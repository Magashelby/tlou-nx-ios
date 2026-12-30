#include "frames.h"
#include "ios_bridge.h"
#include "late.h"
#include "settings.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreHaptics/CoreHaptics.h>
#import <CoreMotion/CoreMotion.h>
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <QuartzCore/CAMetalLayer.h>

#include <atomic>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/vm_map.h>
#include <math.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

namespace {

typedef struct {
    void (*run)(void *);
    void *argument;
    char name[64];
} HostThread;

// Match macOS virtual address layout constraints:
// FREE_AREAS is 5 GiB, so reserve 6 GiB aligned to 64 MiB (GCN_GUEST_PAGE_SHIFT = 26)
// strictly within the 40-bit guest address space (< 1 TiB) for the GPU BDA page table.
constexpr uint64_t GAME_ALIGN = 1ull << 26;
constexpr uint64_t GAME_SPACE_END = 1ull << 40;
constexpr uint64_t GAME_ROOM = 6ull << 30;

constexpr uint32_t AUDIO_BUFFERS = 6;
constexpr uint32_t AUDIO_ROOM = 0x2000;
constexpr uint32_t AUDIO_RATE = 48000;

struct AudioState {
    AudioQueueRef queue;
    AudioQueueBufferRef buffers[AUDIO_BUFFERS];
    dispatch_semaphore_t free_slots;
    uint32_t next;
    bool tried;
    bool ready;
    bool active;
    pthread_mutex_t lock;
};

struct TouchInput {
    std::atomic<uint32_t> buttons{0};
    std::atomic<uint32_t> sticks{0x80808080u}; // lx | ly<<8 | rx<<16 | ry<<24
    std::atomic<uint32_t> triggers{0};         // l2 | r2<<8
};

struct VsyncState {
    pthread_mutex_t lock;
    pthread_cond_t cond;
    uint64_t counter;
};

} // namespace

struct HostPool {
    mach_port_t entry;
    uint64_t size;
};

static thread_local void *local_tls;
static vm_address_t game_space_base;
static void (*crash_report)(uint64_t, uint64_t, const uint64_t *);

static char docs_path[1024];
static char data_path[1024];
static char user_path[1024];
static char settings_path[1024];
static char log_path[1024];
static char image_path[1024];
static char edits_path[1024];

static int log_fd = -1;
static pthread_mutex_t log_lock = PTHREAD_MUTEX_INITIALIZER;

static std::atomic<bool> app_focused{true};
static TouchInput touch_input;
static uint32_t prev_buttons;

static VsyncState vsync = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0};
static AudioState audio = {
    .queue = nullptr,
    .buffers = {},
    .free_slots = nullptr,
    .next = 0,
    .tried = false,
    .ready = false,
    .active = true,
    .lock = PTHREAD_MUTEX_INITIALIZER,
};

static CMMotionManager *motion_manager;
static CHHapticEngine *haptic_engine;
static GCController *active_controller;
static pthread_mutex_t input_lock = PTHREAD_MUTEX_INITIALIZER;

static void *shared_metal_layer;
static pthread_mutex_t layer_lock = PTHREAD_MUTEX_INITIALIZER;

static void init_paths(void) {
    if (docs_path[0]) return;
    @autoreleasepool {
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *docs = paths.firstObject ?: NSTemporaryDirectory();
        strlcpy(docs_path, docs.UTF8String, sizeof docs_path);

        snprintf(data_path, sizeof data_path, "%s/game", docs_path);
        snprintf(user_path, sizeof user_path, "%s/user", docs_path);
        snprintf(settings_path, sizeof settings_path, "%s/" GAME_NAME ".toml", docs_path);
        snprintf(log_path, sizeof log_path, "%s/log.txt", docs_path);

        mkdir(data_path, 0755);
        mkdir(user_path, 0755);

        NSString *bundle_image = [[NSBundle mainBundle] pathForResource:@"image" ofType:@"bin"];
        if (bundle_image && [NSFileManager.defaultManager fileExistsAtPath:bundle_image]) {
            strlcpy(image_path, bundle_image.UTF8String, sizeof image_path);
        } else {
            snprintf(image_path, sizeof image_path, "%s/image.bin", data_path);
        }

        NSString *bundle_edits = [[NSBundle mainBundle] pathForResource:@"edits" ofType:@"bin"];
        if (bundle_edits && [NSFileManager.defaultManager fileExistsAtPath:bundle_edits]) {
            strlcpy(edits_path, bundle_edits.UTF8String, sizeof edits_path);
        } else {
            snprintf(edits_path, sizeof edits_path, "%s/edits.bin", data_path);
        }
    }
}

