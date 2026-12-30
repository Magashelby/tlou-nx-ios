#include "metal.h"

#include <TargetConditionals.h>
#include <atomic>
#include <dispatch/dispatch.h>
#include <mutex>
#include <string.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <unordered_set>

#if defined(HOST_IOS) || (defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE)
#define TLOU_METAL_DISK_ARCHIVE 0
#else
#define TLOU_METAL_DISK_ARCHIVE 1
#endif

namespace {

std::unordered_map<void *, std::string> unsaved;
#if TLOU_METAL_DISK_ARCHIVE
std::unordered_set<void *> from_disk;
#endif
std::string folder;
u64 loaded, compiled;
std::atomic<u64> async_compiled{0};
std::mutex async_lock;
std::unordered_set<std::string> async_pending;
std::unordered_set<std::string> async_failed;
std::unordered_map<std::string, void *> async_ready;

#if TLOU_METAL_DISK_ARCHIVE
dispatch_queue_t save_queue(void) {
    static dispatch_queue_t q = dispatch_queue_create(
        "tlou.metal.libsave",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    return q;
}
#endif

dispatch_queue_t compile_queue(void) {
    static dispatch_queue_t q = dispatch_queue_create(
        "tlou.metal.compile",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INITIATED, 0));
    return q;
}

MTLCompileOptions *compile_options(void) {
    MTLCompileOptions *how = [MTLCompileOptions new];
    how.languageVersion = MTLLanguageVersion3_1;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        how.mathMode = MTLMathModeSafe;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        how.fastMathEnabled = NO;
#pragma clang diagnostic pop
    }
    return how;
}

std::string file_of(const char *source) {
    if (folder.empty()) {
        folder = std::string(host_user_folder()) + "/metal";
#if TLOU_METAL_DISK_ARCHIVE
        mkdir(folder.c_str(), 0755);
#endif
    }
    u64 a = 0xCBF29CE484222325ull, b = 0x9E3779B97F4A7C15ull;
    size_t size = strlen(source);
    for (size_t k = 0; k < size; ++k) a = (a ^ (u8)source[k]) * 0x100000001B3ull, b = (b ^ (u8)source[k]) * 0xBF58476D1CE4E5B9ull, b ^= b >> 31;
    char name[64];
    snprintf(name, sizeof name, "/%016llx%016llx.metallib", a, b);
    return folder + name;
}

#if TLOU_METAL_DISK_ARCHIVE
std::string take_unsaved(id<MTLFunction> function) {
    if (!function) return {};
    void *key = (__bridge void *)function;
    auto entry = unsaved.find(key);
    if (entry == unsaved.end()) return {};
    std::string path = std::move(entry->second);
    unsaved.erase(entry);
    CFRelease(key);
    return path;
}
#endif

}

id<MTLFunction> function_of(const char *source, MTLFunctionType type, const char *what, bool *pending) {
    if (pending) *pending = false;
    std::string path = file_of(source);
    NSError *error = nil;
#if TLOU_METAL_DISK_ARCHIVE
    struct stat about;
    if (!stat(path.c_str(), &about)) {
        id<MTLLibrary> library = [device newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]] error:&error];
        for (NSString *name in library.functionNames) {
            id<MTLFunction> function = [library newFunctionWithName:name];
            if (function.functionType == type) {
                from_disk.insert((__bridge void *)function);
                return ++loaded, function;
            }
        }
    }
#else
    (void)type;
