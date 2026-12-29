#include "metal.h"

#include <atomic>
#include <dispatch/dispatch.h>
#include <mutex>
#include <string.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>

namespace {

std::unordered_map<void *, std::string> unsaved;
std::string folder;
u64 loaded, compiled;
std::atomic<u64> archive_gen{0};
std::atomic<u64> archive_added{0};
id<MTLBinaryArchive> read_archive = nil;
bool read_archive_ready = false;

dispatch_queue_t save_queue(void) {
    static dispatch_queue_t q = dispatch_queue_create(
        "tlou.metal.libsave",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    return q;
}

const std::string &metal_folder(void) {
    if (folder.empty()) {
        folder = std::string(host_user_folder()) + "/metal";
        mkdir(folder.c_str(), 0755);
    }
    return folder;
}

std::string archive_path(void) {
    return metal_folder() + "/pipelines.metallib";
}

id<MTLBinaryArchive> open_archive(const std::string &path, bool create_empty) {
    @try {
        MTLBinaryArchiveDescriptor *desc = [MTLBinaryArchiveDescriptor new];
        struct stat st;
        if (!stat(path.c_str(), &st) && st.st_size > 0) {
            desc.url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
            NSError *err = nil;
            id<MTLBinaryArchive> arch = [device newBinaryArchiveWithDescriptor:desc error:&err];
            if (arch) return arch;
            say("Metal pipeline archive load failed: %.200s", err ? err.localizedDescription.UTF8String : "unknown");
        }
        if (!create_empty) return nil;
        MTLBinaryArchiveDescriptor *empty = [MTLBinaryArchiveDescriptor new];
        return [device newBinaryArchiveWithDescriptor:empty error:nil];
    } @catch (NSException *e) {
        say("Metal pipeline archive exception: %.200s", e.reason ? e.reason.UTF8String : "unknown");
        return nil;
    }
}

// Only accessed on save_queue().
id<MTLBinaryArchive> writer_archive(const std::string &path) {
    static id<MTLBinaryArchive> arch = nil;
    if (!arch) arch = open_archive(path, true);
    return arch;
}

void schedule_archive_flush(const std::string &path) {
    u64 gen = archive_gen.fetch_add(1, std::memory_order_relaxed) + 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), save_queue(), ^{
        if (archive_gen.load(std::memory_order_relaxed) != gen) return;
        @autoreleasepool {
            @try {
                id<MTLBinaryArchive> arch = writer_archive(path);
                if (!arch) return;
                std::string tmp = path + ".tmp";
                NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp.c_str()]];
                if ([arch serializeToURL:url error:nil]) {
                    rename(tmp.c_str(), path.c_str());
                } else {
                    unlink(tmp.c_str());
                }
            } @catch (NSException *e) {
                say("Metal pipeline archive save exception: %.200s", e.reason ? e.reason.UTF8String : "unknown");
            }
        }
    });
}

std::string file_of(const char *source) {
    const std::string &dir = metal_folder();
    u64 a = 0xCBF29CE484222325ull, b = 0x9E3779B97F4A7C15ull;
    size_t size = strlen(source);
    for (size_t k = 0; k < size; ++k) a = (a ^ (u8)source[k]) * 0x100000001B3ull, b = (b ^ (u8)source[k]) * 0xBF58476D1CE4E5B9ull, b ^= b >> 31;
    char name[64];
    snprintf(name, sizeof name, "/%016llx%016llx.metallib", a, b);
    return dir + name;
}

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

}

id<MTLFunction> function_of(const char *source, MTLFunctionType type, const char *what) {
    std::string path = file_of(source);
    NSError *error = nil;
    struct stat about;
    if (!stat(path.c_str(), &about)) {
        id<MTLLibrary> library = [device newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]] error:&error];
        for (NSString *name in library.functionNames) {
            id<MTLFunction> function = [library newFunctionWithName:name];
            if (function.functionType == type) return ++loaded, function;
        }
    }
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
    id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:source] options:how error:&error];
    if (!library) return say("Metal refused %s: %.600s", what, error.localizedDescription.UTF8String), nil;
    ++compiled;
    id<MTLFunction> function = [library newFunctionWithName:@"main0"];
    unsaved[(__bridge_retained void *)function] = path;
    return function;
}

id<MTLBinaryArchive> library_archive(void) {
    if (!read_archive_ready) {
        read_archive_ready = true;
        std::string path = archive_path();
        read_archive = open_archive(path, false);
        if (read_archive) say("Metal pipeline archive loaded from %s", path.c_str());
    }
    return read_archive;
}

void library_save(MTLComputePipelineDescriptor *about) {
    std::string path = take_unsaved(about.computeFunction);
    if (path.empty()) return;
    std::string apath = archive_path();
    MTLComputePipelineDescriptor *desc = [about copy];
    desc.binaryArchives = nil;
    dispatch_async(save_queue(), ^{
        @autoreleasepool {
            @try {
                id<MTLBinaryArchive> single = [device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:nil];
                std::string tmp = path + ".tmp";
                NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp.c_str()]];
                if (single && [single addComputePipelineFunctionsWithDescriptor:desc error:nil] && [single serializeToURL:url error:nil]) {
                    rename(tmp.c_str(), path.c_str());
                } else {
                    unlink(tmp.c_str());
                }
                id<MTLBinaryArchive> arch = writer_archive(apath);
                if (arch && [arch addComputePipelineFunctionsWithDescriptor:desc error:nil]) {
                    archive_added.fetch_add(1, std::memory_order_relaxed);
                    schedule_archive_flush(apath);
                }
            } @catch (NSException *e) {
                say("Metal compute archive exception: %.200s", e.reason ? e.reason.UTF8String : "unknown");
            }
        }
    });
}

void library_save(MTLRenderPipelineDescriptor *about) {
    std::string vpath = take_unsaved(about.vertexFunction);
    std::string fpath = take_unsaved(about.fragmentFunction);
    if (vpath.empty() && fpath.empty()) return;
    std::string apath = archive_path();
    MTLRenderPipelineDescriptor *desc = [about copy];
    desc.binaryArchives = nil;
    dispatch_async(save_queue(), ^{
        @autoreleasepool {
            @try {
                id<MTLBinaryArchive> single = [device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:nil];
                const std::string &primary = !vpath.empty() ? vpath : fpath;
                std::string tmp = primary + ".tmp";
                NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp.c_str()]];
                if (single && [single addRenderPipelineFunctionsWithDescriptor:desc error:nil] && [single serializeToURL:url error:nil]) {
                    if (!vpath.empty() && !fpath.empty() && vpath != fpath) {
                        [NSFileManager.defaultManager copyItemAtPath:url.path toPath:[NSString stringWithUTF8String:fpath.c_str()] error:nil];
                    }
                    rename(tmp.c_str(), primary.c_str());
                } else {
                    unlink(tmp.c_str());
                }
                id<MTLBinaryArchive> arch = writer_archive(apath);
                if (arch && [arch addRenderPipelineFunctionsWithDescriptor:desc error:nil]) {
                    archive_added.fetch_add(1, std::memory_order_relaxed);
                    schedule_archive_flush(apath);
                }
            } @catch (NSException *e) {
                say("Metal render archive exception: %.200s", e.reason ? e.reason.UTF8String : "unknown");
            }
        }
    });
}

void library_print(void) {
    say("Metal libraries: %llu read from disk, %llu compiled, %llu pipelines archived, %zu not saved yet",
        loaded, compiled, (unsigned long long)archive_added.load(std::memory_order_relaxed), unsaved.size());
}