static void init_controllers_and_motion(void) {
    @autoreleasepool {
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:GCControllerDidConnectNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
                        GCController *ctrl = note.object;
                        pthread_mutex_lock(&input_lock);
                        active_controller = ctrl;
                        pthread_mutex_unlock(&input_lock);
                        ios_controller_connected_callback(true);
                    }];
        [nc addObserverForName:GCControllerDidDisconnectNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
                        pthread_mutex_lock(&input_lock);
                        if (active_controller == note.object) {
                            active_controller = [GCController controllers].firstObject;
                        }
                        bool any = active_controller != nil;
                        pthread_mutex_unlock(&input_lock);
                        ios_controller_connected_callback(any);
                    }];

        pthread_mutex_lock(&input_lock);
        active_controller = [GCController current] ?: [GCController controllers].firstObject;
        bool any = active_controller != nil;
        pthread_mutex_unlock(&input_lock);
        ios_controller_connected_callback(any);

        motion_manager = [[CMMotionManager alloc] init];
        if (motion_manager.deviceMotionAvailable) {
            motion_manager.deviceMotionUpdateInterval = 1.0 / 60.0;
            [motion_manager startDeviceMotionUpdates];
        }

        if ([CHHapticEngine capabilitiesForHardware].supportsHaptics) {
            NSError *err = nil;
            haptic_engine = [[CHHapticEngine alloc] initAndReturnError:&err];
            if (haptic_engine && !err) {
                haptic_engine.playsHapticsOnly = YES;
                haptic_engine.autoShutdownEnabled = YES;
                [haptic_engine startAndReturnError:nil];
            }
        }
    }
}

extern "C" {

uint64_t video_flips(void);
uint64_t render_busy(void);
uint64_t gpu_draws(void);

void ios_get_perf_stats(IOSPerfStats *out) {
    if (!out) return;
    out->flips = video_flips();
    out->gpu_busy_ns = render_busy();
    out->draws = gpu_draws();
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        out->ram_mb = (uint64_t)(info.phys_footprint >> 20);
        out->ram_limit_mb = (uint64_t)((info.phys_footprint + info.limit_bytes_remaining) >> 20);
    } else {
        out->ram_mb = 0;
        out->ram_limit_mb = 0;
    }
}

void ios_set_metal_layer(void *layer) {
    pthread_mutex_lock(&layer_lock);
    shared_metal_layer = layer;
    pthread_mutex_unlock(&layer_lock);
}

void *ios_metal_layer(void) {
    pthread_mutex_lock(&layer_lock);
    void *layer = shared_metal_layer;
    pthread_mutex_unlock(&layer_lock);
    return layer;
}

void ios_metal_layer_size(uint32_t *width, uint32_t *height) {
    pthread_mutex_lock(&layer_lock);
    CAMetalLayer *layer = (__bridge CAMetalLayer *)shared_metal_layer;
    CGSize sz = layer ? layer.drawableSize : CGSizeMake(1280, 720);
    pthread_mutex_unlock(&layer_lock);
    if (width) *width = (uint32_t)(sz.width > 1 ? sz.width : 1280);
    if (height) *height = (uint32_t)(sz.height > 1 ? sz.height : 720);
}

void ios_vsync_signal(void) {
    pthread_mutex_lock(&vsync.lock);
    ++vsync.counter;
    pthread_cond_broadcast(&vsync.cond);
    pthread_mutex_unlock(&vsync.lock);
}

void ios_set_focused(bool focused) {
    app_focused.store(focused, std::memory_order_release);
    ios_audio_set_active(focused);
}

void ios_touch_set_buttons(uint32_t mask) { touch_input.buttons.store(mask, std::memory_order_relaxed); }

void ios_touch_set_sticks(uint8_t lx, uint8_t ly, uint8_t rx, uint8_t ry) {
    uint32_t packed = (uint32_t)lx | ((uint32_t)ly << 8) | ((uint32_t)rx << 16) | ((uint32_t)ry << 24);
    touch_input.sticks.store(packed, std::memory_order_relaxed);
}

void ios_touch_set_triggers(uint8_t l2, uint8_t r2) {
    uint32_t packed = (uint32_t)l2 | ((uint32_t)r2 << 8);
    touch_input.triggers.store(packed, std::memory_order_relaxed);
}

const char *host_image_file(void) {
    init_paths();
    return image_path;
}

const char *host_edits_file(void) {
    init_paths();
    return edits_path;
}

