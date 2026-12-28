#include "runtime.h"

#include <float.h>
#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

char IMPORT(_Stdout)[512] __attribute__((aligned(16)));
char IMPORT(_Stderr)[512] __attribute__((aligned(16)));
u64 IMPORT(Need_sceLibc)[2];
u64 IMPORT(__stack_chk_guard)[2] = {0x5AFE57AC4B1D0000ull};

typedef struct {
    i32 digits, mantissa_digits, largest_ten, largest_two, smallest_ten, smallest_two;
    _Alignas(16) float epsilon;
    _Alignas(16) float largest;
    _Alignas(16) float smallest;
} FloatLimits;

_Static_assert(offsetof(FloatLimits, epsilon) == 0x20, "limits of a float as the library of the PS4 lays them out");

const FloatLimits IMPORT(_Flt) = {FLT_DIG, FLT_MANT_DIG, FLT_MAX_10_EXP, FLT_MAX_EXP, FLT_MIN_10_EXP, FLT_MIN_EXP, FLT_EPSILON, FLT_MAX, FLT_MIN};

void *IMPORT(malloc)(u64 size) { return malloc(size ? size : 1); }
void IMPORT(free)(void *at) { free(at); }
void *IMPORT(memalign)(u64 align, u64 size) {
    align = align < 16 ? 16 : align;
    return aligned_alloc(align, size ? (size + align - 1) & ~(align - 1) : align);
}
void *IMPORT(memcpy)(void *a, const void *b, u64 n) { return memcpy(a, b, n); }
void *IMPORT(memmove)(void *a, const void *b, u64 n) { return memmove(a, b, n); }
void *IMPORT(memset)(void *a, i32 b, u64 n) { return memset(a, b, n); }
i32 IMPORT(memcmp)(const void *a, const void *b, u64 n) { return memcmp(a, b, n); }
void *IMPORT(memchr)(const void *a, i32 b, u64 n) { return memchr(a, b, n); }

typedef struct {
    GuestFn *compare;
    Thread *context;
    u64 rsp;
} Order;

static int compared(const Order *order, const void *a, const void *b) {
    return (int)guest_call_at(order->rsp, order->context, order->compare, (u64)a, (u64)b, 0, 0).rax;
}
#if HOST_MAC || HOST_IOS
static int ordered(void *data, const void *a, const void *b) { return compared(data, a, b); }
#else
static int ordered(const void *a, const void *b, void *data) { return compared(data, a, b); }
#endif
void IMPORT(qsort)(void *base, u64 count, u64 size, GuestFn *compare, u64 e, u64 f, u64 rsp, Thread *c) {
    Order order = {compare, c, rsp};
#if HOST_MAC || HOST_IOS
    qsort_r(base, count, size, &order, ordered);
#else
    qsort_r(base, count, size, ordered, &order);
#endif
}
void *IMPORT(bsearch)(const void *key, const u8 *base, u64 count, u64 size, GuestFn *compare, u64 f, u64 rsp, Thread *c) {
    for (u64 low = 0, high = count; low < high;) {
        u64 middle = (low + high) / 2;
        i32 side = (i32)guest_call_at(rsp, c, compare, (u64)key, (u64)(base + middle * size), 0, 0).rax;
        if (!side) return (void *)(base + middle * size);
        if (side < 0) high = middle;
        else low = middle + 1;
    }
    return NULL;
}
i32 IMPORT(rand)(void) { return rand() & 0x7FFFFFFF; }

float IMPORT(acosf)(float a) { return acosf(a); }
float IMPORT(asinf)(float a) { return asinf(a); }
float IMPORT(atanf)(float a) { return atanf(a); }
float IMPORT(atan2f)(float a, float b) { return atan2f(a, b); }
double IMPORT(atan2)(double a, double b) { return atan2(a, b); }
float IMPORT(tanf)(float a) { return tanf(a); }
float IMPORT(expf)(float a) { return expf(a); }
float IMPORT(exp2f)(float a) { return exp2f(a); }
float IMPORT(powf)(float a, float b) { return powf(a, b); }
double IMPORT(pow)(double a, double b) { return pow(a, b); }
double IMPORT(fmod)(double a, double b) { return fmod(a, b); }
float IMPORT(fmodf)(float a, float b) { return fmodf(a, b); }
float IMPORT(modff)(float a, float *whole) { return modff(a, whole); }
i64 IMPORT(lroundf)(float a) { return lroundf(a); }
i32 IMPORT(__isinff)(float a) { return isinf(a) != 0; }
float IMPORT(_FSin)(float a, u32 quarter) {
    float value = quarter & 1 ? cosf(a) : sinf(a);
    return quarter & 2 ? -value : value;
}
double IMPORT(_Sin)(double a, u32 quarter) {
    double value = quarter & 1 ? cos(a) : sin(a);
    return quarter & 2 ? -value : value;
}
float IMPORT(_FSinh)(float a, float scale) { return scale * sinhf(a); }
float IMPORT(_FLog)(float a, i32 decimal) { return decimal > 0 ? log10f(a) : decimal < 0 ? log2f(a) : logf(a); }

