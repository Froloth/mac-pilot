#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "imports.h"
#include "resident.h"
#import "SwiftUIBridge-Swift.h"
#define MAC_CU_SWIFTUI_BRIDGE 1
#include <CommonCrypto/CommonDigest.h>
#include <atomic>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <uuid/uuid.h>
#if __has_feature(objc_arc) || !defined(OBJC_ZEROCOST_EXCEPTIONS)
#error This helper requires explicit MRC and Objective-C exceptions
#endif

static constexpr int kReadFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC;
static std::atomic<int> admission{0}, operationContexts{0};
struct Operation { ResidentRequest request; int directory; unsigned char *payload; };
static void callback(void *opaque);

static uint64_t millis(void) { struct timeval t; gettimeofday(&t, NULL); return (uint64_t)t.tv_sec * 1000 + t.tv_usec / 1000; }
static uint64_t nanos(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec; }
static BOOL fileShape(int fd, off_t len) {
    struct stat s;
    return fd >= 0 && !fstat(fd, &s) && S_ISREG(s.st_mode) && s.st_uid == getuid() && !(s.st_mode & 077) && s.st_nlink == 1 && s.st_size == len;
}
static int privateDirectory(const char *path) {
    if (!path || path[0] != '/' || strnlen(path, 1024) >= 1024) return -1;
    char copy[1024]; strlcpy(copy, path + 1, sizeof(copy));
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    char *save = NULL, *part = strtok_r(copy, "/", &save);
    if (!part) { close(fd); return -1; }
    for (; part && fd >= 0; part = strtok_r(NULL, "/", &save)) {
        if (!strcmp(part, ".") || !strcmp(part, "..")) { close(fd); return -1; }
        int next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); close(fd); fd = next;
    }
    struct stat s;
    if (fd >= 0 && !fstat(fd, &s) && S_ISDIR(s.st_mode) && s.st_uid == getuid() && !(s.st_mode & 077)) return fd;
    if (fd >= 0) close(fd);
    return -1;
}
static BOOL readRequest(int dir, ResidentRequest *r, unsigned char **payload) {
    int fd = openat(dir, "request.bin", kReadFlags); struct stat s;
    BOOL ok = fd >= 0 && !fstat(fd, &s) && s.st_size > (off_t)sizeof(*r) && s.st_size <= (off_t)sizeof(*r) + 65536
        && fileShape(fd, s.st_size) && pread(fd, r, sizeof(*r), 0) == sizeof(*r)
        && r->payloadLength > 0 && r->payloadLength <= 65536 && s.st_size == (off_t)(sizeof(*r) + r->payloadLength);
    if (ok) ok = (*payload = (unsigned char *)malloc((size_t)r->payloadLength))
        && pread(fd, *payload, (size_t)r->payloadLength, sizeof(*r)) == (ssize_t)r->payloadLength;
    if (fd >= 0) close(fd);
    if (!ok && *payload) { free(*payload); *payload = NULL; }
    return ok;
}
static BOOL publish(int dir, const char *name, const char *bytes, size_t len) {
    if (!len || len > 16777216) return NO;
    char tmp[64]; snprintf(tmp, sizeof(tmp), "%s.stage", name);
    int fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    BOOL ok = write(fd, bytes, len) == (ssize_t)len && !fsync(fd);
    if (close(fd)) ok = NO;
    if (ok) ok = !linkat(dir, tmp, dir, name, 0);
    unlinkat(dir, tmp, 0);
    return ok && !fsync(dir);
}
__attribute__((format(printf, 3, 4)))
static BOOL publishFmt(int dir, const char *name, const char *fmt, ...) {
    char buf[2048]; va_list ap; va_start(ap, fmt); int n = vsnprintf(buf, sizeof(buf), fmt, ap); va_end(ap);
    return n > 0 && (size_t)n < sizeof(buf) && publish(dir, name, buf, (size_t)n);
}
static int cancelled(int dir, const char *digest) {
    int fd = openat(dir, "cancel", kReadFlags);
    if (fd < 0) return errno == ENOENT ? 0 : -1;
    char b[64]; BOOL ok = fileShape(fd, sizeof(b)) && pread(fd, b, sizeof(b), 0) == sizeof(b) && !memcmp(b, digest, sizeof(b));
    close(fd); return ok ? 1 : -1;
}
static BOOL textField(const char *s, size_t n) {
    size_t len = strnlen(s, n);
    if (!len || len == n) return NO;
    for (size_t i = 0; i < len; ++i) if (s[i] < 32 || s[i] > 126 || s[i] == '"' || s[i] == '\\') return NO;
    for (size_t i = len; i < n; ++i) if (s[i]) return NO;
    return YES;
}
static BOOL uuidField(const char *s) { uuid_t v; return strnlen(s, 37) == 36 && !uuid_parse(s, v); }
static BOOL validRequest(const ResidentRequest *r, const unsigned char *payload) {
    uint64_t now = millis();
    if (memcmp(r->magic, "MCURP2\0", 8) || r->abi != 2 || r->sequence < 1 || r->sequence > 4096 || r->pid != (uint64_t)getpid()
        || r->startUsec >= 1000000 || !uuidField(r->owner) || !uuidField(r->operationID) || !uuidField(r->device) || !uuidField(r->imageUUID)
        || !textField(r->executable, sizeof(r->executable)) || !textField(r->image, sizeof(r->image))
        || r->digest[64] || r->expiresUnixMS < now || r->expiresUnixMS > now + 120000) return NO;
    unsigned char d[CC_SHA256_DIGEST_LENGTH]; char hex[65]; CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx); CC_SHA256_Update(&ctx, r, (CC_LONG)offsetof(ResidentRequest, digest));
    CC_SHA256_Update(&ctx, payload, (CC_LONG)r->payloadLength); CC_SHA256_Final(d, &ctx);
    for (int i = 0; i < 32; ++i) snprintf(hex + 2 * i, 3, "%02x", d[i]);
    return !memcmp(hex, r->digest, 65);
}
static BOOL identity(const ResidentRequest *r, int *traced) {
    struct kinfo_proc info{}; int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()}; size_t sz = sizeof(info);
    if (sysctl(mib, 4, &info, &sz, NULL, 0) || sz != sizeof(info)) return NO;
    *traced = (info.kp_proc.p_flag & P_TRACED) != 0;
    char path[1024], res[PATH_MAX]; uint32_t n = sizeof(path); const char *dev = getenv("SIMULATOR_UDID");
    return !_NSGetExecutablePath(path, &n) && realpath(path, res) && !strcmp(res, r->executable) && dev && !strcasecmp(dev, r->device)
        && (uint64_t)info.kp_proc.p_starttime.tv_sec == r->startSec && (uint64_t)info.kp_proc.p_starttime.tv_usec == r->startUsec;
}
static BOOL imageIdentity(const ResidentRequest *r, Dl_info *img, char outUUID[37]) {
    char res[PATH_MAX];
    if (!dladdr((void *)&callback, img) || !img->dli_fbase || !img->dli_fname || !realpath(img->dli_fname, res) || strcmp(res, r->image)) return NO;
    const auto *hdr = (const struct mach_header_64 *)img->dli_fbase;
    if (hdr->magic != MH_MAGIC_64 || hdr->ncmds > 1024 || hdr->sizeofcmds > 1024 * 1024) return NO;
    const uint8_t *p = (const uint8_t *)(hdr + 1), *end = p + hdr->sizeofcmds;
    for (uint32_t i = 0; i < hdr->ncmds; ++i) {
        if (p + sizeof(struct load_command) > end) return NO;
        const auto *c = (const struct load_command *)p;
        if (c->cmdsize < sizeof(*c) || c->cmdsize > (size_t)(end - p)) return NO;
        if (c->cmd == LC_UUID && c->cmdsize == sizeof(struct uuid_command)) {
            uuid_unparse_upper(((const struct uuid_command *)c)->uuid, outUUID);
            return !strcasecmp(outUUID, r->imageUUID);
        }
        p += c->cmdsize;
    }
    return NO;
}
static NSMutableDictionary *executeOperation(NSMutableDictionary *q, Operation *nativeOp) {
    auto operationCancelled = [&]() -> BOOL {
        return cancelled(nativeOp->directory, nativeOp->request.digest) != 0 || millis() > nativeOp->request.expiresUnixMS;
    };
    auto operationEntering = [&]() {
        if (!publishFmt(nativeOp->directory, "entered.json", "{\"phase\":\"entered\",\"monotonicNS\":%llu}", (unsigned long long)nanos()))
            @throw [NSException exceptionWithName:@"MacCUEntryPublication" reason:nil userInfo:nil];
    };
#include "operation.inc"
    return out;
}
static void callback(void *opaque) {
    Operation *op = (Operation *)opaque; int fd = op->directory, traced = -1;
    Dl_info img{}; char outUUID[37] = {0}; uint64_t cbAt = nanos(), workAt = 0;
    unsigned char *staged = NULL; size_t stagedLen = 0; BOOL quarantined = YES, cancelledAfter = NO;
    @autoreleasepool {
        @try {
            if (identity(&op->request, &traced) && imageIdentity(&op->request, &img, outUUID) && pthread_main_np() && traced == 0) {
                NSData *in = [NSData dataWithBytes:op->payload length:(NSUInteger)op->request.payloadLength];
                NSMutableDictionary *q = [NSJSONSerialization JSONObjectWithData:in options:NSJSONReadingMutableContainers error:NULL];
                if ([q isKindOfClass:[NSMutableDictionary class]] && [q[@"schemaVersion"] isEqual:@2]
                    && [q[@"operationID"] isEqual:[NSString stringWithUTF8String:op->request.operationID]]
                    && [q[@"ownerID"] isEqual:[NSString stringWithUTF8String:op->request.owner]]
                    && [q[@"sequence"] unsignedLongLongValue] == op->request.sequence
                    && [@[@"capture", @"edit", @"revert", @"release"] containsObject:q[@"kind"]]) {
                    NSMutableDictionary *ans = executeOperation(q, op);
                    cancelledAfter = cancelled(fd, op->request.digest) != 0;
                    quarantined = cancelledAfter || [@[@"uncertain", @"enteredUnverified"] containsObject:ans[@"mutationOutcome"]];
                    ans[@"validationOnly"] = q[@"validationOnly"];
                    NSData *bytes = [NSJSONSerialization dataWithJSONObject:ans options:0 error:NULL];
                    if (bytes && bytes.length <= 16777216 && (staged = (unsigned char *)malloc(bytes.length))) {
                        stagedLen = bytes.length; memcpy(staged, bytes.bytes, stagedLen);
                    }
                }
            }
        } @catch (id) { quarantined = YES; }
        workAt = nanos();
        if (!publishFmt(fd, "work-finished.json", "{\"phase\":\"workFinished\",\"monotonicNS\":%llu}", (unsigned long long)workAt))
            quarantined = YES;
    }
    uint64_t poolAt = nanos(); char opID[37], dig[65];
    strlcpy(opID, op->request.operationID, sizeof(opID)); strlcpy(dig, op->request.digest, sizeof(dig));
    free(op->payload); memset(op, 0, sizeof(*op)); free(op); operationContexts.fetch_sub(1);
    BOOL ansPub = staged && publish(fd, "answer.json", (const char *)staged, stagedLen); free(staged);
    if (!ansPub) quarantined = YES;
    BOOL ok = publishFmt(fd, "terminal.json",
        "{\"abi\":2,\"operationID\":\"%s\",\"requestDigest\":\"%s\",\"mainThread\":%s,\"traced\":%d,\"callbackPC\":%llu,\"imageUUID\":\"%s\","
        "\"callbackNS\":%llu,\"workFinishedNS\":%llu,\"poolExitedNS\":%llu,\"publicationNS\":%llu,\"poolExited\":true,\"operationContexts\":%d,"
        "\"quarantined\":%s,\"cancelObserved\":%s,\"answerPublished\":%s}",
        opID, dig, pthread_main_np() ? "true" : "false", traced, (unsigned long long)(uintptr_t)&callback, outUUID,
        (unsigned long long)cbAt, (unsigned long long)workAt, (unsigned long long)poolAt, (unsigned long long)nanos(),
        operationContexts.load(), quarantined ? "true" : "false", cancelledAfter ? "true" : "false", ansPub ? "true" : "false");
    admission.store(ok && !quarantined ? 0 : 2); close(fd);
}
int mac_cu_resident_submit_v2(const char *directory) {
    if (!pthread_main_np()) return -1;
    int fd = privateDirectory(directory); if (fd < 0) return -2;
    ResidentRequest req; unsigned char *payload = NULL; int traced = -1; Dl_info img{}; char outUUID[37] = {0};
    auto fail = [&](int code, BOOL q) { free(payload); close(fd); if (q) admission.store(2); return code; };
    if (!readRequest(fd, &req, &payload) || !validRequest(&req, payload)
        || !identity(&req, &traced) || !imageIdentity(&req, &img, outUUID) || traced != 1) return fail(-3, NO);
    int expected = 0; if (!admission.compare_exchange_strong(expected, 1)) return fail(-5, NO);
    Operation *op = (Operation *)calloc(1, sizeof(*op)); if (!op) return fail(-6, YES);
    op->request = req; op->directory = fd; op->payload = payload; operationContexts.fetch_add(1);
    if (!publishFmt(fd, "accepted.json", "{\"phase\":\"accepted\",\"monotonicNS\":%llu,\"operationID\":\"%s\",\"requestDigest\":\"%s\"}",
                    (unsigned long long)nanos(), req.operationID, req.digest)) {
        free(op); operationContexts.fetch_sub(1); return fail(-7, YES);
    }
    dispatch_async_f(dispatch_get_main_queue(), op, callback);
    return 1;
}