void host_start(void) {
    init_paths();
    pthread_mutex_lock(&log_lock);
    if (log_fd < 0) {
        log_fd = open(log_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    }
    pthread_mutex_unlock(&log_lock);

    @autoreleasepool {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault
                     options:AVAudioSessionCategoryOptionMixWithOthers
                       error:nil];
        [session setPreferredSampleRate:AUDIO_RATE error:nil];
        [session setPreferredIOBufferDuration:0.00533 error:nil];
        [session setActive:YES error:nil];
    }

    init_controllers_and_motion();
    settings_start();

    char info[256];
    int len = snprintf(info, sizeof info, "iOS host started: docs=%s\n", docs_path);
    if (len > 0) host_log(info, (size_t)len);
}

uint64_t host_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
uint64_t host_thread_time(void) { return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); }
uint64_t host_process_time(void) { return clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID); }
bool host_docked(void) { return false; }
void host_notes(HostNotes *out) { memset(out, 0, sizeof *out); }
bool host_clocks(HostClocks *out) {
    (void)out;
    return false;
}

bool host_refresh_wait(void) {
    pthread_mutex_lock(&vsync.lock);
    uint64_t seen = vsync.counter;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_nsec += 50000000L; // 50 ms timeout fallback
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    while (vsync.counter == seen) {
        if (pthread_cond_timedwait(&vsync.cond, &vsync.lock, &ts) == ETIMEDOUT) {
            pthread_mutex_unlock(&vsync.lock);
            return false;
        }
    }
    pthread_mutex_unlock(&vsync.lock);
    return true;
}

uint64_t host_refresh_length(void) { return 16666667ull; }

void host_sleep(uint64_t ns) {
    struct timespec left = {(time_t)(ns / 1000000000ull), (long)(ns % 1000000000ull)};
    while (nanosleep(&left, &left) && errno == EINTR) {
    }
}

static bool wait_for(uint32_t *at, uint32_t expected, uint64_t ns) {
    return os_sync_wait_on_address_with_timeout(at, expected, 4, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, ns) >= 0 || errno != ETIMEDOUT;
}

bool host_wait(uint32_t *at, uint32_t expected, uint64_t ns) {
    if (!ns) return false;
    if (ns < HOST_FOREVER_LOCK) return wait_for(at, expected, ns);
    while (!wait_for(at, expected, HOST_LOOK_AGAIN)) {
        if (__atomic_load_n(at, __ATOMIC_SEQ_CST) == expected) continue;
        wait_was_late(ns == HOST_FOREVER_LOCK, (const uint64_t *)__builtin_frame_address(0));
        break;
    }
    return true;
}

void host_wake(uint32_t *at, bool all) {
    if (all)
        os_sync_wake_by_address_all(at, 4, OS_SYNC_WAKE_BY_ADDRESS_NONE);
    else
        os_sync_wake_by_address_any(at, 4, OS_SYNC_WAKE_BY_ADDRESS_NONE);
}

void host_yield(void) { sched_yield(); }

static void *thread_main(void *argument) {
    HostThread thread = *(HostThread *)argument;
    free(argument);
    pthread_setname_np(thread.name);
    thread.run(thread.argument);
    return nullptr;
}

bool host_thread_start(void (*run)(void *), void *argument, size_t stack, const char *name, uint32_t priority, uint64_t cores) {
    (void)cores;
    HostThread *thread = (HostThread *)calloc(1, sizeof *thread);
    if (!thread) return false;
    thread->run = run;
    thread->argument = argument;
    strlcpy(thread->name, name, sizeof thread->name);
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    qos_class_t qos = QOS_CLASS_USER_INTERACTIVE;
    int rel = -4;
    if (priority <= 300) {
        qos = QOS_CLASS_USER_INTERACTIVE;
        rel = 0;
    } else if (priority <= HOST_PRIORITY_NORMAL) {
        // Keep SceFiosIO / SceFiosZlib / DCLoader above NdJobWorkerThread (matches PS4 prio 699 vs 767)
        // to avoid priority-inversion streaming freezes when workers wait on level chunks.
        bool low_io = name && (strstr(name, "SaveWorker") || strstr(name, "Write CFG") || strstr(name, "NpTrophy"));
        qos = low_io ? QOS_CLASS_USER_INITIATED : QOS_CLASS_USER_INTERACTIVE;
        rel = -2;
    }
    pthread_attr_set_qos_class_np(&attributes, qos, rel);
    size_t min_stack = 512u << 10;
    pthread_attr_setstacksize(&attributes, stack < min_stack ? min_stack : stack);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_t made;
    int problem = pthread_create(&made, &attributes, thread_main, thread);
    pthread_attr_destroy(&attributes);
    if (problem) free(thread);
    return !problem;
}