static u32 once_lock, once_sequence;
i32 IMPORT(__cxa_guard_acquire)(u8 *guard) {
    if (__atomic_load_n(guard, __ATOMIC_ACQUIRE)) return 0;
    for (;;) {
        u32 seen = __atomic_load_n(&once_sequence, __ATOMIC_SEQ_CST);
        lock_take(&once_lock);
        bool done = guard[0], busy = guard[1];
        if (!done && !busy) guard[1] = 1;
        lock_give(&once_lock);
        if (done) return 0;
        if (!busy) return 1;
        host_wait(&once_sequence, seen, HOST_FOREVER);
    }
}
void IMPORT(__cxa_guard_release)(u8 *guard) {
    lock_take(&once_lock);
    guard[1] = 0;
    __atomic_store_n(guard, 1, __ATOMIC_RELEASE);
    lock_give(&once_lock);
    __atomic_add_fetch(&once_sequence, 1, __ATOMIC_SEQ_CST);
    host_wake(&once_sequence, true);
}
i32 IMPORT(__cxa_atexit)(u64 function, u64 argument, u64 module) { return 0; }
i32 IMPORT(atexit)(u64 function) { return 0; }
void IMPORT(_init_env)(void) {}
void IMPORT(catchReturnFromMain)(i32 code) { say("main returned %d", code); }
_Noreturn void IMPORT(exit)(i32 code) { stop("the game exited with code %d", code); }
_Noreturn void IMPORT(__stack_chk_fail)(void) { stop("the game's stack is damaged"); }
_Noreturn void IMPORT(__cxa_pure_virtual)(void) { stop("pure virtual call"); }
u64 IMPORT(_ZSt15set_new_handlerPFvvE)(u64 handler) { return 0; }
_Noreturn void IMPORT(_ZSt11_Xbad_allocv)(void) { stop("bad_alloc"); }
_Noreturn void IMPORT(_ZSt14_Xlength_errorPKc)(const char *what) { stop("length_error %s", what); }
_Noreturn void IMPORT(_ZSt14_Xout_of_rangePKc)(const char *what) { stop("out_of_range %s", what); }
const char *IMPORT(_ZSt13_Syserror_mapi)(i32 code) { return "system error"; }

FILE *IMPORT(fopen)(const char *path, const char *mode) {
    char real[1024];
    if (!guest_path(path, real, sizeof real)) return NULL;
    if (option(SET_TRACE_FILES)) say("fopen %s", path);
    return fopen(real, mode);
}
i32 IMPORT(fclose)(FILE *file) { return fclose(file); }
u64 IMPORT(fread)(void *out, u64 size, u64 count, FILE *file) { return host_memory_ready(out, size * count), fread(out, size, count, file); }
u64 IMPORT(fwrite)(const void *in, u64 size, u64 count, FILE *file) {
    if ((char *)file != IMPORT(_Stdout) && (char *)file != IMPORT(_Stderr)) return fwrite(in, size, count, file);
    host_log(in, size * count);
    return count;
}
i32 IMPORT(fputs)(const char *text, FILE *file) { return (i32)IMPORT(fwrite)(text, 1, strlen(text), file); }
i32 IMPORT(fflush)(FILE *file) { return (char *)file == IMPORT(_Stdout) || (char *)file == IMPORT(_Stderr) ? 0 : fflush(file); }
i32 IMPORT(fseek)(FILE *file, i64 at, i32 from) { return fseek(file, at, from); }
i64 IMPORT(ftell)(FILE *file) { return ftell(file); }
i32 IMPORT(remove)(const char *path) {
    char real[1024];
    return guest_path(path, real, sizeof real) ? remove(real) : -1;
}