#endif
    if (pending) {
        std::unique_lock<std::mutex> lock(async_lock);
        auto ready = async_ready.find(path);
        if (ready != async_ready.end()) {
            void *ptr = ready->second;
            async_ready.erase(ready);
            lock.unlock();
            id<MTLFunction> function = (__bridge_transfer id<MTLFunction>)ptr;
            ++compiled;
#if TLOU_METAL_DISK_ARCHIVE
            from_disk.erase((__bridge void *)function);
            unsaved[(__bridge_retained void *)function] = path;
#endif
            return function;
        }
        if (async_failed.count(path)) return nil;
        if (async_pending.count(path)) return *pending = true, nil;
        async_pending.insert(path);
        lock.unlock();
        std::string src(source);
        std::string label(what);
        dispatch_async(compile_queue(), ^{
            @autoreleasepool {
                NSError *err = nil;
                id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:src.c_str()]
                                                              options:compile_options()
                                                                error:&err];
                id<MTLFunction> fn = library ? [library newFunctionWithName:@"main0"] : nil;
                if (!fn) {
                    say("Metal refused %s: %.600s", label.c_str(), err ? err.localizedDescription.UTF8String : "unknown");
                    std::lock_guard<std::mutex> g(async_lock);
                    async_pending.erase(path);
                    async_failed.insert(path);
                } else {
                    async_compiled.fetch_add(1, std::memory_order_relaxed);
                    std::lock_guard<std::mutex> g(async_lock);
                    async_pending.erase(path);
                    async_ready[path] = (__bridge_retained void *)fn;
                }
            }
        });
        return *pending = true, nil;
    }
    id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:source] options:compile_options() error:&error];
    if (!library) return say("Metal refused %s: %.600s", what, error.localizedDescription.UTF8String), nil;
    ++compiled;
    id<MTLFunction> function = [library newFunctionWithName:@"main0"];
    if (!function) return nil;
#if TLOU_METAL_DISK_ARCHIVE
    from_disk.erase((__bridge void *)function);
    unsaved[(__bridge_retained void *)function] = path;
#endif
    return function;
}

void library_save(MTLComputePipelineDescriptor *about) {
#if !TLOU_METAL_DISK_ARCHIVE
    (void)about;
    return;
#else
    std::string path = take_unsaved(about.computeFunction);
    if (path.empty()) return;
    if (from_disk.count((__bridge void *)about.computeFunction)) return;
    MTLComputePipelineDescriptor *desc = [about copy];
    dispatch_async(save_queue(), ^{
        @autoreleasepool {
            std::string tmp = path + ".tmp";
            @try {
                id<MTLBinaryArchive> archive = [device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:nil];
                NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp.c_str()]];
                if (archive && [archive addComputePipelineFunctionsWithDescriptor:desc error:nil] && [archive serializeToURL:url error:nil]) {
                    rename(tmp.c_str(), path.c_str());
                } else {
                    unlink(tmp.c_str());
                }
            } @catch (NSException *) {
                unlink(tmp.c_str());
            }
        }
    });
#endif
}

void library_save(MTLRenderPipelineDescriptor *about) {
#if !TLOU_METAL_DISK_ARCHIVE
    (void)about;
    return;
#else
    std::string vpath = take_unsaved(about.vertexFunction);
    std::string fpath = take_unsaved(about.fragmentFunction);
    if (vpath.empty() && fpath.empty()) return;
    if ((about.vertexFunction && from_disk.count((__bridge void *)about.vertexFunction)) ||
        (about.fragmentFunction && from_disk.count((__bridge void *)about.fragmentFunction))) {
        return;
    }
    MTLRenderPipelineDescriptor *desc = [about copy];
    dispatch_async(save_queue(), ^{
        @autoreleasepool {
            const std::string &primary = !vpath.empty() ? vpath : fpath;
            std::string tmp = primary + ".tmp";
            @try {
                id<MTLBinaryArchive> archive = [device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:nil];
                NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp.c_str()]];
                if (archive && [archive addRenderPipelineFunctionsWithDescriptor:desc error:nil] && [archive serializeToURL:url error:nil]) {
                    if (!vpath.empty() && !fpath.empty() && vpath != fpath) {
                        [NSFileManager.defaultManager copyItemAtPath:url.path toPath:[NSString stringWithUTF8String:fpath.c_str()] error:nil];
                    }
                    rename(tmp.c_str(), primary.c_str());
                } else {
                    unlink(tmp.c_str());
                }
            } @catch (NSException *) {
                unlink(tmp.c_str());
            }
        }
    });
#endif
}

void library_print(void) { say("Metal libraries: %llu read from disk, %llu compiled, %zu not saved yet", loaded, compiled, unsaved.size()); }