[[noreturn]] void host_thread_exit(void) { pthread_exit(nullptr); }

uint8_t *host_stack(uint64_t *size) {
    *size = pthread_get_stacksize_np(pthread_self());
    return (uint8_t *)pthread_get_stackaddr_np(pthread_self()) - *size;
}

void host_flush_denormals(bool on) {
    uint64_t control;
    __asm__("mrs %0, fpcr" : "=r"(control));
    control = on ? control | (1ull << 24) : control & ~(1ull << 24);
    __asm__("msr fpcr, %0" : : "r"(control));
}

void *host_thread_local(void) { return local_tls; }
void host_set_thread_local(void *value) { local_tls = value; }

HostPool *host_pool_create(uint64_t size) {
    HostPool *pool = (HostPool *)calloc(1, sizeof *pool);
    if (!pool) return nullptr;
    memory_object_size_t bytes = size;
    kern_return_t problem = mach_make_memory_entry_64(mach_task_self(), &bytes, 0, MAP_MEM_NAMED_CREATE | VM_PROT_READ | VM_PROT_WRITE,
                                                      &pool->entry, MACH_PORT_NULL);
    if (problem != KERN_SUCCESS) {
        char msg[160];
        int len = snprintf(msg, sizeof msg, "iOS mach_make_memory_entry_64(%llu MB) failed: %d (needs increased-memory-limit)\n",
                           (unsigned long long)(size >> 20), problem);
        if (len > 0) host_log(msg, (size_t)len);
        free(pool);
        return nullptr;
    }
    pool->size = bytes;

    // Ask XNU for a 64 MiB-aligned 6 GiB virtual reservation within the process VA space.
    vm_address_t addr = 0;
    problem = vm_map(mach_task_self(), &addr, (vm_size_t)GAME_ROOM, (vm_address_t)(GAME_ALIGN - 1), VM_FLAGS_ANYWHERE,
                     MACH_PORT_NULL, 0, FALSE, VM_PROT_NONE, VM_PROT_NONE, VM_INHERIT_NONE);
    if (problem != KERN_SUCCESS || addr + GAME_ROOM > GAME_SPACE_END) {
        if (problem == KERN_SUCCESS) vm_deallocate(mach_task_self(), addr, (vm_size_t)GAME_ROOM);
        char msg[200];
        int len = snprintf(msg, sizeof msg,
                           "iOS vm_map(6 GB) failed: kr=%d addr=%#llx (needs com.apple.developer.kernel.extended-virtual-addressing)\n",
                           problem, (unsigned long long)addr);
        if (len > 0) host_log(msg, (size_t)len);
        mach_port_deallocate(mach_task_self(), pool->entry);
        free(pool);
        return nullptr;
    }
    game_space_base = addr;
    char msg[128];
    int len = snprintf(msg, sizeof msg, "iOS game virtual space: %#llx - %#llx (pool %llu MB)\n",
                       (unsigned long long)game_space_base, (unsigned long long)(game_space_base + GAME_ROOM),
                       (unsigned long long)(pool->size >> 20));
    if (len > 0) host_log(msg, (size_t)len);
    return pool;
}

bool host_pool_map(HostPool *pool, void *at, uint64_t offset, uint64_t size) {
    vm_address_t address = (vm_address_t)at;
    if (address - game_space_base >= GAME_ROOM || address + size > game_space_base + GAME_ROOM) return false;
    return vm_map(mach_task_self(), &address, (vm_size_t)size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                  pool->entry, (vm_offset_t)offset, FALSE,
                  VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) == KERN_SUCCESS;
}

void *host_reserve(uint64_t size, uint64_t align) {
    vm_address_t address = 0;
    vm_address_t mask = align > 1 ? (vm_address_t)(align - 1) : 0;
    if (vm_map(mach_task_self(), &address, (vm_size_t)size, mask, VM_FLAGS_ANYWHERE, MACH_PORT_NULL, 0, FALSE,
               VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) != KERN_SUCCESS)
        return nullptr;
    return (void *)address;
}

uint64_t host_game_space(void) { return (uint64_t)game_space_base; }

void host_memory_ready(const void *at, uint64_t size) {
    (void)at;
    (void)size;
}

int64_t host_read_at(int file, void *out, uint64_t size, int64_t at) { return pread(file, out, (size_t)size, (off_t)at); }
int64_t host_write_at(int file, const void *data, uint64_t size, int64_t at) { return pwrite(file, data, (size_t)size, (off_t)at); }

static int aside_fd = -1;

int64_t host_aside_open(const char *path) {
    struct stat about;
    aside_fd = open(path, O_RDONLY);
    return aside_fd < 0 || fstat(aside_fd, &about) ? -1 : about.st_size;
}

int64_t host_aside_read(void *out, uint64_t size, int64_t at) { return pread(aside_fd, out, (size_t)size, (off_t)at); }
void host_aside_last(void) {}

void host_release(void *at, uint64_t size) { vm_deallocate(mach_task_self(), (vm_address_t)at, (vm_size_t)size); }

void host_memory_describe(char *out, size_t size) {
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    snprintf(out, size, "iOS footprint %llu MB (limit %llu MB)",
             (unsigned long long)(info.phys_footprint >> 20),
             (unsigned long long)((info.phys_footprint + info.limit_bytes_remaining) >> 20));
}

static uint8_t axis_from_float(float v) {
    float clamped = v < -1.0f ? -1.0f : v > 1.0f ? 1.0f : v;
    int scaled = (int)lroundf((clamped + 1.0f) * 127.5f);
    return (uint8_t)(scaled < 0 ? 0 : scaled > 255 ? 255 : scaled);
}

bool host_pad(HostPad *out) {
    uint32_t buttons = touch_input.buttons.load(std::memory_order_relaxed);
    uint32_t sticks = touch_input.sticks.load(std::memory_order_relaxed);
    uint32_t triggers = touch_input.triggers.load(std::memory_order_relaxed);

    uint8_t lx = (uint8_t)(sticks & 0xFFu);
    uint8_t ly = (uint8_t)((sticks >> 8) & 0xFFu);
    uint8_t rx = (uint8_t)((sticks >> 16) & 0xFFu);
    uint8_t ry = (uint8_t)((sticks >> 24) & 0xFFu);
    uint8_t l2 = (uint8_t)(triggers & 0xFFu);
    uint8_t r2 = (uint8_t)((triggers >> 8) & 0xFFu);

    @autoreleasepool {
        pthread_mutex_lock(&input_lock);
        GCController *ctrl = active_controller;
        pthread_mutex_unlock(&input_lock);

        GCExtendedGamepad *gp = ctrl ? ctrl.extendedGamepad : nil;
        if (gp) {
            // Map physical controller layout to PS4 button bits (same convention as input.c).
            if (gp.buttonA.pressed) buttons |= 0x4000u; // Cross
            if (gp.buttonB.pressed) buttons |= 0x2000u; // Circle
            if (gp.buttonX.pressed) buttons |= 0x8000u; // Square
            if (gp.buttonY.pressed) buttons |= 0x1000u; // Triangle
            if (gp.dpad.up.pressed) buttons |= 0x10u;
            if (gp.dpad.right.pressed) buttons |= 0x20u;
            if (gp.dpad.down.pressed) buttons |= 0x40u;
            if (gp.dpad.left.pressed) buttons |= 0x80u;
            if (gp.leftShoulder.pressed) buttons |= 0x400u;  // L1
            if (gp.rightShoulder.pressed) buttons |= 0x800u; // R1
            if (gp.leftTrigger.pressed || gp.leftTrigger.value > 0.1f) buttons |= 0x100u;   // L2
            if (gp.rightTrigger.pressed || gp.rightTrigger.value > 0.1f) buttons |= 0x200u; // R2
            if (gp.leftThumbstickButton.pressed) buttons |= 0x2u;  // L3
            if (gp.rightThumbstickButton.pressed) buttons |= 0x4u; // R3
            if (gp.buttonMenu.pressed) buttons |= 0x8u;            // Options
            if (gp.buttonOptions.pressed) buttons |= 0x100000u;    // Touchpad / Share

            if ([gp isKindOfClass:[GCDualSenseGamepad class]]) {
                GCDualSenseGamepad *ds = (GCDualSenseGamepad *)gp;
                if (ds.touchpadButton.pressed) buttons |= 0x100000u;
            } else if ([gp isKindOfClass:[GCDualShockGamepad class]]) {
                GCDualShockGamepad *ds4 = (GCDualShockGamepad *)gp;
                if (ds4.touchpadButton.pressed) buttons |= 0x100000u;
            }

            if (fabsf(gp.leftThumbstick.xAxis.value) > 0.05f || fabsf(gp.leftThumbstick.yAxis.value) > 0.05f) {
                lx = axis_from_float(gp.leftThumbstick.xAxis.value);
                ly = axis_from_float(-gp.leftThumbstick.yAxis.value);
            }
            if (fabsf(gp.rightThumbstick.xAxis.value) > 0.05f || fabsf(gp.rightThumbstick.yAxis.value) > 0.05f) {
                rx = axis_from_float(gp.rightThumbstick.xAxis.value);
                ry = axis_from_float(-gp.rightThumbstick.yAxis.value);
            }
            uint8_t gl2 = (uint8_t)lroundf(gp.leftTrigger.value * 255.0f);
            uint8_t gr2 = (uint8_t)lroundf(gp.rightTrigger.value * 255.0f);
            if (gl2 > l2) l2 = gl2;
            if (gr2 > r2) r2 = gr2;
        }
    }

    uint32_t pressed = buttons & ~prev_buttons;
    prev_buttons = buttons;

    out->buttons = buttons;
    out->pressed = pressed;
    out->left[0] = lx;
    out->left[1] = ly;
    out->right[0] = rx;
    out->right[1] = ry;
    out->triggers[0] = l2;
    out->triggers[1] = r2;
    return true;
}

bool host_motion(HostMotion *out) {
    @autoreleasepool {
        CMDeviceMotion *m = motion_manager ? motion_manager.deviceMotion : nil;
        if (!m) return false;
        CMAcceleration acc = m.gravity;
        acc.x += m.userAcceleration.x;
        acc.y += m.userAcceleration.y;
        acc.z += m.userAcceleration.z;
        CMRotationRate rot = m.rotationRate;
        // Landscape-right phone coordinates mapped to DualShock 4 motion frame.
        out->acceleration[0] = (float)acc.y;
        out->acceleration[1] = (float)-acc.x;
        out->acceleration[2] = (float)acc.z;
        out->rotation[0] = (float)rot.y;
        out->rotation[1] = (float)-rot.x;
        out->rotation[2] = (float)rot.z;
        return true;
    }
}

bool host_turning(float *left, float *up) {
    @autoreleasepool {
        CMDeviceMotion *m = motion_manager ? motion_manager.deviceMotion : nil;
        if (!m) return false;
        constexpr float rad_to_deg = 57.2957795f;
        CMRotationRate rot = m.rotationRate;
        CMAcceleration g = m.gravity;
        float len = sqrtf((float)(g.x * g.x + g.y * g.y + g.z * g.z));
        float yaw = len > 0.01f ? -(float)(rot.x * g.x + rot.y * g.y + rot.z * g.z) / len : 0.0f;
        *left = yaw * rad_to_deg;
        *up = (float)rot.y * rad_to_deg;
        return true;
    }
}

void host_rumble(const HostRumble *left, const HostRumble *right) {
    static uint64_t last_pulse_ns;
    float strength = fmaxf(fmaxf(left->low, left->high), fmaxf(right->low, right->high));
    if (strength <= 0.05f || !haptic_engine) return;
    uint64_t now = host_now();
    if (now - last_pulse_ns < 80000000ull) return;
    last_pulse_ns = now;
    @autoreleasepool {
        float intensity = strength > 1.0f ? 1.0f : strength;
        float sharpness = (left->high + right->high) > (left->low + right->low) ? 0.75f : 0.25f;
        CHHapticEventParameter *p_int = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:intensity];
        CHHapticEventParameter *p_shp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
        CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                          parameters:@[p_int, p_shp]
                                                        relativeTime:0
                                                            duration:0.08];
        NSError *err = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
        if (pattern && !err) {
            id<CHHapticPatternPlayer> player = [haptic_engine createPlayerWithPattern:pattern error:&err];
            if (player && !err) [player startAtTime:CHHapticTimeImmediate error:nil];
        }
    }
}

bool host_focused(void) { return app_focused.load(std::memory_order_acquire); }
uint32_t host_stops(void) { return 0; }

static bool speech_archive_exists(const char *lang_name) {
    char p[1200];
    snprintf(p, sizeof p, "%s/build/ps4/main/sound1/streams/speech/%s-sp.psarc", host_data_folder(), lang_name);
    if (access(p, R_OK) == 0) return true;
    strlcat(p, ".lz4b", sizeof p);
    return access(p, R_OK) == 0;
}

int32_t host_language(void) {
    @autoreleasepool {
        NSString *lang = [NSLocale preferredLanguages].firstObject ?: @"en";
        int32_t code = 1;
        if ([lang hasPrefix:@"ja"]) code = 0;
        else if ([lang hasPrefix:@"fr-CA"]) code = 22;
        else if ([lang hasPrefix:@"fr"]) code = 2;
        else if ([lang hasPrefix:@"es-419"] || [lang hasPrefix:@"es-MX"]) code = 20;
        else if ([lang hasPrefix:@"es"]) code = 3;
        else if ([lang hasPrefix:@"de"]) code = 4;
        else if ([lang hasPrefix:@"it"]) code = 5;
        else if ([lang hasPrefix:@"nl"]) code = 6;
        else if ([lang hasPrefix:@"pt-BR"]) code = 17;
        else if ([lang hasPrefix:@"pt"]) code = 7;
        else if ([lang hasPrefix:@"ru"]) code = 8;
        else if ([lang hasPrefix:@"ko"]) code = 9;
        else if ([lang hasPrefix:@"zh-Hant"] || [lang hasPrefix:@"zh-TW"]) code = 10;
        else if ([lang hasPrefix:@"zh"]) code = 11;
        else if ([lang hasPrefix:@"en-GB"]) code = 18;

        // If the shrunk game folder keeps only Russian speech, auto-select Russian
        // even when iOS UI is set to English/Kazakh/other so voices never fail to load.
        if (code != 8 && !speech_archive_exists("english") && speech_archive_exists("russian")) {
            return 8;
        }
        return code;
    }
}

static void audio_callback(void *user, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    (void)user;
    (void)queue;
    (void)buffer;
    if (audio.free_slots) dispatch_semaphore_signal(audio.free_slots);
}

static bool audio_begin(void) {
    pthread_mutex_lock(&audio.lock);
    if (audio.tried) {
        bool ok = audio.ready;
        pthread_mutex_unlock(&audio.lock);
        return ok;
    }
    audio.tried = true;

    AudioStreamBasicDescription fmt = {};
    fmt.mSampleRate = AUDIO_RATE;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBitsPerChannel = 16;
    fmt.mChannelsPerFrame = 2;
    fmt.mBytesPerFrame = 4;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerPacket = 4;

    OSStatus st = AudioQueueNewOutput(&fmt, audio_callback, nullptr, nullptr, nullptr, 0, &audio.queue);
    if (st != noErr || !audio.queue) {
        pthread_mutex_unlock(&audio.lock);
        return false;
    }

    audio.free_slots = dispatch_semaphore_create(AUDIO_BUFFERS);
    for (uint32_t k = 0; k < AUDIO_BUFFERS; ++k) {
        if (AudioQueueAllocateBuffer(audio.queue, AUDIO_ROOM, &audio.buffers[k]) != noErr) {
            AudioQueueDispose(audio.queue, true);
            audio.queue = nullptr;
            pthread_mutex_unlock(&audio.lock);
            return false;
        }
    }

    if (AudioQueueStart(audio.queue, nullptr) != noErr) {
        AudioQueueDispose(audio.queue, true);
        audio.queue = nullptr;
        pthread_mutex_unlock(&audio.lock);
        return false;
    }

    audio.ready = true;
    pthread_mutex_unlock(&audio.lock);
    return true;
}

void ios_audio_set_active(bool active) {
    pthread_mutex_lock(&audio.lock);
    audio.active = active;
    if (audio.ready && audio.queue) {
        if (active) AudioQueueStart(audio.queue, nullptr);
        else AudioQueuePause(audio.queue);
    }
    pthread_mutex_unlock(&audio.lock);
}

static inline int16_t pcm16(float value) {
    return (int16_t)(value > 1.0f ? 32767 : value < -1.0f ? -32767 : value * 32767.0f);
}

bool host_sound(const void *samples, uint32_t count, uint32_t channels, bool real) {
    if (!audio.active || count * 4 > AUDIO_ROOM || !audio_begin()) return false;
    if (dispatch_semaphore_wait(audio.free_slots, dispatch_time(DISPATCH_TIME_NOW, 100000000LL)) != 0) return false;

    AudioQueueBufferRef buf = audio.buffers[audio.next % AUDIO_BUFFERS];
    int16_t *out = (int16_t *)buf->mAudioData;
    uint32_t right = channels > 1 ? 1u : 0u;

    for (uint32_t k = 0; k < count; ++k) {
        const uint32_t at = k * channels;
        if (real) {
            const float *in = (const float *)samples;
            float left = in[at], other = in[at + right];
            if (channels == 8) {
                float centre = in[at + 2] * 0.7f;
                left += centre + (in[at + 4] + in[at + 6]) * 0.5f;
                other += centre + (in[at + 5] + in[at + 7]) * 0.5f;
            }
            out[2 * k] = pcm16(left);
            out[2 * k + 1] = pcm16(other);
        } else {
            const int16_t *in = (const int16_t *)samples;
            out[2 * k] = in[at];
            out[2 * k + 1] = in[at + right];
        }
    }
    buf->mAudioDataByteSize = count * 4;
    if (AudioQueueEnqueueBuffer(audio.queue, buf, 0, nullptr) != noErr) {
        dispatch_semaphore_signal(audio.free_slots);
        return false;
    }
    ++audio.next;
    return true;
}

const char *host_data_folder(void) {
    init_paths();
    const char *p = option_text(SET_GAME_DATA);
    return p ? p : data_path;
}

const char *host_user_folder(void) {
    init_paths();
    const char *p = option_text(SET_GAME_USER);
    return p ? p : user_path;
}

const char *host_settings_file(void) {
    init_paths();
    return settings_path;
}

void host_log(const char *text, size_t size) {
    pthread_mutex_lock(&log_lock);
    if (log_fd >= 0) {
        size_t done = 0;
        while (done < size) {
            ssize_t w = write(log_fd, text + done, size - done);
            if (w <= 0) break;
            done += (size_t)w;
        }
    }
    (void)write(STDERR_FILENO, text, size);
    pthread_mutex_unlock(&log_lock);
}

[[noreturn]] void host_abort(void) {
    if (log_fd >= 0) fsync(log_fd);
    _exit(3);
}

bool host_readable(uint64_t at) {
    if (at < 0x10000 || (at >> 48)) return false;
    uint8_t byte = 0;
    vm_size_t got = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)at, 1, (vm_address_t)&byte, &got) == KERN_SUCCESS && got == 1;
}

static bool thread_place(thread_t thread, HostPlace *out) {
    arm_thread_state64_t state;
    mach_msg_type_number_t size = ARM_THREAD_STATE64_COUNT;
    if (thread_suspend(thread) != KERN_SUCCESS) return false;
    bool known = thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &size) == KERN_SUCCESS;
    if (known) frames_walk(out, arm_thread_state64_get_pc(state), arm_thread_state64_get_lr(state), arm_thread_state64_get_fp(state));
    thread_resume(thread);
    pthread_t owner = pthread_from_mach_thread_np(thread);
    out->name[0] = 0;
    if (owner) pthread_getname_np(owner, out->name, sizeof out->name);
    return known;
}

uint32_t host_threads_where(HostPlace *out, uint32_t room) {
    thread_act_array_t list;
    mach_msg_type_number_t count;
    uint32_t found = 0;
    if (task_threads(mach_task_self(), &list, &count) != KERN_SUCCESS) return 0;
    for (uint32_t k = 0; k < count; ++k) {
        if (found < room && list[k] != pthread_mach_thread_np(pthread_self())) found += thread_place(list[k], &out[found]);
        mach_port_deallocate(mach_task_self(), list[k]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, count * sizeof *list);
    return found;
}

uint64_t host_symbol(uint64_t pc, const char **name) {
    Dl_info info;
    *name = "?";
    if (!dladdr((void *)pc, &info) || !info.dli_sname) return 0;
    *name = info.dli_sname;
    return pc - (uint64_t)info.dli_saddr;
}

static void on_signal(int number, siginfo_t *info, void *context) {
    const ucontext_t *state = (const ucontext_t *)context;
    const arm_thread_state64_t *thread = (const arm_thread_state64_t *)&state->uc_mcontext->__ss;
    uint64_t registers[33];
    memcpy(registers, thread->__x, sizeof thread->__x);
    registers[29] = arm_thread_state64_get_fp(*thread);
    registers[30] = arm_thread_state64_get_lr(*thread);
    registers[31] = arm_thread_state64_get_sp(*thread);
    registers[32] = (uint64_t)number;
    if (crash_report) crash_report(arm_thread_state64_get_pc(*thread), (uint64_t)info->si_addr, registers);
    if (log_fd >= 0) fsync(log_fd);
    _exit(4);
}

void host_install_crash_report(void (*report)(uint64_t, uint64_t, const uint64_t *)) {
    crash_report = report;
    stack_t stack = {.ss_sp = malloc(256 << 10), .ss_size = 256 << 10};
    sigaltstack(&stack, nullptr);
    struct sigaction action = {};
    action.sa_sigaction = on_signal;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    const int signals[5] = {SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE};
    for (int k = 0; k < 5; ++k) sigaction(signals[k], &action, nullptr);
}

} // extern "C"
