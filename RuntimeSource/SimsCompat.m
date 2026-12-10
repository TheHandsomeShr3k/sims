// SimsCompat.dylib — macOS→iOS compatibility layer for the Sims 4 iPad port (Phase 2).
// Provides every macOS-only symbol the game binaries import (AppKit classes + data + NSApplicationMain,
// CoreGraphics display API, LaunchServices, CoreAudio/AudioUnit HAL, libSystem $DARWIN_EXTSN) so the
// retargeted binaries load on iOS and reach the game's main / first AppKit use.
//
// Phase 2 goal: LOAD + reach main. Classes exist and are subclassable; unknown selectors are swallowed
// (logged once) instead of crashing, so bring-up surfaces the real call sites one by one. Real behaviour
// (windows, input, text) is Phase 3, built on the UIKit objects created here.
//
// Build (see build_compat.sh): xcrun -sdk iphoneos clang -arch arm64 -dynamiclib -fobjc-arc
//   -install_name @rpath/SimsCompat.dylib -miphoneos-version-min=14.0
//   -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics
//   -framework AudioToolbox -framework AVFoundation -Wl,-reexport_framework,CoreServices -o SimsCompat.dylib SimsCompat.m

#import <UIKit/UIKit.h>
#include "PortContentGuide.h"
#include "PortUIScale.h"
#include "PortCompanion.h"
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#include <os/log.h>
#include <os/lock.h>
#include <stdarg.h>
#include <sys/time.h>
#include <dirent.h>
#include <time.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdatomic.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <dlfcn.h>
#include <pwd.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <execinfo.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);  // <libproc.h> is macOS-only
#include <string.h>
#include <unistd.h>
#include <stdlib.h>

static os_log_t simlog(void) {
    static os_log_t l; static dispatch_once_t once;
    dispatch_once(&once, ^{ l = os_log_create("com.sims4.compat", "shim"); });
    return l;
}
// Event log mirror: every SHIMLOG line is also appended to <container>/Documents/SimsCompat.log, so the
// log can be pulled off the device over Finder file sharing and shared for diagnosis. The os_log
// annotations (%{public}…) are stripped to plain conversions and the SAME varargs are formatted with
// NSString (which accepts %@/%s/%d/%lx), so each file line matches its Console line. The env loader logs
// key names only, so no secret is ever written here. The macro keeps the literal os_log call (annotations
// must be compile-time) and additionally calls the file sink; args are read-only, so double-evaluation is safe.
static void sc_log_strip(const char *in, char *out, size_t cap) {
    size_t o = 0;
    for (size_t i = 0; in[i] && o + 1 < cap; ) {
        if (in[i] == '%' && in[i + 1] == '{') {            // "%{annotation}conv" -> "%conv"
            out[o++] = '%'; i += 2;
            while (in[i] && in[i] != '}') i++;
            if (in[i] == '}') i++;
        } else out[o++] = in[i++];
    }
    out[o] = 0;
}
// Fixed-capacity diagnostics. Only the utility queue owns the FILE. Normal calls
// enqueue; explicit fatal/exit paths and SIMS_SYNC_FILELOG=1 use synchronous I/O.
// A crash/jetsam can lose the asynchronous tail. This is not signal-handler safe.
#define SC_FILELOG_SLOTS 64
#define SC_FILELOG_TEXT 2048
#define SC_FILELOG_LIMIT (1024u * 1024u)
typedef struct { struct timeval time; char text[SC_FILELOG_TEXT]; } SCFileLogRecord;
static SCFileLogRecord sc_filelog_records[SC_FILELOG_SLOTS];
static os_unfair_lock sc_filelog_lock = OS_UNFAIR_LOCK_INIT;
static unsigned sc_filelog_head, sc_filelog_count;
static uint64_t sc_filelog_dropped;
static dispatch_queue_t sc_filelog_queue;
static dispatch_source_t sc_filelog_events;
static const char sc_filelog_queue_key;
static char sc_filelog_path[PATH_MAX], sc_filelog_previous[PATH_MAX];
static FILE *sc_filelog_stream;
static size_t sc_filelog_bytes;
static time_t sc_filelog_launch_time;
static double sc_filelog_retry_after;
static uint64_t sc_filelog_io_failures;
static BOOL sc_filelog_opened, sc_filelog_sync;
static _Thread_local BOOL sc_filelog_force_sync;

static size_t sc_filelog_utf8_prefix(const char *text, size_t capacity) {
    size_t n = strnlen(text, capacity);
    if (n == capacity) while (n && (((unsigned char)text[n] & 0xc0) == 0x80)) n--;
    return n;
}
static double sc_filelog_clock(void) {
    struct timespec now = {0}; clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}
static void sc_filelog_io_failed(void) {
    if (sc_filelog_io_failures != UINT64_MAX) sc_filelog_io_failures++;
    if (sc_filelog_stream) { fclose(sc_filelog_stream); sc_filelog_stream = NULL; }
    sc_filelog_retry_after = sc_filelog_clock() + 5; // Avoid repeated disk work on a failing volume.
}
static BOOL sc_filelog_open(void) {
    if (sc_filelog_stream) return YES;
    if (!sc_filelog_path[0] || sc_filelog_clock() < sc_filelog_retry_after) return NO;
    struct stat st;
    if (lstat(sc_filelog_path, &st) == 0) {
        if (!S_ISREG(st.st_mode)) goto failed;
        if (st.st_size >= SC_FILELOG_LIMIT && rename(sc_filelog_path, sc_filelog_previous)) goto failed;
    } else if (errno != ENOENT) goto failed;
    int fd = open(sc_filelog_path, O_WRONLY|O_CREAT|O_APPEND|O_CLOEXEC|O_NOFOLLOW, 0600);
    if (fd < 0) goto failed;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) { close(fd); goto failed; }
    sc_filelog_stream = fdopen(fd, "a");
    if (!sc_filelog_stream) { close(fd); goto failed; }
    sc_filelog_bytes = (size_t)st.st_size;
    char stamp[32]; struct tm tm;
    localtime_r(&sc_filelog_launch_time, &tm);
    strftime(stamp, sizeof stamp, "%a %b %d %H:%M:%S %Y", &tm);
    int wrote = fprintf(sc_filelog_stream, "=== SimsCompat %s pid %d @ %s\n",
                        sc_filelog_opened ? "continuation (earlier history omitted)" : "launch", getpid(), stamp);
    if (wrote < 0) goto failed;
    sc_filelog_opened = YES;
    sc_filelog_bytes += (size_t)wrote;
    if (sc_filelog_io_failures) {
        wrote = fprintf(sc_filelog_stream, "[SimsCompat] filelog I/O failures=%llu; history incomplete\n", (unsigned long long)sc_filelog_io_failures);
        if (wrote < 0) goto failed;
        sc_filelog_bytes += (size_t)wrote;
        sc_filelog_io_failures = 0;
    }
    return YES;
failed:
    sc_filelog_io_failed(); return NO;
}
static void sc_filelog_write(const SCFileLogRecord *record) {
    if (!sc_filelog_open()) return;
    size_t length = strlen(record->text);
    if (sc_filelog_bytes + length + 32 > SC_FILELOG_LIMIT) {
        int result = fclose(sc_filelog_stream); sc_filelog_stream = NULL;
        if (result || rename(sc_filelog_path, sc_filelog_previous)) { sc_filelog_io_failed(); return; }
        if (!sc_filelog_open()) return;
    }
    struct tm tm; localtime_r(&record->time.tv_sec, &tm);
    char stamp[16]; strftime(stamp, sizeof stamp, "%H:%M:%S", &tm);
    int wrote = fprintf(sc_filelog_stream, "%s.%03d %s\n", stamp,
                        (int)(record->time.tv_usec / 1000), record->text);
    if (wrote < 0) sc_filelog_io_failed();
    else sc_filelog_bytes += (size_t)wrote;
}
static void sc_filelog_flush_stream(void) {
    if (sc_filelog_stream && fflush(sc_filelog_stream)) sc_filelog_io_failed();
}
static void sc_filelog_drain(void) {
    // Bound the batch, not I/O wall time. Producers cannot monopolize this queue.
    for (unsigned i = 0; i < SC_FILELOG_SLOTS; i++) {
        SCFileLogRecord record; BOOL present;
        os_unfair_lock_lock(&sc_filelog_lock);
        present = sc_filelog_count != 0;
        if (present) {
            record = sc_filelog_records[sc_filelog_head];
            sc_filelog_head = (sc_filelog_head + 1) % SC_FILELOG_SLOTS;
            sc_filelog_count--;
        }
        os_unfair_lock_unlock(&sc_filelog_lock);
        if (!present) break;
        sc_filelog_write(&record);
    }
    os_unfair_lock_lock(&sc_filelog_lock);
    uint64_t dropped = sc_filelog_dropped; sc_filelog_dropped = 0;
    BOOL more = sc_filelog_count != 0;
    os_unfair_lock_unlock(&sc_filelog_lock);
    if (dropped) {
        SCFileLogRecord record = {0}; gettimeofday(&record.time, NULL);
        snprintf(record.text, sizeof record.text, "[SimsCompat] filelog queue-full dropped=%llu (os_log unchanged)", (unsigned long long)dropped);
        sc_filelog_write(&record);
    }
    sc_filelog_flush_stream();
    if (more) dispatch_source_merge_data(sc_filelog_events, 1);
}
static void sc_filelog_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *documents = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        strlcpy(sc_filelog_path, [documents stringByAppendingPathComponent:@"SimsCompat.log"].fileSystemRepresentation, sizeof sc_filelog_path);
        strlcpy(sc_filelog_previous, [documents stringByAppendingPathComponent:@"SimsCompat.previous.log"].fileSystemRepresentation, sizeof sc_filelog_previous);
        sc_filelog_launch_time = time(NULL);
        const char *sync = getenv("SIMS_SYNC_FILELOG"); sc_filelog_sync = sync && !strcmp(sync, "1");
        sc_filelog_queue = dispatch_queue_create("com.sims4.compat.filelog", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        dispatch_queue_set_specific(sc_filelog_queue, &sc_filelog_queue_key, (void *)&sc_filelog_queue_key, NULL);
        sc_filelog_events = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, sc_filelog_queue);
        dispatch_source_set_event_handler(sc_filelog_events, ^{ sc_filelog_drain(); });
        dispatch_resume(sc_filelog_events);
    });
}
static void sc_filelog_flush(void) {
    int saved = errno;
    sc_filelog_init();
    if (dispatch_get_specific(&sc_filelog_queue_key)) sc_filelog_drain();
    else dispatch_sync(sc_filelog_queue, ^{ sc_filelog_drain(); });
    errno = saved;
}
static void sc_filelog(const char *fmt, va_list ap) {
    int saved = errno;
    @autoreleasepool {
        char nf[512]; sc_log_strip(fmt, nf, sizeof nf);
        NSString *message = nil;
        @try { message = [[NSString alloc] initWithFormat:@(nf) arguments:ap]; }
        @catch (__unused NSException *exception) { errno = saved; return; }
        const char *utf8 = message.UTF8String;
        if (!utf8) { errno = saved; return; }
        sc_filelog_init();
        SCFileLogRecord record = {0}; gettimeofday(&record.time, NULL);
        size_t n = sc_filelog_utf8_prefix(utf8, sizeof record.text - 1);
        memcpy(record.text, utf8, n); record.text[n] = 0;
        if (sc_filelog_sync || sc_filelog_force_sync) {
            // Critical messages bypass a possibly full ring; still serialize all FILE access.
            void (^writeNow)(void) = ^{ sc_filelog_drain(); sc_filelog_write(&record); sc_filelog_flush_stream(); };
            if (dispatch_get_specific(&sc_filelog_queue_key)) writeNow();
            else dispatch_sync(sc_filelog_queue, writeNow);
        } else {
            os_unfair_lock_lock(&sc_filelog_lock);
            if (sc_filelog_count < SC_FILELOG_SLOTS) {
                unsigned tail = (sc_filelog_head + sc_filelog_count) % SC_FILELOG_SLOTS;
                sc_filelog_records[tail] = record; sc_filelog_count++;
            } else if (sc_filelog_dropped != UINT64_MAX) sc_filelog_dropped++;
            os_unfair_lock_unlock(&sc_filelog_lock);
            dispatch_source_merge_data(sc_filelog_events, 1);
        }
    }
    errno = saved;
}
static void sc_filelogf(const char *fmt, ...) { va_list ap; va_start(ap, fmt); sc_filelog(fmt, ap); va_end(ap); }
#define SHIMLOG(fmt, ...) do { os_log(simlog(), "[SimsCompat] " fmt, ##__VA_ARGS__); \
                               sc_filelogf("[SimsCompat] " fmt, ##__VA_ARGS__); } while (0)

// Include once, after SHIMLOG. Call sc_memory_install() on the main thread
// from the existing lifecycle installer. Process-lifetime telemetry only.
#ifndef SC_MEMORY_TELEMETRY_H
#define SC_MEMORY_TELEMETRY_H
#import <UIKit/UIKit.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <stdatomic.h>
#include <time.h>
#ifndef SC_MEMORY_STATE_H
#define SC_MEMORY_STATE_H
#include <stdbool.h>
#include <stdint.h>
#include <limits.h>

typedef struct {
    uint64_t peak_footprint, min_headroom, last_log_ns, suppressed;
    bool have_footprint, have_headroom, have_log;
    unsigned long pressure_current, pressure_observed_since_last;
} SCMemoryState;
static inline void sc_memory_note_pressure(SCMemoryState *s, unsigned long flags) {
    s->pressure_current = flags;
    s->pressure_observed_since_last |= flags;
}
static inline bool sc_memory_footprint_valid(int result, unsigned count, unsigned needed) {
    return result == 0 && count >= needed;
}
static inline void sc_memory_record(SCMemoryState *s, bool valid, uint64_t footprint, uint64_t headroom) {
    if (valid && (!s->have_footprint || footprint > s->peak_footprint)) s->peak_footprint = footprint;
    s->have_footprint |= valid;
    if (!s->have_headroom || headroom < s->min_headroom) s->min_headroom = headroom;
    s->have_headroom = true;
}
static inline bool sc_memory_should_log(SCMemoryState *s, uint64_t now) {
    if (s->have_log && (now < s->last_log_ns || now - s->last_log_ns < UINT64_C(5000000000))) {
        if (s->suppressed != UINT64_MAX) ++s->suppressed;
        return false;
    }
    s->have_log = true;
    s->last_log_ns = now;
    return true;
}
#endif


enum { SCMemoryPeriodic = 1, SCMemoryWarning = 2, SCMemoryPressure = 4, SCMemoryLifecycle = 8 };
static dispatch_source_t sc_memory_events, sc_memory_timer, sc_memory_pressure;
static atomic_bool sc_memory_active;
static SCMemoryState sc_memory_state;
static unsigned long sc_memory_pending_reasons;

// Confined to the existing serial memory queue. At most one delayed drain is
// queued; it is not a repeating timer and does not keep a suspended app awake.
static dispatch_queue_t sc_memory_queue;
static bool sc_memory_deferred_pending;
static void sc_memory_snapshot(unsigned long reason);
static void sc_memory_schedule_deferred(uint64_t now, bool clock_valid) {
    if (sc_memory_deferred_pending || !sc_memory_queue || !clock_valid ||
        !sc_memory_state.have_log || now < sc_memory_state.last_log_ns) return;
    uint64_t elapsed = now - sc_memory_state.last_log_ns;
    if (elapsed >= UINT64_C(5000000000)) return;
    uint64_t delay = UINT64_C(5000000000) - elapsed;
    sc_memory_deferred_pending = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay), sc_memory_queue, ^{
        sc_memory_deferred_pending = false;
        unsigned long pending = sc_memory_pending_reasons;
        // Preserve active-only periodic sampling. Explicit pending diagnostics
        // may drain inactive, just as their original event handler permits.
        if (pending && (atomic_load(&sc_memory_active) || (pending & ~SCMemoryPeriodic)))
            sc_memory_snapshot(0);
    });
}


static uint64_t sc_memory_now_ns(bool *valid) {
    struct timespec t;
    *valid = clock_gettime(CLOCK_MONOTONIC, &t) == 0;
    if (!*valid) return 0;
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}
static void sc_memory_snapshot(unsigned long reason) {
    bool clock_valid;
    uint64_t now = sc_memory_now_ns(&clock_valid);
    sc_memory_pending_reasons |= reason;
    // Limit both task_info work and logging under a notification flood.
    if (!sc_memory_should_log(&sc_memory_state, now)) { sc_memory_schedule_deferred(now, clock_valid); return; }
    reason = sc_memory_pending_reasons;
    sc_memory_pending_reasons = 0;
    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count);
    bool valid = sc_memory_footprint_valid(kr, count, TASK_VM_INFO_REV1_COUNT);
    uint64_t headroom = (uint64_t)os_proc_available_memory();
    sc_memory_record(&sc_memory_state, valid, valid ? vm.phys_footprint : 0, headroom);
    if (valid) {
        SHIMLOG("RAM reason=%lu active=%d clock_valid=%d pressure_current=%lu pressure_observed_since_last=%lu footprint_bytes=%llu headroom_bytes=%llu sampled_peak_bytes=%llu sampled_min_headroom_bytes=%llu suppressed_batches=%llu",
                reason, atomic_load(&sc_memory_active), clock_valid, sc_memory_state.pressure_current, sc_memory_state.pressure_observed_since_last,
                (unsigned long long)vm.phys_footprint, (unsigned long long)headroom,
                (unsigned long long)sc_memory_state.peak_footprint,
                (unsigned long long)sc_memory_state.min_headroom,
                (unsigned long long)sc_memory_state.suppressed);
    } else {
        SHIMLOG("RAM reason=%lu active=%d clock_valid=%d pressure_current=%lu pressure_observed_since_last=%lu footprint=invalid kr=%d count=%u required=%u headroom_bytes=%llu peak_valid=%d sampled_peak_bytes=%llu sampled_min_headroom_bytes=%llu suppressed_batches=%llu",
                reason, atomic_load(&sc_memory_active), clock_valid, sc_memory_state.pressure_current, sc_memory_state.pressure_observed_since_last, kr, count,
                (unsigned)TASK_VM_INFO_REV1_COUNT, (unsigned long long)headroom,
                sc_memory_state.have_footprint, (unsigned long long)sc_memory_state.peak_footprint,
                (unsigned long long)sc_memory_state.min_headroom,
                (unsigned long long)sc_memory_state.suppressed);
    }
    sc_memory_state.suppressed = 0;
    sc_memory_state.pressure_observed_since_last = 0;
}
static void sc_memory_install(void) {
    NSCAssert(NSThread.isMainThread, @"sc_memory_install must run on main thread");
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        atomic_store(&sc_memory_active, UIApplication.sharedApplication.applicationState == UIApplicationStateActive);
        sc_memory_queue = dispatch_queue_create("com.sims4.compat.memory", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        dispatch_queue_t queue = sc_memory_queue;
        sc_memory_events = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, queue);
        dispatch_source_set_event_handler(sc_memory_events, ^{
            unsigned long reasons = dispatch_source_get_data(sc_memory_events);
            // Timer events are active-only; explicit lifecycle/pressure events may run inactive.
            if (atomic_load(&sc_memory_active) || (reasons & ~SCMemoryPeriodic)) sc_memory_snapshot(reasons);
        });
        dispatch_resume(sc_memory_events);
        sc_memory_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_timer(sc_memory_timer, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler(sc_memory_timer, ^{
            if (atomic_load(&sc_memory_active)) dispatch_source_merge_data(sc_memory_events, SCMemoryPeriodic);
        });
        dispatch_resume(sc_memory_timer);
        sc_memory_pressure = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
            DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, queue);
        dispatch_source_set_event_handler(sc_memory_pressure, ^{
            sc_memory_note_pressure(&sc_memory_state, dispatch_source_get_data(sc_memory_pressure));
            dispatch_source_merge_data(sc_memory_events, SCMemoryPressure);
        });
        dispatch_resume(sc_memory_pressure);
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        // NotificationCenter retains the block observer tokens for process lifetime.
        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            atomic_store(&sc_memory_active, true);
            dispatch_source_merge_data(sc_memory_events, SCMemoryLifecycle);
        }];
        [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            atomic_store(&sc_memory_active, false);
            dispatch_source_merge_data(sc_memory_events, SCMemoryLifecycle);
        }];
        [center addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            dispatch_source_merge_data(sc_memory_events, SCMemoryWarning);
        }];
        uint64_t physical = NSProcessInfo.processInfo.physicalMemory;
        dispatch_async(queue, ^{
            SHIMLOG("RAM physical_bytes=%llu (installed RAM, not app allowance)", (unsigned long long)physical);
            sc_memory_snapshot(SCMemoryLifecycle);
        });
    });
}
#endif

// Forward decl: -[NSApplication terminate:] (below) logs the game's self-stop caller chain via this (defined later).
static void sc_log_caller_chain(const char *what, int code);

// Log each distinct unhandled selector once, so the bring-up log is a to-do list, not noise.
static void note_unhandled(const char *cls, SEL sel) {
    static NSMutableSet *seen; static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet new]; });
    NSString *key = [NSString stringWithFormat:@"%s %s", cls, sel_getName(sel)];
    @synchronized (seen) { if ([seen containsObject:key]) return; [seen addObject:key]; }
    SHIMLOG("unhandled: -[%s %s] (swallowed, returns 0/nil)", cls, sel_getName(sel));
}

// ABI contracts queried from the installed arm64 macOS AppKit runtime.
// These encode call/return ABI only; an unimplemented selector still returns a zero value.
typedef struct { const char *className, *selector, *encoding; BOOL classMethod; } SCAppKitContract;
static const SCAppKitContract sc_appkit_contracts[] = {
    {"NSAnimationContext","class","#16@0:8",NO},
    {"NSAnimationContext","init","@16@0:8",NO},
    {"NSAnimationContext","isActive","B16@0:8",NO},
    {"NSAnimationContext","isKindOfClass:","B24@0:8#16",NO},
    {"NSAnimationContext","respondsToSelector:","B24@0:8:16",NO},
    {"NSAnimationContext","setDuration:","v24@0:8d16",NO},
    {"NSAnimationContext","valueForKey:","@24@0:8@16",NO},
    {"NSAnimationContext","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSAnimationContext","class","#16@0:8",YES},
    {"NSAnimationContext","currentContext","@16@0:8",YES},
    {"NSAnimationContext","init","@16@0:8",YES},
    {"NSAnimationContext","isKindOfClass:","B24@0:8#16",YES},
    {"NSAnimationContext","load","v16@0:8",YES},
    {"NSAnimationContext","new","@16@0:8",YES},
    {"NSAnimationContext","respondsToSelector:","B24@0:8:16",YES},
    {"NSAnimationContext","valueForKey:","@24@0:8@16",YES},
    {"NSApplication",".cxx_destruct","v16@0:8",NO},
    {"NSApplication","acceptsFirstResponder","B16@0:8",NO},
    {"NSApplication","beginGestureWithEvent:","v24@0:8@16",NO},
    {"NSApplication","class","#16@0:8",NO},
    {"NSApplication","cursorUpdate:","v24@0:8@16",NO},
    {"NSApplication","doCommandBySelector:","v24@0:8:16",NO},
    {"NSApplication","endGestureWithEvent:","v24@0:8@16",NO},
    {"NSApplication","flagsChanged:","v24@0:8@16",NO},
    {"NSApplication","init","@16@0:8",NO},
    {"NSApplication","interpretKeyEvents:","v24@0:8@16",NO},
    {"NSApplication","isActive","B16@0:8",NO},
    {"NSApplication","isKindOfClass:","B24@0:8#16",NO},
    {"NSApplication","keyDown:","v24@0:8@16",NO},
    {"NSApplication","keyUp:","v24@0:8@16",NO},
    {"NSApplication","keyWindow","@16@0:8",NO},
    {"NSApplication","magnifyWithEvent:","v24@0:8@16",NO},
    {"NSApplication","mainMenu","@16@0:8",NO},
    {"NSApplication","mainWindow","@16@0:8",NO},
    {"NSApplication","mouseDown:","v24@0:8@16",NO},
    {"NSApplication","mouseDragged:","v24@0:8@16",NO},
    {"NSApplication","mouseEntered:","v24@0:8@16",NO},
    {"NSApplication","mouseExited:","v24@0:8@16",NO},
    {"NSApplication","mouseMoved:","v24@0:8@16",NO},
    {"NSApplication","mouseUp:","v24@0:8@16",NO},
    {"NSApplication","otherMouseDown:","v24@0:8@16",NO},
    {"NSApplication","otherMouseDragged:","v24@0:8@16",NO},
    {"NSApplication","otherMouseUp:","v24@0:8@16",NO},
    {"NSApplication","performKeyEquivalent:","B24@0:8@16",NO},
    {"NSApplication","presentationOptions","Q16@0:8",NO},
    {"NSApplication","respondsToSelector:","B24@0:8:16",NO},
    {"NSApplication","rightMouseDown:","v24@0:8@16",NO},
    {"NSApplication","rightMouseDragged:","v24@0:8@16",NO},
    {"NSApplication","rightMouseUp:","v24@0:8@16",NO},
    {"NSApplication","rotateWithEvent:","v24@0:8@16",NO},
    {"NSApplication","scrollWheel:","v24@0:8@16",NO},
    {"NSApplication","sendEvent:","v24@0:8@16",NO},
    {"NSApplication","setDelegate:","v24@0:8@16",NO},
    {"NSApplication","setPresentationOptions:","v24@0:8Q16",NO},
    {"NSApplication","swipeWithEvent:","v24@0:8@16",NO},
    {"NSApplication","terminate:","v24@0:8@16",NO},
    {"NSApplication","validateMenuItem:","B24@0:8@16",NO},
    {"NSApplication","valueForKey:","@24@0:8@16",NO},
    {"NSApplication","windows","@16@0:8",NO},
    {"NSApplication","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSApplication","class","#16@0:8",YES},
    {"NSApplication","init","@16@0:8",YES},
    {"NSApplication","isKindOfClass:","B24@0:8#16",YES},
    {"NSApplication","load","v16@0:8",YES},
    {"NSApplication","new","@16@0:8",YES},
    {"NSApplication","respondsToSelector:","B24@0:8:16",YES},
    {"NSApplication","sharedApplication","@16@0:8",YES},
    {"NSApplication","valueForKey:","@24@0:8@16",YES},
    {"NSBitmapImageRep","bitmapData","*16@0:8",NO},
    {"NSBitmapImageRep","bytesPerRow","q16@0:8",NO},
    {"NSBitmapImageRep","class","#16@0:8",NO},
    {"NSBitmapImageRep","init","@16@0:8",NO},
    {"NSBitmapImageRep","initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bitmapFormat:bytesPerRow:bitsPerPixel:","@96@0:8^*16q24q32q40q48B56B60@64Q72q80q88",NO},
    {"NSBitmapImageRep","initWithData:","@24@0:8@16",NO},
    {"NSBitmapImageRep","isKindOfClass:","B24@0:8#16",NO},
    {"NSBitmapImageRep","respondsToSelector:","B24@0:8:16",NO},
    {"NSBitmapImageRep","setOpaque:","v20@0:8B16",NO},
    {"NSBitmapImageRep","size","{CGSize=dd}16@0:8",NO},
    {"NSBitmapImageRep","valueForKey:","@24@0:8@16",NO},
    {"NSBitmapImageRep","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSBitmapImageRep","class","#16@0:8",YES},
    {"NSBitmapImageRep","init","@16@0:8",YES},
    {"NSBitmapImageRep","isKindOfClass:","B24@0:8#16",YES},
    {"NSBitmapImageRep","load","v16@0:8",YES},
    {"NSBitmapImageRep","new","@16@0:8",YES},
    {"NSBitmapImageRep","respondsToSelector:","B24@0:8:16",YES},
    {"NSBitmapImageRep","valueForKey:","@24@0:8@16",YES},
    {"NSColor","class","#16@0:8",NO},
    {"NSColor","init","@16@0:8",NO},
    {"NSColor","isKindOfClass:","B24@0:8#16",NO},
    {"NSColor","respondsToSelector:","B24@0:8:16",NO},
    {"NSColor","set","v16@0:8",NO},
    {"NSColor","type","q16@0:8",NO},
    {"NSColor","valueForKey:","@24@0:8@16",NO},
    {"NSColor","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSColor","class","#16@0:8",YES},
    {"NSColor","init","@16@0:8",YES},
    {"NSColor","isKindOfClass:","B24@0:8#16",YES},
    {"NSColor","load","v16@0:8",YES},
    {"NSColor","new","@16@0:8",YES},
    {"NSColor","respondsToSelector:","B24@0:8:16",YES},
    {"NSColor","valueForKey:","@24@0:8@16",YES},
    {"NSColor","whiteColor","@16@0:8",YES},
    {"NSCursor","class","#16@0:8",NO},
    {"NSCursor","hotSpot","{CGPoint=dd}16@0:8",NO},
    {"NSCursor","image","@16@0:8",NO},
    {"NSCursor","init","@16@0:8",NO},
    {"NSCursor","initWithImage:hotSpot:","@40@0:8@16{CGPoint=dd}24",NO},
    {"NSCursor","isKindOfClass:","B24@0:8#16",NO},
    {"NSCursor","mouseEntered:","v24@0:8@16",NO},
    {"NSCursor","mouseExited:","v24@0:8@16",NO},
    {"NSCursor","respondsToSelector:","B24@0:8:16",NO},
    {"NSCursor","set","v16@0:8",NO},
    {"NSCursor","valueForKey:","@24@0:8@16",NO},
    {"NSCursor","IBeamCursor","@16@0:8",YES},
    {"NSCursor","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSCursor","arrowCursor","@16@0:8",YES},
    {"NSCursor","class","#16@0:8",YES},
    {"NSCursor","currentSystemCursor","@16@0:8",YES},
    {"NSCursor","hide","v16@0:8",YES},
    {"NSCursor","init","@16@0:8",YES},
    {"NSCursor","isKindOfClass:","B24@0:8#16",YES},
    {"NSCursor","load","v16@0:8",YES},
    {"NSCursor","new","@16@0:8",YES},
    {"NSCursor","respondsToSelector:","B24@0:8:16",YES},
    {"NSCursor","unhide","v16@0:8",YES},
    {"NSCursor","valueForKey:","@24@0:8@16",YES},
    {"NSEvent",".cxx_destruct","v16@0:8",NO},
    {"NSEvent","buttonNumber","q16@0:8",NO},
    {"NSEvent","characters","@16@0:8",NO},
    {"NSEvent","charactersIgnoringModifiers","@16@0:8",NO},
    {"NSEvent","class","#16@0:8",NO},
    {"NSEvent","deltaX","d16@0:8",NO},
    {"NSEvent","deltaY","d16@0:8",NO},
    {"NSEvent","deltaZ","d16@0:8",NO},
    {"NSEvent","hasPreciseScrollingDeltas","B16@0:8",NO},
    {"NSEvent","init","@16@0:8",NO},
    {"NSEvent","isARepeat","B16@0:8",NO},
    {"NSEvent","isKindOfClass:","B24@0:8#16",NO},
    {"NSEvent","keyCode","S16@0:8",NO},
    {"NSEvent","locationInWindow","{CGPoint=dd}16@0:8",NO},
    {"NSEvent","magnification","d16@0:8",NO},
    {"NSEvent","modifierFlags","Q16@0:8",NO},
    {"NSEvent","phase","Q16@0:8",NO},
    {"NSEvent","respondsToSelector:","B24@0:8:16",NO},
    {"NSEvent","rotation","f16@0:8",NO},
    {"NSEvent","type","Q16@0:8",NO},
    {"NSEvent","valueForKey:","@24@0:8@16",NO},
    {"NSEvent","windowNumber","q16@0:8",NO},
    {"NSEvent","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSEvent","class","#16@0:8",YES},
    {"NSEvent","init","@16@0:8",YES},
    {"NSEvent","isKindOfClass:","B24@0:8#16",YES},
    {"NSEvent","load","v16@0:8",YES},
    {"NSEvent","modifierFlags","Q16@0:8",YES},
    {"NSEvent","mouseLocation","{CGPoint=dd}16@0:8",YES},
    {"NSEvent","new","@16@0:8",YES},
    {"NSEvent","respondsToSelector:","B24@0:8:16",YES},
    {"NSEvent","valueForKey:","@24@0:8@16",YES},
    {"NSFont","class","#16@0:8",NO},
    {"NSFont","init","@16@0:8",NO},
    {"NSFont","isKindOfClass:","B24@0:8#16",NO},
    {"NSFont","respondsToSelector:","B24@0:8:16",NO},
    {"NSFont","set","v16@0:8",NO},
    {"NSFont","valueForKey:","@24@0:8@16",NO},
    {"NSFont","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSFont","boldSystemFontOfSize:","@24@0:8d16",YES},
    {"NSFont","class","#16@0:8",YES},
    {"NSFont","init","@16@0:8",YES},
    {"NSFont","isKindOfClass:","B24@0:8#16",YES},
    {"NSFont","load","v16@0:8",YES},
    {"NSFont","new","@16@0:8",YES},
    {"NSFont","respondsToSelector:","B24@0:8:16",YES},
    {"NSFont","systemFontOfSize:","@24@0:8d16",YES},
    {"NSFont","valueForKey:","@24@0:8@16",YES},
    {"NSGraphicsContext","attributes","@16@0:8",NO},
    {"NSGraphicsContext","class","#16@0:8",NO},
    {"NSGraphicsContext","flushGraphics","v16@0:8",NO},
    {"NSGraphicsContext","init","@16@0:8",NO},
    {"NSGraphicsContext","isKindOfClass:","B24@0:8#16",NO},
    {"NSGraphicsContext","respondsToSelector:","B24@0:8:16",NO},
    {"NSGraphicsContext","restoreGraphicsState","v16@0:8",NO},
    {"NSGraphicsContext","saveGraphicsState","v16@0:8",NO},
    {"NSGraphicsContext","valueForKey:","@24@0:8@16",NO},
    {"NSGraphicsContext","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSGraphicsContext","class","#16@0:8",YES},
    {"NSGraphicsContext","currentContext","@16@0:8",YES},
    {"NSGraphicsContext","graphicsContextWithBitmapImageRep:","@24@0:8@16",YES},
    {"NSGraphicsContext","init","@16@0:8",YES},
    {"NSGraphicsContext","isKindOfClass:","B24@0:8#16",YES},
    {"NSGraphicsContext","load","v16@0:8",YES},
    {"NSGraphicsContext","new","@16@0:8",YES},
    {"NSGraphicsContext","respondsToSelector:","B24@0:8:16",YES},
    {"NSGraphicsContext","restoreGraphicsState","v16@0:8",YES},
    {"NSGraphicsContext","saveGraphicsState","v16@0:8",YES},
    {"NSGraphicsContext","setCurrentContext:","v24@0:8@16",YES},
    {"NSGraphicsContext","valueForKey:","@24@0:8@16",YES},
    {"NSImage",".cxx_destruct","v16@0:8",NO},
    {"NSImage","addRepresentation:","v24@0:8@16",NO},
    {"NSImage","class","#16@0:8",NO},
    {"NSImage","drawAtPoint:fromRect:operation:fraction:","v80@0:8{CGPoint=dd}16{CGRect={CGPoint=dd}{CGSize=dd}}32Q64d72",NO},
    {"NSImage","init","@16@0:8",NO},
    {"NSImage","initByReferencingFile:","@24@0:8@16",NO},
    {"NSImage","initWithData:","@24@0:8@16",NO},
    {"NSImage","initWithSize:","@32@0:8{CGSize=dd}16",NO},
    {"NSImage","isKindOfClass:","B24@0:8#16",NO},
    {"NSImage","isValid","B16@0:8",NO},
    {"NSImage","name","@16@0:8",NO},
    {"NSImage","respondsToSelector:","B24@0:8:16",NO},
    {"NSImage","setBackgroundColor:","v24@0:8@16",NO},
    {"NSImage","setDelegate:","v24@0:8@16",NO},
    {"NSImage","size","{CGSize=dd}16@0:8",NO},
    {"NSImage","valueForKey:","@24@0:8@16",NO},
    {"NSImage","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSImage","class","#16@0:8",YES},
    {"NSImage","imageNamed:","@24@0:8@16",YES},
    {"NSImage","init","@16@0:8",YES},
    {"NSImage","isKindOfClass:","B24@0:8#16",YES},
    {"NSImage","load","v16@0:8",YES},
    {"NSImage","new","@16@0:8",YES},
    {"NSImage","respondsToSelector:","B24@0:8:16",YES},
    {"NSImage","valueForKey:","@24@0:8@16",YES},
    {"NSMenu","addItem:","v24@0:8@16",NO},
    {"NSMenu","class","#16@0:8",NO},
    {"NSMenu","indexOfItem:","q24@0:8@16",NO},
    {"NSMenu","init","@16@0:8",NO},
    {"NSMenu","isKindOfClass:","B24@0:8#16",NO},
    {"NSMenu","itemAtIndex:","@24@0:8q16",NO},
    {"NSMenu","numberOfItems","q16@0:8",NO},
    {"NSMenu","performKeyEquivalent:","B24@0:8@16",NO},
    {"NSMenu","removeAllItems","v16@0:8",NO},
    {"NSMenu","respondsToSelector:","B24@0:8:16",NO},
    {"NSMenu","setAutoenablesItems:","v20@0:8B16",NO},
    {"NSMenu","setDelegate:","v24@0:8@16",NO},
    {"NSMenu","setFont:","v24@0:8@16",NO},
    {"NSMenu","setTitle:","v24@0:8@16",NO},
    {"NSMenu","size","{CGSize=dd}16@0:8",NO},
    {"NSMenu","valueForKey:","@24@0:8@16",NO},
    {"NSMenu","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSMenu","class","#16@0:8",YES},
    {"NSMenu","init","@16@0:8",YES},
    {"NSMenu","isKindOfClass:","B24@0:8#16",YES},
    {"NSMenu","load","v16@0:8",YES},
    {"NSMenu","menuZone","^{_NSZone=}16@0:8",YES},
    {"NSMenu","new","@16@0:8",YES},
    {"NSMenu","respondsToSelector:","B24@0:8:16",YES},
    {"NSMenu","valueForKey:","@24@0:8@16",YES},
    {"NSMenuItem",".cxx_destruct","v16@0:8",NO},
    {"NSMenuItem","class","#16@0:8",NO},
    {"NSMenuItem","image","@16@0:8",NO},
    {"NSMenuItem","init","@16@0:8",NO},
    {"NSMenuItem","initWithTitle:action:keyEquivalent:","@40@0:8@16:24@32",NO},
    {"NSMenuItem","isKindOfClass:","B24@0:8#16",NO},
    {"NSMenuItem","keyEquivalentModifierMask","Q16@0:8",NO},
    {"NSMenuItem","respondsToSelector:","B24@0:8:16",NO},
    {"NSMenuItem","setEnabled:","v20@0:8B16",NO},
    {"NSMenuItem","setFont:","v24@0:8@16",NO},
    {"NSMenuItem","setHidden:","v20@0:8B16",NO},
    {"NSMenuItem","setKeyEquivalentModifierMask:","v24@0:8Q16",NO},
    {"NSMenuItem","setSubmenu:","v24@0:8@16",NO},
    {"NSMenuItem","setTag:","v24@0:8q16",NO},
    {"NSMenuItem","setTitle:","v24@0:8@16",NO},
    {"NSMenuItem","submenu","@16@0:8",NO},
    {"NSMenuItem","tag","q16@0:8",NO},
    {"NSMenuItem","valueForKey:","@24@0:8@16",NO},
    {"NSMenuItem","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSMenuItem","class","#16@0:8",YES},
    {"NSMenuItem","init","@16@0:8",YES},
    {"NSMenuItem","isKindOfClass:","B24@0:8#16",YES},
    {"NSMenuItem","load","v16@0:8",YES},
    {"NSMenuItem","new","@16@0:8",YES},
    {"NSMenuItem","respondsToSelector:","B24@0:8:16",YES},
    {"NSMenuItem","separatorItem","@16@0:8",YES},
    {"NSMenuItem","valueForKey:","@24@0:8@16",YES},
    {"NSPanel",".cxx_destruct","v16@0:8",NO},
    {"NSPanel","acceptsFirstResponder","B16@0:8",NO},
    {"NSPanel","animator","@16@0:8",NO},
    {"NSPanel","backingScaleFactor","d16@0:8",NO},
    {"NSPanel","becomeMainWindow","v16@0:8",NO},
    {"NSPanel","beginGestureWithEvent:","v24@0:8@16",NO},
    {"NSPanel","canBecomeKeyWindow","B16@0:8",NO},
    {"NSPanel","canBecomeMainWindow","B16@0:8",NO},
    {"NSPanel","center","v16@0:8",NO},
    {"NSPanel","class","#16@0:8",NO},
    {"NSPanel","close","v16@0:8",NO},
    {"NSPanel","contentRectForFrameRect:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSPanel","contentRectForFrameRect:styleMask:","{CGRect={CGPoint=dd}{CGSize=dd}}56@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48",NO},
    {"NSPanel","contentView","@16@0:8",NO},
    {"NSPanel","convertRectFromBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSPanel","convertRectFromScreen:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSPanel","convertRectToBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSPanel","convertRectToScreen:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSPanel","cursorUpdate:","v24@0:8@16",NO},
    {"NSPanel","disableScreenUpdatesUntilFlush","v16@0:8",NO},
    {"NSPanel","doCommandBySelector:","v24@0:8:16",NO},
    {"NSPanel","endGestureWithEvent:","v24@0:8@16",NO},
    {"NSPanel","flagsChanged:","v24@0:8@16",NO},
    {"NSPanel","frame","{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8",NO},
    {"NSPanel","init","@16@0:8",NO},
    {"NSPanel","initWithContentRect:styleMask:backing:defer:","@68@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48Q56B64",NO},
    {"NSPanel","initWithContentRect:styleMask:backing:defer:screen:","@76@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48Q56B64@68",NO},
    {"NSPanel","interpretKeyEvents:","v24@0:8@16",NO},
    {"NSPanel","isKindOfClass:","B24@0:8#16",NO},
    {"NSPanel","isMiniaturized","B16@0:8",NO},
    {"NSPanel","keyDown:","v24@0:8@16",NO},
    {"NSPanel","keyUp:","v24@0:8@16",NO},
    {"NSPanel","magnifyWithEvent:","v24@0:8@16",NO},
    {"NSPanel","makeKeyAndOrderFront:","v24@0:8@16",NO},
    {"NSPanel","mouseDown:","v24@0:8@16",NO},
    {"NSPanel","mouseDragged:","v24@0:8@16",NO},
    {"NSPanel","mouseEntered:","v24@0:8@16",NO},
    {"NSPanel","mouseExited:","v24@0:8@16",NO},
    {"NSPanel","mouseMoved:","v24@0:8@16",NO},
    {"NSPanel","mouseUp:","v24@0:8@16",NO},
    {"NSPanel","orderOut:","v24@0:8@16",NO},
    {"NSPanel","otherMouseDown:","v24@0:8@16",NO},
    {"NSPanel","otherMouseDragged:","v24@0:8@16",NO},
    {"NSPanel","otherMouseUp:","v24@0:8@16",NO},
    {"NSPanel","performKeyEquivalent:","B24@0:8@16",NO},
    {"NSPanel","redo:","v24@0:8@16",NO},
    {"NSPanel","respondsToSelector:","B24@0:8:16",NO},
    {"NSPanel","rightMouseDown:","v24@0:8@16",NO},
    {"NSPanel","rightMouseDragged:","v24@0:8@16",NO},
    {"NSPanel","rightMouseUp:","v24@0:8@16",NO},
    {"NSPanel","rotateWithEvent:","v24@0:8@16",NO},
    {"NSPanel","screen","@16@0:8",NO},
    {"NSPanel","scrollWheel:","v24@0:8@16",NO},
    {"NSPanel","sendEvent:","v24@0:8@16",NO},
    {"NSPanel","setAcceptsMouseMovedEvents:","v20@0:8B16",NO},
    {"NSPanel","setAlphaValue:","v24@0:8d16",NO},
    {"NSPanel","setBackgroundColor:","v24@0:8@16",NO},
    {"NSPanel","setCollectionBehavior:","v24@0:8Q16",NO},
    {"NSPanel","setContentView:","v24@0:8@16",NO},
    {"NSPanel","setDelegate:","v24@0:8@16",NO},
    {"NSPanel","setFloatingPanel:","v20@0:8B16",NO},
    {"NSPanel","setFrame:display:","v52@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16B48",NO},
    {"NSPanel","setLevel:","v24@0:8q16",NO},
    {"NSPanel","setOneShot:","v20@0:8B16",NO},
    {"NSPanel","setOpaque:","v20@0:8B16",NO},
    {"NSPanel","setParentWindow:","v24@0:8@16",NO},
    {"NSPanel","setReleasedWhenClosed:","v20@0:8B16",NO},
    {"NSPanel","setStyleMask:","v24@0:8Q16",NO},
    {"NSPanel","setTitle:","v24@0:8@16",NO},
    {"NSPanel","standardWindowButton:","@24@0:8Q16",NO},
    {"NSPanel","styleMask","Q16@0:8",NO},
    {"NSPanel","swipeWithEvent:","v24@0:8@16",NO},
    {"NSPanel","toggleFullScreen:","v24@0:8@16",NO},
    {"NSPanel","undo:","v24@0:8@16",NO},
    {"NSPanel","validateMenuItem:","B24@0:8@16",NO},
    {"NSPanel","valueForKey:","@24@0:8@16",NO},
    {"NSPanel","windowNumber","q16@0:8",NO},
    {"NSPanel","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSPanel","class","#16@0:8",YES},
    {"NSPanel","contentRectForFrameRect:styleMask:","{CGRect={CGPoint=dd}{CGSize=dd}}56@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48",YES},
    {"NSPanel","init","@16@0:8",YES},
    {"NSPanel","isKindOfClass:","B24@0:8#16",YES},
    {"NSPanel","load","v16@0:8",YES},
    {"NSPanel","new","@16@0:8",YES},
    {"NSPanel","performKeyEquivalent:","B24@0:8@16",YES},
    {"NSPanel","respondsToSelector:","B24@0:8:16",YES},
    {"NSPanel","valueForKey:","@24@0:8@16",YES},
    {"NSPanel","windowNumberAtPoint:belowWindowWithWindowNumber:","q40@0:8{CGPoint=dd}16q32",YES},
    {"NSPasteboard","class","#16@0:8",NO},
    {"NSPasteboard","clearContents","q16@0:8",NO},
    {"NSPasteboard","declareTypes:owner:","q32@0:8@16@24",NO},
    {"NSPasteboard","init","@16@0:8",NO},
    {"NSPasteboard","isKindOfClass:","B24@0:8#16",NO},
    {"NSPasteboard","name","@16@0:8",NO},
    {"NSPasteboard","readObjectsForClasses:options:","@32@0:8@16@24",NO},
    {"NSPasteboard","respondsToSelector:","B24@0:8:16",NO},
    {"NSPasteboard","setString:forType:","B32@0:8@16@24",NO},
    {"NSPasteboard","valueForKey:","@24@0:8@16",NO},
    {"NSPasteboard","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSPasteboard","class","#16@0:8",YES},
    {"NSPasteboard","generalPasteboard","@16@0:8",YES},
    {"NSPasteboard","init","@16@0:8",YES},
    {"NSPasteboard","isKindOfClass:","B24@0:8#16",YES},
    {"NSPasteboard","load","v16@0:8",YES},
    {"NSPasteboard","new","@16@0:8",YES},
    {"NSPasteboard","respondsToSelector:","B24@0:8:16",YES},
    {"NSPasteboard","valueForKey:","@24@0:8@16",YES},
    {"NSScreen",".cxx_destruct","v16@0:8",NO},
    {"NSScreen","backingScaleFactor","d16@0:8",NO},
    {"NSScreen","class","#16@0:8",NO},
    {"NSScreen","convertRectFromBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSScreen","convertRectToBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSScreen","depth","i16@0:8",NO},
    {"NSScreen","frame","{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8",NO},
    {"NSScreen","init","@16@0:8",NO},
    {"NSScreen","isKindOfClass:","B24@0:8#16",NO},
    {"NSScreen","respondsToSelector:","B24@0:8:16",NO},
    {"NSScreen","valueForKey:","@24@0:8@16",NO},
    {"NSScreen","visibleFrame","{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8",NO},
    {"NSScreen","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSScreen","class","#16@0:8",YES},
    {"NSScreen","init","@16@0:8",YES},
    {"NSScreen","isKindOfClass:","B24@0:8#16",YES},
    {"NSScreen","load","v16@0:8",YES},
    {"NSScreen","mainScreen","@16@0:8",YES},
    {"NSScreen","new","@16@0:8",YES},
    {"NSScreen","respondsToSelector:","B24@0:8:16",YES},
    {"NSScreen","valueForKey:","@24@0:8@16",YES},
    {"NSTextField",".cxx_destruct","v16@0:8",NO},
    {"NSTextField","acceptsFirstResponder","B16@0:8",NO},
    {"NSTextField","addSubview:","v24@0:8@16",NO},
    {"NSTextField","addTrackingArea:","v24@0:8@16",NO},
    {"NSTextField","animator","@16@0:8",NO},
    {"NSTextField","backingScaleFactor","d16@0:8",NO},
    {"NSTextField","beginGestureWithEvent:","v24@0:8@16",NO},
    {"NSTextField","class","#16@0:8",NO},
    {"NSTextField","convertPoint:fromView:","{CGPoint=dd}40@0:8{CGPoint=dd}16@32",NO},
    {"NSTextField","convertPoint:toView:","{CGPoint=dd}40@0:8{CGPoint=dd}16@32",NO},
    {"NSTextField","convertRectFromBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSTextField","convertRectToBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSTextField","cursorUpdate:","v24@0:8@16",NO},
    {"NSTextField","doCommandBySelector:","v24@0:8:16",NO},
    {"NSTextField","endGestureWithEvent:","v24@0:8@16",NO},
    {"NSTextField","flagsChanged:","v24@0:8@16",NO},
    {"NSTextField","frame","{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8",NO},
    {"NSTextField","init","@16@0:8",NO},
    {"NSTextField","initWithFrame:","@48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSTextField","interpretKeyEvents:","v24@0:8@16",NO},
    {"NSTextField","isKindOfClass:","B24@0:8#16",NO},
    {"NSTextField","keyDown:","v24@0:8@16",NO},
    {"NSTextField","keyUp:","v24@0:8@16",NO},
    {"NSTextField","layer","@16@0:8",NO},
    {"NSTextField","magnifyWithEvent:","v24@0:8@16",NO},
    {"NSTextField","mouseDown:","v24@0:8@16",NO},
    {"NSTextField","mouseDragged:","v24@0:8@16",NO},
    {"NSTextField","mouseEntered:","v24@0:8@16",NO},
    {"NSTextField","mouseExited:","v24@0:8@16",NO},
    {"NSTextField","mouseMoved:","v24@0:8@16",NO},
    {"NSTextField","mouseUp:","v24@0:8@16",NO},
    {"NSTextField","otherMouseDown:","v24@0:8@16",NO},
    {"NSTextField","otherMouseDragged:","v24@0:8@16",NO},
    {"NSTextField","otherMouseUp:","v24@0:8@16",NO},
    {"NSTextField","performKeyEquivalent:","B24@0:8@16",NO},
    {"NSTextField","removeTrackingArea:","v24@0:8@16",NO},
    {"NSTextField","respondsToSelector:","B24@0:8:16",NO},
    {"NSTextField","rightMouseDown:","v24@0:8@16",NO},
    {"NSTextField","rightMouseDragged:","v24@0:8@16",NO},
    {"NSTextField","rightMouseUp:","v24@0:8@16",NO},
    {"NSTextField","rotateWithEvent:","v24@0:8@16",NO},
    {"NSTextField","scrollWheel:","v24@0:8@16",NO},
    {"NSTextField","sendEvent:","v24@0:8@16",NO},
    {"NSTextField","setAlignment:","v24@0:8q16",NO},
    {"NSTextField","setAlphaValue:","v24@0:8d16",NO},
    {"NSTextField","setBackgroundColor:","v24@0:8@16",NO},
    {"NSTextField","setBezeled:","v20@0:8B16",NO},
    {"NSTextField","setDelegate:","v24@0:8@16",NO},
    {"NSTextField","setDrawsBackground:","v20@0:8B16",NO},
    {"NSTextField","setEditable:","v20@0:8B16",NO},
    {"NSTextField","setEnabled:","v20@0:8B16",NO},
    {"NSTextField","setFont:","v24@0:8@16",NO},
    {"NSTextField","setHidden:","v20@0:8B16",NO},
    {"NSTextField","setLayer:","v24@0:8@16",NO},
    {"NSTextField","setNeedsDisplay:","v20@0:8B16",NO},
    {"NSTextField","setOpaque:","v20@0:8B16",NO},
    {"NSTextField","setSelectable:","v20@0:8B16",NO},
    {"NSTextField","setStringValue:","v24@0:8@16",NO},
    {"NSTextField","setTag:","v24@0:8q16",NO},
    {"NSTextField","setWantsLayer:","v20@0:8B16",NO},
    {"NSTextField","stringValue","@16@0:8",NO},
    {"NSTextField","swipeWithEvent:","v24@0:8@16",NO},
    {"NSTextField","tag","q16@0:8",NO},
    {"NSTextField","valueForKey:","@24@0:8@16",NO},
    {"NSTextField","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSTextField","class","#16@0:8",YES},
    {"NSTextField","init","@16@0:8",YES},
    {"NSTextField","isKindOfClass:","B24@0:8#16",YES},
    {"NSTextField","load","v16@0:8",YES},
    {"NSTextField","new","@16@0:8",YES},
    {"NSTextField","respondsToSelector:","B24@0:8:16",YES},
    {"NSTextField","valueForKey:","@24@0:8@16",YES},
    {"NSTextInputContext",".cxx_destruct","v16@0:8",NO},
    {"NSTextInputContext","attributedSubstringForProposedRange:actualRange:","@40@0:8{_NSRange=QQ}16^{_NSRange=QQ}32",NO},
    {"NSTextInputContext","characterIndexForPoint:","Q32@0:8{CGPoint=dd}16",NO},
    {"NSTextInputContext","class","#16@0:8",NO},
    {"NSTextInputContext","doCommandBySelector:","v24@0:8:16",NO},
    {"NSTextInputContext","firstRectForCharacterRange:actualRange:","{CGRect={CGPoint=dd}{CGSize=dd}}40@0:8{_NSRange=QQ}16^{_NSRange=QQ}32",NO},
    {"NSTextInputContext","hasMarkedText","B16@0:8",NO},
    {"NSTextInputContext","image","@16@0:8",NO},
    {"NSTextInputContext","init","@16@0:8",NO},
    {"NSTextInputContext","initWithClient:","@24@0:8@16",NO},
    {"NSTextInputContext","insertText:replacementRange:","v40@0:8@16{_NSRange=QQ}24",NO},
    {"NSTextInputContext","isActive","B16@0:8",NO},
    {"NSTextInputContext","isKindOfClass:","B24@0:8#16",NO},
    {"NSTextInputContext","markedRange","{_NSRange=QQ}16@0:8",NO},
    {"NSTextInputContext","respondsToSelector:","B24@0:8:16",NO},
    {"NSTextInputContext","selectedKeyboardInputSource","@16@0:8",NO},
    {"NSTextInputContext","selectedRange","{_NSRange=QQ}16@0:8",NO},
    {"NSTextInputContext","setMarkedText:selectedRange:replacementRange:","v56@0:8@16{_NSRange=QQ}24{_NSRange=QQ}40",NO},
    {"NSTextInputContext","unmarkText","v16@0:8",NO},
    {"NSTextInputContext","validAttributesForMarkedText","@16@0:8",NO},
    {"NSTextInputContext","validateMenuItem:","B24@0:8@16",NO},
    {"NSTextInputContext","valueForKey:","@24@0:8@16",NO},
    {"NSTextInputContext","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSTextInputContext","class","#16@0:8",YES},
    {"NSTextInputContext","currentInputContext","@16@0:8",YES},
    {"NSTextInputContext","init","@16@0:8",YES},
    {"NSTextInputContext","isKindOfClass:","B24@0:8#16",YES},
    {"NSTextInputContext","load","v16@0:8",YES},
    {"NSTextInputContext","new","@16@0:8",YES},
    {"NSTextInputContext","respondsToSelector:","B24@0:8:16",YES},
    {"NSTextInputContext","valueForKey:","@24@0:8@16",YES},
    {"NSTextView",".cxx_destruct","v16@0:8",NO},
    {"NSTextView","acceptsFirstResponder","B16@0:8",NO},
    {"NSTextView","addSubview:","v24@0:8@16",NO},
    {"NSTextView","addTrackingArea:","v24@0:8@16",NO},
    {"NSTextView","animator","@16@0:8",NO},
    {"NSTextView","attributedSubstringForProposedRange:actualRange:","@40@0:8{_NSRange=QQ}16^{_NSRange=QQ}32",NO},
    {"NSTextView","backingScaleFactor","d16@0:8",NO},
    {"NSTextView","becomeMainWindow","v16@0:8",NO},
    {"NSTextView","beginGestureWithEvent:","v24@0:8@16",NO},
    {"NSTextView","characterIndexForPoint:","Q32@0:8{CGPoint=dd}16",NO},
    {"NSTextView","class","#16@0:8",NO},
    {"NSTextView","convertPoint:fromView:","{CGPoint=dd}40@0:8{CGPoint=dd}16@32",NO},
    {"NSTextView","convertPoint:toView:","{CGPoint=dd}40@0:8{CGPoint=dd}16@32",NO},
    {"NSTextView","convertRectFromBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSTextView","convertRectToBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSTextView","copy:","v24@0:8@16",NO},
    {"NSTextView","cursorUpdate:","v24@0:8@16",NO},
    {"NSTextView","cut:","v24@0:8@16",NO},
    {"NSTextView","doCommandBySelector:","v24@0:8:16",NO},
    {"NSTextView","endGestureWithEvent:","v24@0:8@16",NO},
    {"NSTextView","firstRectForCharacterRange:actualRange:","{CGRect={CGPoint=dd}{CGSize=dd}}40@0:8{_NSRange=QQ}16^{_NSRange=QQ}32",NO},
    {"NSTextView","flagsChanged:","v24@0:8@16",NO},
    {"NSTextView","frame","{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8",NO},
    {"NSTextView","hasMarkedText","B16@0:8",NO},
    {"NSTextView","init","@16@0:8",NO},
    {"NSTextView","initWithFrame:","@48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSTextView","insertNewline:","v24@0:8@16",NO},
    {"NSTextView","insertTab:","v24@0:8@16",NO},
    {"NSTextView","insertText:replacementRange:","v40@0:8@16{_NSRange=QQ}24",NO},
    {"NSTextView","interpretKeyEvents:","v24@0:8@16",NO},
    {"NSTextView","isKindOfClass:","B24@0:8#16",NO},
    {"NSTextView","keyDown:","v24@0:8@16",NO},
    {"NSTextView","keyUp:","v24@0:8@16",NO},
    {"NSTextView","layer","@16@0:8",NO},
    {"NSTextView","magnifyWithEvent:","v24@0:8@16",NO},
    {"NSTextView","markedRange","{_NSRange=QQ}16@0:8",NO},
    {"NSTextView","mouseDown:","v24@0:8@16",NO},
    {"NSTextView","mouseDragged:","v24@0:8@16",NO},
    {"NSTextView","mouseEntered:","v24@0:8@16",NO},
    {"NSTextView","mouseExited:","v24@0:8@16",NO},
    {"NSTextView","mouseMoved:","v24@0:8@16",NO},
    {"NSTextView","mouseUp:","v24@0:8@16",NO},
    {"NSTextView","moveDown:","v24@0:8@16",NO},
    {"NSTextView","moveUp:","v24@0:8@16",NO},
    {"NSTextView","otherMouseDown:","v24@0:8@16",NO},
    {"NSTextView","otherMouseDragged:","v24@0:8@16",NO},
    {"NSTextView","otherMouseUp:","v24@0:8@16",NO},
    {"NSTextView","paste:","v24@0:8@16",NO},
    {"NSTextView","performKeyEquivalent:","B24@0:8@16",NO},
    {"NSTextView","removeTrackingArea:","v24@0:8@16",NO},
    {"NSTextView","respondsToSelector:","B24@0:8:16",NO},
    {"NSTextView","rightMouseDown:","v24@0:8@16",NO},
    {"NSTextView","rightMouseDragged:","v24@0:8@16",NO},
    {"NSTextView","rightMouseUp:","v24@0:8@16",NO},
    {"NSTextView","rotateWithEvent:","v24@0:8@16",NO},
    {"NSTextView","scrollWheel:","v24@0:8@16",NO},
    {"NSTextView","selectAll:","v24@0:8@16",NO},
    {"NSTextView","selectedRange","{_NSRange=QQ}16@0:8",NO},
    {"NSTextView","sendEvent:","v24@0:8@16",NO},
    {"NSTextView","setAlignment:","v24@0:8q16",NO},
    {"NSTextView","setAlphaValue:","v24@0:8d16",NO},
    {"NSTextView","setBackgroundColor:","v24@0:8@16",NO},
    {"NSTextView","setDelegate:","v24@0:8@16",NO},
    {"NSTextView","setDrawsBackground:","v20@0:8B16",NO},
    {"NSTextView","setEditable:","v20@0:8B16",NO},
    {"NSTextView","setFont:","v24@0:8@16",NO},
    {"NSTextView","setHidden:","v20@0:8B16",NO},
    {"NSTextView","setLayer:","v24@0:8@16",NO},
    {"NSTextView","setMarkedText:selectedRange:replacementRange:","v56@0:8@16{_NSRange=QQ}24{_NSRange=QQ}40",NO},
    {"NSTextView","setNeedsDisplay:","v20@0:8B16",NO},
    {"NSTextView","setOpaque:","v20@0:8B16",NO},
    {"NSTextView","setSelectable:","v20@0:8B16",NO},
    {"NSTextView","setString:","v24@0:8@16",NO},
    {"NSTextView","setWantsLayer:","v20@0:8B16",NO},
    {"NSTextView","string","@16@0:8",NO},
    {"NSTextView","swipeWithEvent:","v24@0:8@16",NO},
    {"NSTextView","tag","q16@0:8",NO},
    {"NSTextView","unmarkText","v16@0:8",NO},
    {"NSTextView","validAttributesForMarkedText","@16@0:8",NO},
    {"NSTextView","validateMenuItem:","B24@0:8@16",NO},
    {"NSTextView","valueForKey:","@24@0:8@16",NO},
    {"NSTextView","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSTextView","class","#16@0:8",YES},
    {"NSTextView","init","@16@0:8",YES},
    {"NSTextView","isKindOfClass:","B24@0:8#16",YES},
    {"NSTextView","load","v16@0:8",YES},
    {"NSTextView","new","@16@0:8",YES},
    {"NSTextView","respondsToSelector:","B24@0:8:16",YES},
    {"NSTextView","valueForKey:","@24@0:8@16",YES},
    {"NSTrackingArea",".cxx_destruct","v16@0:8",NO},
    {"NSTrackingArea","class","#16@0:8",NO},
    {"NSTrackingArea","init","@16@0:8",NO},
    {"NSTrackingArea","initWithRect:options:owner:userInfo:","@72@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48@56@64",NO},
    {"NSTrackingArea","isKindOfClass:","B24@0:8#16",NO},
    {"NSTrackingArea","mouseMoved:","v24@0:8@16",NO},
    {"NSTrackingArea","respondsToSelector:","B24@0:8:16",NO},
    {"NSTrackingArea","valueForKey:","@24@0:8@16",NO},
    {"NSTrackingArea","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSTrackingArea","class","#16@0:8",YES},
    {"NSTrackingArea","init","@16@0:8",YES},
    {"NSTrackingArea","isKindOfClass:","B24@0:8#16",YES},
    {"NSTrackingArea","load","v16@0:8",YES},
    {"NSTrackingArea","new","@16@0:8",YES},
    {"NSTrackingArea","respondsToSelector:","B24@0:8:16",YES},
    {"NSTrackingArea","valueForKey:","@24@0:8@16",YES},
    {"NSView",".cxx_destruct","v16@0:8",NO},
    {"NSView","acceptsFirstResponder","B16@0:8",NO},
    {"NSView","addSubview:","v24@0:8@16",NO},
    {"NSView","addTrackingArea:","v24@0:8@16",NO},
    {"NSView","animator","@16@0:8",NO},
    {"NSView","backingScaleFactor","d16@0:8",NO},
    {"NSView","beginGestureWithEvent:","v24@0:8@16",NO},
    {"NSView","class","#16@0:8",NO},
    {"NSView","convertPoint:fromView:","{CGPoint=dd}40@0:8{CGPoint=dd}16@32",NO},
    {"NSView","convertPoint:toView:","{CGPoint=dd}40@0:8{CGPoint=dd}16@32",NO},
    {"NSView","convertRectFromBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSView","convertRectToBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSView","cursorUpdate:","v24@0:8@16",NO},
    {"NSView","doCommandBySelector:","v24@0:8:16",NO},
    {"NSView","endGestureWithEvent:","v24@0:8@16",NO},
    {"NSView","flagsChanged:","v24@0:8@16",NO},
    {"NSView","frame","{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8",NO},
    {"NSView","init","@16@0:8",NO},
    {"NSView","initWithFrame:","@48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSView","interpretKeyEvents:","v24@0:8@16",NO},
    {"NSView","isKindOfClass:","B24@0:8#16",NO},
    {"NSView","keyDown:","v24@0:8@16",NO},
    {"NSView","keyUp:","v24@0:8@16",NO},
    {"NSView","layer","@16@0:8",NO},
    {"NSView","magnifyWithEvent:","v24@0:8@16",NO},
    {"NSView","mouseDown:","v24@0:8@16",NO},
    {"NSView","mouseDragged:","v24@0:8@16",NO},
    {"NSView","mouseEntered:","v24@0:8@16",NO},
    {"NSView","mouseExited:","v24@0:8@16",NO},
    {"NSView","mouseMoved:","v24@0:8@16",NO},
    {"NSView","mouseUp:","v24@0:8@16",NO},
    {"NSView","otherMouseDown:","v24@0:8@16",NO},
    {"NSView","otherMouseDragged:","v24@0:8@16",NO},
    {"NSView","otherMouseUp:","v24@0:8@16",NO},
    {"NSView","performKeyEquivalent:","B24@0:8@16",NO},
    {"NSView","removeTrackingArea:","v24@0:8@16",NO},
    {"NSView","respondsToSelector:","B24@0:8:16",NO},
    {"NSView","rightMouseDown:","v24@0:8@16",NO},
    {"NSView","rightMouseDragged:","v24@0:8@16",NO},
    {"NSView","rightMouseUp:","v24@0:8@16",NO},
    {"NSView","rotateWithEvent:","v24@0:8@16",NO},
    {"NSView","scrollWheel:","v24@0:8@16",NO},
    {"NSView","sendEvent:","v24@0:8@16",NO},
    {"NSView","setAlphaValue:","v24@0:8d16",NO},
    {"NSView","setBackgroundColor:","v24@0:8@16",NO},
    {"NSView","setHidden:","v20@0:8B16",NO},
    {"NSView","setLayer:","v24@0:8@16",NO},
    {"NSView","setNeedsDisplay:","v20@0:8B16",NO},
    {"NSView","setOpaque:","v20@0:8B16",NO},
    {"NSView","setWantsLayer:","v20@0:8B16",NO},
    {"NSView","swipeWithEvent:","v24@0:8@16",NO},
    {"NSView","tag","q16@0:8",NO},
    {"NSView","valueForKey:","@24@0:8@16",NO},
    {"NSView","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSView","class","#16@0:8",YES},
    {"NSView","init","@16@0:8",YES},
    {"NSView","isKindOfClass:","B24@0:8#16",YES},
    {"NSView","load","v16@0:8",YES},
    {"NSView","new","@16@0:8",YES},
    {"NSView","respondsToSelector:","B24@0:8:16",YES},
    {"NSView","valueForKey:","@24@0:8@16",YES},
    {"NSWindow",".cxx_destruct","v16@0:8",NO},
    {"NSWindow","acceptsFirstResponder","B16@0:8",NO},
    {"NSWindow","animator","@16@0:8",NO},
    {"NSWindow","backingScaleFactor","d16@0:8",NO},
    {"NSWindow","becomeMainWindow","v16@0:8",NO},
    {"NSWindow","beginGestureWithEvent:","v24@0:8@16",NO},
    {"NSWindow","canBecomeKeyWindow","B16@0:8",NO},
    {"NSWindow","canBecomeMainWindow","B16@0:8",NO},
    {"NSWindow","center","v16@0:8",NO},
    {"NSWindow","class","#16@0:8",NO},
    {"NSWindow","close","v16@0:8",NO},
    {"NSWindow","contentRectForFrameRect:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSWindow","contentRectForFrameRect:styleMask:","{CGRect={CGPoint=dd}{CGSize=dd}}56@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48",NO},
    {"NSWindow","contentView","@16@0:8",NO},
    {"NSWindow","convertRectFromBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSWindow","convertRectFromScreen:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSWindow","convertRectToBacking:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSWindow","convertRectToScreen:","{CGRect={CGPoint=dd}{CGSize=dd}}48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16",NO},
    {"NSWindow","cursorUpdate:","v24@0:8@16",NO},
    {"NSWindow","disableScreenUpdatesUntilFlush","v16@0:8",NO},
    {"NSWindow","doCommandBySelector:","v24@0:8:16",NO},
    {"NSWindow","endGestureWithEvent:","v24@0:8@16",NO},
    {"NSWindow","flagsChanged:","v24@0:8@16",NO},
    {"NSWindow","frame","{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8",NO},
    {"NSWindow","init","@16@0:8",NO},
    {"NSWindow","initWithContentRect:styleMask:backing:defer:","@68@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48Q56B64",NO},
    {"NSWindow","initWithContentRect:styleMask:backing:defer:screen:","@76@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48Q56B64@68",NO},
    {"NSWindow","interpretKeyEvents:","v24@0:8@16",NO},
    {"NSWindow","isKindOfClass:","B24@0:8#16",NO},
    {"NSWindow","isMiniaturized","B16@0:8",NO},
    {"NSWindow","keyDown:","v24@0:8@16",NO},
    {"NSWindow","keyUp:","v24@0:8@16",NO},
    {"NSWindow","magnifyWithEvent:","v24@0:8@16",NO},
    {"NSWindow","makeKeyAndOrderFront:","v24@0:8@16",NO},
    {"NSWindow","mouseDown:","v24@0:8@16",NO},
    {"NSWindow","mouseDragged:","v24@0:8@16",NO},
    {"NSWindow","mouseEntered:","v24@0:8@16",NO},
    {"NSWindow","mouseExited:","v24@0:8@16",NO},
    {"NSWindow","mouseMoved:","v24@0:8@16",NO},
    {"NSWindow","mouseUp:","v24@0:8@16",NO},
    {"NSWindow","orderOut:","v24@0:8@16",NO},
    {"NSWindow","otherMouseDown:","v24@0:8@16",NO},
    {"NSWindow","otherMouseDragged:","v24@0:8@16",NO},
    {"NSWindow","otherMouseUp:","v24@0:8@16",NO},
    {"NSWindow","performKeyEquivalent:","B24@0:8@16",NO},
    {"NSWindow","redo:","v24@0:8@16",NO},
    {"NSWindow","respondsToSelector:","B24@0:8:16",NO},
    {"NSWindow","rightMouseDown:","v24@0:8@16",NO},
    {"NSWindow","rightMouseDragged:","v24@0:8@16",NO},
    {"NSWindow","rightMouseUp:","v24@0:8@16",NO},
    {"NSWindow","rotateWithEvent:","v24@0:8@16",NO},
    {"NSWindow","screen","@16@0:8",NO},
    {"NSWindow","scrollWheel:","v24@0:8@16",NO},
    {"NSWindow","sendEvent:","v24@0:8@16",NO},
    {"NSWindow","setAcceptsMouseMovedEvents:","v20@0:8B16",NO},
    {"NSWindow","setAlphaValue:","v24@0:8d16",NO},
    {"NSWindow","setBackgroundColor:","v24@0:8@16",NO},
    {"NSWindow","setCollectionBehavior:","v24@0:8Q16",NO},
    {"NSWindow","setContentView:","v24@0:8@16",NO},
    {"NSWindow","setDelegate:","v24@0:8@16",NO},
    {"NSWindow","setFrame:display:","v52@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16B48",NO},
    {"NSWindow","setLevel:","v24@0:8q16",NO},
    {"NSWindow","setOneShot:","v20@0:8B16",NO},
    {"NSWindow","setOpaque:","v20@0:8B16",NO},
    {"NSWindow","setParentWindow:","v24@0:8@16",NO},
    {"NSWindow","setReleasedWhenClosed:","v20@0:8B16",NO},
    {"NSWindow","setStyleMask:","v24@0:8Q16",NO},
    {"NSWindow","setTitle:","v24@0:8@16",NO},
    {"NSWindow","standardWindowButton:","@24@0:8Q16",NO},
    {"NSWindow","styleMask","Q16@0:8",NO},
    {"NSWindow","swipeWithEvent:","v24@0:8@16",NO},
    {"NSWindow","toggleFullScreen:","v24@0:8@16",NO},
    {"NSWindow","undo:","v24@0:8@16",NO},
    {"NSWindow","validateMenuItem:","B24@0:8@16",NO},
    {"NSWindow","valueForKey:","@24@0:8@16",NO},
    {"NSWindow","windowNumber","q16@0:8",NO},
    {"NSWindow","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSWindow","class","#16@0:8",YES},
    {"NSWindow","contentRectForFrameRect:styleMask:","{CGRect={CGPoint=dd}{CGSize=dd}}56@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16Q48",YES},
    {"NSWindow","init","@16@0:8",YES},
    {"NSWindow","isKindOfClass:","B24@0:8#16",YES},
    {"NSWindow","load","v16@0:8",YES},
    {"NSWindow","new","@16@0:8",YES},
    {"NSWindow","respondsToSelector:","B24@0:8:16",YES},
    {"NSWindow","valueForKey:","@24@0:8@16",YES},
    {"NSWindow","windowNumberAtPoint:belowWindowWithWindowNumber:","q40@0:8{CGPoint=dd}16q32",YES},
    {"NSWorkspace","class","#16@0:8",NO},
    {"NSWorkspace","init","@16@0:8",NO},
    {"NSWorkspace","isKindOfClass:","B24@0:8#16",NO},
    {"NSWorkspace","notificationCenter","@16@0:8",NO},
    {"NSWorkspace","respondsToSelector:","B24@0:8:16",NO},
    {"NSWorkspace","valueForKey:","@24@0:8@16",NO},
    {"NSWorkspace","allocWithZone:","@24@0:8^{_NSZone=}16",YES},
    {"NSWorkspace","class","#16@0:8",YES},
    {"NSWorkspace","init","@16@0:8",YES},
    {"NSWorkspace","isKindOfClass:","B24@0:8#16",YES},
    {"NSWorkspace","load","v16@0:8",YES},
    {"NSWorkspace","new","@16@0:8",YES},
    {"NSWorkspace","respondsToSelector:","B24@0:8:16",YES},
    {"NSWorkspace","sharedWorkspace","@16@0:8",YES},
    {"NSWorkspace","valueForKey:","@24@0:8@16",YES},
};
static NSMethodSignature *sc_appkit_signature(Class receiverClass, SEL selector, BOOL classMethod) {
    if (!receiverClass || !selector) return nil;
    const char *name = sel_getName(selector);
    for (Class cls = receiverClass; cls; cls = class_getSuperclass(cls)) {
        const char *className = class_getName(cls);
        size_t lo = 0, hi = sizeof(sc_appkit_contracts) / sizeof(sc_appkit_contracts[0]);
        while (lo < hi) {
            size_t mid = lo + (hi - lo) / 2;
            const SCAppKitContract *entry = &sc_appkit_contracts[mid];
            int order = strcmp(className, entry->className);
            if (!order) order = (int)classMethod - (int)entry->classMethod;
            if (!order) order = strcmp(name, entry->selector);
            if (order < 0) hi = mid;
            else if (order > 0) lo = mid + 1;
            else return [NSMethodSignature signatureWithObjCTypes:entry->encoding];
        }
    }
    return nil;
}

#pragma mark - Base shim: typed forwarding during bring-up

// Preserve the method's real return ABI without allocating for normal shim returns.
// Larger ABI values retain checked heap storage and defined failure semantics.
static void sc_forward_zero_return(NSInvocation *inv) {
    NSUInteger length = inv.methodSignature.methodReturnLength;
    if (!length) return;
    if (length <= 256) {
        unsigned char zero[256] = {0};
        [inv setReturnValue:zero];
        return;
    }
    void *zero = calloc(1, length);
    if (!zero) {
        [NSException raise:NSMallocException format:@"SimsCompat cannot initialize %lu return bytes for %@",
                          (unsigned long)length, NSStringFromSelector(inv.selector)];
        return;
    }
    @try { [inv setReturnValue:zero]; }
    @finally { free(zero); }
}

// Known AppKit selectors use their real ABI when returning an unimplemented zero value.
// This lets the game get much further during Phase 2; every swallowed call is logged once above.
@interface _AKShim : NSObject @end
@implementation _AKShim
+ (BOOL)resolveInstanceMethod:(SEL)sel { return [super resolveInstanceMethod:sel]; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *s = [super methodSignatureForSelector:sel];
    if (s) return s;
    // Preserve AppKit scalar/float/structure return ABI; using object-return for all selectors
    // leaves floating-point/structure return registers undefined. Unknown contracts remain logged.
    return sc_appkit_signature(object_getClass(self), sel, NO) ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)inv {
    note_unhandled(object_getClassName(self), inv.selector);
    // zero the return value
    sc_forward_zero_return(inv);
}
+ (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *s = [super methodSignatureForSelector:sel];
    if (s) return s;
    return sc_appkit_signature((Class)self, sel, YES) ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
+ (void)forwardInvocation:(NSInvocation *)inv {
    note_unhandled(class_getName((Class)self), inv.selector);
    sc_forward_zero_return(inv);
}
@end

#pragma mark - AppKit classes

// Simple AppKit classes the game references. Each inherits the swallow behaviour; add real methods as
// bring-up reveals which selectors matter.
@interface NSAnimationContext : _AKShim @end  @implementation NSAnimationContext @end
@interface NSBitmapImageRep : _AKShim @end     @implementation NSBitmapImageRep @end
@interface NSColor : _AKShim @end              @implementation NSColor @end
@interface NSFont : _AKShim @end               @implementation NSFont @end
@interface NSGraphicsContext : _AKShim @end    @implementation NSGraphicsContext @end
@interface NSImage : _AKShim @end              @implementation NSImage @end
@interface NSMenu : _AKShim @end               @implementation NSMenu @end
@interface NSMenuItem : _AKShim @end           @implementation NSMenuItem @end
@interface NSTextField : _AKShim @end          @implementation NSTextField @end
@interface NSTextView : _AKShim @end           @implementation NSTextView @end
@interface NSTextInputContext : _AKShim @end   @implementation NSTextInputContext @end
@interface NSTrackingArea : _AKShim @end       @implementation NSTrackingArea @end

// NSCursor — map hide/show to nothing meaningful on touch; exists so calls resolve.
@interface NSCursor : _AKShim @end
@implementation NSCursor
+ (void)hide {} + (void)unhide {}
+ (instancetype)arrowCursor { return [self new]; }
+ (instancetype)currentCursor { return [self new]; }
- (void)set {}
@end

// NSPasteboard — back onto UIPasteboard for the general pasteboard string.
@interface NSPasteboard : _AKShim @end
@implementation NSPasteboard
+ (instancetype)generalPasteboard { static NSPasteboard *g; static dispatch_once_t o; dispatch_once(&o, ^{ g = [self new]; }); return g; }
- (NSString *)stringForType:(NSString *)t { return UIPasteboard.generalPasteboard.string ?: @""; }
- (BOOL)setString:(NSString *)s forType:(NSString *)t { UIPasteboard.generalPasteboard.string = s; return YES; }
- (NSInteger)clearContents { UIPasteboard.generalPasteboard.string = @""; return 0; }
@end

// NSScreen — the display the game queries for size/scale; back onto UIScreen.main.
@interface NSScreen : _AKShim @end
@implementation NSScreen
+ (NSArray *)screens { return @[ [self mainScreen] ]; }
+ (instancetype)mainScreen { static NSScreen *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [self new]; }); return s; }
- (CGRect)frame { return UIScreen.mainScreen.bounds; }
- (CGRect)visibleFrame { return UIScreen.mainScreen.bounds; }
- (CGFloat)backingScaleFactor { return UIScreen.mainScreen.scale; }
- (NSDictionary *)deviceDescription { return @{}; }
@end

// NSWorkspace — the game only reads it / observes a few notifications.
@interface NSWorkspace : _AKShim @end
@implementation NSWorkspace
+ (instancetype)sharedWorkspace { static NSWorkspace *w; static dispatch_once_t o; dispatch_once(&o, ^{ w = [self new]; }); return w; }
- (id)notificationCenter { return NSNotificationCenter.defaultCenter; }
@end

@class NSWindow;
static NSWindow *sc_input_game_window(UIWindow *uiwindow);

// The UIKit layout pass must resize the hosted layer too, including after rotation.
@class NSView;
static void sc_presented_refresh(NSView *view);
@interface SCBackingView : UIView
@property(nonatomic, weak) NSView *owner;
@end
static void sc_input_backing_did_move(SCBackingView *view);

// NSView — subclassed by the game. UIKit is the single source of geometry.
@interface NSView : _AKShim
@property(nonatomic, strong) UIView *uiview;
@property(nonatomic, strong) CALayer *gameLayer;   // CAMetalLayer the game hands us via setLayer:
@property(nonatomic) CGRect frame;
@property(nonatomic) CGRect bounds;
- (void)sc_syncLayerGeometry;
@end
@implementation SCBackingView
- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self.owner sc_syncLayerGeometry];
    sc_input_backing_did_move(self);
}
- (void)layoutSubviews { [super layoutSubviews]; [self.owner sc_syncLayerGeometry]; }
@end
@implementation NSView
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super init])) {
        SCBackingView *backing = [[SCBackingView alloc] initWithFrame:f];
        _uiview = backing;
        backing.owner = self;
    }
    return self;
}
- (instancetype)init { return [self initWithFrame:UIScreen.mainScreen.bounds]; }
- (CGRect)frame { return _uiview.frame; }
- (void)setFrame:(CGRect)r { _uiview.frame = r; [self sc_syncLayerGeometry]; }
- (CGRect)bounds { return _uiview.bounds; }
- (void)setBounds:(CGRect)r { _uiview.bounds = r; [self sc_syncLayerGeometry]; }
- (void)setFrameSize:(CGSize)s { CGRect r = self.frame; r.size = s; self.frame = r; }
- (void)setBoundsSize:(CGSize)s { CGRect r = self.bounds; r.size = s; self.bounds = r; }
- (CALayer *)layer { return _gameLayer ?: _uiview.layer; }
// The game is layer-hosting: it builds its own CAMetalLayer and hands it over here. UIView.layer is read-only, so
// we keep the game's layer as a sublayer of the backing UIView (sized, with contentsScale). Without this the
// CAMetalLayer never reaches the on-screen hierarchy and the drawable it renders into is never shown.
- (void)setLayer:(CALayer *)l {
    if (_gameLayer != l) [_gameLayer removeFromSuperlayer];
    _gameLayer = l;
    if (!l) { sc_presented_refresh(self); return; }
    if (l.superlayer != _uiview.layer) [_uiview.layer addSublayer:l];
    [self sc_syncLayerGeometry];
}
- (void)sc_syncLayerGeometry {
    sc_presented_refresh(self);
    CALayer *l = _gameLayer;
    if (!l) return;
    CGFloat scale = _uiview.window.screen.scale ?: UIScreen.mainScreen.scale;
    BOOL changed = !CGRectEqualToRect(l.frame, _uiview.bounds) || l.contentsScale != scale;
    if (!changed) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    l.frame = _uiview.bounds;
    l.contentsScale = scale;
    [CATransaction commit];
    // The engine explicitly sets drawableSize at +19fbbf4/+19fd308; preserve that resolution.
    static _Atomic int count = 0;
    if (atomic_fetch_add(&count, 1) < 12) {
        SHIMLOG("view geometry: %{public}@ view=%{public}@ layer=%{public}@ scale=%.2f",
                NSStringFromClass(self.class), NSStringFromCGRect(_uiview.bounds), NSStringFromCGRect(l.frame), (double)scale);
    }
}
- (void)setWantsLayer:(BOOL)b {}
- (BOOL)wantsLayer { return YES; }
- (CGFloat)backingScaleFactor { return UIScreen.mainScreen.scale; }
- (id)window { return sc_input_game_window(_uiview.window); }
- (void)setNeedsDisplay:(BOOL)b { [_uiview setNeedsDisplay]; }
- (void)addSubview:(NSView *)v { if (v.uiview) [_uiview addSubview:v.uiview]; }
- (CGRect)convertRect:(CGRect)r toView:(NSView *)v { return r; }
- (CGPoint)convertPoint:(CGPoint)p fromView:(NSView *)v { return p; }
- (CGRect)convertRectToBacking:(CGRect)r { CGFloat s = UIScreen.mainScreen.scale; return CGRectMake(r.origin.x*s, r.origin.y*s, r.size.width*s, r.size.height*s); }
- (CGRect)convertRectFromBacking:(CGRect)r { CGFloat s = UIScreen.mainScreen.scale; return CGRectMake(r.origin.x/s, r.origin.y/s, r.size.width/s, r.size.height/s); }
- (CGRect)convertRectToScreen:(CGRect)r { return r; }
- (CGRect)convertRectFromScreen:(CGRect)r { return r; }
@end

#pragma mark - Window registry (lets -[NSApplication windows] enumerate the game's real windows)

// The game's renderer precondition (TheSims4+0x19fb978, co-verified with Astra) does [NSApp windows], enumerates
// them and looks for one whose contentView isKindOfClass:[Sims4View class], then reads that view's own -device.
// The old windows getter returned mainWindow?@[mainWindow]:@[] and mainWindow was never set, so the list was empty,
// the precondition returned false, and the engine took an error/cleanup path that dereferenced a not-yet-created
// manager (EXC_BAD_ACCESS, x19=NULL, FAR=0x40). Fix (Astra-approved scope): register every NSWindow as it is
// created and return that set here — NO device fallback (Sims4View already implements -device at +0x16fe9e4), NO
// forced main/key (orderFront: must leave them unchanged per AppKit), NO blind manager Ensure. Weak refs so
// released/closed windows drop out on their own; a set so re-registration de-duplicates.
static NSHashTable *g_windows;
static os_unfair_lock g_windows_lk = OS_UNFAIR_LOCK_INIT;
static void sc_register_window(id w) {
    if (!w) return;
    os_unfair_lock_lock(&g_windows_lk);
    if (!g_windows) g_windows = [NSHashTable weakObjectsHashTable];
    [g_windows addObject:w];
    os_unfair_lock_unlock(&g_windows_lk);
}
static NSArray *sc_all_windows(void) {
    os_unfair_lock_lock(&g_windows_lk);
    NSArray *a = g_windows ? g_windows.allObjects : @[];
    os_unfair_lock_unlock(&g_windows_lk);
    return a;
}

// macOS->iOS Metal gap: the game sends -[MTLDevice isDepth24Stencil8PixelFormatSupported] (a macOS-only getter,
// API_UNAVAILABLE(ios), "Never supported on Apple Silicon") to its REAL Metal device during renderer init
// (TheSims4+0x19fbc44 and +0x1a125b8). iOS raises unrecognized-selector -> the game's init aborts -> black screen.
// Add the missing getter to the real device's OWN class (found from the instance, never a hard-coded AGX name),
// returning NO — the truthful answer: Apple GPUs use Depth32Float_Stencil8 (260), not Depth24Unorm_Stencil8 (255),
// and NO drives the game onto its existing iOS-valid depth path (co-verified with Astra: NO->260 at +0x1a1a6f0).
// Missing-only (never overrides a real/inherited method; that check also makes it run once); no global NSObject
// catch; pure ObjC runtime, so no Metal link is needed.
static BOOL sc_mtl_returns_no(id self, SEL _cmd) { (void)self; (void)_cmd; return NO; }
static void sc_ensure_metal_depth_getter(id dev) {
    if (!dev) return;
    Class c = object_getClass(dev);
    SEL sel = @selector(isDepth24Stencil8PixelFormatSupported);
    if (!c || [c instancesRespondToSelector:sel]) return;   // already present/inherited -> leave it (also = run-once)
    BOOL ok = class_addMethod(c, sel, (IMP)sc_mtl_returns_no, "B@:");
    SHIMLOG("Metal device class %s: isDepth24Stencil8PixelFormatSupported was missing -> added ->NO (%s)",
            class_getName(c), ok ? "ok" : "class_addMethod FAILED");
}

#pragma mark - macOS->iOS Metal buffer storage fix (Managed -> Shared) + didModifyRange: no-op

// MTLResourceStorageModeManaged is iOS-unavailable (API_UNAVAILABLE(ios)); Apple recommends Shared on Apple Silicon
// (SDK: "use Shared storage instead"). The game requests a Managed buffer at TheSims4+0x19fbff8
// (-[MTLDevice newBufferWithBytes:length:options:], options 0x10) -> AGXMetal MTLReportFailure -> abort (confirmed
// on-device, pid 1334 .ips). Fix (co-designed with Astra): wrap the two buffer-creation methods on the REAL device
// class and rewrite ONLY the storage-mode field Managed(1<<4) -> Shared(0), preserving CPU-cache (bits 0-3) and
// hazard (bits 8-9). Managed buffers also get -[MTLBuffer didModifyRange:] flushes (macOS-only, iOS-absent); for a
// Shared buffer on unified memory those are unnecessary, so add a no-op (missing-only) that is correct ONLY for Shared
// and loudly flags a non-Shared receiver. Both selectors are 'new'-family (+1), so the wrappers MUST preserve
// ns_returns_retained ownership; the original IMP is captured in the block (NOT re-looked-up via object_getClass(self))
// so base/subclass/super never recurse (Astra-verified: 4000 buffers -> 4000 deallocs, no leak/recursion).

// storage-mode field: MTLResourceStorageModeShift=4; Managed=1<<4=0x10; Shared=0. Clear bits 4-7 -> Shared.
static NSUInteger sc_fix_storage(NSUInteger opts) {
    if (((opts >> 4) & 0xfUL) == 1UL) return opts & ~(0xfUL << 4);  // Managed -> Shared; cache/hazard/other untouched
    return opts;                                                    // Shared/Private/Memoryless/other unchanged
}

static os_unfair_lock g_metalfix_lk = OS_UNFAIR_LOCK_INIT;
static NSMutableSet *g_metalfix_done;   // "<class> <selector>" already wrapped

static Method sc_own_method(Class c, SEL sel);   // fwd decl (defined below)
static NSMutableSet *g_bufwrap_done;             // "<class> didModifyRange:" already wrapped
// One exact class only: immutable after publication, fixed storage. A foreign
// swizzle must miss this shortcut and retain the existing registry behavior.
static _Atomic(uintptr_t) g_bufwrap_fast_class, g_bufwrap_fast_imp;
static BOOL sc_buffer_preparation_cached(Class cls, SEL selector) {
    uintptr_t known = atomic_load_explicit(&g_bufwrap_fast_class, memory_order_acquire);
    return known == (uintptr_t)(__bridge void *)cls && known &&
        (uintptr_t)class_getMethodImplementation(cls, selector) ==
            atomic_load_explicit(&g_bufwrap_fast_imp, memory_order_relaxed);
}
typedef void (*SCDidModifyIMP)(id, SEL, NSRange);

// -[MTLBuffer didModifyRange:] — WRAP the EXISTING implementation on the actual buffer class. IOGPUMetalBuffer DOES
// implement didModifyRange: on iOS (API_UNAVAILABLE(ios) does NOT remove the runtime selector); called on our
// Managed->Shared buffer its real impl asserts ("line 640") -> abort (confirmed: pid1535/1537 .ips). So we do NOT
// add-if-missing (that left the asserting impl in place); we replace it with a wrapper that captures the ORIGINAL IMP
// and: Shared(0) -> safe no-op (unified memory is coherent, no flush needed); non-Shared -> forward to the ORIGINAL
// with the exact NSRange (preserve real behavior/errors); no original at all -> explicit error. Exact-class shadow +
// idempotent per class; self borrowed (no ARC retain to leak on a throw path); void method -> no +1 ownership.
static void sc_prepare_buffer(id buffer) {
    if (!buffer) return;
    Class c = object_getClass(buffer);
    if (!c) return;
    SEL sel = @selector(didModifyRange:);
    if (sc_buffer_preparation_cached(c, sel)) return;
    BOOL failedNoOwn = NO;
    os_unfair_lock_lock(&g_metalfix_lk);
    @try {
    if (!g_bufwrap_done) g_bufwrap_done = [NSMutableSet new];
    NSString *key = [NSString stringWithFormat:@"%s didModifyRange:", class_getName(c)];
    if ([g_bufwrap_done containsObject:key]) return;

    Method m = class_getInstanceMethod(c, sel);                 // present on IOGPUMetalBuffer (possibly inherited)
    SCDidModifyIMP origImp = m ? (SCDidModifyIMP)method_getImplementation(m) : NULL;
    const char *types; char encbuf[32];
    if (m) types = method_getTypeEncoding(m);
    else { snprintf(encbuf, sizeof encbuf, "v@:%s", @encode(NSRange)); types = encbuf; }  // arm64: v@:{_NSRange=QQ}

    IMP newImp = imp_implementationWithBlock(^(__unsafe_unretained id self, NSRange range) {
        NSUInteger sm = ((NSUInteger (*)(id, SEL))objc_msgSend)(self, @selector(storageMode));
        if (sm == 0 /* MTLStorageModeShared */) {               // coherent on unified memory -> no flush needed
            static _Atomic int shown = 0;
            if (atomic_fetch_add(&shown, 1) == 0)
                SHIMLOG("didModifyRange: no-op on Shared buffer (coherent on unified memory) [logged once]");
            return;
        }
        if (origImp) { origImp(self, sel, range); return; }     // non-Shared -> preserve the real implementation
        [NSException raise:NSInvalidArgumentException format:@"-[MTLBuffer didModifyRange:] invalid (no original) storageMode=%lu", (unsigned long)sm];
    });

    BOOL shadowed = class_addMethod(c, sel, newImp, types);     // YES: was inherited -> now shadowed on c
    if (!shadowed) {                                            // method lives ON c -> replace only c's own IMP
        Method own = sc_own_method(c, sel);
        if (own) method_setImplementation(own, newImp);
        else { imp_removeBlock(newImp); failedNoOwn = YES; return; }
    }
    [g_bufwrap_done addObject:key];
    if (!atomic_load_explicit(&g_bufwrap_fast_class, memory_order_relaxed)) {
        atomic_store_explicit(&g_bufwrap_fast_imp, (uintptr_t)newImp, memory_order_relaxed);
        atomic_store_explicit(&g_bufwrap_fast_class, (uintptr_t)(__bridge void *)c, memory_order_release);
    }
    SHIMLOG("Metal buffer class %s: didModifyRange: wrapped (%s; Shared->no-op, non-Shared->original)",
            class_getName(c), origImp ? "existing impl" : "was missing");
    } @finally {
        os_unfair_lock_unlock(&g_metalfix_lk);
        // Preserve the original failure diagnostic's after-unlock ordering.
        if (failedNoOwn) SHIMLOG("Metal buffer class %s: didModifyRange: wrap FAILED (no own method)", class_getName(c));
    }
}

// 'new'-family IMP types with ownership preserved (so ARC neither over-retains nor over-releases the +1 result).
typedef id (*SCNewBytesIMP)(id, SEL, const void *, NSUInteger, NSUInteger) __attribute__((ns_returns_retained));
typedef id (*SCNewLengthIMP)(id, SEL, NSUInteger, NSUInteger) __attribute__((ns_returns_retained));

// Return c's OWN method for sel (not inherited), or NULL -- so we never mutate an inherited Method object.
static Method sc_own_method(Class c, SEL sel) {
    unsigned count = 0; Method found = NULL;
    Method *list = class_copyMethodList(c, &count);
    for (unsigned i = 0; i < count; i++) if (method_getName(list[i]) == sel) { found = list[i]; break; }
    if (list) free(list);
    return found;
}

// Failure-only Metal observations. No replacement shader/state or retry.
// All new-family original IMPs AND block returns retain their +1 contract.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <stdio.h>
#include <errno.h>

typedef struct SCRenderDiagnosticRecord {
    char stage[16],receiver_class[64],vertex[96],fragment[96],function[96],label[96];
    char error_domain[96],error_text[384];
    bool error_out_supplied,error_available,metadata_failed;
    int64_t error_code;uint64_t input_length;
    uint64_t sample_count,depth_format,stencil_format,color_format[8],color_write_mask[8];
} SCRenderDiagnosticRecord;
typedef struct {
    unsigned seen_source,seen_data,seen_pipeline,seen_function;
    unsigned distinct_errors,dropped_duplicates,dropped_capacity,installed_slots;
} SCRenderDiagnosticStats;
enum { SCRenderSource=0,SCRenderData=1,SCRenderPipeline=2,SCRenderFunction=3 };
static const char *sc_render_diag_kind(unsigned k) {
    static const char *names[4]={"source","data","pipeline","function"};return k<4?names[k]:"unknown";
}
#ifndef SC_RENDER_DIAG_EMIT
static void sc_render_diag_emit(const SCRenderDiagnosticRecord *r) {
    char colors[384]={0};size_t used=0;
    for(unsigned i=0;i<8;i++){
        int n=snprintf(colors+used,sizeof colors-used,"%s%u:%llu/%llu",i?",":"",i,
            (unsigned long long)r->color_format[i],(unsigned long long)r->color_write_mask[i]);
        if(n<0||(size_t)n>=sizeof colors-used)break;used+=(size_t)n;
    }
    SHIMLOG("render-diag failure kind=%s class=%s vertex=%s fragment=%s function=%s label=%s error_out=%u error_available=%u domain=%s code=%lld error=%s input_length=%llu samples=%llu depth=%llu stencil=%llu colors=%s metadata_failed=%u",
        r->stage,r->receiver_class,r->vertex,r->fragment,r->function,r->label,
        (unsigned)r->error_out_supplied,(unsigned)r->error_available,r->error_domain,(long long)r->error_code,r->error_text,
        (unsigned long long)r->input_length,(unsigned long long)r->sample_count,(unsigned long long)r->depth_format,
        (unsigned long long)r->stencil_format,colors,(unsigned)r->metadata_failed);
}
#define SC_RENDER_DIAG_EMIT(r) sc_render_diag_emit(r)
#endif
#ifndef SC_RENDER_DIAG_INSTALL_EMIT
#define SC_RENDER_DIAG_INSTALL_EMIT(mask) SHIMLOG("render-diag installed device_mask=%u source=1 data=2 pipeline=4 function=on-returned-library max_distinct_failures=8",(mask))
#endif
#ifndef SC_RENDER_DIAG_COVERAGE_EMIT
#define SC_RENDER_DIAG_COVERAGE_EMIT(kind,present) SHIMLOG("render-diag first-result kind=%s present=%u",sc_render_diag_kind(kind),(unsigned)(present))
#endif

static os_unfair_lock sc_render_diag_record_lock=OS_UNFAIR_LOCK_INIT;
static SCRenderDiagnosticRecord sc_render_diag_records[8];
static unsigned sc_render_diag_record_count;
static _Atomic(unsigned) sc_render_diag_seen[4],sc_render_diag_duplicates,sc_render_diag_capacity;
static _Atomic(bool) sc_render_diag_install_logged;
static _Thread_local unsigned sc_render_diag_depth[4];
typedef struct {unsigned kind;bool entered;} SCRenderDiagnosticScope;
static void sc_render_diag_scope_cleanup(SCRenderDiagnosticScope *s) {
    if(s->entered)sc_render_diag_depth[s->kind]--;
}
static void sc_render_diag_seen_result(unsigned kind,bool present) {
    if(atomic_fetch_add_explicit(&sc_render_diag_seen[kind],1,memory_order_relaxed)==0){
        @try {SC_RENDER_DIAG_COVERAGE_EMIT(kind,present);} @catch(__unused NSException *e) {}
    }
}
static void sc_render_diag_text(char *out,size_t capacity,id value) {
    if(!out||!capacity)return;out[0]=0;
    if(![value isKindOfClass:NSString.class] || capacity-1>(size_t)LONG_MAX)return;
    NSString *text=value;
    // Convert directly into bounded storage: neither a UTF16 substring boundary
    // nor a byte snprintf boundary may split the diagnostic's Unicode scalar.
    CFIndex available=(CFIndex)(capacity-1),used=0;
    CFIndex units=(CFIndex)MIN(text.length,(NSUInteger)available);
    CFStringGetBytes((__bridge CFStringRef)text,CFRangeMake(0,units),kCFStringEncodingUTF8,
                     0,false,(UInt8 *)out,available,&used);
    size_t length=strnlen(out,(size_t)used);
    if(length<(size_t)used)memset(out+length,0,(size_t)used-length); // Preserve C-string semantics for embedded NUL.
    out[(size_t)used]=0;
}
static id sc_render_diag_object(id object,SEL sel) {
    return object&&[object respondsToSelector:sel]?((id(*)(id,SEL))objc_msgSend)(object,sel):nil;
}
static uint64_t sc_render_diag_uint(id object,SEL sel) {
    return object&&[object respondsToSelector:sel]?((NSUInteger(*)(id,SEL))objc_msgSend)(object,sel):0;
}
static void sc_render_diag_failure(unsigned kind,id receiver,id input,NSError *__autoreleasing *error) {
    SCRenderDiagnosticRecord record;memset(&record,0,sizeof record);
    snprintf(record.stage,sizeof record.stage,"%s",sc_render_diag_kind(kind));
    const char *className=class_getName(object_getClass(receiver));
    if(className)snprintf(record.receiver_class,sizeof record.receiver_class,"%s",className);
    record.error_out_supplied=error!=NULL;
    // This function is called only for a nil original result. On success the
    // caller's error slot may be untouched/uninitialized and must not be read.
    @try {
        if(error){NSError *observed=*error;if(observed){
            record.error_available=true;record.error_code=(int64_t)observed.code;
            sc_render_diag_text(record.error_domain,sizeof record.error_domain,observed.domain);
            sc_render_diag_text(record.error_text,sizeof record.error_text,observed.localizedDescription);
        }}
        if(kind==SCRenderSource){record.input_length=sc_render_diag_uint(input,@selector(length));}
        else if(kind==SCRenderData){if(input)record.input_length=dispatch_data_get_size((dispatch_data_t)input);}
        else if(kind==SCRenderFunction){sc_render_diag_text(record.function,sizeof record.function,input);}
        else if(kind==SCRenderPipeline){
            id vertex=sc_render_diag_object(input,@selector(vertexFunction));
            id fragment=sc_render_diag_object(input,@selector(fragmentFunction));
            sc_render_diag_text(record.vertex,sizeof record.vertex,sc_render_diag_object(vertex,@selector(name)));
            sc_render_diag_text(record.fragment,sizeof record.fragment,sc_render_diag_object(fragment,@selector(name)));
            if(!vertex)snprintf(record.vertex,sizeof record.vertex,"<nil>");
            if(!fragment)snprintf(record.fragment,sizeof record.fragment,"<nil>");
            sc_render_diag_text(record.label,sizeof record.label,sc_render_diag_object(input,@selector(label)));
            record.sample_count=[input respondsToSelector:@selector(rasterSampleCount)]?sc_render_diag_uint(input,@selector(rasterSampleCount)):sc_render_diag_uint(input,@selector(sampleCount));
            record.depth_format=sc_render_diag_uint(input,@selector(depthAttachmentPixelFormat));
            record.stencil_format=sc_render_diag_uint(input,@selector(stencilAttachmentPixelFormat));
            id attachments=sc_render_diag_object(input,@selector(colorAttachments));
            if([attachments respondsToSelector:@selector(objectAtIndexedSubscript:)])for(NSUInteger i=0;i<8;i++){
                id attachment=((id(*)(id,SEL,NSUInteger))objc_msgSend)(attachments,@selector(objectAtIndexedSubscript:),i);
                record.color_format[i]=sc_render_diag_uint(attachment,@selector(pixelFormat));
                record.color_write_mask[i]=sc_render_diag_uint(attachment,@selector(writeMask));
            }
        }
    } @catch(__unused NSException *e) {record.metadata_failed=true;}
    bool emit=false;
    os_unfair_lock_lock(&sc_render_diag_record_lock);
    bool duplicate=false;
    for(unsigned i=0;i<sc_render_diag_record_count;i++)if(!memcmp(&record,&sc_render_diag_records[i],sizeof record)){duplicate=true;break;}
    if(duplicate)atomic_fetch_add_explicit(&sc_render_diag_duplicates,1,memory_order_relaxed);
    else if(sc_render_diag_record_count<8){sc_render_diag_records[sc_render_diag_record_count++]=record;emit=true;}
    else atomic_fetch_add_explicit(&sc_render_diag_capacity,1,memory_order_relaxed);
    os_unfair_lock_unlock(&sc_render_diag_record_lock);
    if(emit){@try {SC_RENDER_DIAG_EMIT(&record);} @catch(__unused NSException *e) {}}
}

typedef id (*SCRenderSourceIMP)(id,SEL,NSString *,id,NSError *__autoreleasing *) __attribute__((ns_returns_retained));
typedef id (*SCRenderDataIMP)(id,SEL,dispatch_data_t,NSError *__autoreleasing *) __attribute__((ns_returns_retained));
typedef id (*SCRenderPipelineIMP)(id,SEL,id,NSError *__autoreleasing *) __attribute__((ns_returns_retained));
typedef id (*SCRenderFunctionIMP)(id,SEL,NSString *) __attribute__((ns_returns_retained));
static bool sc_render_diag_install_library(id library);
static IMP sc_render_diag_wrapper(unsigned kind,SEL sel,IMP original) {
    if(kind==SCRenderSource){SCRenderSourceIMP orig=(SCRenderSourceIMP)original;
        return imp_implementationWithBlock(^id __attribute__((ns_returns_retained)) (__unsafe_unretained id receiver,NSString *source,id options,NSError *__autoreleasing *error){
            bool outer=sc_render_diag_depth[SCRenderSource]++==0;
            SCRenderDiagnosticScope scope __attribute__((cleanup(sc_render_diag_scope_cleanup)))={SCRenderSource,true};
            id result=orig(receiver,sel,source,options,error);int saved_errno=errno;
            if(outer){sc_render_diag_seen_result(SCRenderSource,result!=nil);
                if(!result)sc_render_diag_failure(SCRenderSource,receiver,source,error);
                else {@try {(void)sc_render_diag_install_library(result);} @catch(__unused NSException *e) {}}}
            errno=saved_errno;return result;
        });
    }
    if(kind==SCRenderData){SCRenderDataIMP orig=(SCRenderDataIMP)original;
        return imp_implementationWithBlock(^id __attribute__((ns_returns_retained)) (__unsafe_unretained id receiver,dispatch_data_t data,NSError *__autoreleasing *error){
            bool outer=sc_render_diag_depth[SCRenderData]++==0;
            SCRenderDiagnosticScope scope __attribute__((cleanup(sc_render_diag_scope_cleanup)))={SCRenderData,true};
            id result=orig(receiver,sel,data,error);int saved_errno=errno;
            if(outer){sc_render_diag_seen_result(SCRenderData,result!=nil);
                if(!result)sc_render_diag_failure(SCRenderData,receiver,data,error);
                else {@try {(void)sc_render_diag_install_library(result);} @catch(__unused NSException *e) {}}}
            errno=saved_errno;return result;
        });
    }
    if(kind==SCRenderPipeline){SCRenderPipelineIMP orig=(SCRenderPipelineIMP)original;
        return imp_implementationWithBlock(^id __attribute__((ns_returns_retained)) (__unsafe_unretained id receiver,id descriptor,NSError *__autoreleasing *error){
            bool outer=sc_render_diag_depth[SCRenderPipeline]++==0;
            SCRenderDiagnosticScope scope __attribute__((cleanup(sc_render_diag_scope_cleanup)))={SCRenderPipeline,true};
            id result=orig(receiver,sel,descriptor,error);int saved_errno=errno;
            if(outer){sc_render_diag_seen_result(SCRenderPipeline,result!=nil);if(!result)sc_render_diag_failure(SCRenderPipeline,receiver,descriptor,error);}
            errno=saved_errno;return result;
        });
    }
    SCRenderFunctionIMP orig=(SCRenderFunctionIMP)original;
    return imp_implementationWithBlock(^id __attribute__((ns_returns_retained)) (__unsafe_unretained id receiver,NSString *name){
        bool outer=sc_render_diag_depth[SCRenderFunction]++==0;
        SCRenderDiagnosticScope scope __attribute__((cleanup(sc_render_diag_scope_cleanup)))={SCRenderFunction,true};
        id result=orig(receiver,sel,name);int saved_errno=errno;
        if(outer){sc_render_diag_seen_result(SCRenderFunction,result!=nil);if(!result)sc_render_diag_failure(SCRenderFunction,receiver,name,NULL);}
        errno=saved_errno;return result;
    });
}
static const char *sc_render_diag_unqualified(const char *type) {
    while(type&&strchr("rnNoORV",*type)&&*type)type++;return type;
}
static bool sc_render_diag_object_type(const char *type) {
    type=sc_render_diag_unqualified(type);return type&&type[0]=='@'&&type[1]!='?';
}
static bool sc_render_diag_signature(Method method,unsigned kind) {
    if(!method)return false;
    NSMethodSignature *s=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    NSUInteger count=kind==SCRenderSource?5:(kind==SCRenderFunction?3:4);
    if(!s||s.numberOfArguments!=count||!sc_render_diag_object_type(s.methodReturnType)||
       !sc_render_diag_object_type([s getArgumentTypeAtIndex:0])||strcmp(sc_render_diag_unqualified([s getArgumentTypeAtIndex:1]),":"))return false;
    for(NSUInteger i=2;i<count;i++){
        const char *type=sc_render_diag_unqualified([s getArgumentTypeAtIndex:i]);
        if(kind!=SCRenderFunction&&i==count-1){if(!type||*type!='^'||!sc_render_diag_object_type(type+1))return false;}
        else if(!sc_render_diag_object_type(type))return false;
    }
    return true;
}
typedef struct {Class cls;SEL sel;IMP wrapper;} SCRenderDiagnosticInstall;
static os_unfair_lock sc_render_diag_install_lock=OS_UNFAIR_LOCK_INIT;
static SCRenderDiagnosticInstall sc_render_diag_installs[16];
static unsigned sc_render_diag_install_count;
static bool sc_render_diag_install_one(Class cls,SEL sel,unsigned kind) {
    if(!cls||!sel)return false;bool installed=false;
    // Separate from g_metalfix_lk; never call Metal or emit while this lock is held.
    os_unfair_lock_lock(&sc_render_diag_install_lock);
    @try {
        bool known=false;
        for(unsigned i=0;i<sc_render_diag_install_count;i++)if(sc_render_diag_installs[i].cls==cls&&sc_render_diag_installs[i].sel==sel){known=true;installed=class_getMethodImplementation(cls,sel)==sc_render_diag_installs[i].wrapper;break;}
        if(!known&&sc_render_diag_install_count<16){
            Method m=class_getInstanceMethod(cls,sel);
            if(sc_render_diag_signature(m,kind)){
                IMP wrapper=sc_render_diag_wrapper(kind,sel,method_getImplementation(m));
                if(wrapper){
                    bool added=class_addMethod(cls,sel,wrapper,method_getTypeEncoding(m));
                    if(!added){
                        unsigned n=0;Method *list=class_copyMethodList(cls,&n);Method own=NULL;
                        for(unsigned i=0;i<n;i++)if(method_getName(list[i])==sel){own=list[i];break;}
                        if(own)method_setImplementation(own,wrapper);free(list);
                        if(!own){imp_removeBlock(wrapper);wrapper=NULL;}
                    }
                    if(wrapper){sc_render_diag_installs[sc_render_diag_install_count++]=(SCRenderDiagnosticInstall){cls,sel,wrapper};installed=true;}
                }
            }
        }
    } @catch(__unused NSException *e) {} @finally {os_unfair_lock_unlock(&sc_render_diag_install_lock);}
    return installed;
}
static bool sc_render_diag_install_library(id library) {
    return library&&sc_render_diag_install_one(object_getClass(library),@selector(newFunctionWithName:),SCRenderFunction);
}
static unsigned sc_render_diag_install_device(Class cls) {
    int saved_errno=errno;unsigned mask=0;
    if(sc_render_diag_install_one(cls,@selector(newLibraryWithSource:options:error:),SCRenderSource))mask|=1;
    if(sc_render_diag_install_one(cls,@selector(newLibraryWithData:error:),SCRenderData))mask|=2;
    if(sc_render_diag_install_one(cls,@selector(newRenderPipelineStateWithDescriptor:error:),SCRenderPipeline))mask|=4;
    if(!atomic_exchange_explicit(&sc_render_diag_install_logged,true,memory_order_relaxed)){
        @try {SC_RENDER_DIAG_INSTALL_EMIT(mask);} @catch(__unused NSException *e) {}
    }
    errno=saved_errno;return mask;
}
static __attribute__((unused)) SCRenderDiagnosticStats sc_render_diag_stats(void) {
    SCRenderDiagnosticStats s={0};
    s.seen_source=atomic_load_explicit(&sc_render_diag_seen[0],memory_order_relaxed);s.seen_data=atomic_load_explicit(&sc_render_diag_seen[1],memory_order_relaxed);
    s.seen_pipeline=atomic_load_explicit(&sc_render_diag_seen[2],memory_order_relaxed);s.seen_function=atomic_load_explicit(&sc_render_diag_seen[3],memory_order_relaxed);
    s.dropped_duplicates=atomic_load_explicit(&sc_render_diag_duplicates,memory_order_relaxed);s.dropped_capacity=atomic_load_explicit(&sc_render_diag_capacity,memory_order_relaxed);
    os_unfair_lock_lock(&sc_render_diag_record_lock);s.distinct_errors=sc_render_diag_record_count;os_unfair_lock_unlock(&sc_render_diag_record_lock);
    os_unfair_lock_lock(&sc_render_diag_install_lock);s.installed_slots=sc_render_diag_install_count;os_unfair_lock_unlock(&sc_render_diag_install_lock);return s;
}


// Foundation's bundle resource search bypasses the game's libc path rebinding. The macOS game asks for
// ../res/Metal.metallib (+26479cc), which is packaged at GameData/res on iOS. Preserve every original hit
// and every unrelated request. This is deliberately not a general traversal/path normalization hook.
static NSString *sc_shader_resource_fallback(NSBundle *bundle, NSString *name, NSString *type, NSString *original) {
    if (original || bundle != NSBundle.mainBundle || ![name isEqualToString:@"../res/Metal"] ||
        ![type isEqualToString:@"metallib"]) return original;
    NSString *path = [bundle.bundlePath stringByAppendingPathComponent:@"GameData/res/Metal.metallib"];
    BOOL directory = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory] || directory) return nil;
    static _Atomic int count = 0;
    if (atomic_fetch_add(&count, 1) < 4) SHIMLOG("Metal resource: main-bundle fallback -> GameData/res/Metal.metallib");
    return path;
}
static void sc_install_shader_resource_fallback(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = object_getClass(NSBundle.mainBundle);
        SEL sel = @selector(pathForResource:ofType:);
        Method method = class_getInstanceMethod(c, sel);
        if (!method) { SHIMLOG("Metal resource: bundle selector missing"); return; }
        NSString *(*original)(id, SEL, NSString *, NSString *) = (void *)method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^NSString *(NSBundle *bundle, NSString *name, NSString *type) {
            return sc_shader_resource_fallback(bundle, name, type, original(bundle, sel, name, type));
        });
        if (!class_addMethod(c, sel, replacement, method_getTypeEncoding(method))) {
            Method own = sc_own_method(c, sel);
            if (own) method_setImplementation(own, replacement);
            else { imp_removeBlock(replacement); SHIMLOG("Metal resource: hook installation failed"); }
        }
    });
}

typedef id (*SCNewLibraryIMP)(id, SEL, NSString *, NSError * __autoreleasing *) __attribute__((ns_returns_retained));
static void sc_wrap_shader_library(Class c) {
    SEL sel = @selector(newLibraryWithFile:error:);
    NSString *key = [NSString stringWithFormat:@"%s %s", class_getName(c), sel_getName(sel)];
    if (!g_metalfix_done) g_metalfix_done = [NSMutableSet new];
    if ([g_metalfix_done containsObject:key]) return;
    Method method = class_getInstanceMethod(c, sel);
    if (!method) return;
    SCNewLibraryIMP original = (SCNewLibraryIMP)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id __attribute__((ns_returns_retained))
        (id receiver, NSString *path, NSError * __autoreleasing *error) {
        NSString *resource = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"GameData/res/Metal.metallib"];
        if (![path isEqualToString:resource]) return original(receiver, sel, path, error);
        NSError *loadError = nil;
        id library = original(receiver, sel, path, &loadError);
        static _Atomic int count = 0;
        BOOL log = atomic_fetch_add(&count, 1) < 6;
        if (log) SHIMLOG("Metal library original: loaded=%d error=%{public}@", library != nil, loadError);
        if (!library) {
            NSString *fallback = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"GameData/res/Metal.ios.metallib"];
            BOOL directory = NO;
            if ([NSFileManager.defaultManager fileExistsAtPath:fallback isDirectory:&directory] && !directory) {
                NSError *retryError = nil;
                library = original(receiver, sel, fallback, &retryError);
                if (log) SHIMLOG("Metal library iOS retry: loaded=%d error=%{public}@", library != nil, retryError);
                loadError = retryError;
            }
        }
        // This engine checks BOTH result and NSError (+2647a28/+2647a30). A successful retry must not
        // leak the original failure. On failure return the real loader error, never a synthetic library.
        if (error) *error = loadError;
        return library;
    });
    if (!class_addMethod(c, sel, replacement, method_getTypeEncoding(method))) {
        Method own = sc_own_method(c, sel);
        if (own) method_setImplementation(own, replacement);
        else { imp_removeBlock(replacement); return; }
    }
    [g_metalfix_done addObject:key];
}
// Wrap one newBuffer* method on the EXACT device class, idempotent per (class,selector). The original IMP is captured
// in the block; forwarding calls it directly (no object_getClass(self) re-dispatch) so there is no registry recursion.
static void sc_wrap_newbuffer(Class c, SEL sel, BOOL hasBytes) {
    NSString *key = [NSString stringWithFormat:@"%s %s", class_getName(c), sel_getName(sel)];
    if (!g_metalfix_done) g_metalfix_done = [NSMutableSet new];
    if ([g_metalfix_done containsObject:key]) return;
    Method m = class_getInstanceMethod(c, sel);
    if (!m) { SHIMLOG("Metal buffer fix: %s has no %s - skipped", class_getName(c), sel_getName(sel)); return; }
    const char *types = method_getTypeEncoding(m);
    IMP origImp = method_getImplementation(m);
    IMP newImp;
    if (hasBytes) {
        SCNewBytesIMP orig = (SCNewBytesIMP)origImp;
        newImp = imp_implementationWithBlock(^id __attribute__((ns_returns_retained)) (id receiver, const void *bytes, NSUInteger len, NSUInteger opts) {
            NSUInteger fixed = sc_fix_storage(opts);
            id buf = orig(receiver, sel, bytes, len, fixed);
            if (opts != fixed) { static _Atomic int n = 0; if (atomic_fetch_add(&n, 1) < 2) {
                SHIMLOG("newBufferWithBytes:length:options: 0x%lx->0x%lx (Managed->Shared) buf=%p storageMode=%lu",
                    (unsigned long)opts, (unsigned long)fixed, (__bridge void *)buf,
                    buf ? (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(buf, @selector(storageMode)) : 0UL); } }
            sc_prepare_buffer(buf);
            return buf;
        });
    } else {
        SCNewLengthIMP orig = (SCNewLengthIMP)origImp;
        newImp = imp_implementationWithBlock(^id __attribute__((ns_returns_retained)) (id receiver, NSUInteger len, NSUInteger opts) {
            NSUInteger fixed = sc_fix_storage(opts);
            id buf = orig(receiver, sel, len, fixed);
            if (opts != fixed) { static _Atomic int n = 0; if (atomic_fetch_add(&n, 1) < 2) {
                SHIMLOG("newBufferWithLength:options: 0x%lx->0x%lx (Managed->Shared) buf=%p storageMode=%lu",
                    (unsigned long)opts, (unsigned long)fixed, (__bridge void *)buf,
                    buf ? (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(buf, @selector(storageMode)) : 0UL); } }
            sc_prepare_buffer(buf);
            return buf;
        });
    }
    BOOL added = class_addMethod(c, sel, newImp, types);   // YES: method was inherited -> now shadowed on c
    if (!added) {                                          // NO: a method for sel already lives ON c -> replace only that
        Method own = sc_own_method(c, sel);
        if (own) method_setImplementation(own, newImp);
        else { imp_removeBlock(newImp);                    // race/edge: not c's own -> leave inherited alone, fail cleanly
               SHIMLOG("Metal device class %s: %s install FAILED (no own method) - not marked done", class_getName(c), sel_getName(sel));
               return; }
    }
    [g_metalfix_done addObject:key];
    SHIMLOG("Metal device class %s: wrapped %s (Managed->Shared, via %s)", class_getName(c), sel_getName(sel), added ? "addMethod" : "setImp-own");
}
// Diagnostic-only: log the first 32 outer texture creations, then forward unchanged.
// Include after sc_own_method; caller holds g_metalfix_lk during installation.
typedef id (*SCNewTextureDiagnosticIMP)(id, SEL, id) __attribute__((ns_returns_retained));
static _Atomic unsigned g_texturediag_count;
static _Thread_local unsigned g_texturediag_depth;
static unsigned sc_texturediag_slot(void) {
    unsigned value = atomic_load(&g_texturediag_count);
    while (value < 32) {
        if (atomic_compare_exchange_weak(&g_texturediag_count, &value, value + 1)) return value + 1;
    }
    return 0;
}
static NSUInteger sc_texturediag_get(id descriptor, const char *name) {
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, sel_registerName(name));
}
static void sc_wrap_texture_diagnostic(Class c) {
    SEL sel = @selector(newTextureWithDescriptor:);
    NSString *key = [NSString stringWithFormat:@"%s %s", class_getName(c), sel_getName(sel)];
    if (!g_metalfix_done) g_metalfix_done = [NSMutableSet new];
    if ([g_metalfix_done containsObject:key]) return;
    Method method = class_getInstanceMethod(c, sel);
    if (!method) return;
    SCNewTextureDiagnosticIMP original = (SCNewTextureDiagnosticIMP)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id __attribute__((ns_returns_retained))
        (__unsafe_unretained id receiver, __unsafe_unretained id descriptor) {
        BOOL outer = g_texturediag_depth++ == 0;
        @try {
            unsigned slot = outer ? sc_texturediag_slot() : 0;
            if (slot) {
                NSUInteger format = sc_texturediag_get(descriptor, "pixelFormat");
                NSUInteger width = sc_texturediag_get(descriptor, "width");
                NSUInteger height = sc_texturediag_get(descriptor, "height");
                NSUInteger depth = sc_texturediag_get(descriptor, "depth");
                NSUInteger levels = sc_texturediag_get(descriptor, "mipmapLevelCount");
                NSUInteger array = sc_texturediag_get(descriptor, "arrayLength");
                NSUInteger type = sc_texturediag_get(descriptor, "textureType");
                NSUInteger samples = sc_texturediag_get(descriptor, "sampleCount");
                NSUInteger options = sc_texturediag_get(descriptor, "resourceOptions");
                NSUInteger storage = sc_texturediag_get(descriptor, "storageMode");
                NSUInteger usage = sc_texturediag_get(descriptor, "usage");
                SEL sampleQuery = @selector(supportsTextureSampleCount:);
                int supported = [receiver respondsToSelector:sampleQuery] ?
                    (int)((BOOL (*)(id, SEL, NSUInteger))objc_msgSend)(receiver, sampleQuery, samples) : -1;
                SHIMLOG("texture-diag #%u present=%d format=%lu width=%lu height=%lu depth=%lu mipLevels=%lu arrayLength=%lu type=%lu samples=%lu resourceOptions=0x%lx storage=%lu usage=0x%lx sampleSupported=%d",
                    slot, descriptor != nil, (unsigned long)format, (unsigned long)width, (unsigned long)height,
                    (unsigned long)depth, (unsigned long)levels, (unsigned long)array, (unsigned long)type,
                    (unsigned long)samples, (unsigned long)options, (unsigned long)storage, (unsigned long)usage, supported);
            }
            return original(receiver, sel, descriptor);
        } @finally {
            g_texturediag_depth--;
        }
    });
    BOOL added = class_addMethod(c, sel, replacement, method_getTypeEncoding(method));
    if (!added) {
        Method own = sc_own_method(c, sel);
        if (!own) { imp_removeBlock(replacement); return; }
        method_setImplementation(own, replacement);
    }
    [g_metalfix_done addObject:key];
    SHIMLOG("Metal device class %s: texture-diag installed (first32; descriptor unchanged)", class_getName(c));
}

static void sc_ensure_metal_buffer_fix(id dev) {
    if (!dev) return;
    Class c = object_getClass(dev);
    if (!c) return;
    os_unfair_lock_lock(&g_metalfix_lk);
    @try {
    sc_wrap_newbuffer(c, @selector(newBufferWithBytes:length:options:), YES);
    sc_wrap_newbuffer(c, @selector(newBufferWithLength:options:), NO);
    sc_wrap_shader_library(c);
    (void)sc_render_diag_install_device(c);
    sc_wrap_texture_diagnostic(c);
    } @finally { os_unfair_lock_unlock(&g_metalfix_lk); }
}


// Dimensions only: no touch/input coordinates, paths, or account data.
static void sc_geometry_diagnostic(const char *stage, UIView *root, UIWindow *window,
                                   NSView *content, CGSize requested) {
    static _Atomic unsigned count;
    if (atomic_fetch_add(&count, 1) >= 16) return;
    CGSize rootSize = root.bounds.size, windowSize = window.bounds.size;
    CGSize contentSize = content.bounds.size, backingSize = content.uiview.bounds.size;
    CGSize screenSize = UIScreen.mainScreen.bounds.size;
    SHIMLOG("geometry-diag stage=%{public}s requested=%.1fx%.1f root=%.1fx%.1f window=%.1fx%.1f content=%.1fx%.1f backing=%.1fx%.1f screen=%.1fx%.1f hidden=%d",
        stage, (double)requested.width, (double)requested.height,
        (double)rootSize.width, (double)rootSize.height, (double)windowSize.width, (double)windowSize.height,
        (double)contentSize.width, (double)contentSize.height, (double)backingSize.width, (double)backingSize.height,
        (double)screenSize.width, (double)screenSize.height, window.hidden);
}

@interface SCGameViewController : UIViewController
@property(nonatomic, weak) NSView *gameContentView;
@end
@implementation SCGameViewController
// Public immersive-game preferences. System gestures remain available to the user;
// deferral gives the game first priority without changing render geometry or safe areas.
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    sc_geometry_diagnostic("first-layout-before", self.view, self.view.window, self.gameContentView, self.view.bounds.size);
    self.gameContentView.frame = self.view.bounds;
    sc_geometry_diagnostic("first-layout-after", self.view, self.view.window, self.gameContentView, self.view.bounds.size);
}
@end

// NSWindow — subclassed by the game. Backed by a UIWindow + its root view controller's view.
@class NSWindow;
static void sc_lifecycle_window_key(NSWindow *window);
static void sc_lifecycle_window_hidden(NSWindow *window);
static BOOL sc_lifecycle_is_active(void);

@interface NSWindow : _AKShim
@property(nonatomic, strong) UIWindow *uiwindow;
@property(nonatomic, weak) id delegate;
@property(nonatomic) BOOL sc_key;
@property(nonatomic) BOOL sc_main;
- (void)becomeMainWindow;
- (void)resignMainWindow;
- (void)becomeKeyWindow;
- (void)resignKeyWindow;
@property(nonatomic, strong) NSView *contentView;
@property(nonatomic) CGRect frame;
@end
@implementation NSWindow
- (instancetype)initWithContentRect:(CGRect)r styleMask:(NSUInteger)m backing:(NSUInteger)b defer:(BOOL)d {
    if ((self = [super init])) {
        _frame = r;
        _uiwindow = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        _uiwindow.rootViewController = [SCGameViewController new];
        sc_geometry_diagnostic("window-init-before-content", _uiwindow.rootViewController.view, _uiwindow, nil, r.size);
        self.contentView = [[NSView alloc] initWithFrame:_uiwindow.rootViewController.view.bounds];
        sc_geometry_diagnostic("window-init-after-content", _uiwindow.rootViewController.view, _uiwindow, self.contentView, r.size);
        sc_register_window(self);   // so -[NSApplication windows] can enumerate it (even before it becomes key)
    }
    return self;
}
- (void)setContentView:(NSView *)v {
    [_contentView.uiview removeFromSuperview];
    _contentView = v;
    ((SCGameViewController *)_uiwindow.rootViewController).gameContentView = v;
    if (v.uiview) {
        v.uiview.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        sc_geometry_diagnostic("set-content-before", _uiwindow.rootViewController.view, _uiwindow, v, self.frame.size);
        v.frame = _uiwindow.rootViewController.view.bounds;
        sc_geometry_diagnostic("set-content-after", _uiwindow.rootViewController.view, _uiwindow, v, self.frame.size);
        [_uiwindow.rootViewController.view addSubview:v.uiview];
    }
}
- (void)makeKeyAndOrderFront:(id)s { [_uiwindow makeKeyAndVisible]; sc_lifecycle_window_key(self); }
- (void)makeKeyWindow { [_uiwindow makeKeyAndVisible]; sc_lifecycle_window_key(self); }
- (BOOL)isKeyWindow { return self.sc_key; }
- (BOOL)isMainWindow { return self.sc_main; }
- (void)becomeMainWindow { self.sc_main = YES; }
- (void)resignMainWindow { self.sc_main = NO; }
- (void)becomeKeyWindow { self.sc_key = YES; }
- (void)resignKeyWindow { self.sc_key = NO; }
- (void)orderOut:(id)sender { _uiwindow.hidden = YES; sc_lifecycle_window_hidden(self); }
- (void)close { [self orderOut:nil]; }
- (void)orderFront:(id)s { _uiwindow.hidden = NO; }
- (void)center {}
- (void)setTitle:(NSString *)t {}
- (CGRect)contentRectForFrameRect:(CGRect)fr { return fr; }
- (CGRect)contentRectForFrameRect:(CGRect)fr styleMask:(NSUInteger)m { return fr; }
// The game also sends contentRectForFrameRect:styleMask: to the NSWindow CLASS (TheSims4+0x16ff424). Without a real
// class method it falls into _AKShim class forwarding ("@@:") and yields a garbage CGRect in d0-d3, corrupting the
// window geometry. Borderless window: content rect == frame rect (identity). (Instance method above kept as-is.)
+ (CGRect)contentRectForFrameRect:(CGRect)fr styleMask:(NSUInteger)m { return fr; }
- (CGRect)frameRectForContentRect:(CGRect)cr styleMask:(NSUInteger)m { return cr; }
- (NSUInteger)styleMask { return 0; }
- (id)screen { return [NSScreen mainScreen]; }   // non-nil -> game reads a real backingScaleFactor, not 0
- (CGRect)convertRectToBacking:(CGRect)r { CGFloat s = UIScreen.mainScreen.scale; return CGRectMake(r.origin.x*s, r.origin.y*s, r.size.width*s, r.size.height*s); }
- (CGRect)convertRectFromBacking:(CGRect)r { CGFloat s = UIScreen.mainScreen.scale; return CGRectMake(r.origin.x/s, r.origin.y/s, r.size.width/s, r.size.height/s); }
- (CGRect)convertRectToScreen:(CGRect)r { return r; }
- (CGRect)convertRectFromScreen:(CGRect)r { return r; }
- (void)setFrame:(CGRect)fr display:(BOOL)d {
    _frame = fr;
    if (_contentView.uiview) _contentView.frame = _uiwindow.rootViewController.view.bounds;
}
- (CGFloat)backingScaleFactor { return UIScreen.mainScreen.scale; }
- (id)contentView_ { return _contentView; }
@end

// NSPanel is an NSWindow subclass on macOS.
@interface NSPanel : NSWindow @end  @implementation NSPanel @end

// Replace the placeholder NSEvent class with these exact ABI-compatible fields and locked polls.
#include <os/lock.h>
static os_unfair_lock sc_input_poll_lock = OS_UNFAIR_LOCK_INIT;
static CGPoint sc_input_mouse_position;
static NSUInteger sc_input_modifiers, sc_input_buttons;
static BOOL sc_input_mouse_associated=YES;
static CGPoint sc_input_cursor_anchor;
// Read-only per-drag observations. Taps consume no budget; at most 64 moved
// contacts emit at most ten lines each, retaining early Moves and qualification.
typedef struct {
    BOOL associated;
    CGPoint position,anchor;
    uint64_t generation,associateGeneration,warpGeneration;
    uintptr_t associateCaller,warpCaller;
} SCInputCursorTrace;
static uint64_t sc_input_trace_cursor_generation,sc_input_trace_associate_generation,sc_input_trace_warp_generation;
static uintptr_t sc_input_trace_associate_caller,sc_input_trace_warp_caller;
static SCInputCursorTrace sc_input_trace_cursor(void) {
    os_unfair_lock_lock(&sc_input_poll_lock);
    SCInputCursorTrace s={sc_input_mouse_associated,sc_input_mouse_position,sc_input_cursor_anchor,
        sc_input_trace_cursor_generation,sc_input_trace_associate_generation,sc_input_trace_warp_generation,
        sc_input_trace_associate_caller,sc_input_trace_warp_caller};
    os_unfair_lock_unlock(&sc_input_poll_lock);return s;
}
typedef struct {
    unsigned reason;
    BOOL windowKnown,canvasKnown;
    uint8_t locked,relative,relativeEnabled;
    int64_t referenceX,referenceY;
    uint32_t buttons;
    float pressX,pressY;
    CGPoint correction;
    unsigned casReason;
    float casCurrentX,casCurrentY,casStartX,casStartY;
    uint32_t casMask,casDisabled;
} SCInputNativeTrace;
static SCInputNativeTrace sc_input_trace_native(NSWindow *window);
static uintptr_t sc_input_trace_main_offset(uintptr_t caller);

static void sc_input_associate_from(BOOL connected,uintptr_t caller) {
    os_unfair_lock_lock(&sc_input_poll_lock);
    if (!connected && sc_input_mouse_associated) sc_input_cursor_anchor=sc_input_mouse_position;
    sc_input_mouse_associated=connected;
    sc_input_trace_associate_generation=++sc_input_trace_cursor_generation;sc_input_trace_associate_caller=caller;
    os_unfair_lock_unlock(&sc_input_poll_lock);
}
static void sc_input_associate(BOOL connected) {sc_input_associate_from(connected,0);}
static void sc_input_warp_from(CGPoint topLeftScreenPoint, CGFloat screenHeight,uintptr_t caller) {
    os_unfair_lock_lock(&sc_input_poll_lock);
    sc_input_cursor_anchor=CGPointMake(topLeftScreenPoint.x,screenHeight-topLeftScreenPoint.y);
    sc_input_mouse_position=sc_input_cursor_anchor;
    sc_input_trace_warp_generation=++sc_input_trace_cursor_generation;sc_input_trace_warp_caller=caller;
    os_unfair_lock_unlock(&sc_input_poll_lock);
}
static void sc_input_warp(CGPoint p,CGFloat height) __attribute__((unused));
static void sc_input_warp(CGPoint p,CGFloat height) {sc_input_warp_from(p,height,0);}
static BOOL sc_input_virtual_cursor(CGPoint *bottomLeftScreenPoint) {
    os_unfair_lock_lock(&sc_input_poll_lock);
    BOOL virtualCursor=!sc_input_mouse_associated;
    if (bottomLeftScreenPoint) *bottomLeftScreenPoint=sc_input_cursor_anchor;
    os_unfair_lock_unlock(&sc_input_poll_lock);
    return virtualCursor;
}
static void sc_input_publish(CGPoint position, NSUInteger modifiers, NSUInteger buttons) {
    os_unfair_lock_lock(&sc_input_poll_lock);
    sc_input_mouse_position = sc_input_mouse_associated ? position : sc_input_cursor_anchor; sc_input_modifiers = modifiers; sc_input_buttons = buttons;
    os_unfair_lock_unlock(&sc_input_poll_lock);
}
@interface NSEvent : _AKShim
@property(nonatomic) NSUInteger type;
@property(nonatomic) CGPoint locationInWindow;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic) NSUInteger modifierFlags;
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic) NSInteger windowNumber, buttonNumber, clickCount;
@property(nonatomic) float pressure;
@property(nonatomic) CGFloat deltaX, deltaY, deltaZ;
@property(nonatomic) unsigned short keyCode;
@property(nonatomic, copy) NSString *characters, *charactersIgnoringModifiers;
@property(nonatomic, getter=isARepeat) BOOL repeat;
@property(nonatomic) BOOL hasPreciseScrollingDeltas;
@property(nonatomic) NSUInteger phase, momentumPhase;
@property(nonatomic) CGFloat scrollingDeltaX, scrollingDeltaY;
@property(nonatomic) CGFloat magnification;
@property(nonatomic) float rotation;
@end
@implementation NSEvent
- (instancetype)init {
    if ((self = [super init])) { _characters = @""; _charactersIgnoringModifiers = @""; }
    return self;
}
+ (NSUInteger)modifierFlags {
    os_unfair_lock_lock(&sc_input_poll_lock); NSUInteger value = sc_input_modifiers;
    os_unfair_lock_unlock(&sc_input_poll_lock); return value;
}
+ (CGPoint)mouseLocation {
    os_unfair_lock_lock(&sc_input_poll_lock); CGPoint value = sc_input_mouse_position;
    os_unfair_lock_unlock(&sc_input_poll_lock); return value;
}
+ (NSUInteger)pressedMouseButtons {
    os_unfair_lock_lock(&sc_input_poll_lock); NSUInteger value = sc_input_buttons;
    os_unfair_lock_unlock(&sc_input_poll_lock); return value;
}
@end


#pragma mark - NSApplication + NSApplicationMain bridge

id NSApp = nil; // the shared application instance (AppKit global the game reads)

@interface NSApplication : _AKShim
@property(nonatomic, strong) id delegate;
@property(nonatomic, strong) NSWindow *mainWindow;
@property(nonatomic, strong) NSWindow *keyWindow;
@end
@implementation NSApplication
+ (instancetype)sharedApplication {
    if (!NSApp) NSApp = [self new];
    return NSApp;
}
- (void)run {
    // On macOS this blocks in the event loop. Under the UIKit bridge the UIApplication run loop is already
    // running when the game calls this (we call the game delegate from didFinishLaunching), so return.
    SHIMLOG("NSApplication -run called (bridged to UIKit run loop, returns)");
}
- (BOOL)isActive { return sc_lifecycle_is_active(); }
- (void)finishLaunching {}
- (void)activateIgnoringOtherApps:(BOOL)b {}
- (void)setActivationPolicy:(NSInteger)p {}
- (void)stop:(id)s {}
- (void)terminate:(id)s {
    // The game calls [NSApp terminate:] on its OWN failure/stop paths (Init=false -> +0x5570; tick=false -> +0x57c8).
    // On iOS we must NOT exit(); we log the caller chain so a swallowed self-stop becomes VISIBLE in the next log.
    // DIAGNOSTIC ONLY — this is not a real app-shutdown/cleanup implementation.
    SHIMLOG("-[NSApplication terminate:] called by the game (self-stop) — logging caller chain, NOT exiting:");
    sc_log_caller_chain("NSApp terminate:", 0);
}
- (id)mainMenu { return nil; }
- (void)setMainMenu:(id)m {}
// Return every registered NSWindow (not just mainWindow): the game enumerates this list to find its Sims4View and
// query its device. Diagnostic (first few calls): log count + each window's contentView class and device pointer,
// so the device run can confirm the enumeration finds a real Sims4View with a non-null device.
- (NSArray *)windows {
    NSArray *all = sc_all_windows();
    static int logged = 0;
    BOOL doLog = (logged < 8);
    if (doLog) { logged++; SHIMLOG("-[NSApplication windows] -> %lu window(s)", (unsigned long)all.count); }
    id (*msg)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    for (id w in all) {
        id cv  = [w respondsToSelector:@selector(contentView)] ? msg(w, @selector(contentView)) : nil;
        id dev = (cv && [cv respondsToSelector:@selector(device)]) ? msg(cv, @selector(device)) : nil;
        if (dev) {   // ALWAYS (not just while logging), before the game queries the device:
            sc_ensure_metal_depth_getter(dev);   // isDepth24Stencil8PixelFormatSupported -> NO
            sc_ensure_metal_buffer_fix(dev);     // rewrite newBuffer* StorageModeManaged -> Shared
        }
        if (doLog) SHIMLOG("   window %p contentView=%s device=%p",
                           (__bridge void *)w, cv ? object_getClassName(cv) : "(nil)", (__bridge void *)dev);
    }
    return all;
}
@end

// Isolated lifecycle candidate. All state and callback delivery are confined to the main thread.
// Included after NSApplication's implementation. No game-memory writes or synthetic input.
static _Atomic BOOL sc_lifecycle_active = NO;
static BOOL sc_lifecycle_draining = NO;
static NSMutableArray *sc_lifecycle_queue;
static __weak NSWindow *sc_lifecycle_requested_main;

static void sc_lifecycle_enqueue(void (^operation)(void)) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ sc_lifecycle_enqueue(operation); });
        return;
    }
    if (!sc_lifecycle_queue) sc_lifecycle_queue = [NSMutableArray new];
    [sc_lifecycle_queue addObject:[operation copy]];
    if (sc_lifecycle_draining) return;
    sc_lifecycle_draining = YES;
    @try {
        while (sc_lifecycle_queue.count) {
            void (^next)(void) = sc_lifecycle_queue.firstObject;
            [sc_lifecycle_queue removeObjectAtIndex:0];
            next();
        }
    } @finally { sc_lifecycle_draining = NO; }
}
static void sc_lifecycle_notify(id object, id delegate, SEL callback, NSString *name) {
    NSNotification *notification = [NSNotification notificationWithName:name object:object];
    if ([delegate respondsToSelector:callback])
        ((void (*)(id, SEL, NSNotification *))objc_msgSend)(delegate, callback, notification);
    [NSNotificationCenter.defaultCenter postNotification:notification];
}
static NSWindow *sc_lifecycle_game_window(UIWindow *uiwindow) {
    if (!uiwindow) return nil;
    for (NSWindow *window in sc_all_windows()) if (window.uiwindow == uiwindow) return window;
    return nil;
}
static BOOL sc_lifecycle_foreground_active(void) {
    return sc_lifecycle_active && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}
static void sc_lifecycle_main(NSWindow *window) {
    NSApplication *application = NSApp;
    NSWindow *old = application.mainWindow;
    if (old == window) return;
    application.mainWindow = window; // Commit before callbacks: reentrant requests are queued.
    if (old) {
        old.sc_main = NO;
        [old resignMainWindow];
        sc_lifecycle_notify(old, old.delegate, @selector(windowDidResignMain:), @"NSWindowDidResignMainNotification");
    }
    if (window) {
        window.sc_main = YES;
        // Dynamic dispatch deliberately invokes Sims4Window's override (+16fa6d0), which establishes
        // the pending canvas activation when the canvas does not exist yet. It does not call super.
        [window becomeMainWindow];
        sc_lifecycle_notify(window, window.delegate, @selector(windowDidBecomeMain:), @"NSWindowDidBecomeMainNotification");
    }
}
static void sc_lifecycle_key(NSWindow *window) {
    NSApplication *application = NSApp;
    NSWindow *old = application.keyWindow;
    if (old == window) return;
    application.keyWindow = window;
    if (old) {
        old.sc_key = NO;
        [old resignKeyWindow];
        sc_lifecycle_notify(old, old.delegate, @selector(windowDidResignKey:), @"NSWindowDidResignKeyNotification");
    }
    if (window) {
        window.sc_key = YES;
        [window becomeKeyWindow];
        sc_lifecycle_notify(window, window.delegate, @selector(windowDidBecomeKey:), @"NSWindowDidBecomeKeyNotification");
    }
}
static void sc_lifecycle_window_key(NSWindow *window) {
    sc_lifecycle_enqueue(^{
        if (!window.uiwindow.isKeyWindow || window.uiwindow.hidden) return;
        sc_lifecycle_requested_main = window;
        sc_lifecycle_key(window);
        // UIKit may make a window key during launch while still inactive. Remember it, but defer
        // game main-window activation until UIApplication actually becomes active.
        if (sc_lifecycle_foreground_active()) sc_lifecycle_main(window);
    });
}
static void sc_lifecycle_window_resign(NSWindow *window) {
    sc_lifecycle_enqueue(^{
        if (((NSApplication *)NSApp).keyWindow == window && !window.uiwindow.isKeyWindow) sc_lifecycle_key(nil);
    });
}
static void sc_lifecycle_window_hidden(NSWindow *window) {
    sc_lifecycle_enqueue(^{
        if (!window.uiwindow.hidden) return;
        if (((NSApplication *)NSApp).keyWindow == window) sc_lifecycle_key(nil);
        if (sc_lifecycle_requested_main == window) sc_lifecycle_requested_main = nil;
        if (((NSApplication *)NSApp).mainWindow == window) {
            NSWindow *next = ((NSApplication *)NSApp).keyWindow;
            sc_lifecycle_main(sc_lifecycle_foreground_active() && !next.uiwindow.hidden ? next : nil);
        }
    });
}
static void sc_lifecycle_set_active(BOOL active) {
    sc_lifecycle_enqueue(^{
        if (active && UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        if (sc_lifecycle_active == active) return;
        sc_lifecycle_active = active;
        NSApplication *application = NSApp;
        if (active) {
            NSWindow *window = sc_lifecycle_requested_main;
            if (!window || window.uiwindow.hidden || !window.uiwindow.isKeyWindow) {
                window = nil;
                for (NSWindow *candidate in sc_all_windows()) {
                    if (candidate.uiwindow.isKeyWindow && !candidate.uiwindow.hidden) { window = candidate; break; }
                }
            }
            // Key/main are ready before the game delegate looks them up in +1701708.
            sc_lifecycle_key(window);
            if (window && sc_lifecycle_foreground_active()) sc_lifecycle_main(window);
            // A delegate/notification can synchronously change UIKit state while establishing the
            // window. Do not announce foreground activation after that change; undo game focus.
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
                sc_lifecycle_active = NO;
                sc_lifecycle_notify(application, application.delegate, @selector(applicationWillResignActive:), @"NSApplicationWillResignActiveNotification");
                return;
            }
            sc_lifecycle_notify(application, application.delegate, @selector(applicationDidBecomeActive:), @"NSApplicationDidBecomeActiveNotification");
        } else {
            sc_lifecycle_notify(application, application.delegate, @selector(applicationWillResignActive:), @"NSApplicationWillResignActiveNotification");
        }
    });
}
static BOOL sc_lifecycle_is_active(void) { return atomic_load(&sc_lifecycle_active); }
static void sc_lifecycle_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Retain observer tokens. Observe UIKit events only; our AppKit notifications cannot echo back.
        static NSArray *tokens;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        id became = [center addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSWindow *window = sc_lifecycle_game_window(note.object);
            if (window) sc_lifecycle_window_key(window);
        }];
        id resigned = [center addObserverForName:UIWindowDidResignKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSWindow *window = sc_lifecycle_game_window(note.object);
            if (window) sc_lifecycle_window_resign(window);
        }];
        tokens = @[became, resigned];
    });
}

// Insert after the base NSApplication implementation. Mutation and dispatch are UIKit-main-thread only;
// NSEvent class polling is the independently locked snapshot in SCInputEvent.inc.
@interface NSApplication (SCInputRouting)
- (void)sendEvent:(NSEvent *)event;
@end
@interface NSWindow (SCInputRouting)
- (void)sendEvent:(NSEvent *)event;
@end
@implementation NSApplication (SCInputRouting)
- (void)sendEvent:(NSEvent *)event {
    NSWindow *target = event.window ?: self.keyWindow;
    [target sendEvent:event];
}
@end
@implementation NSWindow (SCInputRouting)
- (void)sendEvent:(NSEvent *)event {
    SEL action = NULL;
    switch (event.type) {
        case 1: action = @selector(mouseDown:); break;
        case 2: action = @selector(mouseUp:); break;
        case 3: action = @selector(rightMouseDown:); break;
        case 4: action = @selector(rightMouseUp:); break;
        case 5: action = @selector(mouseMoved:); break;
        case 6: action = @selector(mouseDragged:); break;
        case 7: action = @selector(rightMouseDragged:); break;
        case 22: action = @selector(scrollWheel:); break;
        case 18: action = @selector(rotateWithEvent:); break;
        case 30: action = @selector(magnifyWithEvent:); break;
        case 25: action = @selector(otherMouseDown:); break;
        case 26: action = @selector(otherMouseUp:); break;
        case 27: action = @selector(otherMouseDragged:); break;
        case 10: action = @selector(keyDown:); break;
        case 11: action = @selector(keyUp:); break;
        case 12: action = @selector(flagsChanged:); break;
        default: break;
    }
    if (action && [self respondsToSelector:action])
        ((void (*)(id, SEL, NSEvent *))objc_msgSend)(self, action, event);
}
@end

// USB HID keyboard-page usages -> Apple virtual keycodes (HIToolbox Events.h, ANSI/ISO positions).
// Unknown usages are rejected, never aliased to virtual-keycode zero (the A key).
static unsigned short sc_input_virtual_key(NSUInteger hid) {
    static const unsigned short letters[] = {0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6};
    static const unsigned short digits[] = {18,19,20,21,23,22,26,28,25,29};
    static const unsigned short functions[] = {122,120,99,118,96,97,98,100,101,109,103,111};
    if (hid >= 4 && hid <= 29) return letters[hid-4];
    if (hid >= 30 && hid <= 39) return digits[hid-30];
    if (hid >= 58 && hid <= 69) return functions[hid-58];
    switch (hid) {
        case 40:return 36; case 41:return 53; case 42:return 51; case 43:return 48; case 44:return 49;
        case 45:return 27; case 46:return 24; case 47:return 33; case 48:return 30; case 49:return 42;
        case 50:return 42; case 51:return 41; case 52:return 39; case 53:return 50; case 54:return 43;
        case 55:return 47; case 56:return 44; case 57:return 57;
        case 73:return 114; case 74:return 115; case 75:return 116; case 76:return 117;
        case 77:return 119; case 78:return 121; case 79:return 124; case 80:return 123;
        case 81:return 125; case 82:return 126; case 83:return 71; case 84:return 75;
        case 85:return 67; case 86:return 78; case 87:return 69; case 88:return 76;
        case 89:return 83; case 90:return 84; case 91:return 85; case 92:return 86;
        case 93:return 87; case 94:return 88; case 95:return 89; case 96:return 91;
        case 97:return 92; case 98:return 82; case 99:return 65; case 100:return 10; case 103:return 81;
        case 104:return 105; case 105:return 107; case 106:return 113; case 107:return 106;
        case 108:return 64; case 109:return 79; case 110:return 80; case 111:return 90;
        case 224:return 59; case 225:return 56; case 226:return 58; case 227:return 55;
        case 228:return 62; case 229:return 60; case 230:return 61; case 231:return 54;
        default:return UINT16_MAX;
    }
}
static BOOL sc_input_modifier_key(NSUInteger hid) { return hid == 57 || (hid >= 224 && hid <= 231); }
static NSUInteger sc_input_modifier_bit(NSUInteger hid) {
    switch (hid) {
        case 224:case 228:return 1UL<<18;
        case 225:case 229:return 1UL<<17;
        case 226:case 230:return 1UL<<19;
        case 227:case 231:return 1UL<<20;
        default:return 0;
    }
}
static NSUInteger sc_input_modifier_flags(NSUInteger uiFlags) { return uiFlags & (NSUInteger)0x003f0000; }
static NSWindow *sc_input_game_window(UIWindow *uiwindow) {
    if (!uiwindow) return nil;
    for (NSWindow *window in sc_all_windows()) if (window.uiwindow == uiwindow) return window;
    return nil;
}

// Optional real game-layer presentation telemetry. Enable before launch with
// bundle Info Boolean SimsPresentedDiagnostics=YES (env 0/1 overrides it).
// No render pacing or presentation is changed.
// Insert after sc_input_game_window; call sc_presented_refresh from geometry and
// didMoveToWindow. SC_PRESENTED_HOST_TEST excludes only UIKit binding/timer glue.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <math.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>
#include <errno.h>

#define SC_PRESENTED_CAPACITY 4096
@interface SCPresentedContext : NSObject {
@public
    os_unfair_lock lock;
    _Atomic uint64_t epoch;
    _Atomic bool active;
    _Atomic uint64_t contention;
    _Atomic uint64_t diagnosticErrors;
    _Atomic bool broken;
    double samples[2][SC_PRESENTED_CAPACITY];
    unsigned counts[2], writing;
    uint64_t invalid, overflow;
    double started, previous;
}
@end
@implementation SCPresentedContext
- (instancetype)init {
    if ((self=[super init])) {
        lock=(os_unfair_lock)OS_UNFAIR_LOCK_INIT;
        atomic_init(&epoch,1);atomic_init(&active,false);atomic_init(&contention,0);
        atomic_init(&diagnosticErrors,0);atomic_init(&broken,false);
    }
    return self;
}
@end
typedef struct {
    uint64_t epoch, invalid, overflow, contention, late, diagnosticErrors;
    unsigned frames, intervals, over50ms, over100ms;
    double seconds, fps, p50ms, p95ms, maxms;
    bool valid, unavailable;
} SCPresentedSummary;
static char sc_presented_context_key;
static _Thread_local unsigned sc_presented_next_depth;

// Reset under the same lock as callback writes. Old in-flight callbacks carry
// the previous epoch and cannot seed a resumed measurement.
static void sc_presented_reset(SCPresentedContext *c,bool enabled,double now) {
    os_unfair_lock_lock(&c->lock);
    uint64_t e=atomic_load_explicit(&c->epoch,memory_order_relaxed)+1;if(!e)e=1;
    c->counts[0]=c->counts[1]=0;c->invalid=c->overflow=0;
    c->started=now;c->previous=0;
    atomic_store_explicit(&c->contention,0,memory_order_relaxed);
    atomic_store_explicit(&c->diagnosticErrors,0,memory_order_relaxed);
    atomic_store_explicit(&c->broken,false,memory_order_relaxed);
    atomic_store_explicit(&c->epoch,e,memory_order_release);
    atomic_store_explicit(&c->active,enabled,memory_order_release);
    os_unfair_lock_unlock(&c->lock);
}
static void sc_presented_record(SCPresentedContext *c,uint64_t epoch,double time) {
    if(!atomic_load_explicit(&c->active,memory_order_acquire)||
       atomic_load_explicit(&c->epoch,memory_order_acquire)!=epoch)return;
    if(!os_unfair_lock_trylock(&c->lock)){
        atomic_fetch_add_explicit(&c->contention,1,memory_order_relaxed);return;
    }
    if(atomic_load_explicit(&c->active,memory_order_relaxed)&&
       atomic_load_explicit(&c->epoch,memory_order_relaxed)==epoch){
        unsigned w=c->writing;
        if(!isfinite(time)||time<=0)c->invalid++;
        else if(c->counts[w]>=SC_PRESENTED_CAPACITY)c->overflow++;
        else c->samples[w][c->counts[w]++]=time;
    }
    os_unfair_lock_unlock(&c->lock);
}
static int sc_presented_compare(const void *a,const void *b) {
    double x=*(const double *)a,y=*(const double *)b;return (x>y)-(x<y);
}
// Called serially on the utility queue. Swap fixed buffers under lock, then sort
// outside it. Callback arrival order is not assumed to be presentation order.
// Main-thread reset touches counts/metadata, never the detached sample storage.
static SCPresentedSummary sc_presented_snapshot(SCPresentedContext *c,double now) {
    SCPresentedSummary s={0};
    os_unfair_lock_lock(&c->lock);
    if(!atomic_load_explicit(&c->active,memory_order_relaxed)||now<=c->started){
        os_unfair_lock_unlock(&c->lock);return s;
    }
    s.epoch=atomic_load_explicit(&c->epoch,memory_order_relaxed);
    s.seconds=now-c->started;double start=c->started,previous=c->previous;
    unsigned r=c->writing,n=c->counts[r];c->writing^=1;c->counts[c->writing]=0;
    s.invalid=c->invalid;s.overflow=c->overflow;c->invalid=c->overflow=0;
    s.contention=atomic_exchange_explicit(&c->contention,0,memory_order_relaxed);
    s.diagnosticErrors=atomic_exchange_explicit(&c->diagnosticErrors,0,memory_order_relaxed);
    s.unavailable=atomic_load_explicit(&c->broken,memory_order_relaxed);
    c->started=now;
    os_unfair_lock_unlock(&c->lock);
    double *times=c->samples[r];qsort(times,n,sizeof *times,sc_presented_compare);
    for(unsigned i=0;i<n;i++){
        double t=times[i];
        // Delayed callbacks for an already reported bucket are explicit loss.
        // Duplicate timestamps cannot create a zero interval or inflate FPS.
        if(t<start||t>now||t<=previous){s.late++;continue;}
        s.frames++;
        if(previous>0){
            double ms=(t-previous)*1000;
            times[s.intervals++]=ms;
            if(ms>50)s.over50ms++;if(ms>100)s.over100ms++;
        }
        previous=t;
    }
    s.fps=s.frames/s.seconds;
    if(s.intervals){
        qsort(times,s.intervals,sizeof *times,sc_presented_compare);
        // Exact nearest-rank percentiles of recorded presentation intervals.
        s.p50ms=times[(s.intervals-1)/2];
        s.p95ms=times[(95*s.intervals+99)/100-1];s.maxms=times[s.intervals-1];
    }
    os_unfair_lock_lock(&c->lock);
    if(atomic_load_explicit(&c->active,memory_order_relaxed)&&
       atomic_load_explicit(&c->epoch,memory_order_relaxed)==s.epoch){
        c->previous=previous;s.valid=true;
    }
    os_unfair_lock_unlock(&c->lock);return s;
}

// nextDrawable is not a new/copy method: original and replacement preserve +0.
// Capture the original IMP once; never look it up from the runtime in the hook.
typedef id (*SCPresentedNextIMP)(id,SEL); // Ordinary function-pointer return is +0.
static bool sc_presented_install(Class cls) {
    static NSMutableSet *installed;
    // Installation is main-thread only in production; fixture is serial.
    if(!installed)installed=[NSMutableSet new];
    NSString *key=NSStringFromClass(cls);if([installed containsObject:key])return true;
    if(installed.count>=16)return false; // Finite wrapper/registry allocation.
    SEL sel=sel_registerName("nextDrawable");Method method=class_getInstanceMethod(cls,sel);
    if(!method||method_getNumberOfArguments(method)!=2)return false;
    char *returnType=method_copyReturnType(method);
    bool objectReturn=returnType&&returnType[0]=='@';free(returnType);
    if(!objectReturn)return false;
    SCPresentedNextIMP original=(SCPresentedNextIMP)method_getImplementation(method);
    SEL add=sel_registerName("addPresentedHandler:"),presented=sel_registerName("presentedTime");
    IMP replacement=imp_implementationWithBlock(^id(__unsafe_unretained id receiver){
        bool outer=sc_presented_next_depth++==0;
        int entryErrno=errno;
        SCPresentedContext *context=nil;
        @try {if(outer)context=objc_getAssociatedObject(receiver,&sc_presented_context_key);}
        @catch(__unused NSException *exception) {} // Optional diagnostics only.
        errno=entryErrno;
        uint64_t epoch=context?atomic_load_explicit(&context->epoch,memory_order_acquire):0;
        id drawable;
        @try {drawable=original(receiver,sel);}
        @finally {sc_presented_next_depth--;}
        int nativeErrno=errno;
        @try {
            if(drawable&&context&&atomic_load_explicit(&context->active,memory_order_acquire)&&
               !atomic_load_explicit(&context->broken,memory_order_acquire)){
                if(![drawable respondsToSelector:add]||![drawable respondsToSelector:presented]){
                    atomic_fetch_add(&context->diagnosticErrors,1);atomic_store(&context->broken,true);
                }else{
                    // No drawable/receiver capture and no deferred retain of a drawable.
                    void (^handler)(id)=^(id completed){
                        int callbackErrno=errno;
                        @try {
                            double time=((double (*)(id,SEL))objc_msgSend)(completed,presented);
                            sc_presented_record(context,epoch,time);
                        } @catch(__unused NSException *exception) {
                            if(atomic_load(&context->epoch)==epoch){
                                atomic_fetch_add(&context->diagnosticErrors,1);atomic_store(&context->broken,true);
                            }
                        } @finally {errno=callbackErrno;}
                    };
                    ((void (*)(id,SEL,id))objc_msgSend)(drawable,add,handler);
                }
            }
        } @catch(__unused NSException *exception) {
            if(context){atomic_fetch_add(&context->diagnosticErrors,1);atomic_store(&context->broken,true);}
        } @finally {errno=nativeErrno;}
        return drawable;
    });
    if(!class_addMethod(cls,sel,replacement,method_getTypeEncoding(method))){
        Method own=sc_own_method(cls,sel);
        if(!own){imp_removeBlock(replacement);return false;}
        method_setImplementation(own,replacement);
    }
    [installed addObject:key];return true;
}

#ifndef SC_PRESENTED_HOST_TEST
static __weak NSView *sc_presented_owner;
static __weak CALayer *sc_presented_layer;
static SCPresentedContext *sc_presented_current;
static dispatch_source_t sc_presented_timer;
static _Atomic bool sc_presented_snapshot_pending;
static bool sc_presented_requested(void) {
    static bool requested;static dispatch_once_t once;
    dispatch_once(&once,^{
        const char *p=getenv("SIMS_PRESENTED_DIAGNOSTICS");
        if(p&&(!strcmp(p,"0")||!strcmp(p,"1")))requested=!strcmp(p,"1");
        else {id flag=[NSBundle.mainBundle objectForInfoDictionaryKey:@"SimsPresentedDiagnostics"];
            requested=[flag isKindOfClass:NSNumber.class]&&[flag boolValue];}
    });
    return requested;
}
static void sc_presented_refresh(NSView *view);
static void sc_presented_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once,^{
        NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
        for(NSString *name in @[UIApplicationWillResignActiveNotification,UIApplicationDidEnterBackgroundNotification,
                               UISceneWillDeactivateNotification,UIWindowDidResignKeyNotification])
            [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note){
                UIWindow *window=sc_presented_owner.uiview.window;
                bool ours=[note.name isEqual:UIApplicationWillResignActiveNotification]||
                    [note.name isEqual:UIApplicationDidEnterBackgroundNotification]||
                    ([note.name isEqual:UISceneWillDeactivateNotification]&&note.object==window.windowScene)||
                    ([note.name isEqual:UIWindowDidResignKeyNotification]&&note.object==window);
                if(ours&&sc_presented_current)sc_presented_reset(sc_presented_current,false,CACurrentMediaTime());
            }];
        for(NSString *name in @[UIApplicationDidBecomeActiveNotification,UISceneDidActivateNotification,UIWindowDidBecomeKeyNotification])
            [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note){
                sc_presented_refresh(sc_presented_owner);
            }];
        dispatch_queue_t queue=dispatch_queue_create("com.sims4.presented-diagnostic",dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_UTILITY,0));
        sc_presented_timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,queue);
        dispatch_source_set_timer(sc_presented_timer,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC),15*NSEC_PER_SEC,NSEC_PER_SEC);
        dispatch_source_set_event_handler(sc_presented_timer,^{
            bool expected=false;
            if(!atomic_compare_exchange_strong(&sc_presented_snapshot_pending,&expected,true))return;
            // Transfer the current context on main, then sample/log on utility.
            // One transfer per 15s; never a per-frame main-queue hop.
            dispatch_async(dispatch_get_main_queue(),^{
                sc_presented_refresh(sc_presented_owner);
                SCPresentedContext *context=sc_presented_current;
                if(!context){atomic_store(&sc_presented_snapshot_pending,false);return;}
                dispatch_async(queue,^{
                    SCPresentedSummary s=sc_presented_snapshot(context,CACurrentMediaTime());
                    if(s.valid)SHIMLOG("presented-frame epoch=%llu seconds=%.3f frames=%u fps=%.2f intervals=%u p50_ms=%.3f p95_ms=%.3f max_ms=%.3f over50ms=%u over100ms=%u invalid=%llu overflow=%llu contention=%llu late=%llu diagnosticErrors=%llu unavailable=%d incomplete=%d",
                        (unsigned long long)s.epoch,s.seconds,s.frames,s.fps,s.intervals,s.p50ms,s.p95ms,s.maxms,s.over50ms,s.over100ms,
                        (unsigned long long)s.invalid,(unsigned long long)s.overflow,(unsigned long long)s.contention,(unsigned long long)s.late,
                        (unsigned long long)s.diagnosticErrors,(int)s.unavailable,
                        (int)(s.invalid||s.overflow||s.contention||s.late||s.diagnosticErrors||s.unavailable));
                    atomic_store(&sc_presented_snapshot_pending,false);
                });
            });
        });
        dispatch_resume(sc_presented_timer);
    });
}
static void sc_presented_refresh(NSView *view) {
    if(!NSThread.isMainThread||!sc_presented_requested())return;
    UIWindow *window=view.uiview.window;NSWindow *game=sc_input_game_window(window);
    CALayer *layer=view.gameLayer;
    bool eligible=view&&window&&window.isKeyWindow&&!window.hidden&&!view.uiview.hidden&&
        game.contentView==view&&game.uiwindow==window&&layer&&!layer.hidden&&[layer isKindOfClass:CAMetalLayer.class]&&
        layer.superlayer==view.uiview.layer&&UIApplication.sharedApplication.applicationState==UIApplicationStateActive&&
        (!window.windowScene||window.windowScene.activationState==UISceneActivationStateForegroundActive);
    if(!eligible){
        if(view==sc_presented_owner&&sc_presented_current)
            sc_presented_reset(sc_presented_current,false,CACurrentMediaTime());
        return;
    }
    if(sc_presented_layer!=layer){
        if(sc_presented_current)sc_presented_reset(sc_presented_current,false,CACurrentMediaTime());
        if(sc_presented_layer)objc_setAssociatedObject(sc_presented_layer,&sc_presented_context_key,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(!sc_presented_install(object_getClass(layer)))return;
        sc_presented_owner=view;sc_presented_layer=layer;sc_presented_current=[SCPresentedContext new];
        objc_setAssociatedObject(layer,&sc_presented_context_key,sc_presented_current,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SHIMLOG("presented-frame diagnostics enabled: game-layer-only; 15s summaries; 4096 timestamps/buffer; no pacing changes");
    }
    if(!atomic_load_explicit(&sc_presented_current->active,memory_order_acquire))
        sc_presented_reset(sc_presented_current,true,CACurrentMediaTime());
    sc_presented_start();
}
#endif

// Bounded mouse/touch lifecycle diagnostics only. No keys, characters or positions.
static NSUInteger sc_input_diag_down,sc_input_diag_up,sc_input_diag_moves;
static NSUInteger sc_input_diag_dispatch_lines;
static void sc_input_dispatch(NSEvent *event) {
    // Deliberately use the real application instance: its game subclass sendEvent: override must run.
    BOOL down=event.type==1 || event.type==3 || event.type==25;
    BOOL up=event.type==2 || event.type==4 || event.type==26;
    BOOL move=event.type==5 || event.type==6 || event.type==7 || event.type==27;
    if (down) sc_input_diag_down++;
    if (up) sc_input_diag_up++;
    if (move) sc_input_diag_moves++;
    BOOL trace=(down || up) && sc_input_diag_dispatch_lines<96;
    NSUInteger dispatchLine=0;
    if (trace) {
        dispatchLine=++sc_input_diag_dispatch_lines;
        SHIMLOG("input-diag dispatch-begin line=%lu type=%lu button=%ld target=%d app=%d poll_buttons=%lu downs=%lu ups=%lu moves=%lu",
                (unsigned long)dispatchLine,(unsigned long)event.type,(long)event.buttonNumber,
                event.window != nil,NSApp != nil,(unsigned long)[NSEvent pressedMouseButtons],
                (unsigned long)sc_input_diag_down,(unsigned long)sc_input_diag_up,(unsigned long)sc_input_diag_moves);
    }
    [(NSApplication *)NSApp sendEvent:event];
    if (trace) SHIMLOG("input-diag dispatch-return line=%lu type=%lu poll_buttons=%lu",
                      (unsigned long)dispatchLine,(unsigned long)event.type,(unsigned long)[NSEvent pressedMouseButtons]);
}
@class SCInputDragTrace;
@class SCContactPreparation,SCInputState,SCIndirectTransformSession;
static void sc_contact_cancel(SCInputState *state);
static void sc_contact_cancel_reason(SCInputState *state,const char *reason);
#ifndef SC_CONTACT_PICK_API_H
#define SC_CONTACT_PICK_API_H
// Same composed Objective-C translation unit; source owns changed callback.
typedef NS_ENUM(unsigned, SCContactPickDisposition) { SCContactPickWait, SCContactPickNativeBypass, SCContactPickReject };
static SCContactPickDisposition sc_contact_pick_arm(NSWindow *window, CGPoint cocoaLocalOrigin, CGPoint cocoaScreenOrigin, id *ticket);
static BOOL sc_contact_pick_ready(id ticket, NSWindow *window, CGPoint origin, CGPoint screenOrigin);
// Positive current native UI ownership after origin hover; FALSE retains world readiness.
#ifndef SC_SCROLL_CONTEXT_H
#define SC_SCROLL_CONTEXT_H
#include <stdint.h>
#include <stddef.h>
// Private frozen-build ABI, not a public Scaleform SDK definition.
typedef struct {uintptr_t interface;uint32_t type,padding;uintptr_t data,aux;} SCScrollValue;
_Static_assert(sizeof(SCScrollValue)==32,"GFx value size");
_Static_assert(offsetof(SCScrollValue,type)==8 && offsetof(SCScrollValue,data)==16,"GFx value fields");
typedef enum {SCScrollNone,SCScrollOlympusList,SCScrollScrollerView,SCScrollCLIKList,SCScrollTabbedPanel,SCScrollContextList} SCScrollKind;
typedef struct {
    uintptr_t movie;
    const SCScrollValue *target; // Borrowed only during this synchronous operation.
    SCScrollKind kind;
    int32_t originX,originY;
    void *lease;
    __unsafe_unretained NSWindow *window; // Kept alive by the access lease.
} SCScrollNativeAccess;
static BOOL sc_scroll_context_startup_prepare(void);
// Main-thread only, after the existing neutral-origin hover/UI readiness and
// before accepted MouseDown. Failure has no input side effect and returns nil.
// Keep the same pick ticket armed until scroll termination; no retarget on Move.
// A nil ticket is accepted only with a captured inactive native-picker identity
// and generation zero; the caller must still deliver a fresh neutral hover.
static id sc_scroll_context_create(id pickTicket,NSWindow *window,CGPoint origin);
// Cheap ownership/window/movie/ticket checks for the existing watchdog.
static BOOL sc_scroll_context_valid(id token);
// Between synchronous getters under a lease; public operation edges use valid.
static BOOL sc_scroll_context_live(id token);
// Full current ancestor classification/identity check before every operation.
// Native AS getters/reflection may synchronously reenter: callers must preserve
// and recheck their finger-session generation around this and apply callbacks.
static BOOL sc_scroll_context_access(id token,SCScrollNativeAccess *access);
// Required in @finally after successful access, even on cancellation/reentry.
static void sc_scroll_context_end_access(SCScrollNativeAccess *access);
// Idempotent. All owned values release before the pinned MovieImpl.
static void sc_scroll_context_release(id token);
// Implemented by the separately reviewed proportional UI-scroll bridge.
static BOOL sc_scroll_context_can_scroll(id token,NSWindow *window);
static BOOL sc_scroll_context_apply(id token,NSWindow *window,CGPoint contentDelta);
// Native adapter helpers for the separately reviewed proportional-scroll apply.
// Returned values are owned; use fixed-address storage, then release exactly once.
static BOOL sc_scroll_value_member(const SCScrollValue *object,const char *name,SCScrollValue *out);
static BOOL sc_scroll_value_invoke(const SCScrollValue *object,const char *name,SCScrollValue *out,const SCScrollValue *args,size_t count);
static void sc_scroll_value_release(SCScrollValue *value);
static BOOL sc_scroll_string(const SCScrollValue *value,char *out,size_t capacity);
#endif

static BOOL sc_contact_pick_ui_owned(id ticket, NSWindow *window, CGPoint origin);
static void sc_contact_pick_disarm(id ticket);
static void sc_contact_pick_changed(void);
// Root common7-arg bridge invokes this before UI/DLC/profile dispatch.
static BOOL sc_contact_pick_if_callsite(uintptr_t a0,uintptr_t a1,uintptr_t a2,uintptr_t a3,uintptr_t a4,uintptr_t a5,uintptr_t a6,uintptr_t caller,uintptr_t *result);
static BOOL sc_contact_pick_startup_prepare(void);
#endif

@interface SCInputState : NSObject
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic, weak) SCBackingView *view;
@property(nonatomic) uintptr_t touchIdentity;
@property(nonatomic,strong) SCInputDragTrace *sc_dragTrace;
@property(nonatomic) NSUInteger sc_traceSource;
@property(nonatomic) NSUInteger pointerButtons, generation, cancellationDepth;
// Separate hardware-pointer sequencing; primary finger/Pencil history is unchanged.
@property(nonatomic) NSUInteger pointerSequence, pointerEndingSequence, pointerPendingReleases;
@property(nonatomic) CGPoint pointerOrigin;
@property(nonatomic) BOOL pointerDragQualified;
@property(nonatomic,strong) NSMutableArray<SCContactPreparation *> *sc_contactQueue;
@property(nonatomic,strong) NSMutableSet<NSNumber *> *sc_contactDrain;
@property(nonatomic) BOOL sc_contactProgressing;
@property(nonatomic,strong) SCIndirectTransformSession *sc_transform;
@property(nonatomic,strong) UIPinchGestureRecognizer *sc_indirectPinch;
@property(nonatomic,strong) UIRotationGestureRecognizer *sc_indirectRotation;
@property(nonatomic) BOOL sc_scrollSuppressed;
@property(nonatomic) BOOL positionValid;
@property(nonatomic) CGPoint scrollTranslation;
@property(nonatomic, strong) id hoverRecognizer, scrollRecognizer;
@property(nonatomic) CGPoint point, screenPoint;
// Primary contact history is separate from the polled/virtual cursor.
@property(nonatomic) CGPoint primaryOrigin;
@property(nonatomic) NSUInteger primarySequence;
@property(nonatomic) BOOL primaryDragQualified, primaryEnding;
@property(nonatomic) NSUInteger modifiers;
@property(nonatomic) NSInteger clicks;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSEvent *> *keys;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *pointerTouches;
@end
@implementation SCInputState
- (instancetype)init { if ((self=[super init])) { _keys=[NSMutableDictionary new]; _pointerTouches=[NSMutableDictionary new]; } return self; }
@end
static NSHashTable<SCInputState *> *sc_input_states;
static __weak SCInputState *sc_input_active;
typedef struct {
    NSUInteger type,buttons;
    CGPoint physical,screen,previous,event,delta;
    NSTimeInterval timestamp;
    SCInputCursorTrace cursor;
    SCInputNativeTrace native;
} SCInputDragRecord;
@interface SCInputDragTrace:NSObject
@property NSUInteger serial,source,moves,selectionMove;
@property BOOL selected,downComplete,closed,move1Complete,move2Complete;
@property SCInputDragRecord downBefore,downAfter,move1Before,move1After,move2Before,move2After;
@end
@implementation SCInputDragTrace @end
static NSUInteger sc_input_trace_serial,sc_input_trace_drag_count;
static SCInputDragRecord sc_input_trace_record(SCInputState *state,NSEvent *event,CGPoint previous) {
    SCInputDragRecord r={0};r.type=event.type;r.buttons=[NSEvent pressedMouseButtons];
    r.physical=state.point;r.screen=state.screenPoint;r.previous=previous;
    r.event=event.locationInWindow;r.delta=CGPointMake(event.deltaX,event.deltaY);r.timestamp=event.timestamp;
    r.cursor=sc_input_trace_cursor();r.native=sc_input_trace_native(state.window);return r;
}
static void sc_input_trace_line(SCInputDragTrace *trace,const char *phase,SCInputDragRecord r,BOOL complete) {
    SCInputCursorTrace c=r.cursor;SCInputNativeTrace n=r.native;
    // The file sink strips into a 512-byte FORMAT buffer (including prefix).
    // Keep literal+prefix below that boundary; no change to the shared logger.
    SHIMLOG("drag-trace gesture=%lu source=%lu phase=%s ok=%d type=%lu t=%.6f p=(%.3f,%.3f) s=(%.3f,%.3f) prev=(%.3f,%.3f) e=(%.3f,%.3f) d=(%.3f,%.3f) b=%lu assoc=%d poll=(%.3f,%.3f) anchor=(%.3f,%.3f) gen=%llu ag=%llu as=%s ac=0x%lx wg=%llu ws=%s wc=0x%lx nr=%u wk=%d ck=%d lock=%u rel=%u en=%u ref=(%lld,%lld) press=(%.3f,%.3f) nb=%u adj=(%.3f,%.3f) cas=%u cur=(%.1f,%.1f) start=(%.1f,%.1f) mask=%u dis=%u",
        (unsigned long)trace.serial,(unsigned long)trace.source,phase,complete,(unsigned long)r.type,r.timestamp,
        (double)r.physical.x,(double)r.physical.y,(double)r.screen.x,(double)r.screen.y,(double)r.previous.x,(double)r.previous.y,
        (double)r.event.x,(double)r.event.y,(double)r.delta.x,(double)r.delta.y,(unsigned long)r.buttons,c.associated,
        (double)c.position.x,(double)c.position.y,(double)c.anchor.x,(double)c.anchor.y,
        (unsigned long long)c.generation,(unsigned long long)c.associateGeneration,c.associateCaller ? (sc_input_trace_main_offset(c.associateCaller) ? "main" : "other-image") : "shim",(unsigned long)sc_input_trace_main_offset(c.associateCaller),
        (unsigned long long)c.warpGeneration,c.warpCaller ? (sc_input_trace_main_offset(c.warpCaller) ? "main" : "other-image") : "shim",(unsigned long)sc_input_trace_main_offset(c.warpCaller),
        n.reason,n.windowKnown,n.canvasKnown,n.locked,n.relative,n.relativeEnabled,(long long)n.referenceX,(long long)n.referenceY,
        (double)n.pressX,(double)n.pressY,n.buttons,(double)n.correction.x,(double)n.correction.y,
        n.casReason,(double)n.casCurrentX,(double)n.casCurrentY,(double)n.casStartX,(double)n.casStartY,n.casMask,n.casDisabled);
}
static BOOL sc_input_trace_qualifies(SCInputDragTrace *trace,SCInputState *state,NSEvent *event) {
    CGFloat dx=state.point.x-trace.downBefore.physical.x,dy=state.point.y-trace.downBefore.physical.y;
    CGFloat distance2=dx*dx+dy*dy;NSTimeInterval elapsed=event.timestamp-trace.downBefore.timestamp;
    SCInputCursorTrace cursor=sc_input_trace_cursor();
    BOOL modeChange=cursor.generation!=trace.downBefore.cursor.generation;
    return distance2>=256 || (elapsed>=0.25 && distance2>=9) || modeChange;
}
static void sc_input_trace_select(SCInputDragTrace *trace,NSUInteger currentMove) {
    trace.selected=YES;trace.selectionMove=currentMove;sc_input_trace_drag_count++;
    sc_input_trace_line(trace,"down-before",trace.downBefore,YES);
    sc_input_trace_line(trace,"down-after",trace.downAfter,trace.downComplete);
    if(trace.move1Complete){sc_input_trace_line(trace,"move1-before",trace.move1Before,YES);sc_input_trace_line(trace,"move1-after",trace.move1After,YES);}
    if(trace.move2Complete){sc_input_trace_line(trace,"move2-before",trace.move2Before,YES);sc_input_trace_line(trace,"move2-after",trace.move2After,YES);}
}
// Selection is observational: quick sub-16pt Pencil jitter consumes no budget.
// Cache the first two Moves so late qualification retains the original start.
static SCInputDragTrace *sc_input_trace_before(SCInputState *state,NSEvent *event,CGPoint previous) {
    BOOL down=event.type==1 || event.type==3 || event.type==25;
    BOOL up=event.type==2 || event.type==4 || event.type==26;
    BOOL move=event.type==6 || event.type==7 || event.type==27;
    SCInputDragTrace *trace=state.sc_dragTrace;
    if(down && !trace && sc_input_trace_drag_count>=64)return nil;
    if(down && !trace){trace=[SCInputDragTrace new];trace.serial=++sc_input_trace_serial;trace.source=state.sc_traceSource;state.sc_dragTrace=trace;trace.downBefore=sc_input_trace_record(state,event,previous);}
    if(move && trace){
        trace.moves++;
        if(trace.moves==1)trace.move1Before=sc_input_trace_record(state,event,previous);
        if(trace.moves==2)trace.move2Before=sc_input_trace_record(state,event,previous);
        if(!trace.selected && sc_input_trace_drag_count<64 && sc_input_trace_qualifies(trace,state,event))sc_input_trace_select(trace,trace.moves);
        if(trace.selected && (trace.moves<=2 || trace.moves==trace.selectionMove))
            sc_input_trace_line(trace,trace.moves==1?"move1-before":(trace.moves==2?"move2-before":"qualify-before"),trace.moves==1?trace.move1Before:(trace.moves==2?trace.move2Before:sc_input_trace_record(state,event,previous)),YES);
    }
    if(up && !state.touchIdentity && !state.pointerButtons){
        if(trace.moves && !trace.selected && sc_input_trace_drag_count<64 && sc_input_trace_qualifies(trace,state,event))sc_input_trace_select(trace,NSUIntegerMax);
        if(trace.selected)sc_input_trace_line(trace,"up-before",sc_input_trace_record(state,event,previous),YES);
        trace.closed=YES;state.sc_dragTrace=nil;
    }
    return trace;
}
static void sc_input_trace_after(SCInputState *state,NSEvent *event,CGPoint previous,SCInputDragTrace *trace) {
    if(!trace)return;
    if(event.type==1 || event.type==3 || event.type==25){trace.downAfter=sc_input_trace_record(state,event,previous);trace.downComplete=YES;}
    else if(event.type==6 || event.type==7 || event.type==27){
        SCInputDragRecord r={0};BOOL capture=trace.moves<=2 || (trace.selected && trace.moves==trace.selectionMove);
        if(capture)r=sc_input_trace_record(state,event,previous);
        if(trace.moves==1){trace.move1After=r;trace.move1Complete=YES;}
        if(trace.moves==2){trace.move2After=r;trace.move2Complete=YES;}
        if(trace.selected && capture)sc_input_trace_line(trace,trace.moves==1?"move1-after":(trace.moves==2?"move2-after":"qualify-after"),r,YES);
    }else if((event.type==2 || event.type==4 || event.type==26) && trace.selected && trace.closed)
        sc_input_trace_line(trace,"up-after",sc_input_trace_record(state,event,previous),YES);
}

static NSString *sc_keyboard_special_text(NSUInteger hid);
static BOOL sc_keyboard_proxy_active(SCBackingView *backing);
static void sc_keyboard_profile_attach(SCBackingView *backing);
static void sc_keyboard_restore_backing(SCBackingView *backing);
static void sc_keyboard_game_primary_touch(SCBackingView *backing,UITouch *touch,NSUInteger type,BOOL accepted);
static void sc_finger_cancel(SCInputState *state);
static BOOL sc_finger_scroll_interrupt(SCInputState *state);
static BOOL sc_contact_terminal_scroll_active(SCInputState *state);
static BOOL sc_finger_scroll_conflict(SCInputState *state);
static void sc_keyboard_game_primary_sample(SCBackingView *view,uintptr_t identity,CGPoint point,NSTimeInterval timestamp,NSInteger phase,NSUInteger type,BOOL accepted);
static void sc_input_cancel(SCInputState *state);
static BOOL sc_indirect_transform_active(SCInputState *state);
static void sc_indirect_transform_cancel(SCInputState *state);
static BOOL sc_input_activate(SCInputState *state) {
    if (sc_input_active == state) return YES;
    sc_input_cancel(sc_input_active);
    // A synchronous release callback may have selected a different new session.
    if (sc_input_active && sc_input_active != state) return NO;
    sc_input_active=state; return YES;
}
static CGPoint sc_input_event_location(SCInputState *state);
static NSUInteger sc_input_diag_coordinate_lines;
static BOOL sc_fullscreen_geometry_observe(NSWindow *window,const char *stage,unsigned sample);
static NSEvent *sc_input_event(SCInputState *state, NSUInteger type, NSTimeInterval timestamp) {
    static unsigned geometryDownSamples;
    if((type==1 || type==3 || type==25) && geometryDownSamples<8){
        unsigned sample=++geometryDownSamples;
        (void)sc_fullscreen_geometry_observe(state.window,"accepted-down",sample);
    }
    NSEvent *event=[NSEvent new]; event.type=type; event.timestamp=timestamp;
    // UIKit taps/clicks remain absolute, matching the working 1.1 port behavior.
    // Only the game's motion branch consumes an anchored position plus delta.
    BOOL motion=type==5 || type==6 || type==7 || type==27;
    event.window=state.window; event.locationInWindow=motion ? sc_input_event_location(state) : state.point;
    event.modifierFlags=state.modifiers;
    event.buttonNumber=0; event.clickCount=state.clicks;
    if ((type==1 || type==2 || type==3 || type==4 || type==25 || type==26) && sc_input_diag_coordinate_lines<96) {
        sc_input_diag_coordinate_lines++;
        SHIMLOG("input-diag event line=%lu type=%lu virtual=%d actual_x=%.2f actual_y=%.2f emitted_x=%.2f emitted_y=%.2f",
                (unsigned long)sc_input_diag_coordinate_lines,(unsigned long)type,sc_input_virtual_cursor(NULL),
                (double)state.point.x,(double)state.point.y,(double)event.locationInWindow.x,(double)event.locationInWindow.y);
    }
    return event;
}
static void sc_input_poll_state(SCInputState *state) {
    if (sc_input_active == state) sc_input_publish(state.screenPoint, state.modifiers, state.touchIdentity ? 1 : state.pointerButtons);
}
// point/screenPoint are already Cocoa bottom-left POINTS. There is no Retina multiplication here.
// Emission is shared by normal primary events and the one terminal motion.
static void sc_input_primary_emit(SCInputState *state, NSUInteger type, CGPoint point,
                                   CGPoint screenPoint, NSTimeInterval timestamp, NSUInteger flags) {
    // Refresh only an accepted contact. A touch event cannot clear a tracked
    // held modifier; cancellation deliberately releases with no modifiers.
    state.modifiers=sc_input_modifier_flags(flags);
    if (!state.cancellationDepth)
        for (NSNumber *hid in state.keys) state.modifiers |= sc_input_modifier_bit(hid.unsignedIntegerValue);
    CGPoint previous=state.point; state.point=point; state.screenPoint=screenPoint; state.positionValid=YES;
    if (type == 2) { state.touchIdentity=0; state.primaryEnding=NO; }
    sc_input_poll_state(state);
    NSEvent *event=sc_input_event(state,type,timestamp);
    if (type == 6) { event.deltaX=point.x-previous.x; event.deltaY=previous.y-point.y; }
    event.pressure=type == 2 ? 0 : 1;
    SCInputDragTrace *trace=sc_input_trace_before(state,event,previous);
    sc_input_dispatch(event);sc_input_trace_after(state,event,previous,trace);
}
static BOOL sc_input_mouse(SCInputState *state, NSUInteger type, uintptr_t identity, CGPoint point,
                           CGPoint screenPoint, NSTimeInterval timestamp, NSInteger clicks, NSUInteger flags) {
    if (!state.window || !identity) return NO;
    if (type == 1) {
        if (state.touchIdentity || state.pointerButtons || state.cancellationDepth || sc_indirect_transform_active(state)) return NO;
        if (!sc_input_activate(state)) return NO;
        state.touchIdentity=identity;state.clicks=MAX(1,clicks);
        state.primaryOrigin=point;state.primarySequence++;state.primaryDragQualified=NO;state.primaryEnding=NO;
    } else if (state.touchIdentity != identity || (type != 2 && type != 6)) return NO;
    else if (type == 6 && state.primaryEnding) return NO; // End processing cannot adopt a later reentrant Move.
    CGFloat dx=point.x-state.primaryOrigin.x,dy=point.y-state.primaryOrigin.y;
    if ((type == 6 || type == 2) && dx*dx+dy*dy>=4) state.primaryDragQualified=YES;
    if (type == 2 && !state.cancellationDepth && !state.primaryEnding &&
        sc_input_active==state && state.primaryDragQualified &&
        (point.x!=state.point.x || point.y!=state.point.y)) {
        NSUInteger generation=state.generation,sequence=state.primarySequence;
        NSWindow *target=state.window;SCBackingView *backing=state.view;
        state.primaryEnding=YES;
        // Native mouseUp does not emit the absolute motion packet. Deliver the
        // actual endpoint while the original button is still held, then release.
        sc_input_primary_emit(state,6,point,screenPoint,timestamp,flags);
        // A synchronous native callback may cancel/release, replace the window,
        // or start a new contact (even reusing the old identity). Do not release it.
        if (state.generation!=generation || state.primarySequence!=sequence ||
            sc_input_active!=state || state.touchIdentity!=identity ||
            state.window!=target || state.view!=backing || state.cancellationDepth) return YES;
    }
    sc_input_primary_emit(state,type,point,screenPoint,timestamp,flags);return YES;
}
// UIKit is the only hardware-pointer source: no GCMouse parallel delivery.
// Absolute locations are Cocoa bottom-left points; motion deltas follow AppKit's
// device convention (x right positive, y down positive), independent of location origin.
static NSUInteger sc_input_button_type(NSUInteger button, NSUInteger left, NSUInteger right, NSUInteger other) {
    return button == 0 ? left : (button == 1 ? right : other);
}
static void sc_input_pointer_event(SCInputState *state, NSUInteger type, NSUInteger button,
                                   CGPoint delta, NSTimeInterval timestamp) {
    NSEvent *event=sc_input_event(state,type,timestamp);
    event.buttonNumber=(NSInteger)button;
    event.deltaX=delta.x; event.deltaY=delta.y;
    event.pressure=(type == 2 || type == 4 || type == 26 || type == 5) ? 0 : 1;
    state.sc_traceSource=3;
    SCInputDragTrace *trace=sc_input_trace_before(state,event,CGPointMake(state.point.x-delta.x,state.point.y+delta.y));
    sc_input_dispatch(event);sc_input_trace_after(state,event,CGPointMake(state.point.x-delta.x,state.point.y+delta.y),trace);
}
static BOOL sc_input_pointer(SCInputState *state, NSUInteger buttons, CGPoint point,
                             CGPoint screenPoint, NSTimeInterval timestamp, NSInteger clicks,
                             NSUInteger flags, BOOL motion, BOOL terminal) {
    if((buttons || (motion && sc_contact_terminal_scroll_active(state))) && !state.cancellationDepth && !sc_finger_scroll_interrupt(state))return NO;
    if((buttons || motion) && state.sc_contactQueue.count)sc_contact_cancel_reason(state,"pointer-takeover");
    if (!state.window || state.touchIdentity) return NO;
    if (!state.cancellationDepth && !sc_input_activate(state)) return NO;
    SCInputState *initialActive=sc_input_active;
    NSUInteger generation=state.generation,sequence=++state.pointerSequence;
    NSWindow *target=state.window;SCBackingView *backing=state.view;
    NSUInteger previousButtons=state.pointerButtons;
    CGPoint delta=state.positionValid ? CGPointMake(point.x-state.point.x,state.point.y-point.y) : CGPointZero;
    state.point=point; state.screenPoint=screenPoint; state.positionValid=YES;
    state.modifiers=sc_input_modifier_flags(flags); state.clicks=MAX(1,clicks);
    if(terminal && !state.cancellationDepth){
        state.pointerPendingReleases |= previousButtons & ~buttons;
        state.pointerEndingSequence=sequence;
    }
    @try {
    if (!previousButtons && buttons) {state.pointerOrigin=point;state.pointerDragQualified=NO;}
    if (previousButtons && (motion || terminal)) {
        CGFloat dx=point.x-state.pointerOrigin.x,dy=point.y-state.pointerOrigin.y;
        if(dx*dx+dy*dy>=4)state.pointerDragQualified=YES;
    }
    if (terminal && !state.cancellationDepth && previousButtons && state.pointerDragQualified && (delta.x || delta.y)) {
        // Ended can contain an unseen endpoint. Publish one motion under the old
        // chord before releasing its owners; use ordinary lowest-held-button routing.
        sc_input_poll_state(state);
        NSUInteger button=0;while(!(previousButtons & ((NSUInteger)1<<button)))button++;
        sc_input_pointer_event(state,sc_input_button_type(button,6,7,27),button,delta,timestamp);
        // Cancellation or a nested release can finish the chord and even replace
        // its owners. Never apply the stale outer aggregate mask to that state.
        if(state.generation!=generation || state.pointerSequence!=sequence ||
           sc_input_active!=initialActive || state.window!=target || state.view!=backing ||
           state.pointerButtons!=previousButtons || state.touchIdentity || state.cancellationDepth)return YES;
    }
    // Publish each transition before dispatch so polling agrees with the event.
    for (NSUInteger button=0; button<sizeof(NSUInteger)*CHAR_BIT; button++) {
        NSUInteger bit=(NSUInteger)1<<button;
        if ((previousButtons & bit) && !(buttons & bit)) {
            state.pointerButtons &= ~bit; sc_input_poll_state(state);
            sc_input_pointer_event(state,sc_input_button_type(button,2,4,26),button,CGPointZero,timestamp);
            if (state.generation != generation || state.pointerSequence != sequence || sc_input_active != initialActive ||
                state.window != target || state.view != backing) return YES;
        }
    }
    for (NSUInteger button=0; button<sizeof(NSUInteger)*CHAR_BIT; button++) {
        NSUInteger bit=(NSUInteger)1<<button;
        if (!(previousButtons & bit) && (buttons & bit)) {
            state.pointerButtons |= bit; sc_input_poll_state(state);
            sc_input_pointer_event(state,sc_input_button_type(button,1,3,25),button,CGPointZero,timestamp);
            if (state.generation != generation || state.pointerSequence != sequence || sc_input_active != initialActive ||
                state.window != target || state.view != backing) return YES;
        }
    }
    sc_input_poll_state(state);
    // A button change is already represented above. Moves with unchanged masks are
    // delivered once even if UIKit reports multiple indirect touches in one event.
    if (motion && buttons == previousButtons && (delta.x || delta.y)) {
        if (!buttons) sc_input_pointer_event(state,5,0,delta,timestamp);
        else {
            NSUInteger button=0; while (!(buttons & ((NSUInteger)1<<button))) button++;
            sc_input_pointer_event(state,sc_input_button_type(button,6,7,27),button,delta,timestamp);
        }
    }
    return YES;
    } @finally {
        if(state.pointerEndingSequence==sequence)state.pointerEndingSequence=0;
        state.pointerPendingReleases &= state.pointerButtons;
    }
}
// UIKit Ended is authoritative for a press/release sequence. Its buttonMask
// may still include the released button; it is not a post-release held snapshot.
static NSUInteger sc_input_pointer_touch_union(SCInputState *state, NSNumber *except) {
    NSUInteger buttons=0;
    for (NSNumber *key in state.pointerTouches)
        if (![key isEqual:except]) buttons |= state.pointerTouches[key].unsignedIntegerValue;
    return buttons;
}
static BOOL sc_input_pointer_touch(SCInputState *state, NSUInteger type, uintptr_t identity,
                                   NSUInteger rawButtons, CGPoint point, CGPoint screenPoint,
                                   NSTimeInterval timestamp, NSInteger clicks, NSUInteger flags) {
    if (!identity || !state.window || state.touchIdentity || state.cancellationDepth || sc_indirect_transform_active(state) ||
        (type!=1 && type!=2 && type!=6)) return NO;
    // During terminal motion only already captured releases may reenter.
    // Cancellation clears the token before native release callbacks.
    if(state.pointerEndingSequence && type!=2)return NO;
    NSNumber *key=@(identity),*captured=state.pointerTouches[key];
    if (type!=1 && !captured) return NO; // Orphan/stale Ended must not release another sequence.
    if (type==1 && !rawButtons) return NO; // No evidence of a button press; do not invent primary.
    if (!sc_input_activate(state) || !state.window || state.touchIdentity || state.cancellationDepth) return NO;
    captured=state.pointerTouches[key];
    if (type!=1 && !captured) return NO;
    NSUInteger oldOwners=sc_input_pointer_touch_union(state,nil);
    NSUInteger unowned=state.pointerButtons & ~(oldOwners | state.pointerPendingReleases);
    NSUInteger others=sc_input_pointer_touch_union(state,key);
    if (type==2) [state.pointerTouches removeObjectForKey:key];
    else {
        NSUInteger owned=(captured.unsignedIntegerValue & rawButtons) | (rawButtons & ~others);
        // Identical aggregate masks on concurrent Began events cannot identify
        // individual buttons. Retain shared capture until the last owner ends.
        if (type==1 && !owned) owned=rawButtons;
        state.pointerTouches[key]=@(owned);
    }
    NSUInteger buttons=unowned | sc_input_pointer_touch_union(state,nil);
    // Capture/remove ownership BEFORE synchronous game dispatch; cancellation
    // clears it and no code after dispatch may resurrect a released sequence.
    return sc_input_pointer(state,buttons,point,screenPoint,timestamp,clicks,flags,type==6,type==2);
}
static BOOL sc_input_coordinates(SCBackingView *view, CGPoint inView, CGPoint *point, CGPoint *screenPoint);
static BOOL sc_finger_scroll_conflict(SCInputState *state);
static BOOL sc_input_scroll_hover_allowed(SCInputState *state);
static BOOL sc_input_scroll_eligible(SCInputState *state) {
    SCBackingView *view=state.view;UIWindow *window=view.window;UIViewController *root=window.rootViewController;
    return NSThread.isMainThread && state && !state.cancellationDepth && window && window.isKeyWindow &&
        !window.hidden && !view.hidden && state.window && state.window.uiwindow==window &&
        sc_input_game_window(window)==state.window && state.window.contentView.uiview==view &&
        UIApplication.sharedApplication.applicationState==UIApplicationStateActive &&
        (!window.windowScene || window.windowScene.activationState==UISceneActivationStateForegroundActive) &&
        root && !root.presentedViewController && !root.isBeingPresented && !root.isBeingDismissed;
}
static BOOL sc_input_scroll(SCInputState *state, CGPoint delta, CGPoint localPoint, NSUInteger phase,
                            NSTimeInterval timestamp, NSUInteger flags) {
    if(sc_indirect_transform_active(state)){state.scrollTranslation=CGPointZero;return NO;}
    // Scrolling is new input, including terminal recognizer callbacks.
    if (!state.window || state.touchIdentity || state.cancellationDepth || !isfinite(localPoint.x) || !isfinite(localPoint.y) ||
        !isfinite(delta.x) || !isfinite(delta.y)) return NO;
    if(sc_finger_scroll_conflict(state))return NO;
    BOOL admitting=phase==1 || phase==4;
    if(admitting && !sc_input_scroll_eligible(state))return NO;
    NSWindow *target=state.window;SCBackingView *backing=state.view;NSUInteger generation=state.generation;
    if (!sc_input_activate(state) || state.generation!=generation || state.window!=target || state.view!=backing || sc_finger_scroll_conflict(state) || (admitting && !sc_input_scroll_eligible(state))) return NO;
    CGPoint point,screenPoint;
    // Activation may synchronously resize/transform this same backing. Convert
    // the sampled local point only after activation returns and ownership holds.
    if(!sc_input_coordinates(backing,localPoint,&point,&screenPoint) ||
       !isfinite(point.x) || !isfinite(point.y) || !isfinite(screenPoint.x) || !isfinite(screenPoint.y))return NO;
    state.modifiers=sc_input_modifier_flags(flags);
    if(sc_input_scroll_hover_allowed(state)){
        NSUInteger pointerSequence=state.pointerSequence,primarySequence=state.primarySequence;
        UIWindow *hoverWindow=backing.window;UIViewController *hoverRoot=hoverWindow.rootViewController;
        // Refresh the native UI-hover cache only for a verified free absolute
        // cursor, matching the existing neutral contact-origin hover pipeline.
        state.point=point;state.screenPoint=screenPoint;state.positionValid=YES;sc_input_poll_state(state);
        NSEvent *move=sc_input_event(state,5,timestamp);move.locationInWindow=point;
        move.deltaX=0;move.deltaY=0;move.pressure=0;sc_input_dispatch(move);
        CGPoint currentPoint,currentScreen;
        if(state.generation!=generation || state.window!=target || state.view!=backing ||
           state.pointerSequence!=pointerSequence || state.primarySequence!=primarySequence ||
           backing.window!=hoverWindow || hoverWindow.rootViewController!=hoverRoot ||
           !CGPointEqualToPoint(state.point,point) || !CGPointEqualToPoint(state.screenPoint,screenPoint) ||
           sc_input_active!=state || !sc_input_scroll_hover_allowed(state) || sc_finger_scroll_conflict(state) ||
           !sc_input_coordinates(backing,localPoint,&currentPoint,&currentScreen) ||
           !CGPointEqualToPoint(currentPoint,point) || !CGPointEqualToPoint(currentScreen,screenPoint))return NO;
    }else sc_input_poll_state(state);
    // The native Canvas discards phases and forwards each wheel packet as motion.
    // A no-motion Begin/End needs no native wheel event; keep the verified hover
    // and recognizer lifecycle above, but avoid a synthetic zero-step packet.
    if(delta.x==0 && delta.y==0)return YES;
    NSEvent *event=sc_input_event(state,22,timestamp);
    // Wheel targeting uses the recognizer's current Cocoa content point. Do not
    // overwrite captured pointer/finger positions or their next motion baseline.
    event.locationInWindow=point;
    // UIPan translation is content motion, the same sign as AppKit scroll deltas.
    event.deltaX=delta.x; event.deltaY=delta.y;
    event.scrollingDeltaX=delta.x; event.scrollingDeltaY=delta.y;
    event.hasPreciseScrollingDeltas=YES; event.phase=phase;
    sc_input_dispatch(event);return YES;
}
static BOOL sc_input_key(SCInputState *state, BOOL down, NSUInteger hid, NSUInteger flags,
                         NSString *characters, NSString *unmodified, NSTimeInterval timestamp) {
    NSString *special=sc_keyboard_special_text(hid);
    if(special){characters=special;unmodified=special;}
    unsigned short code=sc_input_virtual_key(hid);
    if (!state.window || code == UINT16_MAX) return NO;
    // Cleanup may synchronously invoke native key callbacks. Release only;
    // never admit a new held key that the outer cancellation would erase.
    if (down && (state.cancellationDepth || !sc_input_activate(state))) return NO;
    NSNumber *identity=@(hid); NSEvent *held=state.keys[identity];
    state.modifiers=sc_input_modifier_flags(flags);
    NSUInteger ownModifier=sc_input_modifier_bit(hid);
    if (ownModifier) {
        BOOL otherHeld=NO;
        for (NSNumber *other in state.keys)
            if (other.unsignedIntegerValue != hid && sc_input_modifier_bit(other.unsignedIntegerValue) == ownModifier) otherHeld=YES;
        if (down || otherHeld) state.modifiers |= ownModifier; else state.modifiers &= ~ownModifier;
    }
    if (!down && !held) { sc_input_poll_state(state); return YES; }
    NSEvent *event=sc_input_event(state,sc_input_modifier_key(hid) ? 12 : (down ? 10 : 11),timestamp);
    event.keyCode=code; event.characters=characters ?: @""; event.charactersIgnoringModifiers=unmodified ?: @"";
    event.repeat=down && held != nil && !sc_input_modifier_key(hid);
    if (down) state.keys[identity]=event; else [state.keys removeObjectForKey:identity];
    sc_input_poll_state(state); sc_input_dispatch(event); return YES;
}
static void sc_input_cancel(SCInputState *state) {
    if (!state) return;
    state.generation++; state.cancellationDepth++;state.pointerEndingSequence=0;state.pointerPendingReleases=0;
    sc_indirect_transform_cancel(state);
    sc_contact_cancel(state);
    sc_finger_cancel(state);
    [state.pointerTouches removeAllObjects];
    NSTimeInterval timestamp=NSProcessInfo.processInfo.systemUptime;
    state.modifiers=0;
    if (state.touchIdentity) sc_input_mouse(state,2,state.touchIdentity,state.point,state.screenPoint,timestamp,state.clicks,0);
    if (state.pointerButtons) sc_input_pointer(state,0,state.point,state.screenPoint,timestamp,state.clicks,0,NO,NO);
    NSArray<NSNumber *> *keys=[state.keys.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSNumber *hid in keys) {
        NSEvent *held=state.keys[hid];
        sc_input_key(state,NO,hid.unsignedIntegerValue,0,held.characters,held.charactersIgnoringModifiers,timestamp);
    }
    [state.keys removeAllObjects]; state.touchIdentity=0; state.pointerButtons=0; state.positionValid=NO;
    state.scrollTranslation=CGPointZero; sc_input_poll_state(state);
    state.cancellationDepth--;
    if (sc_input_active == state) { sc_input_active=nil; sc_input_associate(YES); }
}
static void sc_input_cancel_window(UIWindow *window) {
    for (SCInputState *state in sc_input_states.allObjects)
        if (!window || state.window.uiwindow == window) sc_input_cancel(state);
}
static void sc_input_focus(UIWindow *window) {
    NSWindow *gameWindow=sc_input_game_window(window);
    UIView *view=gameWindow.contentView.uiview;
    if ([view isKindOfClass:SCBackingView.class]) {view.multipleTouchEnabled=YES;sc_keyboard_profile_attach((SCBackingView *)view);}
    if ([view isKindOfClass:SCBackingView.class]) sc_keyboard_restore_backing((SCBackingView *)view);
}
static void sc_input_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sc_input_states=[NSHashTable weakObjectsHashTable];
        NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
        for (NSString *name in @[UIApplicationWillResignActiveNotification,UIApplicationDidEnterBackgroundNotification])
            [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) { sc_input_cancel_window(nil); }];
        [center addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { sc_input_focus(note.object); }];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            for (NSWindow *window in sc_all_windows()) sc_input_focus(window.uiwindow);
        }];
        [center addObserverForName:UIWindowDidResignKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { sc_input_cancel_window(note.object); }];
    });
}

// UIKit owns pointer, finger and key delivery. No UIKeyInput/soft keyboard or GCMouse duplicate source.
static char sc_input_state_key;
static void sc_input_install_recognizers(SCBackingView *view, SCInputState *state);
static SCInputState *sc_input_backing_state(SCBackingView *view) {
    sc_input_install();
    SCInputState *state=objc_getAssociatedObject(view,&sc_input_state_key);
    if (!state) {
        state=[SCInputState new]; state.view=view;
        objc_setAssociatedObject(view,&sc_input_state_key,state,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sc_input_states addObject:state];
        sc_input_install_recognizers(view,state);
    }
    NSWindow *window=sc_input_game_window(view.window);
    if (state.window != window) { sc_input_cancel(state); state.window=window; }
    if(window.contentView.uiview==view)view.multipleTouchEnabled=YES;
    sc_keyboard_profile_attach(view);
    return state;
}
static CGPoint sc_input_bottom_left(CGPoint topLeft, CGFloat height) {
    return CGPointMake(topLeft.x,height-topLeft.y);
}
static BOOL sc_input_coordinates(SCBackingView *view, CGPoint inView, CGPoint *point, CGPoint *screenPoint) {
    UIView *content=sc_input_game_window(view.window).contentView.uiview;
    if (!content || !view.window) return NO;
    *point=sc_input_bottom_left([view convertPoint:inView toView:content],content.bounds.size.height);
    CGPoint inWindow=[view convertPoint:inView toView:view.window];
    CGPoint onScreen=[view.window convertPoint:inWindow toWindow:nil];
    *screenPoint=sc_input_bottom_left(onScreen,view.window.screen.bounds.size.height);
    return YES;
}
// In the game's lockCursor branch AppKit disassociates physical motion from the
// cursor. UIKit cannot warp its system pointer; emulate that contract for the game
// while preserving physical points in SCInputState for the next motion delta.
static CGPoint sc_input_event_location(SCInputState *state) {
    CGPoint anchor;
    if (!sc_input_virtual_cursor(&anchor) || !state.view.window) return state.point;
    UIWindow *window=state.view.window;
    UIView *content=state.window.contentView.uiview;
    CGPoint topLeft=sc_input_bottom_left(anchor,window.screen.bounds.size.height);
    CGPoint inWindow=[window convertPoint:topLeft fromWindow:nil];
    CGPoint inContent=[content convertPoint:inWindow fromView:window];
    return sc_input_bottom_left(inContent,content.bounds.size.height);
}
// Direct fingers only. UIKit's pointer, Pencil, hover, scroll and key paths remain separate.
#include <float.h>
// Stable first-to-second contact vector in AppKit's bottom-left point space.
// Rotation is incremental counterclockwise degrees, matching NSEvent's float ABI.
#ifndef SC_GESTURE_INTENT_H
#define SC_GESTURE_INTENT_H
#include <stdbool.h>
#include <math.h>
#include <float.h>

// Native gesture consumer accepts one transform channel per Begin/End session.
// These raw-input thresholds are usability defaults, not native engine constants.
typedef enum { SCGestureUndecided, SCGestureMagnify, SCGestureRotate } SCGestureChannel;
typedef struct { SCGestureChannel channel; double magnification, rotation; } SCGestureIntent;
typedef struct { double magnification; float rotation; } SCGestureIntentOutput;
static bool sc_gesture_intent_step(SCGestureIntent *state, double magnificationDelta,
                                   double rotationDegrees, SCGestureIntentOutput *out) {
    if(!state || !out)return false;
    *out=(SCGestureIntentOutput){0};
    if(state->channel<SCGestureUndecided || state->channel>SCGestureRotate ||
       !isfinite(magnificationDelta) || fabs(magnificationDelta)>FLT_MAX ||
       !isfinite(rotationDegrees) || fabs(rotationDegrees)>FLT_MAX)return false;
    if(state->channel==SCGestureMagnify){out->magnification=magnificationDelta;return true;}
    if(state->channel==SCGestureRotate){out->rotation=(float)rotationDegrees;return true;}
    double magnification=state->magnification+magnificationDelta;
    double rotation=state->rotation+rotationDegrees;
    if(!isfinite(magnification) || fabs(magnification)>FLT_MAX ||
       !isfinite(rotation) || fabs(rotation)>FLT_MAX)return false;
    state->magnification=magnification;state->rotation=rotation;
    double scaleProgress=fabs(magnification)/0.04,angleProgress=fabs(rotation)/4.0;
    if(scaleProgress<1.0 && angleProgress<1.0)return true;
    // Ties choose rotation deterministically. Never change channel mid-session.
    if(angleProgress>=scaleProgress){state->channel=SCGestureRotate;out->rotation=(float)rotation;}
    else {state->channel=SCGestureMagnify;out->magnification=magnification;}
    state->magnification=0;state->rotation=0;
    return true;
}
#endif

typedef struct { double angle; bool valid; } SCFingerRotation;
static float sc_finger_rotation_delta(SCFingerRotation *state,double ax,double ay,double bx,double by) {
    double dx=bx-ax,dy=by-ay,distance=hypot(dx,dy);
    if(!isfinite(ax)||!isfinite(ay)||!isfinite(bx)||!isfinite(by)||!isfinite(distance)||distance<12){
        state->valid=false;return 0;
    }
    double angle=atan2(dy,dx),delta=state->valid ? remainder(angle-state->angle,2*M_PI) : 0;
    state->angle=angle;state->valid=true;
    if(!isfinite(delta))return 0;
    return (float)(delta*(180.0/M_PI));
}

typedef NS_ENUM(NSUInteger, SCFingerMode) { SCFingerIdle, SCFingerPending, SCFingerSingle, SCFingerPinch, SCFingerDrain, SCFingerScrollPending, SCFingerScrollActive };
@interface SCFingerSample : NSObject
@property(nonatomic) uintptr_t identity;
@property(nonatomic) CGPoint point,screenPoint,localPoint;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic) NSInteger clicks,phase;
@property(nonatomic) NSUInteger flags;
@end
@implementation SCFingerSample @end
@interface SCFingerSession : NSObject
@property(nonatomic,weak) SCInputState *owner;
@property(nonatomic,strong) NSWindow *target;
@property(nonatomic,strong) NSMutableDictionary<NSNumber *,SCFingerSample *> *contacts;
@property(nonatomic,strong) SCFingerSample *origin;
@property(nonatomic) SCFingerMode mode;
@property(nonatomic) uintptr_t first,second;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) CGFloat baseline,lastScale;
@property(nonatomic) SCFingerRotation rotationState;
@property(nonatomic) SCGestureIntent intentState;
@property(nonatomic) BOOL overflow;
@property(nonatomic,weak) SCContactPreparation *preparation;
@property(nonatomic,strong) SCContactPreparation *scrollPreparation;
@property(nonatomic,strong) id scrollContext;
@property(nonatomic,strong) SCFingerSample *scrollLast,*scrollTerminal,*scrollDeferredEnd;
@property(nonatomic) NSUInteger scrollApplyDepth;
@property(nonatomic) NSUInteger scrollRevision;
@property(nonatomic) BOOL bobaHoldCancelled;
@end
@implementation SCFingerSession
- (instancetype)init { if((self=[super init])) _contacts=[NSMutableDictionary new];return self; }
@end
static char sc_finger_key;
static SCFingerSession *sc_finger_session(SCInputState *state,BOOL create) {
    SCFingerSession *s=objc_getAssociatedObject(state,&sc_finger_key);
    if(!s && create){s=[SCFingerSession new];s.owner=state;objc_setAssociatedObject(state,&sc_finger_key,s,OBJC_ASSOCIATION_RETAIN_NONATOMIC);}
    return s;
}
static BOOL sc_finger_eligible(SCFingerSession *s) {
    SCInputState *state=s.owner;SCBackingView *view=state.view;UIWindow *window=view.window;
    UIViewController *root=window.rootViewController;
    return NSThread.isMainThread && !state.cancellationDepth && !sc_indirect_transform_active(state) && window && window.isKeyWindow && state.window==s.target &&
        state.window.uiwindow==window && sc_input_game_window(window)==s.target && s.target.contentView.uiview==view &&
        UIApplication.sharedApplication.applicationState==UIApplicationStateActive &&
        (!window.windowScene || window.windowScene.activationState==UISceneActivationStateForegroundActive) &&
        root && !root.presentedViewController && !root.isBeingPresented && !root.isBeingDismissed;
}

static BOOL sc_input_scroll_hover_allowed(SCInputState *state) {
    if(!sc_input_scroll_eligible(state) || state.pointerButtons || state.touchIdentity || state.sc_contactQueue.count ||
       sc_input_virtual_cursor(NULL))return NO;
    SCFingerSession *finger=sc_finger_session(state,NO);
    if(finger.contacts.count || finger.overflow || (finger && finger.mode!=SCFingerIdle && finger.mode!=SCFingerDrain))return NO;
    SCInputNativeTrace native=sc_input_trace_native(state.window);
    return native.reason==0 && !native.locked && !native.relative;
}
// Indirect transforms have no UITouch objects. Keep their ownership separate
// from the direct-finger session and accept only UIEventTypeTransform below.
@interface SCIndirectTransformSession : NSObject
@property(nonatomic,weak) SCInputState *owner;
@property(nonatomic,weak) SCBackingView *backing;
@property(nonatomic,weak) UIWindow *uiwindow;
@property(nonatomic,weak) UIViewController *root;
@property(nonatomic,strong) NSWindow *target;
@property(nonatomic) NSUInteger activeMask,rejectedMask,generation,pinchSequence,rotationSequence;
@property(nonatomic) CGFloat scale,rotation;
@property(nonatomic) double pendingMagnification,pendingRotation;
@property(nonatomic) SCGestureIntent intent;
@property(nonatomic) BOOL flushScheduled,beganPublished;
@end
@implementation SCIndirectTransformSession @end

static BOOL sc_indirect_transform_active(SCInputState *state) {return state.sc_transform.activeMask!=0;}
static BOOL sc_indirect_transform_lifecycle(SCInputState *state) {
    SCBackingView *view=state.view;UIWindow *window=view.window;UIViewController *root=window.rootViewController;
    return NSThread.isMainThread && state && !state.cancellationDepth && window && window.isKeyWindow &&
        !window.hidden && !view.hidden && state.window && state.window.uiwindow==window &&
        sc_input_game_window(window)==state.window && state.window.contentView.uiview==view &&
        UIApplication.sharedApplication.applicationState==UIApplicationStateActive &&
        (!window.windowScene || window.windowScene.activationState==UISceneActivationStateForegroundActive) &&
        root && !root.presentedViewController && !root.isBeingPresented && !root.isBeingDismissed;
}
static BOOL sc_indirect_transform_uncontested(SCInputState *state) {
    SCFingerSession *finger=sc_finger_session(state,NO);
    return !state.touchIdentity && !state.pointerButtons && !state.sc_contactQueue.count &&
        !finger.contacts.count && !finger.overflow && (finger.mode==SCFingerIdle || finger.mode==SCFingerDrain);
}
static BOOL sc_indirect_transform_scroll_idle(SCInputState *state) {
    NSInteger phase=((UIGestureRecognizer *)state.scrollRecognizer).state;
    return phase!=UIGestureRecognizerStateBegan && phase!=UIGestureRecognizerStateChanged;
}
static BOOL sc_indirect_transform_owned(SCIndirectTransformSession *s,NSUInteger channel,
                                       NSUInteger generation,NSUInteger sequence) {
    SCInputState *state=s.owner;
    return s.generation==generation && (s.activeMask&channel) &&
        (channel==1 ? s.pinchSequence:s.rotationSequence)==sequence &&
        sc_input_active==state && sc_indirect_transform_lifecycle(state) &&
        sc_indirect_transform_uncontested(state) && state.window==s.target && state.view==s.backing &&
        s.backing.window==s.uiwindow && s.uiwindow.rootViewController==s.root;
}
// Isolated native publication boundary. Rotation remains a type18 incremental
// degree event; native camera consumption is verified separately from admission.
static void sc_indirect_transform_event(NSWindow *target,NSUInteger type,NSUInteger phase,
                                         CGFloat change,NSUInteger flags) {
    NSEvent *event=[NSEvent new];event.type=type;event.phase=phase;event.window=target;
    event.timestamp=NSProcessInfo.processInfo.systemUptime;event.modifierFlags=flags;
    if(type==30)event.magnification=change;else event.rotation=(float)change;
    sc_input_dispatch(event);
}
static void sc_indirect_transform_cancel(SCInputState *state) {
    SCIndirectTransformSession *s=state.sc_transform;if(!s.activeMask)return;
    NSWindow *target=s.target;NSUInteger flags=state.modifiers;BOOL published=s.beganPublished;
    s.rejectedMask|=s.activeMask;s.activeMask=0;s.generation++;s.pinchSequence++;s.rotationSequence++;
    s.scale=1;s.rotation=0;s.pendingMagnification=0;s.pendingRotation=0;s.intent=(SCGestureIntent){0};s.flushScheduled=NO;s.beganPublished=NO;
    s.target=nil;s.backing=nil;s.uiwindow=nil;s.root=nil;
    // Retire every channel before native code can synchronously reenter.
    if(published)sc_indirect_transform_event(target,30,16,0,flags);
}
static BOOL sc_indirect_transform_value(NSUInteger channel,CGFloat value) {
    return isfinite(value) && (channel==1 ? value>0 : fabs(value)<=FLT_MAX*(M_PI/180.0));
}
static BOOL sc_indirect_transform_guard(SCIndirectTransformSession *s,NSUInteger channel,
                                        NSUInteger generation,NSUInteger sequence) {
    if(sc_indirect_transform_owned(s,channel,generation,sequence))return YES;
    if(s.owner.sc_transform==s && s.generation==generation && (s.activeMask&channel) &&
       (channel==1?s.pinchSequence:s.rotationSequence)==sequence)sc_indirect_transform_cancel(s.owner);
    return NO;
}
static BOOL sc_indirect_transform_flush(SCIndirectTransformSession *s) {
    if(!s.activeMask)return NO;
    NSUInteger channel=(s.activeMask&1)?1:2,generation=s.generation;
    NSUInteger sequence=channel==1?s.pinchSequence:s.rotationSequence;
    if(!sc_indirect_transform_guard(s,channel,generation,sequence))return NO;
    double magnification=s.pendingMagnification,rotation=s.pendingRotation;
    s.pendingMagnification=0;s.pendingRotation=0;
    SCGestureIntent intent=s.intent;SCGestureIntentOutput output;
    if(!sc_gesture_intent_step(&intent,magnification,rotation,&output)){sc_indirect_transform_cancel(s.owner);return NO;}
    s.intent=intent; // Select the native consumer's one channel before callbacks.
    if(output.magnification)sc_indirect_transform_event(s.target,30,4,output.magnification*0.2,s.owner.modifiers);
    else if(output.rotation)sc_indirect_transform_event(s.target,18,4,output.rotation,s.owner.modifiers);
    // The chosen channel may end while a different captured channel remains.
    if(s.generation!=generation)return NO;
    channel=(s.activeMask&1)?1:2;sequence=channel==1?s.pinchSequence:s.rotationSequence;
    return sc_indirect_transform_guard(s,channel,generation,sequence);
}
static void sc_indirect_transform_schedule(SCIndirectTransformSession *s) {
    if(s.flushScheduled)return;s.flushScheduled=YES;
    NSUInteger generation=s.generation;__weak SCIndirectTransformSession *weak=s;
    dispatch_async(dispatch_get_main_queue(),^{
        SCIndirectTransformSession *current=weak;
        if(!current || current.generation!=generation)return; // Never clear a new session's flag.
        current.flushScheduled=NO;
        sc_indirect_transform_flush(current);
    });
}
static BOOL sc_indirect_transform_accumulate(SCIndirectTransformSession *s,NSUInteger channel,CGFloat value) {
    CGFloat previous=channel==1?s.scale:s.rotation;
    double delta=value-previous;
    if(channel==2)delta=-delta*(180.0/M_PI); // UIKit Y-down rotation -> AppKit CCW degrees.
    double next=(channel==1?s.pendingMagnification:s.pendingRotation)+delta;
    if(!isfinite(delta) || fabs(delta)>FLT_MAX || !isfinite(next) || fabs(next)>FLT_MAX)return NO;
    if(channel==1){s.scale=value;s.pendingMagnification=next;}
    else{s.rotation=value;s.pendingRotation=next;}
    return YES;
}
static void sc_indirect_transform_update(SCInputState *state,NSUInteger channel,
                                         NSInteger phase,CGFloat value,NSUInteger flags) {
    if(channel!=1 && channel!=2)return;
    if(phase!=UIGestureRecognizerStateBegan && phase!=UIGestureRecognizerStateChanged &&
       phase!=UIGestureRecognizerStateEnded && phase!=UIGestureRecognizerStateCancelled &&
       phase!=UIGestureRecognizerStateFailed)return;
    SCIndirectTransformSession *s=state.sc_transform;
    if(phase==UIGestureRecognizerStateBegan){
        if(!s){s=[SCIndirectTransformSession new];s.owner=state;state.sc_transform=s;}
        if(s.activeMask&channel)return; // Never restart an already captured recognizer.
        s.rejectedMask&=~channel;
        if(!sc_indirect_transform_lifecycle(state) || !sc_indirect_transform_uncontested(state) ||
           !sc_indirect_transform_value(channel,value)) {s.rejectedMask|=channel;return;}
        if(!s.activeMask){
            if(!sc_indirect_transform_scroll_idle(state)){s.rejectedMask|=channel;return;}
            NSUInteger stateGeneration=state.generation;NSWindow *target=state.window;
            SCBackingView *backing=state.view;UIWindow *window=backing.window;UIViewController *root=window.rootViewController;
            if(!sc_input_activate(state) || state.generation!=stateGeneration || s.activeMask ||
               !sc_indirect_transform_lifecycle(state) || !sc_indirect_transform_uncontested(state) || !sc_indirect_transform_scroll_idle(state) ||
               state.window!=target || state.view!=backing || backing.window!=window || window.rootViewController!=root){
                s.rejectedMask|=channel;return;
            }
            s.target=target;s.backing=backing;s.uiwindow=window;s.root=root;s.scale=1;s.rotation=0;s.generation++;
            s.pendingMagnification=0;s.pendingRotation=0;s.intent=(SCGestureIntent){0};s.flushScheduled=NO;s.beganPublished=NO;
        }else if(s.target!=state.window || s.backing!=state.view || s.uiwindow!=state.view.window ||
                 s.root!=state.view.window.rootViewController || sc_input_active!=state){
            sc_indirect_transform_cancel(state);return;
        }
        BOOL first=s.activeMask==0;s.activeMask|=channel;
        if(channel==1)s.pinchSequence++;else s.rotationSequence++;
        NSUInteger generation=s.generation,sequence=channel==1?s.pinchSequence:s.rotationSequence;
        if(!sc_indirect_transform_accumulate(s,channel,value)){sc_indirect_transform_cancel(state);return;}
        state.modifiers=sc_input_modifier_flags(flags);
        for(NSNumber *hid in state.keys)state.modifiers|=sc_input_modifier_bit(hid.unsignedIntegerValue);
        sc_input_poll_state(state);
        if(first){
            s.beganPublished=YES;
            sc_indirect_transform_event(s.target,30,1,0,state.modifiers);
            if(!sc_indirect_transform_guard(s,channel,generation,sequence))return;
        }
        sc_indirect_transform_schedule(s);
        return;
    }
    if(!(s.activeMask&channel)){
        if(phase==UIGestureRecognizerStateEnded || phase==UIGestureRecognizerStateCancelled || phase==UIGestureRecognizerStateFailed)
            s.rejectedMask&=~channel;
        return; // Orphan Changed/terminal callbacks cannot acquire ownership.
    }
    if(phase==UIGestureRecognizerStateCancelled || phase==UIGestureRecognizerStateFailed){sc_indirect_transform_cancel(state);return;}
    NSUInteger generation=s.generation,sequence=channel==1?s.pinchSequence:s.rotationSequence;
    if(!sc_indirect_transform_owned(s,channel,generation,sequence) || !sc_indirect_transform_value(channel,value)){
        sc_indirect_transform_cancel(state);return;
    }
    // Commit raw cumulative values before dispatch so nested changes are additive.
    if(!sc_indirect_transform_accumulate(s,channel,value)){sc_indirect_transform_cancel(state);return;}
    state.modifiers=sc_input_modifier_flags(flags);
    for(NSNumber *hid in state.keys)state.modifiers|=sc_input_modifier_bit(hid.unsignedIntegerValue);
    sc_input_poll_state(state);
    if(phase!=UIGestureRecognizerStateEnded){sc_indirect_transform_schedule(s);return;}
    // Normal terminals preserve final residuals while still owning the channel.
    // Cancellation takes the earlier branch and never flushes pending movement.
    if(!sc_indirect_transform_flush(s) || !sc_indirect_transform_guard(s,channel,generation,sequence))return;
    s.activeMask&=~channel;s.rejectedMask&=~channel;
    if(channel==1){s.pinchSequence++;s.scale=1;}else{s.rotationSequence++;s.rotation=0;}
    if(s.activeMask)return;
    NSWindow *target=s.target;NSUInteger currentFlags=state.modifiers;BOOL published=s.beganPublished;
    s.generation++;s.scale=1;s.rotation=0;s.pendingMagnification=0;s.pendingRotation=0;s.intent=(SCGestureIntent){0};s.flushScheduled=NO;s.beganPublished=NO;
    s.target=nil;s.backing=nil;s.uiwindow=nil;s.root=nil;
    if(published)sc_indirect_transform_event(target,30,8,0,currentFlags);
}

static void sc_contact_cancel_finger(SCFingerSession *s);
static SCContactPreparation *sc_contact_begin(SCInputState *state,SCFingerSession *finger,SCFingerSample *origin,NSUInteger source);
static BOOL sc_contact_finger_intent(SCFingerSession *s);
static BOOL sc_contact_buffer(SCContactPreparation *p,SCFingerSample *sample,NSUInteger type);
static void sc_contact_progress(SCInputState *state);
static BOOL sc_finger_scroll_mode(SCFingerSession *s);
static void sc_finger_scroll_release(id context,SCContactPreparation *p);
static BOOL sc_finger_scroll_check(SCFingerSession *s);
static BOOL sc_finger_scroll_fallback(SCFingerSession *s,SCFingerSample *terminal);
static BOOL sc_finger_scroll_step(SCFingerSession *s,SCFingerSample *sample);
static BOOL sc_finger_scroll_admit(SCContactPreparation *p);
static NSUInteger sc_finger_diag_entries,sc_finger_diag_changes,sc_finger_rotation_diag_changes;
static void sc_finger_dispatch(NSEvent *event) {
    if(event.type==18){
        BOOL trace=sc_finger_rotation_diag_changes<8;
        if(trace){sc_finger_rotation_diag_changes++;SHIMLOG("touch-rotate bridge-dispatch phase=changed degrees=%.6f",(double)event.rotation);}
        sc_input_dispatch(event);
        if(trace)SHIMLOG("touch-rotate bridge-return phase=changed degrees=%.6f",(double)event.rotation);
        return;
    }
    BOOL trace=sc_finger_diag_entries<=30 && (event.phase!=4 || sc_finger_diag_changes<8);
    const char *phase=event.phase==1 ? "begin" : (event.phase==4 ? "changed" : (event.phase==8 ? "end" : "cancel"));
    if(trace){sc_finger_diag_entries+=2;if(event.phase==4)sc_finger_diag_changes++;SHIMLOG("touch-pinch bridge-dispatch phase=%s",phase);}
    sc_input_dispatch(event);
    if(trace)SHIMLOG("touch-pinch bridge-return phase=%s",phase);
}
static BOOL sc_finger_event(SCFingerSession *s,NSUInteger phase,CGFloat change) {
    NSWindow *target=s.target;if(!target)return NO;NSUInteger generation=s.generation;
    NSEvent *event=[NSEvent new];event.type=30;event.phase=phase;
    // Apply user-requested 20% sensitivity only to output; keep raw pair baselines.
    event.magnification=change*0.2*sc_boba_number(@"zoom",1);
    event.timestamp=NSProcessInfo.processInfo.systemUptime;event.window=target;
    event.modifierFlags=s.owner.modifiers;sc_finger_dispatch(event);return s.generation==generation;
}
static BOOL sc_finger_rotate_event(SCFingerSession *s,float change) {
    NSWindow *target=s.target;if(!target)return NO;NSUInteger generation=s.generation;
    NSEvent *event=[NSEvent new];event.type=18;event.phase=4;event.rotation=change*sc_boba_number(@"rotation",1);
    event.timestamp=NSProcessInfo.processInfo.systemUptime;event.window=target;
    event.modifierFlags=s.owner.modifiers;sc_finger_dispatch(event);return s.generation==generation;
}
static BOOL sc_finger_finish(SCFingerSession *s,NSUInteger phase,BOOL clear) {
    if(!s)return YES;BOOL pinch=s.mode==SCFingerPinch;
    SCContactPreparation *scrollPreparation=s.scrollPreparation;id scrollContext=s.scrollContext;
    SCFingerSample *deferredEnd=s.scrollDeferredEnd;
    s.scrollDeferredEnd=nil;s.scrollApplyDepth=0;
    // A nested normal End retained this original contact until synchronous apply
    // unwinds. Forced cancellation retires it now, without touching a replacement.
    if(deferredEnd && s.contacts[@(deferredEnd.identity)]==deferredEnd)
        [s.contacts removeObjectForKey:@(deferredEnd.identity)];
    s.scrollPreparation=nil;s.scrollContext=nil;s.scrollLast=nil;s.scrollTerminal=nil;
    s.preparation=nil;sc_contact_cancel_finger(s);
    s.generation++;s.mode=SCFingerDrain;s.first=0;s.second=0;s.origin=nil;
    s.rotationState=(SCFingerRotation){0};s.intentState=(SCGestureIntent){0};
    if(clear){[s.contacts removeAllObjects];s.overflow=NO;s.mode=SCFingerIdle;}
    else if(deferredEnd && !s.contacts.count && !s.overflow)s.mode=SCFingerIdle;
    // Commit termination BEFORE the synchronous native callback; reentry cannot end twice.
    NSWindow *target=s.target;s.target=nil;
    NSUInteger generation=s.generation;
    sc_finger_scroll_release(scrollContext,scrollPreparation);
    if(s.generation!=generation)return NO;
    if(pinch){
        NSEvent *event=[NSEvent new];event.type=30;event.phase=phase;event.window=target;
        event.timestamp=NSProcessInfo.processInfo.systemUptime;event.magnification=0;sc_finger_dispatch(event);
    }
    return s.generation==generation;
}
static void sc_finger_cancel(SCInputState *state) {
    SCFingerSession *s=sc_finger_session(state,NO);
    if(s.mode==SCFingerSingle)sc_keyboard_game_primary_sample(state.view,s.first,CGPointZero,0,UITouchPhaseCancelled,2,NO);
    sc_finger_finish(s,16,YES);
}
static BOOL sc_finger_mouse(SCFingerSession *s,SCFingerSample *sample,NSUInteger type) {
    SCInputState *state=s.owner;NSUInteger generation=s.generation;
    if(type==1)state.sc_traceSource=1;
    BOOL accepted=sc_input_mouse(state,type,sample.identity,sample.point,sample.screenPoint,sample.timestamp,sample.clicks,sample.flags);
    if(accepted && generation==s.generation)
        sc_keyboard_game_primary_sample(state.view,sample.identity,sample.localPoint,sample.timestamp,sample.phase,type,YES);
    return accepted && generation==s.generation;
}
static BOOL sc_finger_commit(SCFingerSession *s) {
    if(s.mode!=SCFingerPending || !sc_finger_eligible(s))return NO;
    return sc_contact_finger_intent(s);
}
static void sc_finger_watch(SCFingerSession *s) {
    NSUInteger generation=s.generation;__weak SCFingerSession *weakSession=s;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,120*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        SCFingerSession *current=weakSession;
        if(!current || current.generation!=generation ||
           (current.mode!=SCFingerPending && current.mode!=SCFingerSingle && current.mode!=SCFingerPinch && !sc_finger_scroll_mode(current)))return;
        if(!sc_finger_eligible(current) || (sc_finger_scroll_mode(current) && !sc_finger_scroll_check(current))){sc_input_cancel(current.owner);return;}
        SCFingerSample *sample=current.contacts[@(current.first)],*origin=current.origin;
        if(sc_boba_number(@"rightClick",1) && !current.bobaHoldCancelled && current.mode==SCFingerPending && current.contacts.count==1 && sample && origin &&
           NSProcessInfo.processInfo.systemUptime-origin.timestamp>=sc_boba_number(@"holdSeconds",0.6) &&
           hypot(sample.localPoint.x-origin.localPoint.x,sample.localPoint.y-origin.localPoint.y)<8){
            SCInputState *owner=current.owner;CGPoint point=sample.point,screen=sample.screenPoint;
            NSUInteger flags=sample.flags;NSTimeInterval timestamp=NSProcessInfo.processInfo.systemUptime;
            sc_input_cancel(owner);
            if(sc_input_pointer(owner,2,point,screen,timestamp,1,flags,NO,NO))
                sc_input_pointer(owner,0,point,screen,timestamp,1,flags,NO,YES);
            return;
        }
        if(current.mode==SCFingerPending && (!sc_boba_number(@"rightClick",1) || current.bobaHoldCancelled) && !sc_finger_commit(current)){
            if(current.generation==generation)sc_finger_finish(current,16,NO);return;
        }
        if(current.generation==generation)sc_finger_watch(current);
    });
}
static void sc_finger_idle_if_empty(SCFingerSession *s) {
    if(!s.contacts.count && !s.overflow){s.generation++;s.mode=SCFingerIdle;s.first=0;s.second=0;s.origin=nil;s.target=nil;}
}
static SCFingerSample *sc_finger_sample(SCBackingView *view,UITouch *touch,UIEvent *event) {
    SCFingerSample *sample=[SCFingerSample new];sample.identity=(uintptr_t)(__bridge void *)touch;
    sample.localPoint=[touch locationInView:view];
    CGPoint point,screenPoint;
    if(!sc_input_coordinates(view,sample.localPoint,&point,&screenPoint))return nil;
    sample.point=point;sample.screenPoint=screenPoint;
    if(!isfinite(sample.point.x)||!isfinite(sample.point.y)||!isfinite(sample.screenPoint.x)||!isfinite(sample.screenPoint.y))return nil;
    sample.timestamp=touch.timestamp;sample.clicks=MAX(1,(NSInteger)touch.tapCount);sample.phase=touch.phase;
    sample.flags=event ? (NSUInteger)event.modifierFlags : sc_input_backing_state(view).modifiers;return sample;
}
// A preparation owns no native button until a complete origin pick is ready.
@interface SCContactPreparation : NSObject
@property(nonatomic,weak) SCInputState *owner;
@property(nonatomic,weak) SCFingerSession *finger;
@property(nonatomic,weak) SCBackingView *view;
@property(nonatomic,weak) UIWindow *uiwindow;
@property(nonatomic,weak) UIViewController *root;
@property(nonatomic) NSTimeInterval deadline;
@property(nonatomic) NSUInteger primarySequence;
@property(nonatomic) uint64_t serial;
@property(nonatomic,strong) NSWindow *target;
@property(nonatomic,strong) SCFingerSample *origin;
@property(nonatomic,strong) NSMutableArray<SCFingerSample *> *samples;
@property(nonatomic,strong) id ticket;
@property(nonatomic) NSUInteger source,stateGeneration,fingerGeneration;
@property(nonatomic) BOOL intent,ended,armed,uiOnly,uiOwned,intentHovered,canceled,scrollBypass,terminalScrollActive;
@property(nonatomic,strong) id terminalScrollContext;
@end
@implementation SCContactPreparation
- (instancetype)init {if((self=[super init]))_samples=[NSMutableArray new];return self;}
@end
static uint64_t sc_contact_serial;
static NSUInteger sc_contact_log_wait,sc_contact_log_bypass,sc_contact_log_dropped;
static void sc_contact_log(SCContactPreparation *p,const char *phase,const char *reason) {
    NSUInteger *budget=p.uiOnly ? &sc_contact_log_bypass : &sc_contact_log_wait;
    if(*budget>=(p.uiOnly ? 32:256)){sc_contact_log_dropped++;return;}(*budget)++;
    SHIMLOG("contact-gate id=%llu source=%lu phase=%s policy=%s reason=%s origin=(%.2f,%.2f) samples=%lu ticket=%p suppressed=%lu",
        (unsigned long long)p.serial,(unsigned long)p.source,phase,p.uiOnly ? "native-bypass":(p.uiOwned ? "native-ui":"pick"),reason,
        (double)p.origin.point.x,(double)p.origin.point.y,(unsigned long)p.samples.count,(__bridge void *)p.ticket,(unsigned long)sc_contact_log_dropped);
}
static BOOL sc_contact_absolute(SCInputState *state) {
    if(sc_input_virtual_cursor(NULL))return NO;
    SCInputNativeTrace n=sc_input_trace_native(state.window);
    return n.reason!=0 || (!n.locked && !n.relative);
}
static BOOL sc_contact_geometry(SCContactPreparation *p) {
    if(p.owner.view!=p.view || p.view.window!=p.uiwindow)return NO;
    CGPoint point,screen;
    if(!sc_input_coordinates(p.view,p.origin.localPoint,&point,&screen))return NO;
    return isfinite(point.x)&&isfinite(point.y)&&isfinite(screen.x)&&isfinite(screen.y)&&
        CGPointEqualToPoint(point,p.origin.point)&&CGPointEqualToPoint(screen,p.origin.screenPoint);
}
static BOOL sc_contact_lifecycle(SCContactPreparation *p) {
    SCInputState *state=p.owner;SCBackingView *view=state.view;UIWindow *w=view.window;
    UIViewController *root=w.rootViewController;
    return NSThread.isMainThread && state && state.generation==p.stateGeneration &&
        view==p.view && w==p.uiwindow && root==p.root && w && w.isKeyWindow &&
        state.window==p.target && state.window.uiwindow==w && sc_input_game_window(w)==p.target &&
        p.target.contentView.uiview==view &&
        UIApplication.sharedApplication.applicationState==UIApplicationStateActive &&
        (!w.windowScene || w.windowScene.activationState==UISceneActivationStateForegroundActive) &&
        root && !root.presentedViewController && !root.isBeingPresented && !root.isBeingDismissed;
}
static BOOL sc_contact_eligible(SCContactPreparation *p) {
    SCInputState *state=p.owner;
    return !p.canceled && sc_contact_lifecycle(p) && NSProcessInfo.processInfo.systemUptime<p.deadline &&
        !state.cancellationDepth && !state.touchIdentity && !state.pointerButtons &&
        sc_contact_absolute(state) && sc_contact_geometry(p);
}
static void sc_contact_progress(SCInputState *state);
static void sc_contact_drop(SCContactPreparation *p,const char *reason) {
    if(!p || p.canceled)return;
    p.canceled=YES;sc_contact_log(p,"canceled",reason);SCInputState *state=p.owner;
    [state.sc_contactQueue removeObjectIdenticalTo:p];
    id context=p.terminalScrollContext;p.terminalScrollContext=nil;p.terminalScrollActive=NO;
    id ticket=p.ticket;p.ticket=nil;sc_scroll_context_release(context);sc_contact_pick_disarm(ticket);
    if(p.source==2 && !p.ended)[state.sc_contactDrain addObject:@(p.origin.identity)];
    SCFingerSession *s=p.finger;
    if(s.preparation==p){s.preparation=nil;sc_finger_finish(s,16,NO);}
}
static void sc_contact_cancel_reason(SCInputState *state,const char *reason) {
    for(SCContactPreparation *p in [state.sc_contactQueue copy])sc_contact_drop(p,reason);
}
static void sc_contact_cancel(SCInputState *state) {sc_contact_cancel_reason(state,"cancel");}
static void sc_contact_cancel_finger(SCFingerSession *s) {
    for(SCContactPreparation *p in [s.owner.sc_contactQueue copy])if(p.finger==s && !p.ended)sc_contact_drop(p,"finger-finish");
}
static BOOL sc_contact_hover(SCContactPreparation *p) {
    SCInputState *state=p.owner;
    if(!sc_contact_eligible(p))return NO;
    // Initial Pencil hover also supplies its intent-time ownership observation.
    if(p.intent)p.intentHovered=YES;
    state.point=p.origin.point;state.screenPoint=p.origin.screenPoint;state.positionValid=YES;
    state.modifiers=sc_input_modifier_flags(p.origin.flags);
    for(NSNumber *hid in state.keys)state.modifiers|=sc_input_modifier_bit(hid.unsignedIntegerValue);
    sc_input_poll_state(state);
    NSEvent *event=sc_input_event(state,5,p.origin.timestamp);
    event.deltaX=0;event.deltaY=0;event.pressure=0;
    sc_input_dispatch(event);
    return sc_contact_eligible(p) && [state.sc_contactQueue containsObject:p];
}
static BOOL sc_contact_owned(SCContactPreparation *p,NSUInteger type) {
    SCInputState *state=p.owner;
    return sc_contact_lifecycle(p) && state.generation==p.stateGeneration && state.primarySequence==p.primarySequence &&
        sc_input_active==state && state.window==p.target && state.view==p.view && p.view.window==p.uiwindow &&
        (type==2 ? state.touchIdentity==0 : state.touchIdentity==p.origin.identity);
}
static BOOL sc_contact_emit(SCContactPreparation *p,SCFingerSample *sample,NSUInteger type) {
    SCInputState *state=p.owner;NSUInteger generation=state.generation;
    if(type!=1 && !sc_contact_owned(p,6))return NO;
    BOOL accepted=sc_input_mouse(state,type,sample.identity,sample.point,sample.screenPoint,
                                 sample.timestamp,sample.clicks,sample.flags);
    if(accepted && state.generation==generation && sc_contact_owned(p,type))
        sc_keyboard_game_primary_sample(state.view,sample.identity,sample.localPoint,sample.timestamp,sample.phase,type,YES);
    BOOL owned=accepted && state.generation==generation && sc_contact_owned(p,type);
    if(accepted && !owned && type!=2 && state.generation==p.stateGeneration &&
       state.primarySequence==p.primarySequence && state.touchIdentity==p.origin.identity && state.window==p.target)
        sc_input_cancel(state); // Pair only our original accepted press, never a replacement sequence.
    return owned;
}
static BOOL sc_contact_terminal_scroll_intent(SCContactPreparation *p,NSUInteger *winner);
static BOOL sc_contact_terminal_scroll(SCContactPreparation *p);
static void sc_contact_progress(SCInputState *state) {
    if(!state || state.sc_contactProgressing)return;
    state.sc_contactProgressing=YES;
    @try {
        while(state.sc_contactQueue.count){
            SCContactPreparation *p=state.sc_contactQueue.firstObject;
            if(!sc_contact_eligible(p)){sc_contact_drop(p,NSProcessInfo.processInfo.systemUptime>=p.deadline ? "deadline":"identity-or-geometry");continue;}
            if(!p.armed){
                p.armed=YES;id ticket=nil;
                SCContactPickDisposition disposition=sc_contact_pick_arm(p.target,p.origin.point,p.origin.screenPoint,&ticket);
                p.ticket=ticket;p.uiOnly=disposition==SCContactPickNativeBypass;sc_contact_log(p,"armed",p.uiOnly ? "native-inactive":"request");
                if(disposition==SCContactPickReject || (disposition==SCContactPickWait && !ticket)){
                    sc_contact_drop(p,"native-reject");continue;
                }
                if(!p.uiOnly && !sc_contact_hover(p)){sc_contact_drop(p,"eligibility");continue;}
            }
            if(!p.intent)return;
            if(p.uiOnly && p.source==1 && (!p.ended || sc_contact_terminal_scroll_intent(p,NULL)) && !p.scrollBypass && !p.intentHovered && !sc_contact_hover(p)){sc_contact_drop(p,"bypass-origin-hover");continue;}
            if(p.uiOnly){
                // A delayed finger tap may cross native picker activation. Revalidate bypass at admission.
                id ticket=nil;SCContactPickDisposition disposition=sc_contact_pick_arm(p.target,p.origin.point,p.origin.screenPoint,&ticket);
                if(disposition!=SCContactPickNativeBypass){
                    p.ticket=ticket;p.uiOnly=NO;
                    if(disposition==SCContactPickReject || !ticket){sc_contact_drop(p,"bypass-changed");continue;}
                    sc_contact_log(p,"armed","picker-enabled");
                    if(!sc_contact_hover(p)){sc_contact_drop(p,"eligibility");continue;}
                }else sc_contact_pick_disarm(ticket);
            }
            // The native UI classifier is valid only after the neutral origin hover.
            // Refresh once when finger intent arrives; never once per completion.
            if(!p.uiOnly && !p.intentHovered && !sc_contact_hover(p)){sc_contact_drop(p,"intent-hover");continue;}
            // Recheck at admission: a prior UI hit must not release a world contact.
            p.uiOwned=!p.uiOnly && sc_contact_pick_ui_owned(p.ticket,p.target,p.origin.point);
            if(!p.uiOnly && !p.uiOwned && !sc_contact_pick_ready(p.ticket,p.target,p.origin.point,p.origin.screenPoint))return;
            if(!sc_contact_eligible(p)){sc_contact_drop(p,NSProcessInfo.processInfo.systemUptime>=p.deadline ? "deadline":"identity-or-geometry");continue;}
            if(sc_contact_terminal_scroll(p))continue;
            if(!sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p){sc_contact_drop(p,"terminal-scroll-preflight-owner");continue;}
            if(sc_finger_scroll_admit(p))continue;
            if(!sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p){sc_contact_drop(p,"scroll-preflight-owner");continue;}
            if(p.uiOnly){
                // Reflection/preflight may synchronously activate the world picker.
                // Never carry an old UI-only bypass into an ordinary MouseDown.
                id ticket=nil;SCContactPickDisposition disposition=sc_contact_pick_arm(p.target,p.origin.point,p.origin.screenPoint,&ticket);
                if(disposition!=SCContactPickNativeBypass){
                    p.ticket=ticket;p.uiOnly=NO;
                    if(disposition==SCContactPickReject || !ticket){sc_contact_drop(p,"bypass-after-scroll-preflight");continue;}
                    if(!sc_contact_hover(p)){sc_contact_drop(p,"bypass-after-scroll-hover");continue;}
                    continue; // Re-evaluate the original UI/full-result gate with the new real ticket.
                }else sc_contact_pick_disarm(ticket);
            }
            if(!sc_contact_eligible(p)){sc_contact_drop(p,"scroll-preflight-reentry");continue;}
            if(!p.uiOnly){
                // AS preflight can replace the Movie/UI owner while UIKit identity
                // remains unchanged. Refresh the ordinary UI/world admission gate.
                p.uiOwned=sc_contact_pick_ui_owned(p.ticket,p.target,p.origin.point);
                if(!sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p){sc_contact_drop(p,"post-scroll-ui-owner");continue;}
                BOOL ready=p.uiOwned || sc_contact_pick_ready(p.ticket,p.target,p.origin.point,p.origin.screenPoint);
                if(!sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p){sc_contact_drop(p,"post-scroll-pick-owner");continue;}
                if(!ready)return;
            }
            SCFingerSession *s=p.finger;
            if(s && !p.ended){
                if(s.preparation!=p || s.generation!=p.fingerGeneration || s.mode!=SCFingerPending){
                    sc_contact_drop(p,"eligibility");continue;
                }
                s.mode=SCFingerSingle;s.preparation=nil;
            }
            // Retire pending ownership before synchronous native callbacks.
            [state.sc_contactQueue removeObjectAtIndex:0];
            sc_contact_log(p,"accepted",p.uiOnly ? "native-inactive":(p.uiOwned ? "native-ui-owned":"new-full-result"));
            id ticket=p.ticket;p.ticket=nil;sc_contact_pick_disarm(ticket);
            state.sc_traceSource=p.source;p.primarySequence=state.primarySequence+1;
            if(!sc_contact_emit(p,p.origin,1)){
                p.canceled=YES;
                if(s && !p.ended && s.generation==p.fingerGeneration && s.first==p.origin.identity &&
                   state.generation==p.stateGeneration && state.touchIdentity==0 &&
                   (state.primarySequence==p.primarySequence || state.primarySequence+1==p.primarySequence))
                    sc_finger_finish(s,16,NO);
                continue;
            }
            for(SCFingerSample *sample in p.samples){
                if(!sc_contact_geometry(p)){
                    if(sc_contact_owned(p,6))sc_input_cancel(state);
                    p.canceled=YES;break;
                }
                NSUInteger type=sample.phase==UITouchPhaseEnded ? 2 : 6;
                if(!sc_contact_emit(p,sample,type)){p.canceled=YES;break;}
            }
            if(!p.ended)return;
        }
    } @finally {state.sc_contactProgressing=NO;}
}
static SCContactPreparation *sc_contact_begin(SCInputState *state,SCFingerSession *finger,
                                              SCFingerSample *origin,NSUInteger source) {
    if(source==2 && !sc_finger_scroll_interrupt(state))return nil;
    if(!state || state.cancellationDepth || state.touchIdentity || state.pointerButtons || sc_indirect_transform_active(state))return nil;
    if(!state.sc_contactQueue)state.sc_contactQueue=[NSMutableArray new];
    if(!state.sc_contactDrain)state.sc_contactDrain=[NSMutableSet new];
    if(state.sc_contactQueue.count>=2)return nil;
    SCContactPreparation *last=state.sc_contactQueue.lastObject;
    if(last && !last.ended)return nil;
    if(!sc_input_activate(state))return nil;
    SCContactPreparation *p=[SCContactPreparation new];p.owner=state;p.finger=finger;
    p.target=state.window;p.origin=origin;p.source=source;p.stateGeneration=state.generation;
    p.view=state.view;p.uiwindow=state.view.window;p.root=p.uiwindow.rootViewController;
    p.deadline=NSProcessInfo.processInfo.systemUptime+0.150;p.serial=++sc_contact_serial;
    p.fingerGeneration=finger.generation;p.intent=source==2;
    if(finger)finger.preparation=p;
    [state.sc_contactQueue addObject:p];
    __weak SCContactPreparation *weak=p;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,150*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        SCContactPreparation *current=weak;SCInputState *owner=current.owner;
        if(current && !current.terminalScrollActive && [owner.sc_contactQueue containsObject:current] && NSProcessInfo.processInfo.systemUptime>=current.deadline){
            sc_contact_drop(current,"deadline");sc_contact_progress(owner);
        }
    });
    sc_contact_progress(state);return p.canceled ? nil : p;
}
static BOOL sc_contact_buffer(SCContactPreparation *p,SCFingerSample *sample,NSUInteger type) {
    if(!p || p.canceled || ![p.owner.sc_contactQueue containsObject:p])return NO;
    if(p.samples.count>=64){sc_contact_drop(p,"sample-limit");return NO;}
    if(type==2)p.ended=YES;
    [p.samples addObject:sample];return YES;
}
static BOOL sc_contact_finger_intent(SCFingerSession *s) {
    SCContactPreparation *p=s.preparation;if(!p || p.canceled)return NO;
    p.intent=YES;sc_contact_progress(s.owner);
    return s.mode==SCFingerSingle || sc_finger_scroll_mode(s) || [s.owner.sc_contactQueue containsObject:p];
}
// These sessions own no native mouse button. Retire ownership before releases,
// getters, controller calls or fresh preparations can synchronously reenter.
static BOOL sc_finger_scroll_mode(SCFingerSession *s) {
    return s.mode==SCFingerScrollPending || s.mode==SCFingerScrollActive;
}
static void sc_finger_scroll_release(id context,SCContactPreparation *p) {
    id ticket=p.ticket;p.ticket=nil;p.canceled=YES;
    sc_scroll_context_release(context);sc_contact_pick_disarm(ticket);
}
static BOOL sc_finger_scroll_owned(SCFingerSession *s,SCContactPreparation *p,id context,NSUInteger generation) {
    SCInputState *state=s.owner;
    return s && sc_finger_scroll_mode(s) && s.generation==generation && s.scrollPreparation==p && s.scrollContext==context &&
        !p.canceled && s.first==p.origin.identity && s.contacts[@(s.first)] &&
        sc_contact_lifecycle(p) && !p.view.hidden && !p.uiwindow.hidden && sc_contact_geometry(p) &&
        !state.cancellationDepth && !state.touchIdentity && !state.pointerButtons &&
        sc_contact_absolute(state) && sc_scroll_context_valid(context);
}
static BOOL sc_finger_scroll_conflict(SCInputState *state) {return sc_finger_scroll_mode(sc_finger_session(state,NO)) || sc_contact_terminal_scroll_active(state);}
static BOOL sc_finger_scroll_interrupt(SCInputState *state) {
    SCContactPreparation *terminal=state.sc_contactQueue.firstObject;
    if(terminal.terminalScrollActive){
        NSUInteger generation=state.generation;NSWindow *target=state.window;SCBackingView *backing=state.view;
        sc_contact_drop(terminal,"terminal-scroll-takeover");
        return state.generation==generation && state.window==target && state.view==backing &&
            sc_contact_lifecycle(terminal) && sc_contact_geometry(terminal) && !terminal.view.hidden && !terminal.uiwindow.hidden &&
            !state.cancellationDepth && !state.touchIdentity && !state.pointerButtons;
    }
    SCFingerSession *s=sc_finger_session(state,NO);if(!sc_finger_scroll_mode(s))return YES;
    SCContactPreparation *p=s.scrollPreparation;
    NSUInteger generation=state.generation;NSWindow *target=state.window;SCBackingView *backing=state.view;
    if(!sc_finger_finish(s,16,NO))return NO;
    return state.generation==generation && state.window==target && state.view==backing &&
        sc_contact_lifecycle(p) && sc_contact_geometry(p) && !p.view.hidden && !p.uiwindow.hidden &&
        !state.cancellationDepth && !state.touchIdentity && !state.pointerButtons;
}
static BOOL sc_finger_scroll_check(SCFingerSession *s) {
    return sc_finger_scroll_owned(s,s.scrollPreparation,s.scrollContext,s.generation);
}
static BOOL sc_finger_scroll_fallback(SCFingerSession *s,SCFingerSample *terminal) {
    SCContactPreparation *old=s.scrollPreparation;id context=s.scrollContext;
    NSUInteger generation=s.generation,stateGeneration=s.owner.generation;
    if(!sc_finger_scroll_owned(s,old,context,generation))return sc_finger_finish(s,16,NO);
    SCInputState *state=s.owner;SCFingerSample *origin=old.origin;
    NSArray<SCFingerSample *> *samples=[old.samples copy];
    SCFingerSample *current=s.contacts[@(s.first)];
    s.scrollPreparation=nil;s.scrollContext=nil;s.scrollLast=nil;
    s.preparation=nil;s.mode=SCFingerPending;s.generation++;generation=s.generation;
    sc_finger_scroll_release(context,old);
    if(s.generation!=generation)return NO;
    if(state.generation!=stateGeneration || s.mode!=SCFingerPending || s.contacts[@(origin.identity)]!=current ||
       (terminal && current!=terminal) || !sc_contact_lifecycle(old) || !sc_contact_geometry(old) ||
       !sc_contact_absolute(state) || old.view.hidden || old.uiwindow.hidden || state.touchIdentity || state.pointerButtons || state.cancellationDepth)
        return sc_finger_finish(s,16,NO);
    SCContactPreparation *p=sc_contact_begin(state,s,origin,1);
    if(s.generation!=generation)return NO;
    if(!p || s.preparation!=p || state.generation!=stateGeneration || s.mode!=SCFingerPending)
        return sc_finger_finish(s,16,NO);
    p.scrollBypass=YES;
    for(SCFingerSample *sample in samples)if(!sc_contact_buffer(p,sample,6))return NO;
    if(terminal){
        if(!sc_contact_buffer(p,terminal,2))return NO;
        s.preparation=nil;s.mode=SCFingerDrain;s.first=0;
    }
    p.intent=YES;sc_contact_progress(state);
    if(s.generation!=generation)return NO;
    if(!terminal && (s.mode==SCFingerPending || s.mode==SCFingerSingle))sc_finger_watch(s);
    return YES;
}
static BOOL sc_finger_scroll_step(SCFingerSession *s,SCFingerSample *sample) {
    s.scrollRevision++;
    SCContactPreparation *p=s.scrollPreparation;id context=s.scrollContext;NSUInteger generation=s.generation;
    if(!sc_finger_scroll_owned(s,p,context,generation))return sc_finger_finish(s,16,NO);
    if(s.mode==SCFingerScrollPending){
        CGFloat dx=sample.localPoint.x-p.origin.localPoint.x,dy=sample.localPoint.y-p.origin.localPoint.y;
        if(fabs(dy)>=8 && fabs(dy)>=fabs(dx)){s.mode=SCFingerScrollActive;[p.samples removeAllObjects];}
        else if((fabs(dx)>=8 && fabs(dx)>fabs(dy)) || p.samples.count>=64)
            return sc_finger_scroll_fallback(s,sample.phase==UITouchPhaseEnded ? sample:nil);
        else return YES;
    }
    SCFingerSample *last=s.scrollLast;s.scrollLast=sample;
    CGPoint delta=CGPointMake(sample.localPoint.x-last.localPoint.x,sample.localPoint.y-last.localPoint.y);
    if(!isfinite(delta.x) || !isfinite(delta.y))return sc_finger_finish(s,16,NO);
    delta.x*=sc_boba_number(@"sensitivity",1);delta.y*=sc_boba_number(@"sensitivity",1);
    if(delta.y==0)return YES;
    BOOL applied=NO;s.scrollApplyDepth++;
    @try {applied=sc_scroll_context_apply(context,p.target,delta);}
    @finally {
        if(s.generation==generation && s.scrollPreparation==p && s.scrollContext==context && s.scrollApplyDepth)
            s.scrollApplyDepth--;
    }
    if(s.generation!=generation || s.scrollPreparation!=p || s.scrollContext!=context)return NO;
    if(!applied || !sc_finger_scroll_owned(s,p,context,generation))return sc_finger_finish(s,16,NO);
    // The row adapter may queue a nested Move. Normal End waits for the entire
    // outer operation to return, then flushes its endpoint before releasing.
    SCFingerSample *terminal=s.scrollDeferredEnd;
    if(!s.scrollApplyDepth && terminal && terminal!=sample){
        if(!sc_finger_scroll_step(s,terminal) || s.generation!=generation)return NO;
        if(s.scrollPreparation!=p || s.scrollContext!=context || s.scrollDeferredEnd!=terminal)return NO;
        return sc_finger_finish(s,8,NO);
    }
    return YES;
}
static void sc_finger_scroll_hold(SCFingerSession *s) {
    NSUInteger generation=s.generation;__weak SCFingerSession *weak=s;
    __weak SCContactPreparation *weakPreparation=s.scrollPreparation;
    NSTimeInterval remaining=s.origin.timestamp+0.5-NSProcessInfo.processInfo.systemUptime;
    int64_t delay=(int64_t)(MAX(0,MIN(0.5,remaining))*NSEC_PER_SEC);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,delay),dispatch_get_main_queue(),^{
        SCFingerSession *current=weak;SCContactPreparation *p=weakPreparation;
        if(!current || !p || current.generation!=generation || current.mode!=SCFingerScrollPending || current.scrollPreparation!=p)return;
        if(!sc_finger_scroll_check(current)){sc_finger_finish(current,16,NO);return;}
        sc_finger_scroll_fallback(current,nil);
    });
}
static BOOL sc_finger_scroll_admit(SCContactPreparation *p) {
    SCFingerSession *s=p.finger;SCInputState *state=p.owner;
    if(!s || p.source!=1 || p.ended || p.scrollBypass || (!p.uiOnly && (!p.uiOwned || !p.ticket)) ||
       s.mode!=SCFingerPending || s.preparation!=p || s.generation!=p.fingerGeneration)return NO;
    id context=sc_scroll_context_create(p.ticket,p.target,p.origin.point);
    if(!context)return NO;
    if(!sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p || s.preparation!=p ||
       s.mode!=SCFingerPending || s.generation!=p.fingerGeneration){sc_scroll_context_release(context);return NO;}
    BOOL canScroll=sc_scroll_context_can_scroll(context,p.target);
    if(!canScroll || !sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p || s.preparation!=p ||
       s.mode!=SCFingerPending || s.generation!=p.fingerGeneration){sc_scroll_context_release(context);return NO;}
    [state.sc_contactQueue removeObjectIdenticalTo:p];s.preparation=nil;
    s.scrollPreparation=p;s.scrollContext=context;s.scrollLast=p.origin;s.mode=SCFingerScrollPending;
    NSUInteger generation=s.generation;
    NSArray<SCFingerSample *> *samples=[p.samples copy];
    for(SCFingerSample *sample in samples){
        NSUInteger revision=s.scrollRevision;
        if(!sc_finger_scroll_step(s,sample) || s.generation!=generation || !sc_finger_scroll_mode(s) ||
           s.scrollRevision!=revision+1)return YES; // A nested newer Move already subsumed the remaining backlog.
    }
    if(s.mode==SCFingerScrollPending)sc_finger_scroll_hold(s);
    return YES;
}

// A completed preparation owns its immutable history independently of whatever
// finger generation is now live. Never resurrect or rewrite SCFingerSession.
static BOOL sc_contact_terminal_scroll_intent(SCContactPreparation *p,NSUInteger *winner) {
    if(p.source!=1 || !p.ended || p.scrollBypass || !p.origin || !p.samples.count || p.samples.count>64)return NO;
    for(NSUInteger i=0;i<p.samples.count;i++){
        SCFingerSample *sample=p.samples[i];
        NSTimeInterval elapsed=sample.timestamp-p.origin.timestamp;
        CGFloat dx=sample.localPoint.x-p.origin.localPoint.x,dy=sample.localPoint.y-p.origin.localPoint.y;
        if(!isfinite(elapsed) || elapsed<0 || elapsed>=0.5 || !isfinite(dx) || !isfinite(dy))return NO;
        if(fabs(dx)<8 && fabs(dy)<8)continue;
        if(fabs(dy)>=8 && fabs(dy)>=fabs(dx)){if(winner)*winner=i;return YES;}
        return NO; // First directional decision was an ordinary horizontal drag.
    }
    return NO;
}
static BOOL sc_contact_terminal_scroll_active(SCInputState *state) {
    SCContactPreparation *p=state.sc_contactQueue.firstObject;return p.terminalScrollActive;
}
static BOOL sc_contact_terminal_scroll_owned(SCContactPreparation *p,id context) {
    SCInputState *state=p.owner;
    return p.terminalScrollActive && p.terminalScrollContext==context && !p.canceled &&
        state.sc_contactQueue.firstObject==p && sc_contact_lifecycle(p) &&
        !p.view.hidden && !p.uiwindow.hidden && !state.cancellationDepth &&
        !state.touchIdentity && !state.pointerButtons && sc_contact_absolute(state) &&
        sc_contact_geometry(p) && sc_scroll_context_valid(context);
}
static BOOL sc_contact_terminal_scroll(SCContactPreparation *p) {
    NSUInteger winner=0;
    if(!sc_contact_terminal_scroll_intent(p,&winner))return NO;
    SCInputState *state=p.owner;
    if(!sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p)return NO;
    id context=sc_scroll_context_create(p.ticket,p.target,p.origin.point);
    if(!context)return NO;
    BOOL admitted=NO;
    @try {
        if(!sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p)return NO;
        BOOL canScroll=sc_scroll_context_can_scroll(context,p.target);
        if(!canScroll || !sc_contact_eligible(p) || state.sc_contactQueue.firstObject!=p)return NO;
        // Queue-head ownership survives original End cleanup/new finger capture.
        // Cancellation/pointer takeover retire this context through contact_drop.
        p.terminalScrollContext=context;p.terminalScrollActive=YES;admitted=YES;
        NSArray<SCFingerSample *> *history=[p.samples copy];SCFingerSample *last=p.origin;
        for(NSUInteger i=winner;i<history.count;i++){
            if(!sc_contact_terminal_scroll_owned(p,context))return YES;
            SCFingerSample *sample=history[i];
            CGPoint delta=CGPointMake(sample.localPoint.x-last.localPoint.x,sample.localPoint.y-last.localPoint.y);
            last=sample;
            if(!isfinite(delta.x) || !isfinite(delta.y))return YES;
            if(delta.y!=0 && !sc_scroll_context_apply(context,p.target,delta))return YES;
            if(!sc_contact_terminal_scroll_owned(p,context))return YES;
        }
        return YES;
    } @finally {
        if(admitted)sc_contact_drop(p,"terminal-scroll-finished");
        sc_scroll_context_release(context); // Idempotent if a callback already retired it.
    }
}

static void sc_contact_pick_changed(void) {
    // Completion can originate on the native render thread. Never reenter its dispatcher.
    dispatch_async(dispatch_get_main_queue(),^{
        for(SCInputState *state in sc_input_states.allObjects)sc_contact_progress(state);
    });
}
static BOOL sc_contact_pencil(SCBackingView *view,UITouch *touch,NSUInteger type,UIEvent *event) {
    SCInputState *state=sc_input_backing_state(view);uintptr_t identity=(uintptr_t)(__bridge void *)touch;
    NSNumber *key=@(identity);
    if(type==1)[state.sc_contactDrain removeAllObjects];
    if([state.sc_contactDrain containsObject:key]){
        if(type==2)[state.sc_contactDrain removeObject:key];return YES;
    }
    SCContactPreparation *p=nil;
    for(SCContactPreparation *candidate in state.sc_contactQueue)
        if(candidate.source==2 && candidate.origin.identity==identity){p=candidate;break;}
    if(type==1){
        for(SCContactPreparation *candidate in [state.sc_contactQueue copy])
            if(candidate.source==1)sc_contact_drop(candidate,"pencil-preempt");
        SCFingerSample *sample=sc_finger_sample(view,touch,event);
        if(!sample)return NO;
        p=sc_contact_begin(state,nil,sample,2);
        if(!p){if(!state.sc_contactDrain)state.sc_contactDrain=[NSMutableSet new];[state.sc_contactDrain addObject:key];}
        return YES;
    }
    if(!p)return NO; // Already accepted Pencil uses the original primary event path.
    SCFingerSample *sample=sc_finger_sample(view,touch,event);
    if(!sample){sc_contact_drop(p,"eligibility");return YES;}
    if(sc_contact_buffer(p,sample,type))sc_contact_progress(state);
    return YES;
}

static CGFloat sc_finger_distance(SCFingerSession *s) {
    SCFingerSample *a=s.contacts[@(s.first)],*b=s.contacts[@(s.second)];
    return a && b ? hypot(a.point.x-b.point.x,a.point.y-b.point.y) : 0;
}
static BOOL sc_finger_pair_changed(SCFingerSession *s) {
    if(!sc_finger_eligible(s)){sc_input_cancel(s.owner);return YES;}
    CGFloat distance=sc_finger_distance(s),scale=distance/s.baseline,delta=scale-s.lastScale;
    // AppKit magnification is an additive change of normalized scale.
    if(!isfinite(distance)||distance<=0||!isfinite(scale)||scale<=0||!isfinite(delta)||fabs(delta)>FLT_MAX)
        return sc_finger_finish(s,16,NO);
    SCFingerSample *a=s.contacts[@(s.first)],*b=s.contacts[@(s.second)];
    SCFingerRotation rotation=s.rotationState;
    float degrees=sc_finger_rotation_delta(&rotation,a.point.x,a.point.y,b.point.x,b.point.y);
    // Commit both baselines before synchronous callbacks, including reentrant Moves.
    s.lastScale=scale;s.rotationState=rotation;
    SCGestureIntent intent=s.intentState;
    // A too-close/nonfinite angular sample invalidates its old pending angle;
    // re-seeding the tracker must not later flush an angle across that gap.
    if(!rotation.valid && intent.channel==SCGestureUndecided)intent.rotation=0;
    SCGestureIntentOutput selected;
    if(!sc_gesture_intent_step(&intent,delta,degrees,&selected))return sc_finger_finish(s,16,NO);
    s.intentState=intent; // Publish the latch before synchronous/reentrant callbacks.
    delta=selected.magnification;degrees=selected.rotation;
    if(delta && !sc_finger_event(s,4,delta))return NO;
    if(degrees){
        // Nested Moves still owe this additive delta; only termination discards it.
        if(s.mode!=SCFingerPinch)return NO;
        if(!sc_finger_eligible(s)){sc_input_cancel(s.owner);return NO;}
        if(!sc_finger_rotate_event(s,degrees))return NO;
    }
    return YES;
}
// Normal Ended samples are already in contacts. Consume the original pair's
// final residual before its one shared terminal event; third-contact Ended and
// cancellation must never manufacture a pair change.
static BOOL sc_finger_pair_ending(SCFingerSession *s,NSArray<NSNumber *> *ended,NSUInteger type) {
    if(type!=2 || s.mode!=SCFingerPinch)return YES;
    if(![ended containsObject:@(s.first)] && ![ended containsObject:@(s.second)])return YES;
    NSMutableDictionary<NSNumber *,SCFingerSample *> *finished=[NSMutableDictionary new];
    for(NSNumber *identity in ended){SCFingerSample *sample=s.contacts[identity];if(sample)finished[identity]=sample;}
    BOOL current=sc_finger_pair_changed(s);
    if(!current){
        // A synchronous callback may finish with clear=NO. UIKit will not send
        // another Ended for this batch: remove only its original sample objects,
        // never a reentrant replacement captured under the same identities.
        for(NSNumber *identity in finished)
            if(s.contacts[identity]==finished[identity])[s.contacts removeObjectForKey:identity];
        if(s.mode==SCFingerDrain)sc_finger_idle_if_empty(s);
    }
    return current;
}
// One batch is sampled before pinch math, so two changed contacts generate one delta.
static BOOL sc_finger_touches(SCBackingView *view,NSSet<UITouch *> *touches,NSUInteger type,UIEvent *event) {
    SCInputState *state=sc_input_backing_state(view);SCFingerSession *s=sc_finger_session(state,YES);
    BOOL direct=NO,external=NO;
    for(UITouch *touch in touches){if(touch.type==UITouchTypeDirect)direct=YES;
        if(type==1 && (touch.type==UITouchTypePencil || touch.type==UITouchTypeIndirectPointer))external=YES;}
    if(state.cancellationDepth || sc_indirect_transform_active(state))return direct;
    if(s.scrollTerminal && type!=0)return direct; // Only cancellation may reenter this original terminal sample.
    if(external && (s.mode==SCFingerPending || s.mode==SCFingerPinch || sc_finger_scroll_mode(s)) && !sc_finger_finish(s,16,NO))return direct;
    if(!direct)return NO;
    NSMutableArray<SCFingerSample *> *began=[NSMutableArray new];
    NSMutableArray<NSNumber *> *ended=[NSMutableArray new];
    NSMutableSet<NSNumber *> *changed=[NSMutableSet new];
    for(UITouch *touch in touches){
        if(touch.type!=UITouchTypeDirect)continue;
        NSNumber *identity=@((uintptr_t)(__bridge void *)touch);BOOL captured=s.contacts[identity]!=nil;
        if(type!=1 && !captured)continue; // Never adopt orphan Move/End as a fresh click.
        if(type==0){[ended addObject:identity];continue;}
        SCFingerSample *sample=sc_finger_sample(view,touch,event);
        if(!sample){
            if(captured){sc_keyboard_game_primary_sample(view,identity.unsignedLongLongValue,CGPointZero,touch.timestamp,UITouchPhaseCancelled,2,NO);sc_input_cancel(state);return YES;}
            continue;
        }
        if(type==6 && captured && s.origin &&
           hypot(sample.localPoint.x-s.origin.localPoint.x,sample.localPoint.y-s.origin.localPoint.y)>=8)s.bobaHoldCancelled=YES;
        if(type==1 && !captured){
            if(s.contacts.count>=16){sc_input_cancel(state);s.overflow=YES;s.mode=SCFingerDrain;continue;}
            s.contacts[identity]=sample;[began addObject:sample];
        }else {s.contacts[identity]=sample;[changed addObject:identity];}
        if(type==2)[ended addObject:identity];
    }
    // A terminal native callback may synchronously replace this session. Retain
    // the exact sampled objects so cleanup cannot remove a replacement contact.
    NSMutableDictionary<NSNumber *,SCFingerSample *> *finished=ended.count?[NSMutableDictionary new]:nil;
    for(NSNumber *identity in ended){SCFingerSample *sample=s.contacts[identity];if(sample)finished[identity]=sample;}
    @try {
    if(type==0){
        BOOL owner=NO;for(NSNumber *identity in ended)if(identity.unsignedLongLongValue==s.first || identity.unsignedLongLongValue==s.second)owner=YES;
        if(owner && s.mode==SCFingerSingle){sc_keyboard_game_primary_sample(view,s.first,CGPointZero,0,UITouchPhaseCancelled,2,NO);sc_input_cancel(state);}
        else if(owner && !sc_finger_finish(s,16,NO))return YES;
        if(!ended.count)sc_finger_idle_if_empty(s);return YES;
    }
    if(s.mode==SCFingerIdle && began.count){
        [began sortUsingComparator:^NSComparisonResult(SCFingerSample *a,SCFingerSample *b){return a.timestamp<b.timestamp ? NSOrderedAscending : (a.timestamp>b.timestamp ? NSOrderedDescending : (a.identity<b.identity ? NSOrderedAscending:NSOrderedDescending));}];
        if(external || state.pointerButtons || state.touchIdentity || s.overflow){s.mode=SCFingerDrain;}
        else{
            s.target=state.window;s.first=began.firstObject.identity;s.origin=began.firstObject;s.bobaHoldCancelled=NO;s.generation++;
            s.mode=SCFingerPending;
            if(!sc_finger_eligible(s)||!sc_input_activate(state)){sc_finger_finish(s,16,NO);}
            else {
                if(!sc_contact_begin(state,s,s.origin,1))sc_finger_finish(s,16,NO);
                else sc_finger_watch(s);
            }
        }
    }
    if(sc_finger_scroll_mode(s) && s.contacts.count>1 && type==1){if(!sc_finger_finish(s,16,NO))return YES;}
    if(s.mode==SCFingerPending && s.contacts.count==2 && type==1 && !external){
        for(NSNumber *identity in s.contacts)if(identity.unsignedLongLongValue!=s.first)s.second=identity.unsignedLongLongValue;
        CGFloat distance=sc_finger_distance(s);
        if(!isfinite(distance)||distance<2){sc_finger_finish(s,16,NO);}
        else {
            s.preparation=nil;sc_contact_cancel_reason(state,"pinch");s.baseline=distance;s.lastScale=1;
            SCFingerSample *a=s.contacts[@(s.first)],*b=s.contacts[@(s.second)];
            SCFingerRotation rotation={0};sc_finger_rotation_delta(&rotation,a.point.x,a.point.y,b.point.x,b.point.y);
            s.rotationState=rotation;s.intentState=(SCGestureIntent){0};s.mode=SCFingerPinch;
            if(!sc_finger_event(s,1,0))return YES;
        }
    }else if(s.mode==SCFingerPending && s.contacts.count>2)sc_finger_finish(s,16,NO);
    if((s.mode==SCFingerPending || s.mode==SCFingerSingle || s.mode==SCFingerPinch || sc_finger_scroll_mode(s)) &&
       (!sc_finger_eligible(s) || (sc_finger_scroll_mode(s) && !sc_finger_scroll_check(s)))){sc_input_cancel(state);return YES;}
    if(sc_finger_scroll_mode(s) && type==6 && [changed containsObject:@(s.first)]){
        SCFingerSample *sample=s.contacts[@(s.first)];
        if(s.mode==SCFingerScrollPending)[s.scrollPreparation.samples addObject:sample];
        sc_finger_scroll_step(s,sample);return YES;
    }
    if(s.mode==SCFingerPending && type==6 && [changed containsObject:@(s.first)]){
        SCFingerSample *sample=s.contacts[@(s.first)];CGFloat dx=sample.point.x-s.origin.point.x,dy=sample.point.y-s.origin.point.y;
        if(dx*dx+dy*dy>=4 || s.preparation.intent){
            SCContactPreparation *p=s.preparation;
            if(sc_contact_buffer(p,sample,6))sc_finger_commit(s);
        } // Intent and native pick completion are independent gates.
    }else if(s.mode==SCFingerSingle && type==6 && [changed containsObject:@(s.first)]){SCFingerSample *sample=s.contacts[@(s.first)];if(sample && !sc_finger_mouse(s,sample,6))return YES;}
    if(s.mode==SCFingerPinch && type==6 && !sc_finger_pair_changed(s))return YES;
    if(!sc_finger_pair_ending(s,ended,type))return YES;
    for(NSNumber *identity in ended){
        SCFingerSample *sample=finished[identity];if(!sample || s.contacts[identity]!=sample)continue;
        BOOL owner=identity.unsignedLongLongValue==s.first;
        if((owner || identity.unsignedLongLongValue==s.second) && s.mode==SCFingerPinch){if(!sc_finger_finish(s,8,NO))return YES;}
        else if(owner && sc_finger_scroll_mode(s)){
            s.scrollTerminal=sample;NSUInteger generation=s.generation;
            if(s.scrollApplyDepth){s.scrollDeferredEnd=sample;return YES;}
            if(!sc_finger_scroll_step(s,sample) || s.generation!=generation)return YES;
            if(s.mode==SCFingerScrollPending){if(!sc_finger_scroll_fallback(s,sample))return YES;}
            else if(s.mode==SCFingerScrollActive){if(!sc_finger_finish(s,8,NO))return YES;}
        }
        else if(owner && s.mode==SCFingerPending){
            SCContactPreparation *p=s.preparation;
            if(sc_contact_buffer(p,sample,2)){
                p.intent=YES;s.preparation=nil;s.mode=SCFingerDrain;s.first=0;
                NSUInteger generation=s.generation;sc_contact_progress(state);
                if(s.generation!=generation)return YES;
            } else if(!sc_finger_finish(s,16,NO))return YES;
        }else if(owner && s.mode==SCFingerSingle){s.mode=SCFingerDrain;s.first=0;if(!sc_finger_mouse(s,sample,2))return YES;}
    }
    if(!ended.count)sc_finger_idle_if_empty(s);return YES;
    } @finally {
        for(NSNumber *identity in finished){
            if(s.scrollDeferredEnd==finished[identity])continue;
            if(s.scrollTerminal==finished[identity])s.scrollTerminal=nil;
            if(s.contacts[identity]==finished[identity])[s.contacts removeObjectForKey:identity];
        }
        // A new Pending/Single/Pinch generation belongs to the callback.
        if(ended.count && s.mode==SCFingerDrain)sc_finger_idle_if_empty(s);
    }
}

static NSUInteger sc_input_diag_touch_lines,sc_input_diag_move_lines;
static BOOL sc_input_touch(SCBackingView *view, UITouch *touch, NSUInteger type, UIEvent *uiEvent) {
    if (touch.type != UITouchTypeDirect && touch.type != UITouchTypePencil && touch.type != UITouchTypeIndirectPointer) return NO;
    SCInputState *state=sc_input_backing_state(view);
    if(touch.type==UITouchTypePencil && sc_contact_pencil(view,touch,type,uiEvent))return YES;
    BOOL trace=type==6 ? sc_input_diag_move_lines<8 : sc_input_diag_touch_lines<96;
    NSUInteger line=0;
    if (trace) {
        line=type==6 ? ++sc_input_diag_move_lines : ++sc_input_diag_touch_lines;
        SHIMLOG("input-diag touch-receive line=%lu callback=%lu phase=%ld touch_type=%ld event_type=%ld raw_buttons=%lu pointer_held=%lu direct_held=%d direct_matches=%d window=%d downs=%lu ups=%lu moves=%lu",
                (unsigned long)line,(unsigned long)type,(long)touch.phase,(long)touch.type,(long)uiEvent.type,
                (unsigned long)uiEvent.buttonMask,(unsigned long)state.pointerButtons,state.touchIdentity!=0,
                state.touchIdentity==(uintptr_t)(__bridge void *)touch,state.window!=nil,
                (unsigned long)sc_input_diag_down,(unsigned long)sc_input_diag_up,(unsigned long)sc_input_diag_moves);
    }
    CGPoint point,screenPoint;
    BOOL geometry=sc_input_coordinates(view,[touch locationInView:view],&point,&screenPoint);
    // A captured press must terminate even if its view detached or geometry
    // became unavailable before Ended. Preserve its last accepted coordinates.
    uintptr_t identity=(uintptr_t)(__bridge void *)touch;
    if (!geometry && type==2 && (state.touchIdentity==identity ||
        (touch.type==UITouchTypeIndirectPointer && state.pointerTouches[@(identity)]))) {
        point=state.point; screenPoint=state.screenPoint; geometry=YES;
    }
    BOOL primary=touch.type!=UITouchTypeIndirectPointer || (type==1 ? ((NSUInteger)uiEvent.buttonMask&1)!=0 : (state.pointerTouches[@(identity)].unsignedIntegerValue&1)!=0);
    BOOL handled=NO;
    if (geometry) {
        if (touch.type == UITouchTypeIndirectPointer) {
            handled=sc_input_pointer_touch(state,type,(uintptr_t)(__bridge void *)touch,(NSUInteger)uiEvent.buttonMask,
                                           point,screenPoint,touch.timestamp,(NSInteger)touch.tapCount,(NSUInteger)uiEvent.modifierFlags);
        } else {
            // Real UIKit touch events carry modifiers; nil synthetic events
            // retain the last snapshot instead of inventing a key release.
            NSUInteger flags=uiEvent ? (NSUInteger)uiEvent.modifierFlags : state.modifiers;
            if(type==1)state.sc_traceSource=touch.type==UITouchTypePencil ? 2 : 1;
            handled=sc_input_mouse(state,type,(uintptr_t)(__bridge void *)touch,point,screenPoint,touch.timestamp,(NSInteger)touch.tapCount,flags);
        }
    }
    if (trace) SHIMLOG("input-diag touch-result line=%lu callback=%lu geometry=%d handled=%d pointer_held=%lu direct_held=%d poll_buttons=%lu downs=%lu ups=%lu moves=%lu",
                       (unsigned long)line,(unsigned long)type,geometry,handled,(unsigned long)state.pointerButtons,
                       state.touchIdentity!=0,(unsigned long)[NSEvent pressedMouseButtons],
                       (unsigned long)sc_input_diag_down,(unsigned long)sc_input_diag_up,(unsigned long)sc_input_diag_moves);
    sc_keyboard_game_primary_touch(view,touch,type,handled && primary);
    return handled;
}
static NSSet<UIPress *> *sc_input_presses(SCBackingView *view, NSSet<UIPress *> *presses, BOOL down) {
    if(sc_keyboard_proxy_active(view))return [NSSet set]; // UIKit proxy owns text; do not duplicate bubbled physical keys.
    SCInputState *state=sc_input_backing_state(view);
    NSMutableSet<UIPress *> *unhandled=[NSMutableSet new];
    for (UIPress *press in presses) {
        UIKey *key=press.key;
        if (!key || !sc_input_key(state,down,key.keyCode,(NSUInteger)key.modifierFlags,
                                  key.characters,key.charactersIgnoringModifiers,press.timestamp)) [unhandled addObject:press];
    }
    return unhandled;
}
static void sc_input_install_recognizers(SCBackingView *view, SCInputState *state) {
    UIHoverGestureRecognizer *hover=[[UIHoverGestureRecognizer alloc] initWithTarget:view action:@selector(sc_input_hover:)];
    hover.allowedTouchTypes=@[@(UITouchTypeIndirectPointer),@(UITouchTypePencil)];
    hover.cancelsTouchesInView=NO; hover.delaysTouchesBegan=NO; hover.delaysTouchesEnded=NO;
    [view addGestureRecognizer:hover]; state.hoverRecognizer=hover;
    UIPanGestureRecognizer *scroll=[[UIPanGestureRecognizer alloc] initWithTarget:view action:@selector(sc_input_scroll:)];
    scroll.allowedTouchTypes=@[]; // Crucial: scroll recognition must never cancel a finger/button drag.
    scroll.allowedScrollTypesMask=UIScrollTypeMaskAll;
    scroll.cancelsTouchesInView=NO; scroll.delaysTouchesBegan=NO; scroll.delaysTouchesEnded=NO;
    [view addGestureRecognizer:scroll]; state.scrollRecognizer=scroll;
    UIPinchGestureRecognizer *pinch=[[UIPinchGestureRecognizer alloc]initWithTarget:view action:@selector(sc_indirect_pinch:)];
    UIRotationGestureRecognizer *rotation=[[UIRotationGestureRecognizer alloc]initWithTarget:view action:@selector(sc_indirect_rotate:)];
    for(UIGestureRecognizer *recognizer in @[pinch,rotation]){
        recognizer.delegate=(id<UIGestureRecognizerDelegate>)view;
        recognizer.allowedTouchTypes=@[];
        recognizer.cancelsTouchesInView=NO;recognizer.delaysTouchesBegan=NO;recognizer.delaysTouchesEnded=NO;
        [view addGestureRecognizer:recognizer];
    }
    state.sc_indirectPinch=pinch;state.sc_indirectRotation=rotation;
}
// Keep one concrete didMoveToWindow implementation. A category override would
// replace the class implementation, and super would skip its geometry work.
static void sc_input_backing_did_move(SCBackingView *view) {
    (void)sc_input_backing_state(view);
    sc_keyboard_profile_attach(view);
    sc_keyboard_restore_backing(view);
}
@implementation SCBackingView (SCInput)
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveEvent:(UIEvent *)event {
    SCInputState *state=objc_getAssociatedObject(self,&sc_input_state_key);
    return (recognizer==state.sc_indirectPinch || recognizer==state.sc_indirectRotation) && event.type==UIEventTypeTransform;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    SCInputState *state=objc_getAssociatedObject(self,&sc_input_state_key);
    return (recognizer==state.sc_indirectPinch && other==state.sc_indirectRotation) ||
        (recognizer==state.sc_indirectRotation && other==state.sc_indirectPinch);
}
- (void)sc_indirect_pinch:(UIPinchGestureRecognizer *)recognizer {
    sc_indirect_transform_update(sc_input_backing_state(self),1,recognizer.state,recognizer.scale,(NSUInteger)recognizer.modifierFlags);
}
- (void)sc_indirect_rotate:(UIRotationGestureRecognizer *)recognizer {
    sc_indirect_transform_update(sc_input_backing_state(self),2,recognizer.state,recognizer.rotation,(NSUInteger)recognizer.modifierFlags);
}
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)sc_input_hover:(UIHoverGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan && recognizer.state != UIGestureRecognizerStateChanged) return;
    SCInputState *state=sc_input_backing_state(self);
    if (state.pointerButtons || state.touchIdentity) return; // Hover pauses while any button is held.
    CGPoint point,screenPoint;
    if (sc_input_coordinates(self,[recognizer locationInView:self],&point,&screenPoint))
        sc_input_pointer(state,0,point,screenPoint,NSProcessInfo.processInfo.systemUptime,0,(NSUInteger)recognizer.modifierFlags,YES,NO);
}
- (void)sc_input_scroll:(UIPanGestureRecognizer *)recognizer {
    SCInputState *state=sc_input_backing_state(self);
    NSInteger scrollPhase=recognizer.state;
    if(sc_indirect_transform_active(state) || (state.sc_scrollSuppressed && scrollPhase!=UIGestureRecognizerStateBegan)){
        [recognizer setTranslation:CGPointZero inView:self];state.scrollTranslation=CGPointZero;
        state.sc_scrollSuppressed=scrollPhase==UIGestureRecognizerStateBegan || scrollPhase==UIGestureRecognizerStateChanged;
        return; // Drain suppressed scrolls; never introduce an orphan Changed after transform End.
    }
    state.sc_scrollSuppressed=NO;
    CGPoint localPoint=[recognizer locationInView:self],point,screenPoint;
    if(!sc_input_coordinates(self,localPoint,&point,&screenPoint) ||
       !isfinite(point.x) || !isfinite(point.y) || !isfinite(screenPoint.x) || !isfinite(screenPoint.y)){
        [recognizer setTranslation:CGPointZero inView:self];state.scrollTranslation=CGPointZero;
        state.sc_scrollSuppressed=scrollPhase==UIGestureRecognizerStateBegan || scrollPhase==UIGestureRecognizerStateChanged;
        return; // A failed Begin cannot become an orphan Changed when geometry returns.
    }
    CGPoint translation=[recognizer translationInView:self];
    CGPoint delta=CGPointMake(translation.x-state.scrollTranslation.x,translation.y-state.scrollTranslation.y);
    state.scrollTranslation=translation;
    NSUInteger phase=0;
    switch (recognizer.state) {
        case UIGestureRecognizerStateBegan: phase=1; break; // NSEventPhaseBegan
        case UIGestureRecognizerStateChanged: phase=4; break;
        case UIGestureRecognizerStateEnded: phase=8; break;
        case UIGestureRecognizerStateCancelled: phase=16; break;
        default:return;
    }
    if(!sc_input_scroll(state,delta,localPoint,phase,NSProcessInfo.processInfo.systemUptime,(NSUInteger)recognizer.modifierFlags)){
        [recognizer setTranslation:CGPointZero inView:self];state.scrollTranslation=CGPointZero;
        state.sc_scrollSuppressed=phase==1 || phase==4;
        return; // Rejected activation/lifecycle cannot resume as an orphan Changed.
    }
    if (phase == 8 || phase == 16) state.scrollTranslation=CGPointZero;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    sc_keyboard_restore_backing(self);
    UITouch *first=nil; BOOL handled=sc_finger_touches(self,touches,1,event);
    for (UITouch *touch in touches) {
        if (touch.type == UITouchTypeIndirectPointer) { if (sc_input_touch(self,touch,1,event)) handled=YES; }
        else if (touch.type == UITouchTypePencil) {
            // Prefer Pencil when both new contacts arrive together; an already
            // captured contact still wins through the core identity check.
            if (!first || (touch.type==UITouchTypePencil && first.type!=UITouchTypePencil) ||
                (touch.type==first.type && touch.timestamp<first.timestamp)) first=touch;
        }
    }
    if (first && sc_input_touch(self,first,1,event)) handled=YES;
    if (!handled) [super touchesBegan:touches withEvent:event];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    BOOL handled=sc_finger_touches(self,touches,6,event);
    for (UITouch *touch in touches) if (touch.type!=UITouchTypeDirect && sc_input_touch(self,touch,6,event)) handled=YES;
    if (!handled) [super touchesMoved:touches withEvent:event];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    BOOL handled=sc_finger_touches(self,touches,2,event);
    for (UITouch *touch in touches) if (touch.type!=UITouchTypeDirect && sc_input_touch(self,touch,2,event)) handled=YES;
    if (!handled) [super touchesEnded:touches withEvent:event];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)sc_finger_touches(self,touches,0,event);
    static NSUInteger cancellationLines;
    SCInputState *state=sc_input_backing_state(self);
    BOOL trace=cancellationLines<16;
    if (trace) {
        cancellationLines++;
        SHIMLOG("input-diag touch-cancel line=%lu count=%lu raw_buttons=%lu pointer_held=%lu direct_held=%d downs=%lu ups=%lu",
                (unsigned long)cancellationLines,(unsigned long)touches.count,(unsigned long)event.buttonMask,
                (unsigned long)state.pointerButtons,state.touchIdentity!=0,(unsigned long)sc_input_diag_down,(unsigned long)sc_input_diag_up);
    }
    for (UITouch *touch in touches) {
        if(touch.type==UITouchTypeDirect)continue;
        uintptr_t identity=(uintptr_t)(__bridge void *)touch;
        BOOL pending=NO;
        for(SCContactPreparation *p in state.sc_contactQueue)if(p.origin.identity==identity){pending=YES;break;}
        if (pending || state.touchIdentity==identity)
            sc_input_cancel(state); // Preserve captured-contact cancellation/cursor reset.
        else if (touch.type==UITouchTypeIndirectPointer && state.pointerTouches[@(identity)]) {
            if (state.pointerTouches.count==1 && state.pointerTouches[@(identity)].unsignedIntegerValue==state.pointerButtons)
                sc_input_cancel(state); // Final captured sequence retains existing focus/cursor cleanup.
            else sc_input_pointer_touch(state,2,identity,0,state.point,state.screenPoint,touch.timestamp,state.clicks,(NSUInteger)event.modifierFlags);
        }
    }
    if (trace) SHIMLOG("input-diag touch-cancel-return line=%lu pointer_held=%lu direct_held=%d poll_buttons=%lu downs=%lu ups=%lu",
                       (unsigned long)cancellationLines,(unsigned long)state.pointerButtons,state.touchIdentity!=0,
                       (unsigned long)[NSEvent pressedMouseButtons],(unsigned long)sc_input_diag_down,(unsigned long)sc_input_diag_up);
    [super touchesCancelled:touches withEvent:event];
}
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSSet<UIPress *> *unhandled=sc_input_presses(self,presses,YES);
    if (unhandled.count) [super pressesBegan:unhandled withEvent:event];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSSet<UIPress *> *unhandled=sc_input_presses(self,presses,NO);
    if (unhandled.count) [super pressesEnded:unhandled withEvent:event];
}
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    sc_input_cancel(sc_input_backing_state(self));
    [super pressesCancelled:presses withEvent:event];
}
@end

// The UIKit app delegate that hosts the game. Phase 2: it proves we reached the UIKit launch and then
// hands off to the game's NSApplicationDelegate (applicationDidFinishLaunching:). Phase 3 refines the handoff.
// ASTRA-036 init-failure status snapshot: READ-ONLY, UUID-guarded, safe (vm_read_overwrite, never a raw deref). The
// engine copies its init-failure record to owner+0x48 (errorCode, +0x4c stageID, +0x50 serviceHash, +0x54 extra); owner ptr is
// a global at unslid VA 0x102a691f8 (set at Main+0x14d7568). We read it only on the proven main build, off the main
// thread, bounded (6s/12s) and only while the game's didFinishLaunching is still running -> surfaces the real init-failer
// before the 18s watchdog, without touching engine memory writably or inferring success/failure.
#define SC_OWNER_OFF 0x2a691f8ULL   /* owner-global VA 0x102a691f8 - main base 0x100000000 */
static const uint8_t SC_MAIN_UUID[16] = {0x7e,0xb2,0x54,0x78,0xee,0xf2,0x3a,0x1d,0x94,0x69,0xbf,0xa4,0xa6,0xcb,0x31,0x76};
static _Atomic int g_launch_in_progress = 0;
static int sc_main_uuid_ok(const struct mach_header *h) {
    if (!h) return 0;
    const struct mach_header_64 *h64 = (const struct mach_header_64 *)h;
    if (h64->magic != MH_MAGIC_64 || h64->cputype != CPU_TYPE_ARM64) return 0;
    if ((uintptr_t)h > UINTPTR_MAX - sizeof(*h64) - h64->sizeofcmds) return 0;        // header+cmds overflow -> fail closed
    if (h64->sizeofcmds < sizeof(struct load_command) || h64->ncmds > h64->sizeofcmds / sizeof(struct load_command)) return 0;
    const uint8_t *p = (const uint8_t *)(h64 + 1);
    uint32_t remaining = h64->sizeofcmds;
    for (uint32_t i = 0; i < h64->ncmds; i++) {
        if (remaining < sizeof(struct load_command)) return 0;
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < sizeof(struct load_command) || lc->cmdsize > remaining) return 0;
        if (lc->cmd == LC_UUID) {
            if (lc->cmdsize < sizeof(struct uuid_command)) return 0;
            return memcmp(((const struct uuid_command *)lc)->uuid, SC_MAIN_UUID, 16) == 0;
        }
        p += lc->cmdsize; remaining -= lc->cmdsize;
    }
    return 0;
}
// <mach/mach_vm.h> is #error-unsupported in the iOS SDK; use vm_read_overwrite, which on arm64 is a 64-bit path
// (vm_address_t/vm_size_t are 64-bit, asserted below). Read-only self memory: KERN error, never SIGSEGV (ASTRA-040).
_Static_assert(sizeof(vm_address_t) == 8 && sizeof(vm_size_t) == 8, "vm_read_overwrite needs 64-bit vm types on this target");
static kern_return_t sc_safe_read(uint64_t addr, void *buf, size_t n) {
    if (!addr || !buf || n == 0 || addr + n < addr) return KERN_INVALID_ARGUMENT;   // reject NULL/size0/overflow
    vm_size_t got = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr, (vm_size_t)n, (vm_address_t)(uintptr_t)buf, &got);
    if (kr != KERN_SUCCESS) return kr;
    return (got == (vm_size_t)n) ? KERN_SUCCESS : KERN_FAILURE;
}
// No game calls or writes. Offset use is gated by the exact main UUID, exact
// Objective-C class/IMP identity, named runtime ivar types, and canvas vtable.
static uintptr_t sc_input_trace_main_offset(uintptr_t caller) {
    const struct mach_header *h=_dyld_get_image_header(0);uintptr_t base=(uintptr_t)h;
    return caller>=base && caller-base<0x26f0000 && sc_main_uuid_ok(h) ? caller-base : 0;
}
static BOOL sc_input_trace_read(uintptr_t address,void *out,size_t length) {
    return address>=4096 && length<=UINTPTR_MAX-address && sc_safe_read(address,out,length)==KERN_SUCCESS;
}
static BOOL sc_input_trace_ivar(Class cls,const char *name,const char *type,size_t size,ptrdiff_t *offset) {
    Ivar ivar=class_getInstanceVariable(cls,name);
    if(!ivar || strcmp(ivar_getTypeEncoding(ivar),type))return NO;
    ptrdiff_t o=ivar_getOffset(ivar);size_t instance=class_getInstanceSize(cls);
    if(o<0 || (size_t)o>instance || size>instance-(size_t)o)return NO;
    *offset=o;return YES;
}
// Read-only exact CAS position observation, never a target call or write.
static void sc_input_trace_cas(SCInputNativeTrace *n) {
    const struct mach_header *h=_dyld_get_image_header(0);uintptr_t base=(uintptr_t)h;
    n->casReason=2;
    if(!base || !sc_main_uuid_ok(h))return;
    uintptr_t owner=0,ownerTable=0,service=0,serviceTable=0,slot=0;
    n->casReason=3;
    if(!sc_input_trace_read(base+0x2a63b08,&owner,8) || !owner || (owner&7) ||
       !sc_input_trace_read(owner,&ownerTable,8) || ownerTable!=base+0x28dd6c8 ||
       !sc_input_trace_read(ownerTable+0x290,&slot,8) || slot!=base+0x108b90c)return;
    n->casReason=4;
    if(!sc_input_trace_read(owner+0x1d0,&service,8) || !service || (service&7) ||
       !sc_input_trace_read(service,&serviceTable,8) || serviceTable!=base+0x28db378)return;
    static const uintptr_t offsets[]={0x3a0,0x3a8,0x3b0,0x798};
    static const uintptr_t targets[]={0x1044514,0x10448e0,0x1044cb8,0x105d774};
    n->casReason=5;
    for(size_t i=0;i<4;i++)if(!sc_input_trace_read(serviceTable+offsets[i],&slot,8)||slot!=base+targets[i])return;
    // Exact field-width/layout evidence: q1 current/start stores, uint32 mask
    // load, and the shared uint32 disabled gate. No transient constructor vptr.
    static const unsigned char downStores[]={0x61,0x7e,0x82,0x3d,0x61,0x7a,0x82,0x3d};
    static const unsigned char moveStore[]={0x61,0x7e,0x82,0x3d};
    static const unsigned char upStore[]={0x61,0x7e,0x82,0x3d};
    static const unsigned char maskLoad[]={0x68,0x02,0x4a,0xb9};
    static const unsigned char disabledLoad[]={0x08,0xac,0x49,0xb9};
    unsigned char observed[8];
    n->casReason=6;
    if(!sc_input_trace_read(base+0x1044578,observed,8)||memcmp(observed,downStores,8)||
       !sc_input_trace_read(base+0x1044d0c,observed,4)||memcmp(observed,moveStore,4)||
       !sc_input_trace_read(base+0x1044920,observed,4)||memcmp(observed,upStore,4)||
       !sc_input_trace_read(base+0x1044d58,observed,4)||memcmp(observed,maskLoad,4)||
       !sc_input_trace_read(base+0x105d774,observed,4)||memcmp(observed,disabledLoad,4))return;
    float current[2]={0},start[2]={0};uint32_t mask=0,disabled=0;
    n->casReason=7;
    if(!sc_input_trace_read(service+0x9f0,current,sizeof current)||
       !sc_input_trace_read(service+0x9e0,start,sizeof start)||
       !sc_input_trace_read(service+0xa00,&mask,4)||
       !sc_input_trace_read(service+0x9ac,&disabled,4))return;
    uintptr_t checkOwner=0,checkOwnerTable=0,checkService=0,checkServiceTable=0;
    n->casReason=8;
    if(!sc_input_trace_read(base+0x2a63b08,&checkOwner,8)||checkOwner!=owner||
       !sc_input_trace_read(owner,&checkOwnerTable,8)||checkOwnerTable!=ownerTable||
       !sc_input_trace_read(owner+0x1d0,&checkService,8)||checkService!=service||
       !sc_input_trace_read(service,&checkServiceTable,8)||checkServiceTable!=serviceTable)return;
    n->casCurrentX=current[0];n->casCurrentY=current[1];n->casStartX=start[0];n->casStartY=start[1];
    n->casMask=mask;n->casDisabled=disabled;n->casReason=0;
}

static SCInputNativeTrace sc_input_trace_native(NSWindow *window) {
    SCInputNativeTrace n={0};n.reason=1;n.casReason=1;
    if(!window)return n;
    const struct mach_header *h=_dyld_get_image_header(0);uintptr_t base=(uintptr_t)h;
    if(!base || !sc_main_uuid_ok(h)){n.reason=2;return n;}
    Class cls=NSClassFromString(@"Sims4Window");
    if(!cls || object_getClass(window)!=cls ||
       (uintptr_t)class_getMethodImplementation(cls,@selector(mouseMoved:))!=base+0x1470b98 ||
       (uintptr_t)class_getMethodImplementation(cls,@selector(lockCursor:))!=base+0x147164c){n.reason=3;return n;}
    ptrdiff_t canvasOffset=0,lockedOffset=0,correctionOffset=0;
    if(!sc_input_trace_ivar(cls,"mpCanvas","^v",8,&canvasOffset) ||
       !sc_input_trace_ivar(cls,"mbLockCursor","B",1,&lockedOffset) ||
       !sc_input_trace_ivar(cls,"mMouseDeltaAdjust","{CGPoint=\"x\"d\"y\"d}",sizeof(CGPoint),&correctionOffset)){n.reason=4;return n;}
    uintptr_t object=(uintptr_t)(__bridge void *)window,canvas=0,table=0,slots[3]={0};
    if(!sc_input_trace_read(object+(uintptr_t)lockedOffset,&n.locked,1) ||
       !sc_input_trace_read(object+(uintptr_t)correctionOffset,&n.correction,sizeof n.correction) ||
       !sc_input_trace_read(object+(uintptr_t)canvasOffset,&canvas,8)){n.reason=5;return n;}
    n.windowKnown=YES;
    if(!canvas || (canvas&7) || !sc_input_trace_read(canvas,&table,8) || table!=base+0x28ed7b0 ||
       !sc_input_trace_read(table+0x298,slots,sizeof slots) || slots[0]!=base+0x12c48cc ||
       slots[1]!=base+0x12c4c1c || slots[2]!=base+0x12c4ec8){n.reason=6;return n;}
    int64_t reference[2]={0};float press[2]={0};
    if(!sc_input_trace_read(canvas+0x68,reference,sizeof reference) ||
       !sc_input_trace_read(canvas+0x78,&n.relative,1) ||
       !sc_input_trace_read(canvas+0x94,&n.buttons,4) ||
       !sc_input_trace_read(canvas+0x98,press,sizeof press) ||
       !sc_input_trace_read(canvas+0xd7,&n.relativeEnabled,1)){n.reason=5;return n;}
    uintptr_t verifyCanvas=0,verifyTable=0;uint8_t verifyLocked=0;
    if(!sc_input_trace_read(object+(uintptr_t)canvasOffset,&verifyCanvas,8) || verifyCanvas!=canvas ||
       !sc_input_trace_read(canvas,&verifyTable,8) || verifyTable!=table ||
       !sc_input_trace_read(object+(uintptr_t)lockedOffset,&verifyLocked,1) || verifyLocked!=n.locked ||
       object_getClass(window)!=cls){n.reason=7;return n;}
    n.referenceX=reference[0];n.referenceY=reference[1];n.pressX=press[0];n.pressY=press[1];
    n.canvasKnown=YES;n.reason=0;sc_input_trace_cas(&n);return n;
}

// Passive v1.20 proposal. Public UIKit/layer getters and UUID-guarded safe reads
// only. No drawable acquisition, geometry setter, target call or input mutation.
static BOOL sc_fullscreen_geometry_observe(NSWindow *window,const char *stage,unsigned sample) {
    int savedErrno=errno;
    @try {
    if(!NSThread.isMainThread || !window ||
       UIApplication.sharedApplication.applicationState!=UIApplicationStateActive)return NO;
    Class windowClass=NSClassFromString(@"Sims4Window");
    Class viewClass=NSClassFromString(@"Sims4View");
    if(!windowClass || !viewClass || object_getClass(window)!=windowClass)return NO;
    // Every shim getter below must still be inherited, never a native override.
    for(NSString *name in @[@"uiwindow",@"contentView",@"frame"]){
        SEL selector=NSSelectorFromString(name);
        if(class_getMethodImplementation(windowClass,selector)!=
           class_getMethodImplementation(NSWindow.class,selector))return NO;
    }
    NSView *content=window.contentView;
    if(!content || object_getClass(content)!=viewClass)return NO;
    for(NSString *name in @[@"uiview",@"gameLayer",@"frame",@"bounds"]){
        SEL selector=NSSelectorFromString(name);
        if(class_getMethodImplementation(viewClass,selector)!=
           class_getMethodImplementation(NSView.class,selector))return NO;
    }
    UIWindow *uiwindow=window.uiwindow;
    UIView *backing=content.uiview;
    SCGameViewController *controller=(SCGameViewController *)uiwindow.rootViewController;
    if(!uiwindow || !uiwindow.isKeyWindow || uiwindow.hidden ||
       object_getClass(controller)!=SCGameViewController.class ||
       controller.gameContentView!=content || !controller.isViewLoaded)return NO;
    UIView *root=controller.view;
    CALayer *hosted=content.gameLayer;
    if(![backing isKindOfClass:SCBackingView.class] || backing.window!=uiwindow ||
       backing.superview!=root || root.window!=uiwindow || root.hidden || backing.hidden ||
       sc_input_game_window(uiwindow)!=window ||
       (uiwindow.windowScene && uiwindow.windowScene.activationState!=UISceneActivationStateForegroundActive) ||
       ![hosted isKindOfClass:CAMetalLayer.class] || hosted.hidden || hosted.superlayer!=backing.layer)return NO;
    CAMetalLayer *metal=(CAMetalLayer *)hosted;
    UIScreen *screen=uiwindow.screen;
    if(!screen)return NO;
    // Strong locals retain the current object chain for these public reads.
    CGRect windowFrame=window.frame,uiFrame=uiwindow.frame,uiBounds=uiwindow.bounds;
    CGRect rootFrame=root.frame,rootBounds=root.bounds;
    CGRect contentFrame=content.frame,contentBounds=content.bounds;
    CGRect backingFrame=backing.frame,backingBounds=backing.bounds;
    CGRect layerFrame=metal.frame,layerBounds=metal.bounds,contentsRect=metal.contentsRect;
    CGSize drawable=metal.drawableSize;
    NSString *gravity=metal.contentsGravity;
    CATransform3D layerTransform=metal.transform,sublayerTransform=backing.layer.sublayerTransform;
    CGAffineTransform uiTransform=uiwindow.transform,rootTransform=root.transform,backingTransform=backing.transform;
    CGRect logical=screen.bounds,native=screen.nativeBounds;
    CGFloat scale=screen.scale,nativeScale=screen.nativeScale,layerScale=metal.contentsScale;
    UIEdgeInsets insets=root.safeAreaInsets;

    // Reason:0 stable valid,1 UUID,2 native class/IMP,3 ivar,4 chain/slots,
    // 5 payload read,6 changed chain/payload. Never expose target addresses.
    unsigned reason=1;int32_t dims[8]={0};uint8_t transformed=0;float affine[4]={0};
    const struct mach_header *header=_dyld_get_image_header(0);uintptr_t base=(uintptr_t)header;
    if(base && sc_main_uuid_ok(header)){
        reason=2;
        if((uintptr_t)class_getMethodImplementation(windowClass,@selector(mouseMoved:))==base+0x1470b98 &&
           (uintptr_t)class_getMethodImplementation(windowClass,@selector(lockCursor:))==base+0x147164c){
            ptrdiff_t offset=0;reason=3;
            if(sc_input_trace_ivar(windowClass,"mpCanvas","^v",8,&offset)){
                uintptr_t object=(uintptr_t)(__bridge void *)window,canvas=0,table=0,slots[3]={0};reason=4;
                if(sc_input_trace_read(object+(uintptr_t)offset,&canvas,8) && canvas && !(canvas&7) &&
                   sc_input_trace_read(canvas,&table,8) && table==base+0x28ed7b0 &&
                   sc_input_trace_read(table+0x178,slots,sizeof slots) &&
                   slots[0]==base+0x12c3a90 && slots[1]==base+0x12c3a9c && slots[2]==base+0x12c3abc){
                    reason=5;
                    if(sc_input_trace_read(canvas+0xb4,dims,sizeof dims) &&
                       sc_input_trace_read(canvas+0xd4,&transformed,1) && transformed<=1 &&
                       sc_input_trace_read(canvas+0xe0,affine,sizeof affine)){
                        uintptr_t verifyCanvas=0,verifyTable=0;int32_t verifyDims[8]={0};
                        uint8_t verifyTransformed=0;float verifyAffine[4]={0};reason=6;
                        if(sc_input_trace_read(object+(uintptr_t)offset,&verifyCanvas,8) && verifyCanvas==canvas &&
                           sc_input_trace_read(canvas,&verifyTable,8) && verifyTable==table &&
                           sc_input_trace_read(canvas+0xb4,verifyDims,sizeof verifyDims) && !memcmp(dims,verifyDims,sizeof dims) &&
                           sc_input_trace_read(canvas+0xd4,&verifyTransformed,1) && verifyTransformed==transformed &&
                           sc_input_trace_read(canvas+0xe0,verifyAffine,sizeof verifyAffine) && !memcmp(affine,verifyAffine,sizeof affine) &&
                           object_getClass(window)==windowClass)reason=0;
                    }
                }
            }
        }
    }
    // Refuse a replaced/hidden presentation chain; property values are still a
    // passive snapshot, not an atomic engine resize transaction.
    if(window.uiwindow!=uiwindow || window.contentView!=content || content.uiview!=backing ||
       content.gameLayer!=hosted || controller.gameContentView!=content ||
       backing.window!=uiwindow || hosted.superlayer!=backing.layer ||
       !uiwindow.isKeyWindow || uiwindow.hidden || backing.hidden || hosted.hidden ||
       UIApplication.sharedApplication.applicationState!=UIApplicationStateActive)return NO;
    SHIMLOG("fullscreen-geometry stage=%{public}s sample=%u frame=%{public}@ ui-frame=%{public}@ ui-bounds=%{public}@ root-frame=%{public}@ root-bounds=%{public}@",
        stage,sample,NSStringFromCGRect(windowFrame),NSStringFromCGRect(uiFrame),NSStringFromCGRect(uiBounds),NSStringFromCGRect(rootFrame),NSStringFromCGRect(rootBounds));
    SHIMLOG("fullscreen-content stage=%{public}s sample=%u frame=%{public}@ bounds=%{public}@ backing-frame=%{public}@ backing-bounds=%{public}@ safe=%.1f,%.1f,%.1f,%.1f",
        stage,sample,NSStringFromCGRect(contentFrame),NSStringFromCGRect(contentBounds),NSStringFromCGRect(backingFrame),NSStringFromCGRect(backingBounds),
        (double)insets.top,(double)insets.left,(double)insets.bottom,(double)insets.right);
    SHIMLOG("fullscreen-layer stage=%{public}s sample=%u frame=%{public}@ bounds=%{public}@ drawable=%.1fx%.1f scale=%.3f gravity=%{public}@ rect=%{public}@",
        stage,sample,NSStringFromCGRect(layerFrame),NSStringFromCGRect(layerBounds),(double)drawable.width,(double)drawable.height,
        (double)layerScale,gravity,NSStringFromCGRect(contentsRect));
    SHIMLOG("fullscreen-display stage=%{public}s sample=%u logical=%{public}@ native=%{public}@ scale=%.3f native-scale=%.3f view-scale=%.3f",
        stage,sample,NSStringFromCGRect(logical),NSStringFromCGRect(native),(double)scale,(double)nativeScale,(double)backing.contentScaleFactor);
    SHIMLOG("fullscreen-view-transform stage=%{public}s sample=%u window=%{public}@ root=%{public}@ backing=%{public}@",
        stage,sample,NSStringFromCGAffineTransform(uiTransform),NSStringFromCGAffineTransform(rootTransform),NSStringFromCGAffineTransform(backingTransform));
    SHIMLOG("fullscreen-layer-transform stage=%{public}s sample=%u matrix=%.5g,%.5g,%.5g,%.5g/%.5g,%.5g,%.5g,%.5g/%.5g,%.5g,%.5g,%.5g/%.5g,%.5g,%.5g,%.5g",
        stage,sample,layerTransform.m11,layerTransform.m12,layerTransform.m13,layerTransform.m14,
        layerTransform.m21,layerTransform.m22,layerTransform.m23,layerTransform.m24,
        layerTransform.m31,layerTransform.m32,layerTransform.m33,layerTransform.m34,
        layerTransform.m41,layerTransform.m42,layerTransform.m43,layerTransform.m44);
    SHIMLOG("fullscreen-host-transform stage=%{public}s sample=%u matrix=%.5g,%.5g,%.5g,%.5g/%.5g,%.5g,%.5g,%.5g/%.5g,%.5g,%.5g,%.5g/%.5g,%.5g,%.5g,%.5g",
        stage,sample,sublayerTransform.m11,sublayerTransform.m12,sublayerTransform.m13,sublayerTransform.m14,
        sublayerTransform.m21,sublayerTransform.m22,sublayerTransform.m23,sublayerTransform.m24,
        sublayerTransform.m31,sublayerTransform.m32,sublayerTransform.m33,sublayerTransform.m34,
        sublayerTransform.m41,sublayerTransform.m42,sublayerTransform.m43,sublayerTransform.m44);
    if(!reason)SHIMLOG("fullscreen-canvas stage=%{public}s sample=%u valid=1 backend=%d,%d viewport=%d,%d,%d,%d virtual=%d,%d transformed=%u scale=%.7g,%.7g translation=%.7g,%.7g",
        stage,sample,dims[0],dims[1],dims[2],dims[3],dims[4],dims[5],dims[6],dims[7],transformed,
        (double)affine[0],(double)affine[1],(double)affine[2],(double)affine[3]);
    else SHIMLOG("fullscreen-canvas stage=%{public}s sample=%u valid=0 reason=%u",stage,sample,reason);
    return YES;
    } @catch(__unused NSException *exception) {
        return NO;
    } @finally {
        errno=savedErrno;
    }
}

static void sc_fullscreen_geometry_schedule(void) {
    if(!NSThread.isMainThread)return;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        // Three one-shot attempts per process. Inactive/absent game windows are
        // skipped without retry; no timer or frame callback is installed.
        const unsigned delays[3]={1,5,15};
        for(unsigned i=0;i<3;i++){
            unsigned delay=delays[i],sample=i+1;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)delay*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                for(NSWindow *window in sc_all_windows())
                    if(sc_fullscreen_geometry_observe(window,"delayed-active",sample))break;
            });
        }
    });
}

static BOOL sc_profile_is_validated_shadow(uintptr_t vptr);
static unsigned sc_profile_adapter_install_origin(void);
// Read-only v1.6 frontend observations, six samples; include after SHIMLOG,
// sc_main_uuid_ok and sc_safe_read. No target calls, writes or account reads.
typedef struct {
    unsigned reason;
    unsigned profileOrigin;
    BOOL sdkValid, rootValid, menuValid, tasksValid, casValid;
    int32_t sdkState;
    uint8_t flag217, flag218, requestOnline, sdkStatus;
    uint32_t currentState, nextState, inhibit, tasksTotal, tasksCompleted, proxyCount;
    uint8_t enabled, tickEnabled, menu18, menu19, menu1a, casFlags;
    BOOL pending, child, casInitialized, casVtableOK, casProxy, casProxyTypeOK;
    BOOL casRunning, casCreator, casStarted;
} SCOfflineFrontendSnapshot;
static _Atomic unsigned sc_offline_frontend_main_heartbeat;
static BOOL sc_offline_frontend_read(uint64_t address, void *out, size_t size) {
    return address>=4096 && size<=UINT64_MAX-address &&
        sc_safe_read(address,out,size)==KERN_SUCCESS;
}
static BOOL sc_offline_frontend_pointer(uint64_t address, uint64_t *out) {
    return sc_offline_frontend_read(address,out,sizeof *out) &&
        (!*out || (*out>=4096 && !(*out&7) && *out<=UINT64_MAX-0x300));
}
static SCOfflineFrontendSnapshot sc_offline_frontend_capture(void) {
    SCOfflineFrontendSnapshot v={0};
    const struct mach_header *header=_dyld_get_image_header(0);
    uint64_t base=(uint64_t)(uintptr_t)header;
    if (!base || base>UINT64_MAX-0x2a70818ULL) {v.reason=1;return v;}
    if (!sc_main_uuid_ok(header)) {v.reason=2;return v;}
    // Exact retained local initializer plus the chosen native AppConfig offline
    // branch. Change these guards only together with a reviewed Main patchset.
    static const uint8_t initExpected[12]={0x1f,0xa8,0x00,0xb9,0x20,0x00,0x80,0x52,0xc0,0x03,0x5f,0xd6};
    static const uint8_t configExpected[4]={0x1f,0x20,0x03,0xd5};
    static const uint8_t getterExpected[8]={0x00,0x10,0x40,0xb9,0xc0,0x03,0x5f,0xd6};
    uint8_t init[12],config[4],getter[8];
    if (!sc_offline_frontend_read(base+0x12d44a8,init,sizeof init) || memcmp(init,initExpected,sizeof init) ||
        !sc_offline_frontend_read(base+0x12642b0,config,sizeof config) || memcmp(config,configExpected,sizeof config) ||
        !sc_offline_frontend_read(base+0x1c0d08,getter,sizeof getter) || memcmp(getter,getterExpected,sizeof getter)) {v.reason=3;return v;}
    v.profileOrigin=sc_profile_adapter_install_origin();
    uint64_t object=base+0x29fa2f8,table=0;
    if (sc_offline_frontend_read(object,&table,8) && (table==base+0x28ee000 || sc_profile_is_validated_shadow((uintptr_t)table))) {
        uint8_t flags[5];
        if (sc_offline_frontend_read(object+0xa8,&v.sdkState,4) && sc_offline_frontend_read(object+0xc5,flags,sizeof flags)) {
            v.sdkValid=YES;v.flag217=flags[0];v.flag218=flags[1];v.requestOnline=flags[2];v.sdkStatus=flags[4];
        }
    }
    uint64_t machine=0,state=0,pending=0,child=0,verifyState=0,verifyMachine=0;
    uint32_t verifyCurrent=0;
    if (sc_offline_frontend_pointer(base+0x2a707c8,&machine) && machine &&
        sc_offline_frontend_read(machine+0x10,&v.currentState,4) && sc_offline_frontend_read(machine+0x14,&v.nextState,4) &&
        sc_offline_frontend_pointer(machine+0x18,&state) && sc_offline_frontend_pointer(machine+0x20,&pending) &&
        sc_offline_frontend_pointer(machine+0x38,&child) && sc_offline_frontend_read(machine+0x40,&v.enabled,1) &&
        sc_offline_frontend_read(machine+0x41,&v.tickEnabled,1) && sc_offline_frontend_read(machine+0x44,&v.inhibit,4)) {
        v.rootValid=YES;v.pending=pending!=0;v.child=child!=0;
        if (v.currentState==0xdd4141d5 && state && sc_offline_frontend_read(state,&table,8) && table==base+0x28e8600) {
            uint8_t flags[3];
            if (sc_offline_frontend_read(state+0x18,flags,sizeof flags)) {v.menuValid=YES;v.menu18=flags[0];v.menu19=flags[1];v.menu1a=flags[2];}
        }
        // A transition during this utility-queue snapshot invalidates the root
        // subrecord; never present mixed old/new state flags as one observation.
        if (!sc_offline_frontend_pointer(base+0x2a707c8,&verifyMachine) || verifyMachine!=machine ||
            !sc_offline_frontend_read(machine+0x10,&verifyCurrent,4) || verifyCurrent!=v.currentState ||
            !sc_offline_frontend_pointer(machine+0x18,&verifyState) || verifyState!=state) {v.rootValid=NO;v.menuValid=NO;}
    }
    uint64_t manager=0,begin=0,end=0;
    if (sc_offline_frontend_pointer(base+0x2a6abc8,&manager) && manager &&
        sc_offline_frontend_read(manager,&table,8) && table==base+0x28f5c58 &&
        sc_offline_frontend_pointer(manager+0x30,&begin) && sc_offline_frontend_pointer(manager+0x38,&end) &&
        sc_offline_frontend_read(manager+0x48,&v.tasksCompleted,4) && end>=begin && !((end-begin)&15) &&
        (end-begin)/16<=4096 && v.tasksCompleted<=4096) {v.tasksTotal=(uint32_t)((end-begin)/16);v.tasksValid=YES;}
    uint8_t initialized=0,creator=0,running=0,started=0;
    object=base+0x29f6070;
    if (sc_offline_frontend_read(base+0x29f6008,&initialized,1)) {
        v.casInitialized=(initialized&1)!=0;
        if (!v.casInitialized) v.casValid=YES;
        else if (sc_offline_frontend_read(object,&table,8) && table==base+0x28e7928) {
            v.casVtableOK=YES;uint64_t proxy=0;
            if (sc_offline_frontend_pointer(object+0xb0,&proxy) &&
                sc_offline_frontend_read(object+0x178,&running,1) && sc_offline_frontend_read(object+0x238,&v.casFlags,1) &&
                sc_offline_frontend_read(base+0x29f5ff0,&creator,1) && sc_offline_frontend_read(base+0x2a68ce0,&started,1) &&
                sc_offline_frontend_pointer(object+0x120,&begin) && sc_offline_frontend_pointer(object+0x128,&end) &&
                end>=begin && !((end-begin)&7) && (end-begin)/8<=4096) {
                v.casProxy=proxy!=0;v.casRunning=running!=0;v.casCreator=(creator&1)!=0;v.casStarted=started!=0;
                v.proxyCount=(uint32_t)((end-begin)/8);
                v.casProxyTypeOK=!proxy || (sc_offline_frontend_read(proxy,&table,8) && table==base+0x28e6d58);
                v.casValid=v.casProxyTypeOK;
            }
        }
    }
    return v;
}
static void sc_dlc_diagnostic_emit(unsigned sequence);
static void sc_offline_frontend_emit(unsigned sequence) {
    sc_dlc_diagnostic_emit(sequence);
    SCOfflineFrontendSnapshot v=sc_offline_frontend_capture();
    unsigned completed=atomic_load_explicit(&sc_offline_frontend_main_heartbeat,memory_order_acquire);
    if (v.reason) {SHIMLOG("offline-front sample=%u identity_valid=0 reason=%u heartbeat=%u/%u",sequence,v.reason,completed,sequence);return;}
    SHIMLOG("offline-front sample=%u identity_valid=1 sdk_valid=%d sdk_state=%d profile_origin=%u flag217=%u flag218=%u request_online=%u sdk_status=%u root_valid=%d state=%08x next=%08x enabled=%u tick=%u inhibit=%u pending=%d child=%d menu_valid=%d menu_flags=%u,%u,%u tasks_valid=%d tasks=%u/%u heartbeat=%u/%u",
        sequence,v.sdkValid,v.sdkState,v.profileOrigin,v.flag217,v.flag218,v.requestOnline,v.sdkStatus,v.rootValid,v.currentState,v.nextState,
        v.enabled,v.tickEnabled,v.inhibit,v.pending,v.child,v.menuValid,v.menu18,v.menu19,v.menu1a,v.tasksValid,v.tasksCompleted,v.tasksTotal,completed,sequence);
    SHIMLOG("offline-front-cas sample=%u valid=%d initialized=%d vtable_ok=%d proxy=%d proxy_type_ok=%d running=%d creator=%d started=%d proxy_count=%u low_flags=%02x unavailable_permanent=%d unavailable_temporary=%d",
        sequence,v.casValid,v.casInitialized,v.casVtableOK,v.casProxy,v.casProxyTypeOK,v.casRunning,v.casCreator,v.casStarted,v.proxyCount,v.casFlags,(v.casFlags&8)!=0,(v.casFlags&16)!=0);
}
static void sc_offline_frontend_diag_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const unsigned seconds[]={5,15,30,60,90,180};
        for (unsigned i=0;i<sizeof seconds/sizeof seconds[0];i++) {
            unsigned sequence=i+1;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)seconds[i]*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
                dispatch_async(dispatch_get_main_queue(), ^{atomic_store_explicit(&sc_offline_frontend_main_heartbeat,sequence,memory_order_release);});
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{sc_offline_frontend_emit(sequence);});
            });
        }
    });
}

static void sc_init_status_snapshot(const char *trigger) {
    if (!atomic_load(&g_launch_in_progress)) return;            // only while the game's didFinishLaunching is still running
    const struct mach_header *h = _dyld_get_image_header(0);    // main executable
    if (!sc_main_uuid_ok(h)) {                                  // re-check per snapshot (no racy plain cache)
        static _Atomic int warned = 0; if (atomic_fetch_add(&warned, 1) == 0) SHIMLOG("init-status: unsupported main UUID, skipped");
        return;
    }
    uint64_t base = (uint64_t)(uintptr_t)h;
    if (base > UINT64_MAX - SC_OWNER_OFF - sizeof(uint64_t)) { SHIMLOG("init-status[%s]: owner-global addr overflow", trigger); return; }
    uint64_t ownerGlobal = base + SC_OWNER_OFF;
    uint64_t ownerPtr = 0;
    if (sc_safe_read(ownerGlobal, &ownerPtr, sizeof ownerPtr) != KERN_SUCCESS) { SHIMLOG("init-status[%s]: owner-global read failed/short", trigger); return; }
    if (!ownerPtr) { SHIMLOG("init-status[%s]: owner ptr NULL (init record not populated yet)", trigger); return; }
    uint32_t rec[4] = {0,0,0,0};
    if (ownerPtr > UINT64_MAX - 0x48 - sizeof rec) { SHIMLOG("init-status[%s]: record addr overflow", trigger); return; }
    if (sc_safe_read(ownerPtr + 0x48, rec, sizeof rec) != KERN_SUCCESS) { SHIMLOG("init-status[%s]: record read failed/short @owner+0x48", trigger); return; }
    SHIMLOG("init-status[%s]: owner=0x%llx errorCode(+48)=%08x stageID(+4c)=%08x serviceHash(+50)=%08x extra(+54)=%08x [raw; no success/fail inferred]",
            trigger, (unsigned long long)ownerPtr, rec[0], rec[1], rec[2], rec[3]);
}

static void sc_intro_audio_prepare(void);

// The locale selects a translated player-directory name. Keep that name as a
// contained alias to the existing player directory; never copy, merge or replace.
static BOOL g_german_userdata_ready;
static BOOL g_seed_contents_ready;
static BOOL g_port_base_ready;
static NSString *g_port_base_reason;
static BOOL sc_port_guide_embedded(void) {
    id flag=NSBundle.mainBundle.infoDictionary[@"PortToIosBundledContent"];
    return [flag isKindOfClass:NSNumber.class]&&CFGetTypeID((__bridge CFTypeRef)flag)==CFBooleanGetTypeID()&&[flag boolValue];
}
#include <dirent.h>
// This is initialization bookkeeping, never a game save or localized player folder.
static const char sc_namespace_pending_name[]=".Sims4NamespaceInit.v1";
static const char sc_namespace_pending_text[]="SimsCompat namespace initialization v1\n";
static BOOL sc_namespace_scan(int parent,BOOL allowTarget,BOOL allowAlias,BOOL allowMarker) {
    int fd=openat(parent,".",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if(fd<0)return NO;DIR *directory=fdopendir(fd);
    if(!directory){int e=errno;close(fd);errno=e;return NO;}
    BOOL valid=YES;size_t count=0;
    for(;;){
        errno=0;struct dirent *entry=readdir(directory);
        if(!entry){if(errno)valid=NO;break;}
        const char *name=entry->d_name;
        if(!strcmp(name,".")||!strcmp(name,".."))continue;
        // Finder view metadata is not a localized player namespace. Ignore
        // only this exact regular leaf; never follow or ignore a named link/dir.
        if(!strcmp(name,".DS_Store")){
            struct stat metadata;
            if(fstatat(parent,name,&metadata,AT_SYMLINK_NOFOLLOW)!=0){valid=NO;break;}
            if(S_ISREG(metadata.st_mode))continue;
        }
        if(++count>64||!((allowTarget&&!strcmp(name,"The Sims 4"))||
            (allowAlias&&!strcmp(name,"Die Sims 4"))||
            (allowMarker&&!strcmp(name,sc_namespace_pending_name)))){errno=EEXIST;valid=NO;break;}
    }
    int e=errno;closedir(directory);errno=e;return valid;
}
// Open and hold the exact pending marker. Unknown/malformed markers never reset.
static int sc_namespace_marker_open(int parent,struct stat *identity) {
    int fd=openat(parent,sc_namespace_pending_name,O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC);
    if(fd<0)return -1;
    char bytes[sizeof sc_namespace_pending_text];size_t got=0;
    struct stat before,after;BOOL valid=fstat(fd,&before)==0&&S_ISREG(before.st_mode)&&
        before.st_nlink==1&&before.st_size==(off_t)(sizeof sc_namespace_pending_text-1);
    while(valid&&got<sizeof sc_namespace_pending_text-1){
        ssize_t n=pread(fd,bytes+got,sizeof sc_namespace_pending_text-1-got,(off_t)got);
        if(n<0&&errno==EINTR)continue;if(n<=0){valid=NO;break;}got+=(size_t)n;
    }
    valid=valid&&!memcmp(bytes,sc_namespace_pending_text,sizeof sc_namespace_pending_text-1)&&
        fstat(fd,&after)==0&&before.st_dev==after.st_dev&&before.st_ino==after.st_ino&&
        before.st_size==after.st_size&&before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec&&
        before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec&&
        before.st_ctimespec.tv_sec==after.st_ctimespec.tv_sec&&before.st_ctimespec.tv_nsec==after.st_ctimespec.tv_nsec;
    if(!valid){close(fd);errno=EINVAL;return -1;}*identity=after;return fd;
}
static int sc_namespace_marker_create(int parent,struct stat *identity) {
    int fd=openat(parent,sc_namespace_pending_name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
    if(fd<0)return -1;
    size_t sent=0;BOOL valid=YES;
    while(sent<sizeof sc_namespace_pending_text-1){
        ssize_t n=write(fd,sc_namespace_pending_text+sent,sizeof sc_namespace_pending_text-1-sent);
        if(n<0&&errno==EINTR)continue;if(n<=0){valid=NO;break;}sent+=(size_t)n;
    }
    valid=valid&&fstat(fd,identity)==0&&S_ISREG(identity->st_mode)&&identity->st_nlink==1&&identity->st_size==(off_t)(sizeof sc_namespace_pending_text-1)&&
        fsync(fd)==0&&fsync(parent)==0;
    // Keep a failed/incomplete marker: a subsequent launch must not mistake a
    // partially initialized canonical directory for an established namespace.
    if(!valid){int e=errno;close(fd);errno=e;return -1;}return fd;
}
static BOOL sc_german_userdata_prepare_at(const char *home) {
    const char target[] = "The Sims 4", alias[] = "Die Sims 4";
    int savedErrno = errno, homeFD = -1, docsFD = -1, parentFD = -1;
    int canonicalFD = -1, aliasFD = -1, markerFD = -1;
    struct stat canonical = {0}, opened = {0}, linkInfo = {0}, check = {0};
    struct stat docsIdentity = {0}, parentIdentity = {0}, markerIdentity = {0};
    BOOL pending = NO;
    char linkTarget[sizeof target];
    const char *reason = "container";
    BOOL ready = NO, created = NO;
    if (!home || home[0] != '/' || strnlen(home, PATH_MAX) >= PATH_MAX) { errno = EINVAL; goto done; }
    homeFD = open(home, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (homeFD < 0) goto done;
    reason = "documents";
    docsFD = openat(homeFD, "Documents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (docsFD < 0 || fstat(docsFD, &docsIdentity) != 0) goto done;
    reason = "parent";
    parentFD = openat(docsFD, "Electronic Arts", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (parentFD < 0 && errno == ENOENT) {
        // A concurrently created parent is adopted only after a clean restart.
        if (mkdirat(docsFD, "Electronic Arts", 0700) != 0 || fsync(docsFD) != 0) goto done;
        parentFD = openat(docsFD, "Electronic Arts", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    }
    if (parentFD < 0 || fstat(parentFD, &parentIdentity) != 0) goto done;
    reason = "namespace-pending";
    if(fstatat(parentFD,sc_namespace_pending_name,&check,AT_SYMLINK_NOFOLLOW)==0){
        markerFD=sc_namespace_marker_open(parentFD,&markerIdentity);
        if(markerFD<0)goto done;pending=YES;
        if(!sc_namespace_scan(parentFD,YES,YES,YES))goto done;
    }else if(errno!=ENOENT)goto done;
    reason = "canonical";
    if (fstatat(parentFD, target, &canonical, AT_SYMLINK_NOFOLLOW) != 0) {
        if (errno != ENOENT) goto done;
        // Begin only inside a genuinely empty Electronic Arts namespace. The
        // durable marker also makes crashes and failed fresh starts retry-safe.
        if(!pending){
            if(!sc_namespace_scan(parentFD,NO,NO,NO))goto done;
            markerFD=sc_namespace_marker_create(parentFD,&markerIdentity);
            if(markerFD<0)goto done;pending=YES;
        }
        if(!sc_namespace_scan(parentFD,NO,YES,YES))goto done;
        // EEXIST is a concurrent initializer/import, never permission to adopt
        // an unobserved directory during this invocation. Preserve it and retry.
        if(mkdirat(parentFD,target,0700)!=0)goto done;
        if(fstatat(parentFD,target,&canonical,AT_SYMLINK_NOFOLLOW)!=0)goto done;
        if(!sc_namespace_scan(parentFD,YES,YES,YES))goto done;
    }
    if (!S_ISDIR(canonical.st_mode)) { errno = EINVAL; goto done; }
    canonicalFD = openat(parentFD, target, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (canonicalFD < 0 || fstat(canonicalFD, &opened) != 0) goto done;
    if (canonical.st_dev != opened.st_dev || canonical.st_ino != opened.st_ino) { errno = EAGAIN; goto done; }
    reason = "alias-conflict";
    if (fstatat(parentFD, alias, &linkInfo, AT_SYMLINK_NOFOLLOW) != 0) {
        if (errno != ENOENT) goto done;
        reason = "alias-create";
        if (symlinkat(target, parentFD, alias) == 0) created = YES;
        else if (errno != EEXIST) goto done;
        if (fstatat(parentFD, alias, &linkInfo, AT_SYMLINK_NOFOLLOW) != 0) goto done;
    }
    reason = "alias-target";
    if (!S_ISLNK(linkInfo.st_mode)) { errno = EEXIST; goto done; }
    if (readlinkat(parentFD, alias, linkTarget, sizeof linkTarget) != (ssize_t)(sizeof target - 1) ||
        memcmp(linkTarget, target, sizeof target - 1) != 0) { errno = EINVAL; goto done; }
    // Follow only the exact relative alias, then compare its opened directory
    // with the canonical descriptor held since before alias creation.
    reason = "alias-identity";
    aliasFD = openat(parentFD, alias, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (aliasFD < 0 || fstat(aliasFD, &check) != 0) goto done;
    if (check.st_dev != canonical.st_dev || check.st_ino != canonical.st_ino) { errno = EAGAIN; goto done; }
    if (fstatat(parentFD, target, &check, AT_SYMLINK_NOFOLLOW) != 0) goto done;
    if (!S_ISDIR(check.st_mode) || check.st_dev != canonical.st_dev || check.st_ino != canonical.st_ino) { errno = EAGAIN; goto done; }
    if (fstatat(parentFD, alias, &check, AT_SYMLINK_NOFOLLOW) != 0) goto done;
    if (!S_ISLNK(check.st_mode) || check.st_dev != linkInfo.st_dev || check.st_ino != linkInfo.st_ino) { errno = EAGAIN; goto done; }
    reason = "parent-identity";
    if (fstatat(homeFD, "Documents", &check, AT_SYMLINK_NOFOLLOW) != 0) goto done;
    if (!S_ISDIR(check.st_mode) || check.st_dev != docsIdentity.st_dev || check.st_ino != docsIdentity.st_ino) { errno = EAGAIN; goto done; }
    if (fstatat(docsFD, "Electronic Arts", &check, AT_SYMLINK_NOFOLLOW) != 0) goto done;
    if (!S_ISDIR(check.st_mode) || check.st_dev != parentIdentity.st_dev || check.st_ino != parentIdentity.st_ino) { errno = EAGAIN; goto done; }
    if(pending){
        reason="namespace-final";
        if(!sc_namespace_scan(parentFD,YES,YES,YES))goto done;
        if(fstatat(parentFD,sc_namespace_pending_name,&check,AT_SYMLINK_NOFOLLOW)!=0||
            !S_ISREG(check.st_mode)||check.st_nlink!=1||check.st_dev!=markerIdentity.st_dev||
            check.st_ino!=markerIdentity.st_ino||check.st_size!=markerIdentity.st_size||
            check.st_mtimespec.tv_sec!=markerIdentity.st_mtimespec.tv_sec||check.st_mtimespec.tv_nsec!=markerIdentity.st_mtimespec.tv_nsec||
            check.st_ctimespec.tv_sec!=markerIdentity.st_ctimespec.tv_sec||check.st_ctimespec.tv_nsec!=markerIdentity.st_ctimespec.tv_nsec)goto done;
        // Persist the fully checked directory/alias before removing the pending
        // marker. Any prior failure keeps it, so retry rechecks all siblings.
        if(fsync(parentFD)!=0)goto done;
        if(unlinkat(parentFD,sc_namespace_pending_name,0)!=0)goto done;
        // Commit is now visible and validated; if this sync fails after commit,
        // either the complete state or its valid pending marker can survive a
        // crash. Both are safe to validate on the next launch.
        (void)fsync(parentFD);
    }
    ready = YES;
done:;
    int error = errno;
    if (markerFD >= 0) close(markerFD);
    if (aliasFD >= 0) close(aliasFD);
    if (canonicalFD >= 0) close(canonicalFD);
    if (parentFD >= 0) close(parentFD);
    if (docsFD >= 0) close(docsFD);
    if (homeFD >= 0) close(homeFD);
    if (ready) SHIMLOG("userdata-alias ready=1 created=%d relative=1", created);
    else SHIMLOG("userdata-alias ready=0 reason=%{public}s error=%d; game startup blocked", reason, error);
    errno = savedErrno;
    return ready;
}
static BOOL sc_german_userdata_prepare(void) {
    @autoreleasepool {
        @try { return sc_german_userdata_prepare_at(NSHomeDirectory().fileSystemRepresentation); }
        @catch (__unused NSException *exception) {
            SHIMLOG("userdata-alias ready=0 reason=exception; game startup blocked");
            return NO;
        }
    }
}

static BOOL sc_content_health_prepare(void);
static void sc_content_health_present(UIViewController *presenter);
static BOOL g_content_health_ready;
@interface _SimsHostAppDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation _SimsHostAppDelegate
- (void)showContentGuide {
    PortContentGuidePresent(self.window.rootViewController,sc_port_guide_embedded());
}
- (void)showInitialContentGuide {
    // The game creates its own UIWindow after the host recovery window. Present
    // only on the visible key window; a modal on the old host can be invisible.
    NSArray *nativeWindows = sc_all_windows();
    UIViewController *presenter = nil;
    for (NSWindow *native in nativeWindows) {
        UIWindow *window = native.uiwindow;
        if (window && window.isKeyWindow && !window.hidden) {
            presenter = window.rootViewController;
            break;
        }
    }
    // Recovery launches never create a native window. A native window that is
    // still starting must become key before the guide can be considered seen.
    if (!presenter && nativeWindows.count == 0 && self.window.isKeyWindow && !self.window.hidden) {
        presenter = self.window.rootViewController;
    }
    PortContentGuidePresentIfNeeded(presenter,sc_port_guide_embedded());
}
- (void)addContentGuideButton:(UIViewController *)presenter {
    UIButton *help=[UIButton buttonWithType:UIButtonTypeSystem];
    [help setTitle:SCPortGuideText(@"Hilfe zu Dateien & Inhalten",@"Files & content help") forState:UIControlStateNormal];
    help.titleLabel.font=SCPortGuideFont(17,UIFontWeightBold,UIFontTextStyleHeadline);
    help.titleLabel.adjustsFontForContentSizeCategory=YES;help.titleLabel.numberOfLines=0;
    help.backgroundColor=SCPortGuideGreen();[help setTitleColor:SCPortGuideOnGreen() forState:UIControlStateNormal];
    help.layer.cornerRadius=18;help.contentEdgeInsets=UIEdgeInsetsMake(12,18,12,18);
    help.titleLabel.textAlignment=NSTextAlignmentCenter;help.translatesAutoresizingMaskIntoConstraints=NO;
    [help addTarget:self action:@selector(showContentGuide) forControlEvents:UIControlEventTouchUpInside];
    [presenter.view addSubview:help];UILayoutGuide *safe=presenter.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[[help.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [help.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [help.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [help.heightAnchor constraintGreaterThanOrEqualToConstant:48]]];
}
- (void)applicationDidBecomeActive:(UIApplication *)application {
    if (!g_seed_contents_ready || !g_german_userdata_ready || !g_content_health_ready) return;
    sc_lifecycle_set_active(YES);
    // Initial UIKit activation can follow the final layer layout. Bootstrap
    // telemetry here even when no subsequent layout/notification refresh runs.
    for(NSWindow *window in sc_all_windows())sc_presented_refresh(window.contentView);
    sc_fullscreen_geometry_schedule();
}
- (void)applicationWillResignActive:(UIApplication *)application { if (!g_seed_contents_ready || !g_german_userdata_ready || !g_content_health_ready) return; sc_input_cancel_window(nil);  sc_lifecycle_set_active(NO); }
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    SHIMLOG("reached UIKit didFinishLaunching — dyld load + main OK");
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *vc = [SCGameViewController new];
    vc.view.backgroundColor = UIColor.blackColor;
    self.window.rootViewController = vc;
    [self.window makeKeyAndVisible];
    if (!g_seed_contents_ready || !g_german_userdata_ready || !g_port_base_ready) {
        // Keep the reason visible after the existing alert is dismissed.
        // This view has no connection to content-reference or bootstrap state.
        vc.view.backgroundColor=SCPortGuideBackground();
        UITextView *status=[UITextView new];status.editable=NO;status.selectable=YES;status.scrollEnabled=YES;
        status.textAlignment=NSTextAlignmentCenter;status.backgroundColor=SCPortGuideSurface();
        status.layer.cornerRadius=24;status.textContainerInset=UIEdgeInsetsMake(24,20,24,20);
        status.font=SCPortGuideFont(17,UIFontWeightMedium,UIFontTextStyleBody);
        status.adjustsFontForContentSizeCategory=YES;status.textColor=SCPortGuideInk();
        NSString *setupReason=!g_port_base_ready?(g_port_base_reason?:@"Die Basisdaten fehlen oder sind unvollständig."):
            (g_seed_contents_ready?@"Der Spielordner konnte nicht sicher zugeordnet werden.":@"Die benötigten Spieldatei-Pfade konnten nicht sicher vorbereitet werden.");
        status.text=[NSString stringWithFormat:SCPortGuideText(@"Noch nicht spielbereit\n\n%@\n\nPrüfe die Dateien und starte die App danach neu.",@"Not ready to play yet\n\n%@\n\nCheck the files, then restart the app."),setupReason];
        status.translatesAutoresizingMaskIntoConstraints=NO;[vc.view addSubview:status];
        UILayoutGuide *safe=vc.view.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [status.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
            [status.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
            [status.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
            [status.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-88]
        ]];
        [self addContentGuideButton:vc];
        // Missing data remains a usable UIKit setup screen; no game delegate runs.
        dispatch_async(dispatch_get_main_queue(), ^{ [self showInitialContentGuide]; });
        return YES;
    }

    // The constructor's native catalog is immutable. Decide before principal
    // classes/game delegate creation; consent never resumes this launch.
    g_content_health_ready=sc_content_health_prepare();
    if(!g_content_health_ready){
        [self addContentGuideButton:vc];
        dispatch_async(dispatch_get_main_queue(), ^{ sc_content_health_present(vc); });
        return YES;
    }

    // AppKit window layout uses logical points; nativeBounds are render pixels.
    CGSize uiPoints = UIScreen.mainScreen.bounds.size;
    SCUIScaleResult uiScale = sc_port_ui_scale_prepare(NSHomeDirectory().fileSystemRepresentation,
                                                       (unsigned)uiPoints.width, (unsigned)uiPoints.height);
    SHIMLOG("ui-scale migration result=%d", (int)uiScale);
    sc_boba_prepare(NSHomeDirectory(), NSBundle.mainBundle.bundlePath,
                    (unsigned)uiPoints.width, (unsigned)uiPoints.height,
                    UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad,
                    NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"1.38");

    // What macOS NSApplicationMain does: instantiate the principal class (Info.plist NSPrincipalClass), then load
    // the main nib, whose top-level AppDelegate object becomes NSApp.delegate. iOS cannot load a macOS nib, so the
    // nib's one relevant object is created here. The names come from custom keys (not NSPrincipalClass, which UIKit
    // would read as its own UIApplication subclass), with the Sims 4 values as fallback.
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *pcName = info[@"SimsPrincipalClass"] ?: @"Sims4Application";
    NSString *dgName = info[@"SimsAppDelegateClass"] ?: @"AppDelegate";
    Class pc = NSClassFromString(pcName);
    if (!pc || ![pc isSubclassOfClass:[NSApplication class]]) {
        SHIMLOG("principal class %{public}@ missing or not an NSApplication subclass; using NSApplication", pcName);
        pc = [NSApplication class];
    }
    @try { [pc sharedApplication]; }
    @catch (NSException *e) { SHIMLOG("+[%{public}@ sharedApplication] threw: %{public}@", pcName, e); }
    SHIMLOG("NSApp = %{public}@", NSStringFromClass([NSApp class]));

    if (![NSApp delegate]) {
        Class dc = NSClassFromString(dgName);
        if (dc) {
            id d = nil;
            @try { d = [dc new]; } @catch (NSException *e) { SHIMLOG("[%{public}@ new] threw: %{public}@", dgName, e); }
            if (d) { [NSApp setDelegate:d]; SHIMLOG("nib emulation: NSApp.delegate = new %{public}@", dgName); }
        } else SHIMLOG("app delegate class %{public}@ not found", dgName);
    }

    sc_lifecycle_install();
    sc_memory_install();
    sc_offline_frontend_diag_install();
    sc_intro_audio_prepare();
    id gd = [NSApp delegate];
    NSNotification *will = [NSNotification notificationWithName:@"NSApplicationWillFinishLaunchingNotification" object:NSApp];
    NSNotification *did  = [NSNotification notificationWithName:@"NSApplicationDidFinishLaunchingNotification" object:NSApp];
    atomic_store(&g_launch_in_progress, 1);   // ASTRA-036: bounded off-main-queue init-status snapshots while launching
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ sc_init_status_snapshot("6s"); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ sc_init_status_snapshot("12s"); });
    @try {
        if ([gd respondsToSelector:@selector(applicationWillFinishLaunching:)]) {
            SHIMLOG("calling game applicationWillFinishLaunching:");
            [gd performSelector:@selector(applicationWillFinishLaunching:) withObject:will];
        }
        [NSNotificationCenter.defaultCenter postNotification:will];
        if ([gd respondsToSelector:@selector(applicationDidFinishLaunching:)]) {
            SHIMLOG("calling game applicationDidFinishLaunching:");
            [gd performSelector:@selector(applicationDidFinishLaunching:) withObject:did];
            SHIMLOG("game applicationDidFinishLaunching: returned");
        } else SHIMLOG("game delegate has no applicationDidFinishLaunching:");
        [NSNotificationCenter.defaultCenter postNotification:did];
    } @catch (NSException *e) { SHIMLOG("game launch threw: %{public}@ — %{public}@", e.name, e.reason); }
    @finally { atomic_store(&g_launch_in_progress, 0); }   // real @finally: resets even if the @catch logger itself throws
    dispatch_async(dispatch_get_main_queue(), ^{ [self showInitialContentGuide]; });
    return YES;
}
@end

// NSApplicationMain replacement: start the UIKit app with our host delegate. The principal class is passed
// explicitly as UIApplication, so a stray NSPrincipalClass key can never make UIKit instantiate the game's
// NSApplication subclass as the UIApplication.
int NSApplicationMain(int argc, const char *argv[]) {
    SHIMLOG("NSApplicationMain → UIApplicationMain (host delegate _SimsHostAppDelegate)");
    @autoreleasepool {
        return UIApplicationMain(argc, (char **)argv, @"UIApplication", NSStringFromClass([_SimsHostAppDelegate class]));
    }
}

#pragma mark - AppKit data symbols

double NSAppKitVersionNumber = 2299.0; // ~ macOS 13 AppKit; some code gates on this
NSString *const NSDeviceRGBColorSpace = @"NSDeviceRGBColorSpace";
NSString *const NSPasteboardTypeString = @"public.utf8-plain-text";
NSString *const NSTextInputContextKeyboardSelectionDidChangeNotification = @"NSTextInputContextKeyboardSelectionDidChangeNotification";
NSString *const NSWorkspaceScreensDidSleepNotification = @"NSWorkspaceScreensDidSleepNotification";
NSString *const NSWorkspaceScreensDidWakeNotification = @"NSWorkspaceScreensDidWakeNotification";
NSString *const NSWorkspaceSessionDidBecomeActiveNotification = @"NSWorkspaceSessionDidBecomeActiveNotification";
NSString *const NSWorkspaceSessionDidResignActiveNotification = @"NSWorkspaceSessionDidResignActiveNotification";

#pragma mark - CoreGraphics display API (macOS-only) → UIScreen

typedef uint32_t CGDirectDisplayID;
typedef struct CGDisplayMode *CGDisplayModeRef;
#define kMainDisplay 1

const CFStringRef kCGDisplayShowDuplicateLowResolutionModes = CFSTR("kCGDisplayShowDuplicateLowResolutionModes");

CGDirectDisplayID CGMainDisplayID(void) { return kMainDisplay; }
CGRect CGDisplayBounds(CGDirectDisplayID d) { return UIScreen.mainScreen.bounds; }

// nativeBounds is permanently portrait-up, while bounds follows interface
// rotation. CoreGraphics pixel dimensions must have the same axes as bounds.
static CGSize sc_display_oriented_pixels(CGSize logical, CGSize physical) {
    if ((logical.width > logical.height) != (physical.width > physical.height)) {
        return CGSizeMake(physical.height, physical.width);
    }
    return physical;
}
static CGSize sc_display_screen_pixels(UIScreen *screen) {
    return sc_display_oriented_pixels(screen.bounds.size, screen.nativeBounds.size);
}
size_t CGDisplayPixelsWide(CGDirectDisplayID d) { return (size_t)sc_display_screen_pixels(UIScreen.mainScreen).width; }
size_t CGDisplayPixelsHigh(CGDirectDisplayID d) { return (size_t)sc_display_screen_pixels(UIScreen.mainScreen).height; }
uint32_t CGDisplaySerialNumber(CGDirectDisplayID d) { return 0; }

int CGGetActiveDisplayList(uint32_t maxDisplays, CGDirectDisplayID *displays, uint32_t *count) {
    if (count) *count = 1;
    if (displays && maxDisplays >= 1) displays[0] = kMainDisplay;
    return 0; // kCGErrorSuccess
}
int CGGetDisplaysWithRect(CGRect r, uint32_t maxDisplays, CGDirectDisplayID *displays, uint32_t *count) {
    return CGGetActiveDisplayList(maxDisplays, displays, count);
}

// Replace only the old display-mode function block. CGDirectDisplayID, CGDisplayModeRef and
// kMainDisplay remain declared by SimsCompat.m above this component.
#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

typedef struct {
    double width, height, pixelWidth, pixelHeight, refreshRate;
} SCDisplayModeMetrics;

// The test provider replaces only UIKit metric acquisition; token and public API code stays exact.
#ifndef SC_DISPLAY_MODE_METRICS_PROVIDER
#define SC_DISPLAY_MODE_METRICS_PROVIDER sc_display_mode_screen_metrics
static bool sc_display_mode_screen_metrics(SCDisplayModeMetrics *metrics) {
    UIScreen *screen = UIScreen.mainScreen;
    if (!screen || !metrics) return false;
    CGRect bounds = screen.bounds;
    CGSize pixels = sc_display_screen_pixels(screen);
    *metrics = (SCDisplayModeMetrics){bounds.size.width, bounds.size.height,
        pixels.width, pixels.height, screen.maximumFramesPerSecond};
    return true;
}
#else
static bool SC_DISPLAY_MODE_METRICS_PROVIDER(SCDisplayModeMetrics *metrics);
#endif

// An immutable CF object is essential: game code calls CFRetain/CFRelease directly on modes.
// This private representation is intentionally not a fabricated native CGDisplayMode runtime type.
typedef struct {
    uint8_t magic[8];
    uint32_t version, reserved;
    uint64_t width, height, pixelWidth, pixelHeight;
    double refreshRate;
} SCDisplayModePayload;
static const uint8_t sc_display_mode_magic[8] = {'S','C','M','o','d','e','0','1'};

static bool sc_display_mode_extent(double value, uint64_t *result) {
    // UIKit dimensions are finite positive values. Reject out-of-range conversion rather than cast UB.
    if (!isfinite(value) || value < 1 || value >= (double)SIZE_MAX) return false;
    *result = (uint64_t)value;  // preserve the existing getters' size_t truncation semantics
    return true;
}
static bool sc_display_mode_current_payload(SCDisplayModePayload *payload) {
    SCDisplayModeMetrics metrics;
    if (!payload || !SC_DISPLAY_MODE_METRICS_PROVIDER(&metrics)) return false;
    SCDisplayModePayload value = {0};
    memcpy(value.magic, sc_display_mode_magic, sizeof value.magic);
    value.version = 1;
    if (!sc_display_mode_extent(metrics.width, &value.width) ||
        !sc_display_mode_extent(metrics.height, &value.height) ||
        !sc_display_mode_extent(metrics.pixelWidth, &value.pixelWidth) ||
        !sc_display_mode_extent(metrics.pixelHeight, &value.pixelHeight) ||
        !isfinite(metrics.refreshRate) || metrics.refreshRate <= 0) return false;
    value.refreshRate = metrics.refreshRate;
    *payload = value;
    return true;
}
static bool sc_display_mode_decode(CGDisplayModeRef mode, SCDisplayModePayload *payload) {
    if (!mode || CFGetTypeID((CFTypeRef)mode) != CFDataGetTypeID()) return false;
    CFDataRef data = (CFDataRef)mode;
    if (CFDataGetLength(data) != (CFIndex)sizeof(SCDisplayModePayload)) return false;
    SCDisplayModePayload value;
    memcpy(&value, CFDataGetBytePtr(data), sizeof value);
    if (memcmp(value.magic, sc_display_mode_magic, sizeof value.magic) || value.version != 1 ||
        value.reserved || !value.width || !value.height || !value.pixelWidth || !value.pixelHeight ||
        value.width > SIZE_MAX || value.height > SIZE_MAX || value.pixelWidth > SIZE_MAX ||
        value.pixelHeight > SIZE_MAX || !isfinite(value.refreshRate) || value.refreshRate <= 0) return false;
    if (payload) *payload = value;
    return true;
}

CGDisplayModeRef CGDisplayCopyDisplayMode(CGDirectDisplayID display) {
    if (display != kMainDisplay) return NULL;
    SCDisplayModePayload payload;
    if (!sc_display_mode_current_payload(&payload)) return NULL;
    return (CGDisplayModeRef)CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&payload, sizeof payload);
}
CFArrayRef CGDisplayCopyAllDisplayModes(CGDirectDisplayID display, CFDictionaryRef options) {
    if (display != kMainDisplay || (options && CFGetTypeID(options) != CFDictionaryGetTypeID())) return NULL;
    // Only the existing UIScreen mode is available. Enumeration options cannot create extra modes.
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (!mode) return NULL;
    const void *values[] = {mode};
    CFArrayRef modes = CFArrayCreate(kCFAllocatorDefault, values, 1, &kCFTypeArrayCallBacks);
    CFRelease((CFTypeRef)mode);  // array owns its retained element, including allocation-failure cleanup
    return modes;
}
void CGDisplayModeRelease(CGDisplayModeRef mode) {
    if (sc_display_mode_decode(mode, NULL)) CFRelease((CFTypeRef)mode);
}
size_t CGDisplayModeGetWidth(CGDisplayModeRef mode) {
    SCDisplayModePayload value;
    return sc_display_mode_decode(mode, &value) ? (size_t)value.width : 0;
}
size_t CGDisplayModeGetHeight(CGDisplayModeRef mode) {
    SCDisplayModePayload value;
    return sc_display_mode_decode(mode, &value) ? (size_t)value.height : 0;
}
size_t CGDisplayModeGetPixelWidth(CGDisplayModeRef mode) {
    SCDisplayModePayload value;
    return sc_display_mode_decode(mode, &value) ? (size_t)value.pixelWidth : 0;
}
size_t CGDisplayModeGetPixelHeight(CGDisplayModeRef mode) {
    SCDisplayModePayload value;
    return sc_display_mode_decode(mode, &value) ? (size_t)value.pixelHeight : 0;
}
double CGDisplayModeGetRefreshRate(CGDisplayModeRef mode) {
    SCDisplayModePayload value;
    return sc_display_mode_decode(mode, &value) ? value.refreshRate : 0;
}
int CGDisplaySetDisplayMode(CGDirectDisplayID display, CGDisplayModeRef mode, CFDictionaryRef options) {
    SCDisplayModePayload requested, current;
    // Options are reserved by this API. A valid token for the current mode is an actual no-op.
    if (display != kMainDisplay || options || !sc_display_mode_decode(mode, &requested)) return 1001;
    if (!sc_display_mode_current_payload(&current)) return 1004;
    return memcmp(&requested, &current, sizeof current) == 0 ? 0 : 1006;
}

// Fade / cursor / reconfiguration — no-ops on a single fixed touchscreen.
typedef uint32_t CGDisplayFadeReservationToken;
int CGAcquireDisplayFadeReservation(float seconds, CGDisplayFadeReservationToken *token) { if (token) *token = 1; return 0; }
int CGReleaseDisplayFadeReservation(CGDisplayFadeReservationToken token) { return 0; }
int CGDisplayFade(CGDisplayFadeReservationToken t, float dur, float a, float b, float r, float g, float bl, int wait) { return 0; }
int CGDisplayHideCursor(CGDirectDisplayID d) { return 0; }
int CGDisplayShowCursor(CGDirectDisplayID d) { return 0; }
int CGWarpMouseCursorPosition(CGPoint p) { sc_input_warp_from(p, CGDisplayBounds(kMainDisplay).size.height,(uintptr_t)__builtin_return_address(0)); return 0; }
int CGAssociateMouseAndMouseCursorPosition(int connected) { sc_input_associate_from(connected != 0,(uintptr_t)__builtin_return_address(0)); return 0; }
int CGDisplayRegisterReconfigurationCallback(void *cb, void *ud) { return 0; }

// Offline variant: no Origin USB listeners, worker or host metadata.
// Keep sysctl forwarding for unrelated game callers.
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
static int (*real_sysctl)(const int *, u_int, void *, size_t *, const void *, size_t);
static int sc_sysctl(const int *name, u_int n, void *oldp, size_t *len, const void *newp, size_t newlen) {
    if (real_sysctl) return real_sysctl(name, n, oldp, len, newp, newlen);
    errno = ENOSYS;
    return -1;
}


#pragma mark - LaunchServices (CoreServices) → UIApplication openURL / stubs

OSStatus LSOpenCFURLRef(CFURLRef url, CFURLRef *outURL) {
    if (url) { NSURL *u = (__bridge NSURL *)url;
        dispatch_async(dispatch_get_main_queue(), ^{ [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil]; }); }
    if (outURL) *outURL = NULL;
    return 0; // noErr
}
OSStatus LSOpenApplication(const void *appParams, void *outPSN) { return -10814; /* kLSApplicationNotFoundErr */ }
OSStatus LSFindApplicationForInfo(uint32_t creator, CFStringRef bundleID, CFStringRef name, void *outAppRef, CFURLRef *outAppURL) {
    (void)creator; (void)bundleID; (void)name; (void)outAppRef;
    if (outAppURL) *outAppURL = NULL;
    static _Atomic unsigned count = 0;
    if (atomic_fetch_add(&count, 1) < 4) SHIMLOG("Offline: desktop application lookup unavailable");
    return -10814; // kLSApplicationNotFoundErr; never report a fabricated EA host.
}

#pragma mark - CoreAudio / AudioUnit HAL (macOS-only) → stubs / AudioToolbox

// AudioUnitGetProperty/SetProperty exist in AudioToolbox on iOS; forwarding keeps the game's audio-unit code working.
// The two-level bind is to AudioUnit, so we provide thin forwarders.
extern OSStatus AudioUnitGetProperty(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
extern OSStatus AudioUnitSetProperty(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
// (No wrappers needed if we just let the linker resolve them from AudioToolbox; but because the game binds them
//  to "AudioUnit", the load command for AudioUnit is redirected to SimsCompat, so we must export them here.)
OSStatus _shim_AudioUnitGetProperty(AudioUnit u, AudioUnitPropertyID p, AudioUnitScope s, AudioUnitElement e, void *d, UInt32 *sz) {
    return AudioUnitGetProperty(u, p, s, e, d, sz);
}
/* Include once after SHIMLOG and sc_main_uuid_ok are defined. No exported symbols.
 * Root integration must call these helpers at the ORIGINAL wrappers, preserving the original
 * caller pointer; see README. The shim's own AudioToolbox imports are never rebound. */
#ifndef SC_AUDIO_CAPS_CORE_H
#define SC_AUDIO_CAPS_CORE_H
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <math.h>

/* Only a capability-view handle. It is not an iOS AudioObjectID. */
#define SCAC_DEVICE 0x53434150u
#define SCAC_LAYOUT 0x73726e64u /* srnd: AudioChannelLayout */
#define SCAC_RATES  0x6e737223u /* nsr#: AudioValueRange[] */
#define SCAC_BAD_DEVICE ((int32_t)0x21646576u) /* !dev */
#define SCAC_BAD_SIZE ((int32_t)0x2173697au)   /* !siz */
#define SCAC_UNKNOWN ((int32_t)0x77686f3fu)    /* who? */
#define SCAC_PARAM ((int32_t)-50)

typedef struct { double rate; uint32_t channels; uint32_t valid; } SCACSnapshot;
typedef struct { double minimum,maximum; } SCACRange;
typedef struct { uint32_t tag,bitmap,descriptions; } SCACLayout;
_Static_assert(sizeof(SCACRange)==16,"AudioValueRange ABI");
_Static_assert(sizeof(SCACLayout)==12,"AudioChannelLayout header ABI");

static int scac_snapshot_valid(const SCACSnapshot *s) {
    return s && (s->valid==1 || s->valid==2) && isfinite(s->rate) && s->rate>0 &&
           (s->channels==1 || s->channels==2);
}
/* Publish only a coherent snapshot of the active session and native hardware side. */
static int32_t scac_make_snapshot(double sessionRate,uint32_t sessionChannels,
                                  double unitRate,uint32_t unitChannels,int routePresent,
                                  int unitPCM,SCACSnapshot *out) {
    if(!out)return SCAC_PARAM;
    *out=(SCACSnapshot){0};
    SCACSnapshot candidate={unitRate,unitChannels,1};
    if(!routePresent || !unitPCM || !isfinite(sessionRate) || sessionRate<=0 ||
       sessionRate!=unitRate || sessionChannels!=unitChannels || !scac_snapshot_valid(&candidate))
        return SCAC_BAD_DEVICE;
    *out=candidate;return 0;
}
/* Before initialization RemoteIO may expose 0Hz ASBD. An active session route is
 * still a real hardware capability source when the native component is verified.
 * valid=1 denotes observed ASBD; valid=2 denotes route plus native RemoteIO identity. */
static int32_t scac_make_route_snapshot(double rate,uint32_t channels,int routePresent,
                                        uint32_t type,uint32_t subtype,uint32_t manufacturer,
                                        SCACSnapshot *out) {
    if(!out)return SCAC_PARAM;
    *out=(SCACSnapshot){0};
    SCACSnapshot candidate={rate,channels,2};
    if(!routePresent || type!=0x61756f75u || subtype!=0x72696f63u || manufacturer!=0x6170706cu ||
       !scac_snapshot_valid(&candidate))return SCAC_BAD_DEVICE;
    *out=candidate;return 0;
}
static int scac_current_context(int mainIdentity,uint64_t offset,uint32_t property,uint32_t scope,uint32_t element) {
    return mainIdentity && (offset==0xb30e0 || offset==0xbf1bac) &&
           property==2000 && scope==2 && element==1;
}
static int scac_info_context(int mainIdentity,uint64_t offset,uint32_t selector) {
    return mainIdentity && ((offset==0xb3100 && selector==SCAC_LAYOUT) ||
        ((offset==0xb3124 || offset==0xbf1bd0) && selector==SCAC_RATES));
}
static int scac_data_context(int mainIdentity,uint64_t offset,uint32_t selector) {
    return mainIdentity && ((offset==0xb3198 && selector==SCAC_LAYOUT) ||
        ((offset==0xb32fc || offset==0xbf1c08) && selector==SCAC_RATES));
}
static int32_t scac_info(const SCACSnapshot *s,uint32_t device,uint32_t channel,uint8_t input,
                        uint32_t selector,uint32_t *size,uint8_t *writable) {
    /* The exact guarded srnd consumer ignores errors and dereferences this header.
     * Report its structural capacity even on failure, never a successful capability. */
    if(size)*size=(selector==SCAC_LAYOUT && !channel && !input)?12:0;
    if(writable)*writable=0;
    if(device!=SCAC_DEVICE || !scac_snapshot_valid(s))return SCAC_BAD_DEVICE;
    if(channel || input)return SCAC_UNKNOWN;
    uint32_t need=selector==SCAC_LAYOUT?12:selector==SCAC_RATES?16:0;
    if(!need)return SCAC_UNKNOWN;
    if(!size)return SCAC_PARAM;
    *size=need;
    return 0;
}
static int32_t scac_data(const SCACSnapshot *s,uint32_t device,uint32_t channel,uint8_t input,
                        uint32_t selector,uint32_t *size,void *data) {
    uint32_t cap=size?*size:0,need=0;
    int32_t status=scac_info(s,device,channel,input,selector,&need,NULL);
    if(size)*size=need;
    /* For the known layout caller, make a sufficiently sized failure buffer safe.
     * tag0/bitmap0/descriptionCount0 causes the proven parser to skip descriptions.
     * Do not touch rates, unknown selectors, invalid scopes, or undersized buffers. */
    if(selector==SCAC_LAYOUT && !channel && !input && data && cap>=12)
        memset(data,0,12);
    if(status)return status;
    if(!size || !data)return SCAC_PARAM;
    if(cap<need)return SCAC_BAD_SIZE;
    if(selector==SCAC_LAYOUT) {
        /* CoreAudio standard mono/stereo tags; channel count comes from the real route. */
        SCACLayout layout={((s->channels==1?100u:101u)<<16)|s->channels,0,0};
        memcpy(data,&layout,sizeof layout);
    } else {
        /* The one observed hardware rate, not the device's unqueried potential rate range. */
        SCACRange range={s->rate,s->rate};memcpy(data,&range,sizeof range);
    }
    return 0;
}
#endif

#include <pthread.h>

static pthread_mutex_t scac_lock=PTHREAD_MUTEX_INITIALIZER;
static SCACSnapshot scac_live;
static uint64_t scac_caller_offset(void *caller,int *identity) {
    const struct mach_header *h=_dyld_get_image_header(0);
    *identity=h && sc_main_uuid_ok(h);
    return *identity && (uintptr_t)caller>=(uintptr_t)h?
        (uint64_t)((uintptr_t)caller-(uintptr_t)h):UINT64_MAX;
}
static SCACSnapshot scac_read_snapshot(void) {
    pthread_mutex_lock(&scac_lock);SCACSnapshot s=scac_live;pthread_mutex_unlock(&scac_lock);return s;
}
static int32_t scac_capture_native(AudioUnit unit,SCACSnapshot *snapshot) {
    *snapshot=(SCACSnapshot){0};
    if(!unit)return SCAC_PARAM;
    AVAudioSession *session=AVAudioSession.sharedInstance;
    double rate=session.sampleRate;NSInteger channels=session.outputNumberOfChannels;
    if(session.currentRoute.outputs.count==0 || !isfinite(rate) || rate<=0 || (channels!=1 && channels!=2))
        return SCAC_BAD_DEVICE;
    AudioComponent component=AudioComponentInstanceGetComponent(unit);
    AudioComponentDescription description={0};
    OSStatus identity=component?AudioComponentGetDescription(component,&description):SCAC_BAD_DEVICE;
    if(identity)return identity;
    SCACSnapshot route={0};
    OSStatus routeStatus=scac_make_route_snapshot(rate,(uint32_t)channels,1,
        description.componentType,description.componentSubType,description.componentManufacturer,&route);
    if(routeStatus)return routeStatus;
    AudioStreamBasicDescription hardware={0};UInt32 bytes=sizeof hardware;
    /* Output scope/bus0 describes the hardware side. After Open but before Initialize,
     * real RemoteIO can return an otherwise valid ASBD with sampleRate=0. Never claim
     * that zero/unknown format is an observed format at the session's rate. */
    OSStatus status=AudioUnitGetProperty(unit,kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output,0,&hardware,&bytes);
    if(session.currentRoute.outputs.count==0 || session.sampleRate!=rate || session.outputNumberOfChannels!=channels)
        return SCAC_BAD_DEVICE; /* route changed during the observation */
    if(!status && bytes==sizeof hardware && hardware.mSampleRate>0) {
        return scac_make_snapshot(rate,(uint32_t)channels,hardware.mSampleRate,
            hardware.mChannelsPerFrame,1,hardware.mFormatID==kAudioFormatLinearPCM,snapshot);
    }
    /* The capability comes from the actual active route and verified native unit,
     * not from an uninitialized ASBD. No client/unit format is changed. */
    *snapshot=route;return 0;
}
/* Return 1 only for the exact proven CurrentDevice calls; otherwise preserve the
 * existing AudioUnitGetProperty pass-through. *status is valid only when handled. */
static int scac_try_unit_property(void *caller,AudioUnit unit,UInt32 property,UInt32 scope,
                                  UInt32 element,void *data,UInt32 *size,OSStatus *status) {
    int identity=0;uint64_t off=scac_caller_offset(caller,&identity);
    if(!scac_current_context(identity,off,property,scope,element))return 0;
    UInt32 cap=size?*size:0;
    if(size)*size=sizeof(uint32_t);
    if(data && cap>=sizeof(uint32_t)){uint32_t zero=0;memcpy(data,&zero,sizeof zero);}
    if(!data || !size || !status){if(status)*status=SCAC_PARAM;return 1;}
    if(cap<sizeof(uint32_t)){*status=SCAC_BAD_SIZE;return 1;}
    SCACSnapshot s={0};*status=scac_capture_native(unit,&s);
    pthread_mutex_lock(&scac_lock);scac_live=s;pthread_mutex_unlock(&scac_lock);
    if(!*status){uint32_t device=SCAC_DEVICE;memcpy(data,&device,sizeof device);}
    SHIMLOG("native audio capability caller=Main+0x%llx status=%d rate=%.0f channels=%u source=%u",(unsigned long long)off,(int)*status,s.rate,s.channels,s.valid);
    return 1;
}
static OSStatus scac_device_info(void *caller,uint32_t device,uint32_t channel,Boolean input,
                                 uint32_t selector,uint32_t *size,Boolean *writable) {
    int identity=0;uint64_t off=scac_caller_offset(caller,&identity);
    if(!scac_info_context(identity,off,selector)) {
        if(size)*size=0;if(writable)*writable=0;return -1; /* original unsupported behavior */
    }
    SCACSnapshot s=scac_read_snapshot();return scac_info(&s,device,channel,input,selector,size,writable);
}
static OSStatus scac_device_data(void *caller,uint32_t device,uint32_t channel,Boolean input,
                                 uint32_t selector,uint32_t *size,void *data) {
    int identity=0;uint64_t off=scac_caller_offset(caller,&identity);
    if(!scac_data_context(identity,off,selector)){if(size)*size=0;return -1;} /* fail with no produced bytes */
    SCACSnapshot s=scac_read_snapshot();return scac_data(&s,device,channel,input,selector,size,data);
}

// Scoped macOS HAL capability queries backed by the current native route.
OSStatus AudioDeviceGetProperty(uint32_t dev, uint32_t chan, Boolean isInput, uint32_t sel, uint32_t *size, void *data) { return scac_device_data(__builtin_return_address(0),dev,chan,isInput,sel,size,data); }
OSStatus AudioDeviceGetPropertyInfo(uint32_t dev, uint32_t chan, Boolean isInput, uint32_t sel, uint32_t *size, Boolean *writable) { return scac_device_info(__builtin_return_address(0),dev,chan,isInput,sel,size,writable); }

// Intro audio: real iOS session setup + bounded render callback diagnostics.
typedef struct OpaqueAUGraph *SCIntroGraph;
typedef int32_t SCIntroNode;
typedef OSStatus (*SCIntroSetCallback)(SCIntroGraph,SCIntroNode,UInt32,const AURenderCallbackStruct *);

static int sc_intro_audio_at(void *caller,uint64_t offset) {
    const struct mach_header *h=_dyld_get_image_header(0);
    return h && sc_main_uuid_ok(h) && (uintptr_t)caller==(uintptr_t)h+offset;
}
static void sc_intro_audio_session_snapshot(const char *stage) {
    AVAudioSession *s=AVAudioSession.sharedInstance;
    NSMutableArray<NSString *> *ports=[NSMutableArray array];
    for(AVAudioSessionPortDescription *p in s.currentRoute.outputs) [ports addObject:p.portType];
    SHIMLOG("audio session %{public}s category=%{public}@ mode=%{public}@ rate=%.0f duration=%.6f outputChannels=%lu volume=%.3f outputs=%{public}@",
            stage,s.category,s.mode,s.sampleRate,s.IOBufferDuration,(unsigned long)s.outputNumberOfChannels,s.outputVolume,ports);
}
static void sc_intro_audio_prepare(void) {
    if(!sc_main_uuid_ok(_dyld_get_image_header(0))) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AVAudioSession *s=AVAudioSession.sharedInstance;
        sc_intro_audio_session_snapshot("before");
        NSError *categoryError=nil,*durationError=nil,*activeError=nil;
        BOOL category=[s setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:&categoryError];
        // Native callback has a 1024-frame underrun pad. Request 512 frames at
        // the observed 48kHz; this is a preference, so log actual negotiated size.
        BOOL duration=[s setPreferredIOBufferDuration:512.0/48000.0 error:&durationError];
        BOOL active=[s setActive:YES error:&activeError];
        SHIMLOG("audio session setup category=%d error=%{public}@ duration=%d error=%{public}@ active=%d error=%{public}@",
                category,categoryError,duration,durationError,active,activeError);
        sc_intro_audio_session_snapshot("after");
    });
}

// Never reuse or free these eight small process-lifetime slots. AudioToolbox may
// retain a copied callback/refcon while a graph is being replaced or disposed.
// Immutable originals are published before registration; callback telemetry uses
// lock-free 32-bit atomics. The optional PCM check reads a bounded number of returned samples
// and retains aggregate counters only. No allocation, locks, logging, Objective-C, or game-global
// memory probing occurs on the audio render thread.
typedef struct {
    _Atomic uint32_t claimed,ready,callbacks,errors,maxFrames;
    AURenderCallback original;
    void *originalRefcon;
} SCIntroAudioProbe;
static SCIntroAudioProbe sc_intro_audio_probes[8];
_Static_assert(ATOMIC_INT_LOCK_FREE==2,"Audio probe requires lock-free counters");
typedef struct {
    _Atomic uint32_t attempts,inspected,allZero,nonzero,nonfinite,skipped,silenceFlag;
} SCIntroAudioPCMStats;
static SCIntroAudioPCMStats sc_intro_audio_pcm_stats[8];
static _Atomic uint32_t sc_intro_audio_pcm_channels;
_Static_assert(ATOMIC_INT_LOCK_FREE==2,"PCM diagnostic requires lock-free counters");

// Off the render thread; successful actual converter-input ASBD is required.
static void sc_intro_audio_diag_format(const void *data) {
    if(!data) {atomic_store_explicit(&sc_intro_audio_pcm_channels,0,memory_order_release);return;}
    AudioStreamBasicDescription f;memcpy(&f,data,sizeof f);
    AudioFormatFlags wanted=kAudioFormatFlagIsFloat|kAudioFormatFlagIsNonInterleaved;
    int valid=f.mFormatID==kAudioFormatLinearPCM &&
        (f.mFormatFlags&wanted)==wanted && !(f.mFormatFlags&kAudioFormatFlagIsBigEndian) &&
        f.mBitsPerChannel==32 && f.mBytesPerFrame==4 && f.mBytesPerPacket==4 &&
        f.mFramesPerPacket==1 && f.mChannelsPerFrame>=1 && f.mChannelsPerFrame<=2;
    atomic_store_explicit(&sc_intro_audio_pcm_channels,valid?f.mChannelsPerFrame:0,memory_order_release);
    SHIMLOG("audio PCM diagnostic format enabled=%d channels=%u",valid,(unsigned)f.mChannelsPerFrame);
}
static void sc_intro_audio_diag_skip(SCIntroAudioPCMStats *s) {
    atomic_fetch_add_explicit(&s->skipped,1,memory_order_relaxed);
}
static void sc_intro_audio_diag_measure(unsigned index,OSStatus status,const AudioUnitRenderActionFlags *flags,
                                      UInt32 frames,const AudioBufferList *data) {
    if(index>=8)return;
    SCIntroAudioPCMStats *s=&sc_intro_audio_pcm_stats[index];
    // At most 1024 callbacks, two channels, 1024 frames/channel: at most 8 KiB
    // read per invocation and 8 MiB over this probe's process lifetime.
    // Saturate so the lifetime budget cannot reopen after counter wrap. A
    // single CAS bounds render-thread work; a contended observation is skipped.
    uint32_t attempt=atomic_load_explicit(&s->attempts,memory_order_relaxed);
    if(attempt>=1024 || !atomic_compare_exchange_strong_explicit(&s->attempts,&attempt,attempt+1,memory_order_relaxed,memory_order_relaxed))return;
    uint32_t channels=atomic_load_explicit(&sc_intro_audio_pcm_channels,memory_order_acquire);
    if(status || !channels || !data || !frames || frames>1024 || data->mNumberBuffers!=channels) {
        sc_intro_audio_diag_skip(s);return;
    }
    size_t bytes=(size_t)frames*sizeof(uint32_t);
    for(unsigned i=0;i<channels;i++) {
        const AudioBuffer *b=&data->mBuffers[i];
        if(b->mNumberChannels!=1 || !b->mData || b->mDataByteSize<bytes) {sc_intro_audio_diag_skip(s);return;}
    }
    int nonzero=0,nonfinite=0;
    for(unsigned i=0;i<channels;i++) {
        const uint8_t *p=data->mBuffers[i].mData;
        for(unsigned j=0;j<frames;j++) {
            uint32_t bits;memcpy(&bits,p+(size_t)j*4,4);bits&=0x7fffffff;
            if(bits>=0x7f800000)nonfinite=1;
            else if(bits)nonzero=1; // Both +0.0 and -0.0 count as zero.
        }
    }
    atomic_fetch_add_explicit(&s->inspected,1,memory_order_relaxed);
    if(nonfinite)atomic_fetch_add_explicit(&s->nonfinite,1,memory_order_relaxed);
    if(nonzero)atomic_fetch_add_explicit(&s->nonzero,1,memory_order_relaxed);
    else if(!nonfinite)atomic_fetch_add_explicit(&s->allZero,1,memory_order_relaxed);
    if(flags && (*flags&kAudioUnitRenderAction_OutputIsSilence))
        atomic_fetch_add_explicit(&s->silenceFlag,1,memory_order_relaxed);
}
static void sc_intro_audio_diag_report(unsigned index) {
    if(index>=8)return;SCIntroAudioPCMStats *s=&sc_intro_audio_pcm_stats[index];
    SHIMLOG("audio PCM probe=%u inspected=%u allZero=%u nonzero=%u nonfinite=%u skipped=%u silenceFlag=%u",
            index,atomic_load_explicit(&s->inspected,memory_order_relaxed),
            atomic_load_explicit(&s->allZero,memory_order_relaxed),atomic_load_explicit(&s->nonzero,memory_order_relaxed),
            atomic_load_explicit(&s->nonfinite,memory_order_relaxed),atomic_load_explicit(&s->skipped,memory_order_relaxed),
            atomic_load_explicit(&s->silenceFlag,memory_order_relaxed));
}

static OSStatus sc_intro_audio_render(void *opaque,AudioUnitRenderActionFlags *flags,
                                    const AudioTimeStamp *time,UInt32 bus,UInt32 frames,AudioBufferList *data) {
    SCIntroAudioProbe *p=opaque;
    if(!atomic_load_explicit(&p->ready,memory_order_acquire)) return kAudio_ParamError;
    atomic_fetch_add_explicit(&p->callbacks,1,memory_order_relaxed);
    uint32_t old=atomic_load_explicit(&p->maxFrames,memory_order_relaxed);
    while(old<frames && !atomic_compare_exchange_weak_explicit(&p->maxFrames,&old,frames,memory_order_relaxed,memory_order_relaxed)) {}
    OSStatus status=p->original(p->originalRefcon,flags,time,bus,frames,data);
    sc_intro_audio_diag_measure((unsigned)(p-sc_intro_audio_probes),status,flags,frames,data);
    if(status) atomic_fetch_add_explicit(&p->errors,1,memory_order_relaxed);
    return status;
}
static void sc_intro_audio_report(SCIntroAudioProbe *p,unsigned index,unsigned seconds) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)seconds*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        SHIMLOG("audio callback probe=%u after=%us calls=%u errors=%u maxFrames=%u",
                index,seconds,atomic_load_explicit(&p->callbacks,memory_order_relaxed),
                atomic_load_explicit(&p->errors,memory_order_relaxed),atomic_load_explicit(&p->maxFrames,memory_order_relaxed));
        sc_intro_audio_diag_report(index);
        sc_intro_audio_session_snapshot("callback-probe");
    });
}
static OSStatus sc_intro_AUGraphSetNodeInputCallback(SCIntroGraph graph,SCIntroNode node,UInt32 bus,const AURenderCallbackStruct *callback) {
    static SCIntroSetCallback realSetter;
    static dispatch_once_t once;
    dispatch_once(&once,^{realSetter=(SCIntroSetCallback)dlsym(RTLD_DEFAULT,"AUGraphSetNodeInputCallback");});
    if(!realSetter) return kAudio_ParamError;
    void *caller=__builtin_return_address(0);
    // Proven call return +0xb47b0, callback +0xb5668. Other graphs pass through.
    if(!sc_intro_audio_at(caller,0xb47b0) || !graph || bus || !callback ||
       !sc_intro_audio_at((void *)callback->inputProc,0xb5668))
        return realSetter(graph,node,bus,callback);
    for(unsigned i=0;i<8;i++) {
        SCIntroAudioProbe *p=&sc_intro_audio_probes[i];uint32_t expected=0;
        if(!atomic_compare_exchange_strong(&p->claimed,&expected,1)) continue;
        p->original=callback->inputProc;p->originalRefcon=callback->inputProcRefCon;
        atomic_store_explicit(&p->ready,1,memory_order_release);
        AURenderCallbackStruct wrapped={sc_intro_audio_render,p};
        OSStatus status=realSetter(graph,node,bus,&wrapped);
        SHIMLOG("audio callback attach graph=%p node=%d bus=%u probe=%u -> OSStatus %d",graph,(int)node,(unsigned)bus,i,(int)status);
        if(!status) {sc_intro_audio_report(p,i,1);sc_intro_audio_report(p,i,3);sc_intro_audio_report(p,i,6);}
        return status;
    }
    SHIMLOG("audio callback probe slots exhausted; forwarding original registration");
    return realSetter(graph,node,bus,callback);
}

#pragma mark - macOS->iOS audio: AUGraph DefaultOutput -> RemoteIO + status diagnostics (Astra ASTRA-035)

// The game builds an AUGraph with an Apple OUTPUT node whose AudioComponentDescription is {type 'auou',
// subType 'def '=kAudioUnitSubType_DefaultOutput, manufacturer 'appl', flags 0, mask 0} (proven at the AUGraphAddNode
// callsite, descriptor const @VA 0x102a9ae20). DefaultOutput is macOS-only; on iOS AUGraphOpen cannot instantiate it
// (-> AUGraphOpen -2005, Connect/Initialize -50): a PROVEN incompatible component. SEPARATELY observed on device:
// overall engine-init returned false and the failed-init cleanup stalled -> 18s scene-create watchdog (0x8BADF00D). The
// ORIGINAL init-failer is NOT yet proven to be this audio path (see the init-status snapshot) -- do not assert that
// causality. Fix (game-image-only rebind): rewrite ONLY that exact proven
// descriptor to {auou,'rioc'=RemoteIO,appl} in a LOCAL copy; the converter node ('aufc'/'conv'/'appl') and every other
// or NULL descriptor pass through UNCHANGED. Plus bounded status logging on the AUGraph lifecycle so the device log
// shows exactly where audio now succeeds/fails. No Session/EnableIO/format/CurrentDevice fakes; real OSStatus preserved.
#define SC_AU_TYPE_OUTPUT   0x61756F75u  /* 'auou' kAudioUnitType_Output */
#define SC_AU_SUB_DEFOUT    0x64656620u  /* 'def ' kAudioUnitSubType_DefaultOutput (macOS-only; absent from iOS SDK) */
#define SC_AU_SUB_REMOTEIO  0x72696F63u  /* 'rioc' kAudioUnitSubType_RemoteIO (iOS device output) */
#define SC_AU_MFR_APPLE     0x6170706Cu  /* 'appl' kAudioUnitManufacturer_Apple */
typedef struct OpaqueAUGraph *SCAUGraph;   // AUGraph typedef is deprecated on iOS; opaque avoids -Wdeprecated-declarations
typedef int32_t SCAUNode;
static OSStatus (*real_AUGraphAddNode)(SCAUGraph, const AudioComponentDescription *, SCAUNode *);
static OSStatus (*real_AUGraphOpen)(SCAUGraph);
static OSStatus (*real_AUGraphInitialize)(SCAUGraph);
static OSStatus (*real_AUGraphStart)(SCAUGraph);
static OSStatus (*real_AUGraphStop)(SCAUGraph);
static OSStatus (*real_AUGraphConnectNodeInput)(SCAUGraph, SCAUNode, uint32_t, SCAUNode, uint32_t);
static OSStatus (*real_AUGraphNodeInfo)(SCAUGraph, SCAUNode, AudioComponentDescription *, AudioUnit *);
static OSStatus (*real_AudioUnitGetProperty)(AudioUnit, uint32_t, uint32_t, uint32_t, void *, uint32_t *);
static OSStatus (*real_AudioUnitSetProperty)(AudioUnit, uint32_t, uint32_t, uint32_t, const void *, uint32_t);

static void sc_audio_log(const char *fn, const void *obj, const char *detail, OSStatus st, void *caller, _Atomic int *ctr) {
    if (atomic_fetch_add(ctr, 1) >= 24) return;   // bounded + atomic; several probe graphs precede the render graph
    Dl_info di; unsigned long off = 0; const char *img = "?";
    if (caller && dladdr(caller, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/'); img = b ? b + 1 : di.dli_fname;
        off = (unsigned long)((const char *)caller - (const char *)di.dli_fbase);
    }
    SHIMLOG("%s g/u=%p%s -> OSStatus %d (caller %s+0x%lx)", fn, obj, detail ? detail : "", (int)st, img, off);
}
static OSStatus sc_AUGraphAddNode(SCAUGraph g, const AudioComponentDescription *d, SCAUNode *n) {
    void *caller = __builtin_return_address(0);
    if (!real_AUGraphAddNode) { SHIMLOG("AUGraphAddNode: real symbol missing -> paramErr (no silent success)"); return -50; }
    BOOL rewrite = (d && d->componentType == SC_AU_TYPE_OUTPUT && d->componentSubType == SC_AU_SUB_DEFOUT
                    && d->componentManufacturer == SC_AU_MFR_APPLE && d->componentFlags == 0 && d->componentFlagsMask == 0);
    AudioComponentDescription fixed;
    if (rewrite) { fixed = *d; fixed.componentSubType = SC_AU_SUB_REMOTEIO; }   // local copy; caller's const untouched
    OSStatus st = real_AUGraphAddNode(g, rewrite ? &fixed : d, n);             // converter/foreign/NULL unchanged
    static _Atomic int c = 0; char det[160];
    if (d) snprintf(det, sizeof det, " node=%d type=0x%08x sub=0x%08x->0x%08x mfr=0x%08x flags=0x%x mask=0x%x", (st == 0 && n) ? (int)*n : -1,
                    (unsigned)d->componentType, (unsigned)d->componentSubType,
                    (unsigned)(rewrite ? SC_AU_SUB_REMOTEIO : d->componentSubType), (unsigned)d->componentManufacturer,
                    (unsigned)d->componentFlags, (unsigned)d->componentFlagsMask);
    else snprintf(det, sizeof det, " desc=NULL");
    sc_audio_log(rewrite ? "AUGraphAddNode[def->rioc]" : "AUGraphAddNode", (const void *)g, det, st, caller, &c);
    return st;
}
static OSStatus sc_AUGraphOpen(SCAUGraph g) {
    void *cr = __builtin_return_address(0); OSStatus st = real_AUGraphOpen ? real_AUGraphOpen(g) : -50;
    static _Atomic int c = 0; sc_audio_log("AUGraphOpen", (const void *)g, "", st, cr, &c); return st;
}
static OSStatus sc_AUGraphInitialize(SCAUGraph g) {
    void *cr = __builtin_return_address(0); OSStatus st = real_AUGraphInitialize ? real_AUGraphInitialize(g) : -50;
    static _Atomic int c = 0; sc_audio_log("AUGraphInitialize", (const void *)g, "", st, cr, &c); return st;
}
static OSStatus sc_AUGraphStart(SCAUGraph g) {
    void *cr = __builtin_return_address(0); OSStatus st = real_AUGraphStart ? real_AUGraphStart(g) : -50;
    static _Atomic int c = 0; sc_audio_log("AUGraphStart", (const void *)g, "", st, cr, &c); return st;
}
static OSStatus sc_AUGraphStop(SCAUGraph g) {
    // AUGraphStop runs in the init-failure cleanup, which may destroy the owner BEFORE the 6s timer (ASTRA-038): grab a
    // bounded (<=2) RAW init-status snapshot right BEFORE the real stop, then forward unchanged (no wait, no fake success).
    void *cr = __builtin_return_address(0);
    static _Atomic int snaps = 0;
    if (atomic_load(&g_launch_in_progress) && atomic_fetch_add(&snaps, 1) < 2) sc_init_status_snapshot("AUGraphStop-during-launch");
    OSStatus st = real_AUGraphStop ? real_AUGraphStop(g) : -50;
    static _Atomic int c = 0; sc_audio_log("AUGraphStop", (const void *)g, "", st, cr, &c); return st;
}
static OSStatus sc_AUGraphConnectNodeInput(SCAUGraph g, SCAUNode sn, uint32_t so, SCAUNode dn, uint32_t din) {
    void *cr = __builtin_return_address(0);
    OSStatus st = real_AUGraphConnectNodeInput ? real_AUGraphConnectNodeInput(g, sn, so, dn, din) : -50;
    static _Atomic int c = 0; char det[64]; snprintf(det, sizeof det, " src=%d:%u -> dst=%d:%u", (int)sn, (unsigned)so, (int)dn, (unsigned)din);
    sc_audio_log("AUGraphConnectNodeInput", (const void *)g, det, st, cr, &c); return st;
}
static OSStatus sc_AUGraphNodeInfo(SCAUGraph g, SCAUNode node, AudioComponentDescription *outDesc, AudioUnit *outUnit) {
    void *cr = __builtin_return_address(0);
    OSStatus st = real_AUGraphNodeInfo ? real_AUGraphNodeInfo(g, node, outDesc, outUnit) : -50;
    static _Atomic int c = 0; char det[64]; snprintf(det, sizeof det, " node=%d unit=%p", (int)node, (st == 0 && outUnit) ? (void *)*outUnit : NULL);
    sc_audio_log("AUGraphNodeInfo", (const void *)g, det, st, cr, &c); return st;
}
static OSStatus sc_AudioUnitGetProperty(AudioUnit u, uint32_t pid, uint32_t scope, uint32_t elem, void *data, uint32_t *sz) {
    void *cr = __builtin_return_address(0);
    OSStatus st;
    if (!scac_try_unit_property(cr,u,pid,scope,elem,data,sz,&st))
        st = real_AudioUnitGetProperty ? real_AudioUnitGetProperty(u, pid, scope, elem, data, sz) : -50;
    static _Atomic int c = 0; char det[80]; snprintf(det, sizeof det, " GET prop=%u scope=%u elem=%u", (unsigned)pid, (unsigned)scope, (unsigned)elem);
    sc_audio_log("AudioUnitProperty", (const void *)u, det, st, cr, &c); return st;   // outparams NOT read (may be uninitialised)
}
static OSStatus sc_AudioUnitSetProperty(AudioUnit u, uint32_t pid, uint32_t scope, uint32_t elem, const void *data, uint32_t sz) {
    void *cr = __builtin_return_address(0);
    OSStatus st = real_AudioUnitSetProperty ? real_AudioUnitSetProperty(u, pid, scope, elem, data, sz) : -50;
    if (!st && pid == kAudioUnitProperty_StreamFormat && scope == kAudioUnitScope_Input && elem == 0 &&
        sz == sizeof(AudioStreamBasicDescription) && data && sc_intro_audio_at(cr,0xb5580))
        sc_intro_audio_diag_format(data);
    static _Atomic int c = 0; char det[80]; snprintf(det, sizeof det, " SET prop=%u scope=%u elem=%u size=%u", (unsigned)pid, (unsigned)scope, (unsigned)elem, (unsigned)sz);
    sc_audio_log("AudioUnitProperty", (const void *)u, det, st, cr, &c); return st;
}

#pragma mark - libSystem $DARWIN_EXTSN rebinds

#include <grp.h>
#include <sys/select.h>
int getgroups$DARWIN_EXTSN(int gidsetsize, gid_t grouplist[]) { return getgroups(gidsetsize, grouplist); }
char *realpath$DARWIN_EXTSN(const char *path, char *resolved) { return realpath(path, resolved); }
int select$DARWIN_EXTSN(int nfds, fd_set *r, fd_set *w, fd_set *e, struct timeval *t) { return select(nfds, r, w, e, t); }

#pragma mark - Subprocess / passwd rebinding (fishhook-style, game images only)

// iOS has no shell and does not let an app spawn processes: system() aborts by design (libActivation calls it from
// its static initializer, before main), fork/exec fail or misbehave. In the simulator they would even really spawn
// macOS processes. So in the game's own images every pointer to these functions is redirected to a harmless stub.
// This runs in SimsCompat's constructor; libActivation and the exe depend on SimsCompat, so dyld runs this before
// their initializers, and all images are already bound by then. Images loaded later (Simulation, Python modules)
// are rebound by the add-image callback. Works on device too (no __interpose / DYLD_ env needed).

#include <sys/stdio.h>
#include <dirent.h>
// Restricted literal file commands, not a shell. Decode token bytes as UTF-8
// once; never interpret individual UTF-8 bytes with NSString's %c formatting.
#define SC_SYSTEM_COMMAND_LIMIT 65536u
#define SC_SYSTEM_TOKEN_LIMIT 64u
static NSArray<NSString *> *sc_words(const char *cmd) {
    if(!cmd)return nil;size_t length=strnlen(cmd,SC_SYSTEM_COMMAND_LIMIT+1);
    if(length>SC_SYSTEM_COMMAND_LIMIT)return nil;
    NSMutableArray<NSString *> *words=[NSMutableArray new];NSMutableData *token=nil;BOOL quoted=NO;
    for(size_t i=0;i<length;i++){
        unsigned char c=(unsigned char)cmd[i];
        if((c<32&&c!='\t')||c==127||c=='$'||c=='`')return nil;
        if(!quoted&&(c==' '||c=='\t')){
            if(token){NSString *word=[[NSString alloc]initWithData:token encoding:NSUTF8StringEncoding];
                if(!word||words.count>=SC_SYSTEM_TOKEN_LIMIT)return nil;[words addObject:word];token=nil;}
            continue;
        }
        if(!quoted&&!token&&c=='#')return nil;
        if(!token)token=[NSMutableData new];
        if(c=='"'){quoted=!quoted;continue;}
        if(c=='\\'){
            if(!quoted||i+1>=length||(cmd[i+1]!='"'&&cmd[i+1]!='\\'))return nil;
            c=(unsigned char)cmd[++i];
        }else if(!quoted&&strchr("';&|<>(){}*?[]~",c))return nil;
        [token appendBytes:&c length:1];
    }
    if(quoted)return nil;
    if(token){NSString *word=[[NSString alloc]initWithData:token encoding:NSUTF8StringEncoding];
        if(!word||words.count>=SC_SYSTEM_TOKEN_LIMIT)return nil;[words addObject:word];}
    return words;
}
static NSString *sc_abs(NSString *path) {
    if(!path.length)return nil;if(path.isAbsolutePath)return path;
    char cwd[PATH_MAX];return getcwd(cwd,sizeof cwd)?[[NSString stringWithUTF8String:cwd] stringByAppendingPathComponent:path]:nil;
}
static BOOL sc_system_same(const struct stat *a,const struct stat *b){return a->st_dev==b->st_dev&&a->st_ino==b->st_ino;}
static BOOL sc_system_stable(const struct stat *a,const struct stat *b){
    return sc_system_same(a,b)&&a->st_size==b->st_size&&a->st_mode==b->st_mode&&
        a->st_mtimespec.tv_sec==b->st_mtimespec.tv_sec&&a->st_mtimespec.tv_nsec==b->st_mtimespec.tv_nsec&&
        a->st_ctimespec.tv_sec==b->st_ctimespec.tv_sec&&a->st_ctimespec.tv_nsec==b->st_ctimespec.tv_nsec;
}
static BOOL sc_system_lexical_operand(NSString *path){
    if(!path.length)return NO;
    NSArray *parts=[path componentsSeparatedByString:@"/"];NSString *last=nil;
    for(NSString *part in parts)if(part.length)last=part;
    return last&&![last isEqual:@"."]&&![last isEqual:@".."];
}
static NSString *sc_system_real_directory(NSString *path){
    char resolved[PATH_MAX];return realpath(path.fileSystemRepresentation,resolved)?[NSString stringWithUTF8String:resolved]:nil;
}
static BOOL sc_system_inside(NSString *path,NSString *directory){
    return [path isEqual:directory]||[path hasPrefix:[directory isEqual:@"/"]?@"/":[directory stringByAppendingString:@"/"]];
}
// File staging is descriptor-based and bounded. No existing destination is
// removed until all bytes are staged, checked and synced. Metadata equivalence
// beyond basic permissions is not claimed by this restricted implementation.
static BOOL sc_system_copy_file(NSString *src,NSString *dst,const struct stat *source,const struct stat *target,BOOL exists){
    int input=-1,parent=-1,output=-1;BOOL ok=NO,ownsTemp=NO;char temp[96]={0};struct stat opened,after,current;
    NSString *parentPath=dst.stringByDeletingLastPathComponent,*leaf=dst.lastPathComponent;
    const char *name=leaf.fileSystemRepresentation;if(!name||!leaf.length||strlen(name)>NAME_MAX)return NO;
    input=open(src.fileSystemRepresentation,O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC);
    if(input<0||fstat(input,&opened)||!S_ISREG(opened.st_mode)||opened.st_size<0||!sc_system_stable(source,&opened))goto done;
    parent=open(parentPath.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(parent<0)goto done;
    mode_t mode=(exists?target->st_mode:source->st_mode)&0777;
    for(unsigned attempt=0;attempt<8;attempt++){
        snprintf(temp,sizeof temp,".SimsCopy-%ld-%08x.tmp",(long)getpid(),arc4random());
        output=openat(parent,temp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,mode);
        if(output>=0){ownsTemp=YES;break;}if(errno!=EEXIST)break;
    }
    if(output<0)goto done;if(exists&&fchmod(output,mode))goto done;
    unsigned char buffer[65536];off_t remaining=opened.st_size;
    while(remaining){
        size_t want=remaining>(off_t)sizeof buffer?sizeof buffer:(size_t)remaining;
        ssize_t got=read(input,buffer,want);if(got<0&&errno==EINTR)continue;if(got<=0)goto done;
        size_t sent=0;while(sent<(size_t)got){ssize_t n=write(output,buffer+sent,(size_t)got-sent);
            if(n<0&&errno==EINTR)continue;if(n<=0)goto done;sent+=(size_t)n;}
        remaining-=got;
    }
    ssize_t extra;do{extra=read(input,buffer,1);}while(extra<0&&errno==EINTR);
    if(extra!=0||fsync(output))goto done;
    if(close(output)){output=-1;goto done;}output=-1;
    // Revalidate after blocking staging I/O, immediately before publication.
    // Plain forced rename still is not an inode-CAS against foreign writers.
    if(fstat(input,&after)||!sc_system_stable(&opened,&after)||
        lstat(src.fileSystemRepresentation,&current)||!sc_system_stable(&opened,&current))goto done;
    int present=fstatat(parent,name,&current,AT_SYMLINK_NOFOLLOW);
    if(exists){if(present||!S_ISREG(current.st_mode)||current.st_nlink!=1||!sc_system_stable(target,&current))goto done;}
    else if(!present||errno!=ENOENT)goto done;
    if(exists){if(renameat(parent,temp,parent,name))goto done;}
    else if(renameatx_np(parent,temp,parent,name,RENAME_EXCL))goto done;
    ownsTemp=NO;ok=YES;
    (void)fsync(parent); // no stronger power-loss promise than the copied content
 done:;
    int error=errno;if(output>=0)close(output);if(ownsTemp)unlinkat(parent,temp,0);if(parent>=0)close(parent);if(input>=0)close(input);errno=error;return ok;
}
static int sc_system_copy(NSArray<NSString *> *args,BOOL recursive,BOOL force){
    if(args.count!=2)return 1<<8;
    NSString *src=args[0],*dst=args[1];struct stat source,target,container;BOOL exists=NO;
    if(lstat(src.fileSystemRepresentation,&source)||(!S_ISREG(source.st_mode)&&!S_ISDIR(source.st_mode)))return 1<<8;
    if(lstat(dst.fileSystemRepresentation,&container)==0){
        if(S_ISLNK(container.st_mode))return 1<<8;
        if(S_ISDIR(container.st_mode))dst=[dst stringByAppendingPathComponent:src.lastPathComponent];
    }else if(errno!=ENOENT)return 1<<8;
    if(lstat(dst.fileSystemRepresentation,&target)==0)exists=YES;else if(errno!=ENOENT)return 1<<8;
    if(exists&&sc_system_same(&source,&target))return 1<<8;
    if(S_ISDIR(source.st_mode)){
        // Directory merge/overwrite is deliberately unsupported. Never delete
        // an existing tree to approximate cp. A wholly new -R tree is supported.
        if(!recursive||exists||[src hasSuffix:@"/"])return 1<<8;
        NSString *realSource=sc_system_real_directory(src),*realParent=sc_system_real_directory(dst.stringByDeletingLastPathComponent);
        if(!realSource||!realParent||sc_system_inside(realParent,realSource))return 1<<8;
        return [NSFileManager.defaultManager copyItemAtPath:src toPath:dst error:NULL]?0:1<<8;
    }
    if(exists&&(!force||!S_ISREG(target.st_mode)||target.st_nlink!=1))return 1<<8;
    return sc_system_copy_file(src,dst,&source,&target,exists)?0:1<<8;
}
// No path-based recursive delete. Only an anchored empty directory can be
// removed; -R on a nonempty tree is an explicit unsupported error before writes.
static BOOL sc_system_empty_directory(int parent,const char *name,const struct stat *expected){
    int fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(fd<0)return NO;
    struct stat st;if(fstat(fd,&st)||!sc_system_same(&st,expected)){close(fd);return NO;}
    DIR *directory=fdopendir(fd);if(!directory){int e=errno;close(fd);errno=e;return NO;}
    BOOL empty=YES;
    for(;;){errno=0;struct dirent *entry=readdir(directory);if(!entry){if(errno)empty=NO;break;}
        if(strcmp(entry->d_name,".")&&strcmp(entry->d_name,"..")){empty=NO;errno=ENOTEMPTY;break;}}
    int error=errno;closedir(directory);errno=error;return empty;
}
typedef struct {int parent;struct stat identity;char leaf[NAME_MAX+1];BOOL directory,skip;} SCSystemRemoval;
static int sc_system_remove(NSArray<NSString *> *args,BOOL recursive,BOOL directories,BOOL force){
    if(!args.count)return force?0:1<<8;
    if(args.count>SC_SYSTEM_TOKEN_LIMIT)return 1<<8;
    SCSystemRemoval plans[SC_SYSTEM_TOKEN_LIMIT];memset(plans,0,sizeof plans);
    for(size_t i=0;i<SC_SYSTEM_TOKEN_LIMIT;i++)plans[i].parent=-1;
    int result=1<<8;char cwd[PATH_MAX];if(!getcwd(cwd,sizeof cwd))return result;
    NSString *realCwd=sc_system_real_directory([NSString stringWithUTF8String:cwd]);
    NSMutableArray<NSString *> *operations=[NSMutableArray new];
    @try {
        // Validate every operand and capture every parent before the first write.
        for(NSUInteger i=0;i<args.count;i++){
            NSString *path=args[i];SCSystemRemoval *p=&plans[i];
            if(lstat(path.fileSystemRepresentation,&p->identity)){
                if(errno==ENOENT&&force){p->skip=YES;[operations addObject:@""];continue;}return result;
            }
            p->directory=S_ISDIR(p->identity.st_mode);
            if(p->directory){
                if(!recursive&&!directories)return result;
                NSString *real=sc_system_real_directory(path);
                if(!real||!realCwd||[real isEqual:@"/"]||sc_system_inside(realCwd,real))return result;
            }
            NSString *leaf=path.lastPathComponent;const char *bytes=leaf.fileSystemRepresentation;
            if(!bytes||!leaf.length||strlen(bytes)>NAME_MAX)return result;strlcpy(p->leaf,bytes,sizeof p->leaf);
            p->parent=open(path.stringByDeletingLastPathComponent.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
            if(p->parent<0)return result;
            if(p->directory&&!sc_system_empty_directory(p->parent,p->leaf,&p->identity))return result;
            NSString *realParent=sc_system_real_directory(path.stringByDeletingLastPathComponent);
            if(!realParent)return result;NSString *operation=[realParent stringByAppendingPathComponent:leaf];
            for(NSUInteger j=0;j<i;j++)if(!plans[j].skip){
                NSString *other=operations[j];
                if([operation isEqual:other]||(p->directory&&sc_system_inside(other,operation))||
                    (plans[j].directory&&sc_system_inside(operation,other)))return result;
            }
            [operations addObject:operation];
        }
        result=0;
        for(NSUInteger i=0;i<args.count;i++){
            SCSystemRemoval *p=&plans[i];if(p->skip)continue;struct stat current;
            if(fstatat(p->parent,p->leaf,&current,AT_SYMLINK_NOFOLLOW)||!sc_system_same(&p->identity,&current)||
                (p->identity.st_mode&S_IFMT)!=(current.st_mode&S_IFMT)){result=1<<8;continue;}
            int status=unlinkat(p->parent,p->leaf,p->directory?AT_REMOVEDIR:0);
            if(status)result=1<<8;
        }
    } @finally {for(size_t i=0;i<SC_SYSTEM_TOKEN_LIMIT;i++)if(plans[i].parent>=0)close(plans[i].parent);}
    return result;
}
static int sc_system(const char *cmd){
    if(!cmd)return 0;
    NSArray<NSString *> *words=sc_words(cmd);if(!words.count)return 127<<8;
    BOOL copy=[words[0] isEqual:@"cp"],remove=[words[0] isEqual:@"rm"];
    if(!copy&&!remove)return 127<<8;
    BOOL recursive=NO,force=NO,directories=NO,options=YES;NSMutableArray<NSString *> *args=[NSMutableArray new];
    for(NSUInteger i=1;i<words.count;i++){
        NSString *word=words[i];
        if(options&&[word isEqual:@"--"]){options=NO;continue;}
        if(options&&word.length>1&&[word hasPrefix:@"-"]){
            for(NSUInteger j=1;j<word.length;j++){
                unichar flag=[word characterAtIndex:j];
                if(flag=='R'||(remove&&flag=='r'))recursive=YES;
                else if(flag=='f')force=YES;
                else if(remove&&flag=='d')directories=YES;
                else return 127<<8;
            }
        }else {
            options=NO;if(!sc_system_lexical_operand(word))return 1<<8;
            NSString *path=sc_abs(word);if(!path)return 1<<8;
            if([word hasSuffix:@"/"]){
                // A trailing slash requires a real directory, never a symlink.
                // cp source/ means merge contents, outside this supported subset.
                if(copy&&!args.count)return 1<<8;
                while(path.length>1&&[path hasSuffix:@"/"])path=[path substringToIndex:path.length-1];
                struct stat slashTarget;if(lstat(path.fileSystemRepresentation,&slashTarget)||!S_ISDIR(slashTarget.st_mode))return 1<<8;
            }
            [args addObject:path];
        }
    }
    int result=copy?sc_system_copy(args,recursive,force):sc_system_remove(args,recursive,directories,force);
    SHIMLOG("system literal %{public}s status=%d",copy?"cp":"rm",result>>8);return result;
}

// A missing macOS diagnostic executable normally yields an empty pipe and a failed child status.
// Returning NULL here instead reaches the game's broken string(NULL) branch (+c750fc). For exactly
// its system_profiler query, supply a real EOF stream and report exit 127 at pclose. The game's
// existing empty-property-list handling then records unavailable data. No subprocess or device data
// is fabricated. All other subprocess requests retain the original unsupported behavior.
typedef struct SCProfilerStream {
    FILE *file;
    struct SCProfilerStream *next;
} SCProfilerStream;
static SCProfilerStream *g_profiler_streams;
static os_unfair_lock g_profiler_stream_lock = OS_UNFAIR_LOCK_INIT;
static BOOL sc_profiler_forget(FILE *file) {
    BOOL found = NO;
    os_unfair_lock_lock(&g_profiler_stream_lock);
    SCProfilerStream **link = &g_profiler_streams;
    while (*link) {
        if ((*link)->file == file) { *link = (*link)->next; found = YES; break; }
        link = &(*link)->next;
    }
    os_unfair_lock_unlock(&g_profiler_stream_lock);
    return found;
}
static int sc_profiler_read(void *cookie, char *buffer, int size) {
    (void)cookie; (void)buffer; (void)size;
    return 0;
}
static int sc_profiler_close(void *cookie) {
    SCProfilerStream *stream = cookie;
    sc_profiler_forget(stream->file);  // also handles direct fclose rather than pclose
    free(stream);
    return 0;
}
static FILE *sc_profiler_open(void) {
    SCProfilerStream *stream = calloc(1, sizeof(*stream));
    if (!stream) { errno = ENOMEM; return NULL; }
    FILE *file = funopen(stream, sc_profiler_read, NULL, NULL, sc_profiler_close);
    if (!file) { int saved = errno; free(stream); errno = saved; return NULL; }
    stream->file = file;
    os_unfair_lock_lock(&g_profiler_stream_lock);
    stream->next = g_profiler_streams;
    g_profiler_streams = stream;
    os_unfair_lock_unlock(&g_profiler_stream_lock);
    return file;
}
static BOOL sc_profiler_request(const char *cmd, const char *mode, const void *caller) {
    static const char query[] = "/usr/sbin/system_profiler -xml SPDisplaysDataType SPHardwareDataType SPDiscBurningDataType SPNetworkDataType SPSoftwareDataType";
    if (!cmd || !mode || strcmp(mode, "r") || strcmp(cmd, query)) return NO;
    const struct mach_header *header = _dyld_get_image_header(0);
    if (!header || !sc_main_uuid_ok(header)) return NO;
    uintptr_t base = (uintptr_t)header;
    return base <= UINTPTR_MAX - 0xa9ce30 && (uintptr_t)caller == base + 0xa9ce30;
}
static FILE *sc_popen(const char *cmd, const char *mode) {
    if (sc_profiler_request(cmd, mode, __builtin_return_address(0))) {
        FILE *file = sc_profiler_open();
        static _Atomic int count = 0;
        if (atomic_fetch_add(&count, 1) < 4)
            SHIMLOG("system_profiler unavailable on iOS: diagnostic EOF stream=%p; close reports exit127", file);
        return file;
    }
    SHIMLOG("popen(\"%{public}s\") blocked: iOS has no shell", cmd ? cmd : "(null)");
    errno = ENOSYS; return NULL;
}
static int sc_pclose(FILE *f) {
    if (f && sc_profiler_forget(f)) {
        if (fclose(f) != 0) return -1;
        return 127 << 8;
    }
    errno = ECHILD; return -1;
}
static pid_t sc_fork(void) { SHIMLOG("fork() blocked"); errno = ENOSYS; return -1; }
static int sc_execv(const char *p, char *const a[]) { SHIMLOG("execv(%{public}s) blocked", p ? p : "(null)"); errno = ENOSYS; return -1; }
static int sc_execvp(const char *p, char *const a[]) { SHIMLOG("execvp(%{public}s) blocked", p ? p : "(null)"); errno = ENOSYS; return -1; }
static int sc_execve(const char *p, char *const a[], char *const e[]) { SHIMLOG("execve(%{public}s) blocked", p ? p : "(null)"); errno = ENOSYS; return -1; }

// getpwuid/getpwnam: the simulator has no passwd entry for the host uid (501), so the real call returns NULL.
// Fall back to a synthetic entry for the current user whose home is the app container ($HOME).
static struct passwd *(*real_getpwuid)(uid_t);
static struct passwd *(*real_getpwnam)(const char *);
static struct passwd *sc_fake_pw(void) {
    static struct passwd pw; static char home[PATH_MAX];
    static char name[] = "mobile", pass[] = "*", shell[] = "/bin/sh", gecos[] = "Mobile User", cls[] = "";
    const char *h = getenv("HOME");
    strlcpy(home, h ? h : NSHomeDirectory().fileSystemRepresentation, sizeof home);
    pw = (struct passwd){ .pw_name = name, .pw_passwd = pass, .pw_uid = getuid(), .pw_gid = getgid(),
                          .pw_dir = home, .pw_shell = shell, .pw_gecos = gecos, .pw_class = cls };
    return &pw;
}
static struct passwd *sc_getpwuid(uid_t uid) {
    struct passwd *p = real_getpwuid ? real_getpwuid(uid) : NULL;
    return p ? p : (uid == getuid() ? sc_fake_pw() : NULL);
}
static struct passwd *sc_getpwnam(const char *n) {
    struct passwd *p = real_getpwnam ? real_getpwnam(n) : NULL;
    if (p) return p;
    struct passwd *f = sc_fake_pw();
    return (n && !strcmp(n, f->pw_name)) ? f : NULL;
}

// exit/_exit from game code: log the status and the caller chain (image+offset), then really exit. The game ends
// itself without a crash report when a startup check fails, and this names the check.
static void (*real_exit)(int);
static void (*real__exit)(int);
// os_log is async and the process dies right after exit(), so the chain is written SYNCHRONOUSLY to a file
// (<tmp>/sims_exit.txt, read back after the run) and to stderr, in addition to os_log.
static void sc_log_caller_chain(const char *what, int code) {
    BOOL previousSync = sc_filelog_force_sync; sc_filelog_force_sync = YES;
    @try {
    void *frames[24]; int n = backtrace(frames, 24);
    SHIMLOG("%{public}s(%d) called — caller chain:", what, code);
    const char *tmp = getenv("TMPDIR");
    char path[PATH_MAX]; snprintf(path, sizeof path, "%s/sims_exit.txt", tmp ? tmp : "/tmp");
    FILE *f = fopen(path, "w");
    for (int i = 1; i < n; i++) {
        Dl_info di;
        if (!dladdr(frames[i], &di) || !di.dli_fname) continue;
        const char *b = strrchr(di.dli_fname, '/'); b = b ? b + 1 : di.dli_fname;
        unsigned long off = (unsigned long)((const char *)frames[i] - (const char *)di.dli_fbase);
        SHIMLOG("  #%d %{public}s+0x%lx %{public}s", i, b, off, di.dli_sname ? di.dli_sname : "");
        if (i == 1) { fprintf(stderr, "[SimsCompat] %s(%d) caller chain:\n", what, code);
                      if (f) fprintf(f, "%s(%d) caller chain:\n", what, code); }
        fprintf(stderr, "  #%d %s+0x%lx %s\n", i, b, off, di.dli_sname ? di.dli_sname : "");
        if (f) fprintf(f, "  #%d %s+0x%lx %s\n", i, b, off, di.dli_sname ? di.dli_sname : "");
    }
    fflush(stderr);
    if (f) { fflush(f); fclose(f); }
    sc_filelog_flush();
    } @finally { sc_filelog_force_sync = previousSync; }
}
static void (*real__Exit)(int);
static void sc_exit(int code) { sc_log_caller_chain("exit", code); real_exit(code); __builtin_unreachable(); }
static void sc__exit(int code) { sc_log_caller_chain("_exit", code); real__exit(code); __builtin_unreachable(); }
static void sc__Exit(int code) { sc_log_caller_chain("_Exit", code); real__Exit(code); __builtin_unreachable(); }

#pragma mark - Executable-path virtualization + file-open logging

// The game builds resource paths as dirname(_NSGetExecutablePath()) + "/../res", "/../Resources", etc. On macOS
// the exe is at <bundle>/Contents/MacOS/, so "../res" = <bundle>/Contents/res. On the flat iOS bundle the exe is at
// <bundle>/TheSims4, so "../res" would escape the bundle — and the bundle is read-only on a non-JB device anyway.
// So sc_seed_contents() (see below) builds a writable Contents tree under <container>/Documents/Contents and we
// report a VIRTUAL exe path <container>/Documents/Contents/MacOS/TheSims4, which makes exe-dir = that MacOS/ and
// "../res" -> Documents/Contents/res (a symlink into the bundle's read-only GameData/res). A real, current copy of
// the exe lives at the virtual path, so realpath() and libActivation's on-disk re-read of the 5AOO block succeed.
// NOTE: the exe MUST stay thin arm64 — never fat. libActivation's fat-slice matcher reads the running image's
// cputype via task_for_pid()+mach_vm_region_recurse(), both blocked in the iOS sandbox -> returns NULL -> it then
// dereferences [NULL+4] and segfaults in its dyld initializer (before main). A thin Mach-O skips that whole path.
static char g_virtual_exe[PATH_MAX];
static char g_docs_contents[PATH_MAX];   // <container>/Documents/Contents; set in sc_seed_contents, drives sc_redirect()
#import <CommonCrypto/CommonDigest.h>
#include <stdatomic.h>
#include <dirent.h>
#ifndef SC_DLC_CATALOG_H
#define SC_DLC_CATALOG_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Content evidence only. These are never native installed/mounted/entitlement flags.
typedef struct {
    char pack_id[6];
    uint32_t pack_enum;
    bool full_valid, delta_valid;
    bool external_content; // Complete pair from Documents; never mix halves across roots.
    char full_assets_version[128];
    char delta_assets_version[128];
} SCDLCCatalogEntry;

// Immutable after the first real startup measurement. Calls before configured
// sandbox/bundle paths or during reentrant preparation return false/empty, and
// do not cache an early empty result. No device, account or ownership operation.
static bool sc_dlc_catalog_prepare(void);
static size_t sc_dlc_catalog_count(void);
static const SCDLCCatalogEntry *sc_dlc_catalog_entry(size_t index);
static bool sc_dlc_content_valid(const char *pack_id);
#endif

#ifndef SC_DLC_PATH_CORE_H
#define SC_DLC_PATH_CORE_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdio.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <limits.h>

#define SC_DLC_META_LIMIT 16384
#define SC_DLC_FILE_LIMIT 256
#define SC_DLC_PACK_LIMIT 160

static bool sc_dlc_pack_id(const char *s) {
    if(!s)return false;size_t n=strnlen(s,6);
    if(n!=4 && n!=5)return false;
    if(!((s[0]=='E'||s[0]=='G'||s[0]=='S'||s[0]=='F')&&s[1]=='P'))return false;
    for(size_t i=2;i<n;i++)if(s[i]<'0'||s[i]>'9')return false;
    return true;
}
static bool sc_dlc_relative_limit(const char *s,size_t maxDepth) {
    if(!s || !*s || strnlen(s,PATH_MAX)>=PATH_MAX)return false;
    size_t component=0,depth=1;const char *start=s;
    for(const unsigned char *p=(const unsigned char *)s;;p++){
        unsigned char c=*p;
        if(c=='/' || !c){
            if(!component || (component==1 && start[0]=='.') || (component==2 && start[0]=='.'&&start[1]=='.'))return false;
            if(!c)return true;
            if(++depth>maxDepth)return false;
            start=(const char *)p+1;component=0;
        }else {
            if(c<32 || c>126 || c=='\\' || c==':' || c=='%')return false;
            if(++component>NAME_MAX)return false;
        }
    }
}
static bool sc_dlc_relative(const char *s) {return sc_dlc_relative_limit(s,8);}
// Derive the same sibling folder as native CFBundleCopyBundleURL -> last slash.
// Inputs are configured from that exact CFBundle URL, not from executable virtualization.
static bool sc_dlc_native_prefix(const char *bundle,char *out,size_t capacity) {
    if(!bundle || bundle[0]!='/' || !out || !capacity)return false;
    size_t n=strnlen(bundle,PATH_MAX);if(!n || n>=PATH_MAX)return false;
    while(n>1 && bundle[n-1]=='/')n--;
    if(n<4 || memcmp(bundle+n-4,".app",4))return false;
    size_t parent=n;while(parent && bundle[parent-1]!='/')parent--;
    const char suffix[]="The Sims 4 Packs";
    if(!parent || parent==n-4 || parent+sizeof(suffix)>capacity)return false;
    char result[PATH_MAX];if(parent+sizeof(suffix)>sizeof(result))return false;
    memcpy(result,bundle,parent);memcpy(result+parent,suffix,sizeof(suffix));
    memcpy(out,result,parent+sizeof(suffix));return true;
}
static bool sc_dlc_map_pack_path(const char *path,const char *source,const char *target,char *out,size_t capacity) {
    if(!path || !source || source[0]!='/' || !target || target[0]!='/' || !out)return false;
    size_t p=strnlen(path,PATH_MAX),n=strnlen(source,PATH_MAX),t=strnlen(target,PATH_MAX);
    if(p>=PATH_MAX || n>=PATH_MAX || t>=PATH_MAX || p<n || memcmp(path,source,n) || (path[n] && path[n]!='/'))return false;
    if(!sc_dlc_relative_limit(source+1,64)||!sc_dlc_relative_limit(target+1,64))return false;
    const char *rest=path+n;bool rootSlash=*rest=='/';if(rootSlash)rest++;
    size_t r=strlen(rest),checkLength=r;if(checkLength && rest[checkLength-1]=='/')checkLength--;
    if(*rest){
        char check[PATH_MAX];memcpy(check,rest,checkLength);check[checkLength]=0;
        if(!sc_dlc_relative(check))return false;
        size_t idn=strcspn(check,"/");if(idn>=6)return false;
        char id[6];memcpy(id,check,idn);id[idn]=0;if(!sc_dlc_pack_id(id))return false;
    }
    size_t needed=t+(r?1+r:(rootSlash?1:0))+1;
    if(needed>capacity || needed>PATH_MAX)return false;
    char result[PATH_MAX];memcpy(result,target,t);
    if(r){result[t++]='/';memcpy(result+t,rest,r);t+=r;}else if(rootSlash)result[t++]='/';result[t]=0;
    memcpy(out,result,t+1);return true;
}
// Anchor at a trusted directory fd and reject symlinks at every copied component.
// O_NONBLOCK prevents an unexpected FIFO from blocking before fstat rejects it.
static int sc_dlc_open_child(int root,const char *relative,bool directory) {
    if(root<0 || !sc_dlc_relative(relative)){errno=EINVAL;return -1;}
    char path[PATH_MAX];memcpy(path,relative,strlen(relative)+1);
    int parent=dup(root);if(parent<0)return -1;
    char *part=path;
    for(;;){char *slash=strchr(part,'/');if(slash)*slash=0;
        bool dir=slash || directory;
        int next=openat(parent,part,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|(dir?O_DIRECTORY:O_NONBLOCK));
        int error=errno;close(parent);errno=error;if(next<0)return -1;
        struct stat st;
        if(fstat(next,&st)){error=errno;close(next);errno=error;return -1;}
        if(dir?!S_ISDIR(st.st_mode):!S_ISREG(st.st_mode)){close(next);errno=EINVAL;return -1;}
        if(!slash)return next;parent=next;part=slash+1;
    }
}
typedef struct {char pack_version[128],assets_version[128],base_assets_version[128],game_version[128];} SCDLCVersion;
static bool sc_dlc_ascii_equal(const char *a,size_t length,const char *b) {
    if(length!=strlen(b))return false;
    for(size_t i=0;i<length;i++)if(tolower((unsigned char)a[i])!=(unsigned char)b[i])return false;
    return true;
}
// Parse only bounded textual metadata before the optional opaque #< signature trailer.
// Duplicate recognized fields fail closed. Other sections and unknown fields remain untouched.
static bool sc_dlc_parse_version(const unsigned char *bytes,size_t length,SCDLCVersion *out) {
    if(!bytes || !out || !length || length>SC_DLC_META_LIMIT)return false;
    memset(out,0,sizeof(*out));bool section=false;unsigned fields=0;size_t pos=0,lines=0;
    if(length>=3 && !memcmp(bytes,"\xef\xbb\xbf",3))pos=3;
    while(pos<length){
        if(++lines>512)return false;size_t start=pos;
        while(pos<length && bytes[pos]!='\n' && bytes[pos]!='\r')pos++;
        size_t end=pos;while(pos<length && (bytes[pos]=='\n'||bytes[pos]=='\r'))pos++;
        while(start<end && (bytes[start]==' '||bytes[start]=='\t'))start++;
        while(end>start && (bytes[end-1]==' '||bytes[end-1]=='\t'))end--;
        if(end-start>=2 && bytes[start]=='#' && bytes[start+1]=='<')break;
        for(size_t i=start;i<end;i++)if((bytes[i]<32 && bytes[i]!='\t') || bytes[i]>126)return false;
        if(start==end || bytes[start]=='#'||bytes[start]==';')continue;
        if(bytes[start]=='['){section=sc_dlc_ascii_equal((const char *)bytes+start,end-start,"[version]");continue;}
        if(!section)continue;
        size_t eq=start;while(eq<end && bytes[eq]!='=')eq++;if(eq==end)continue;
        size_t keyEnd=eq;while(keyEnd>start && (bytes[keyEnd-1]==' '||bytes[keyEnd-1]=='\t'))keyEnd--;
        size_t value=eq+1;while(value<end && (bytes[value]==' '||bytes[value]=='\t'))value++;
        char *dest=NULL;unsigned bit=0;
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"packversion")){dest=out->pack_version;bit=1;}
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"assetsversion")){dest=out->assets_version;bit=2;}
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"baseassetsversion")){dest=out->base_assets_version;bit=4;}
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"gameversion")){dest=out->game_version;bit=8;}
        if(dest){size_t n=end-value;if(!n || n>=128 || (fields&bit))return false;memcpy(dest,bytes+value,n);dest[n]=0;fields|=bit;}
    }
    return fields!=0;
}
static bool sc_dlc_same_stat(const struct stat *a,const struct stat *b) {
    return a->st_dev==b->st_dev && a->st_ino==b->st_ino && a->st_size==b->st_size && a->st_mode==b->st_mode &&
        a->st_mtimespec.tv_sec==b->st_mtimespec.tv_sec && a->st_mtimespec.tv_nsec==b->st_mtimespec.tv_nsec &&
        a->st_ctimespec.tv_sec==b->st_ctimespec.tv_sec && a->st_ctimespec.tv_nsec==b->st_ctimespec.tv_nsec;
}
static bool sc_dlc_same_identity(const struct stat *a,const struct stat *b) {
    return a->st_dev==b->st_dev && a->st_ino==b->st_ino && a->st_size==b->st_size && a->st_mode==b->st_mode;
}
// Some iOS named-entry queries omit timestamps. Pin the no-follow name to an
// opened descriptor, and take both full timestamp snapshots from that descriptor.
static bool sc_dlc_stat_child(int parent,const char *name,bool directory,struct stat *result) {
    struct stat named,before,after,finalName;
    if(parent<0||!result||fstatat(parent,name,&named,AT_SYMLINK_NOFOLLOW) ||
       (directory?!S_ISDIR(named.st_mode):!S_ISREG(named.st_mode)))return false;
    int fd=sc_dlc_open_child(parent,name,directory);if(fd<0)return false;
    bool stable=fstat(fd,&before)==0 && sc_dlc_same_identity(&named,&before) &&
        fstatat(parent,name,&finalName,AT_SYMLINK_NOFOLLOW)==0 &&
        sc_dlc_same_identity(&before,&finalName) && fstat(fd,&after)==0 &&
        sc_dlc_same_stat(&before,&after);
    if(stable)*result=after;
    int error=errno;close(fd);errno=error;return stable;
}
static bool sc_dlc_named_stable(int fd,int parent,const char *name,const struct stat *before) {
    struct stat named,after;
    return fd>=0 && before && fstatat(parent,name,&named,AT_SYMLINK_NOFOLLOW)==0 &&
        sc_dlc_same_identity(before,&named) && fstat(fd,&after)==0 && sc_dlc_same_stat(before,&after);
}
#endif

#ifndef SC_DLC_MANIFEST_H
#define SC_DLC_MANIFEST_H
#ifndef SC_DLC_EXPECTED_MANIFEST_SHA256
#define SC_DLC_EXPECTED_MANIFEST_SHA256 "565cb1fcc8623712a14588617d162273e0f061722287fc5151281f2a7716703c"
#endif
#endif


#include "PortContentRoot.h"

typedef struct {SCDLCCatalogEntry entries[SC_DLC_PACK_LIMIT];size_t health_invalid;char health_invalid_ids[SC_DLC_PACK_LIMIT][6];size_t count,invalid,delta_only,discovered,unsupported,incompatible;char unsupported_ids[SC_DLC_PACK_LIMIT][6],incompatible_ids[SC_DLC_PACK_LIMIT][6],incompatible_versions[SC_DLC_PACK_LIMIT][128];uint64_t bytes_read,files_checked;bool roots_absent;} SCDLCMeasurement;
static char sc_dlc_source_root[PATH_MAX],sc_dlc_full_root[PATH_MAX],sc_dlc_content_root[PATH_MAX],sc_dlc_bundle[PATH_MAX],sc_dlc_external_root[PATH_MAX];
static bool sc_dlc_bundled_content,sc_dlc_dynamic_packs;
static _Atomic(bool) sc_dlc_paths_ready;
static _Atomic(unsigned) sc_dlc_catalog_state; // 0 unmeasured,1 measuring,2 immutable ready,3 failed closed.
static SCDLCMeasurement sc_dlc_measured;
static _Atomic(unsigned) sc_dlc_path_lines;
static NSString *sc_dlc_digest(NSData *data) {
    if(data.length>UINT32_MAX)return nil;unsigned char digest[CC_SHA256_DIGEST_LENGTH];CC_SHA256(data.bytes,(CC_LONG)data.length,digest);
    char text[65];for(size_t i=0;i<sizeof(digest);i++)snprintf(text+2*i,3,"%02x",digest[i]);return [NSString stringWithUTF8String:text];
}
static BOOL sc_dlc_string(id value) {
    if(![value isKindOfClass:NSString.class])return NO;
    const char *s=[value UTF8String];return s && strlen(s)==[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}
static BOOL sc_dlc_uint(id value,uint64_t *out) {
    if(![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID())return NO;
    double d=[value doubleValue];if(!isfinite(d)||d<0||d>9007199254740991.0||floor(d)!=d)return NO;*out=(uint64_t)d;return YES;
}
static BOOL sc_dlc_sha_string(id value) {
    if(!sc_dlc_string(value)||[value length]!=64)return NO;
    const char *s=[value UTF8String];for(size_t i=0;i<64;i++)if(!((s[i]>='0'&&s[i]<='9')||(s[i]>='a'&&s[i]<='f')))return NO;return YES;
}
static NSData *sc_dlc_read_at(int root,const char *relative,uint64_t expected,size_t amount,SCDLCMeasurement *measurement) {
    if(!amount || amount>SC_DLC_META_LIMIT)return nil;
    int fd=sc_dlc_open_child(root,relative,false);if(fd<0)return nil;
    struct stat before,after;BOOL ok=fstat(fd,&before)==0 && before.st_size>=0 && (uint64_t)before.st_size==expected && expected>=amount;
    NSMutableData *bytes=ok ? [NSMutableData dataWithLength:amount] : nil;size_t got=0;
    while(ok && got<amount){ssize_t n=pread(fd,(char *)bytes.mutableBytes+got,amount-got,(off_t)got);if(n<0&&errno==EINTR)continue;if(n<=0){ok=NO;break;}got+=(size_t)n;}
    ok=ok && fstat(fd,&after)==0 && sc_dlc_same_stat(&before,&after);int error=errno;close(fd);errno=error;
    if(measurement){measurement->bytes_read+=got;measurement->files_checked++;}
    return ok ? bytes : nil;
}
static BOOL sc_dlc_tree_shape(id tree,BOOL delta) {
    if(![tree isKindOfClass:NSDictionary.class] || [tree count]!=2)return NO;
    NSDictionary *version=tree[@"version"];NSArray *files=tree[@"files"];
    if(![version isKindOfClass:NSDictionary.class] || version.count!=(delta?3:2) || ![files isKindOfClass:NSArray.class] || !files.count || files.count>SC_DLC_FILE_LIMIT)return NO;
    for(NSString *key in (delta ? @[@"packversion",@"assetsversion",@"baseassetsversion"] : @[@"packversion",@"assetsversion"])){
        id value=version[key];if(!sc_dlc_string(value)||![value length]||[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>=128)return NO;
    }
    NSMutableSet *paths=[NSMutableSet new];
    for(id object in files){
        if(![object isKindOfClass:NSDictionary.class]||[object count]!=3)return NO;
        NSDictionary *file=object;id path=file[@"path"];uint64_t size=0;
        if(!sc_dlc_string(path)||!sc_dlc_relative([path UTF8String])||[paths containsObject:path]||!sc_dlc_uint(file[@"bytes"],&size)||!size||size>INT64_MAX)return NO;
        [paths addObject:path];BOOL package=[path hasSuffix:@".package"]||[path hasSuffix:@".world"];
        if(package){
            if(size<12||!sc_dlc_string(file[@"header12"])||[file[@"header12"] length]!=24||![file[@"header12"] hasPrefix:@"44425046"])return NO;
            const char *s=[file[@"header12"] UTF8String];for(size_t i=0;i<24;i++)if(!((s[i]>='0'&&s[i]<='9')||(s[i]>='a'&&s[i]<='f')))return NO;
        }else if(!([path hasSuffix:@".cfg"]||[path hasSuffix:@".ini"])||size>SC_DLC_META_LIMIT||!sc_dlc_sha_string(file[@"sha256"]))return NO;
    }
    NSArray *required=delta ? @[@"Version.ini",@"ResourceClient.cfg",@"ResourceSimulation.cfg",@"ClientDeltaBuild0.package",@"SimulationDeltaBuild0.package"] : @[@"Version.ini",@"ResourceClient.cfg",@"ResourceSimulation.cfg",@"ClientFullBuild0.package",@"SimulationFullBuild0.package"];
    for(NSString *path in required)if(![paths containsObject:path])return NO;return YES;
}
static BOOL sc_dlc_inventory(int directory,NSSet *files,NSSet *directories,NSString *prefix,size_t *seen,size_t *found) {
    int copy=dup(directory);if(copy<0)return NO;DIR *stream=fdopendir(copy);if(!stream){close(copy);return NO;}rewinddir(stream);BOOL valid=YES;
    for(;;){errno=0;struct dirent *entry=readdir(stream);if(!entry){if(errno)valid=NO;break;}
        if(!strcmp(entry->d_name,".")||!strcmp(entry->d_name,".."))continue;
        if(++*seen>SC_DLC_FILE_LIMIT*2){valid=NO;break;}
        NSString *name=[NSString stringWithUTF8String:entry->d_name];struct stat st;
        if(!name||fstatat(directory,entry->d_name,&st,AT_SYMLINK_NOFOLLOW)||
            (!S_ISREG(st.st_mode)&&!S_ISDIR(st.st_mode))||
            !sc_dlc_stat_child(directory,entry->d_name,S_ISDIR(st.st_mode),&st)){valid=NO;break;}
        if(S_ISREG(st.st_mode)&&([name isEqual:@".DS_Store"]||[name hasPrefix:@"._"]))continue;
        NSString *path=prefix.length?[prefix stringByAppendingPathComponent:name]:name;
        if(S_ISDIR(st.st_mode)){
            if(![directories containsObject:path]){valid=NO;break;}
            (*found)++;int child=sc_dlc_open_child(directory,entry->d_name,true);BOOL childOK=child>=0&&sc_dlc_inventory(child,files,directories,path,seen,found);if(child>=0)close(child);if(!childOK){valid=NO;break;}
        }else if(!S_ISREG(st.st_mode)||![files containsObject:path]){valid=NO;break;}else (*found)++;
    }
    closedir(stream);return valid;
}
static BOOL sc_dlc_validate_tree(int root,NSString *pack,NSDictionary *tree,SCDLCVersion *version,SCDLCMeasurement *measurement) {
    if(root<0)return NO;BOOL hasVersion=NO;int packFD=sc_dlc_open_child(root,pack.UTF8String,true);if(packFD<0)return NO;
    struct stat before;BOOL valid=fstat(packFD,&before)==0;
    NSMutableSet *paths=[NSMutableSet new],*directories=[NSMutableSet new];
    for(NSDictionary *file in tree[@"files"]){NSString *path=file[@"path"];[paths addObject:path];NSString *parent=path.stringByDeletingLastPathComponent;while(parent.length){[directories addObject:parent];parent=parent.stringByDeletingLastPathComponent;}}
    size_t seen=0,found=0;valid=valid&&sc_dlc_inventory(packFD,paths,directories,@"",&seen,&found)&&found==paths.count+directories.count;
    for(NSDictionary *file in tree[@"files"]){
        if(!valid)break;uint64_t expected=[file[@"bytes"] unsignedLongLongValue];NSString *relative=file[@"path"];
        BOOL package=file[@"header12"]!=nil;size_t count=package?12:(size_t)expected;
        NSData *data=sc_dlc_read_at(packFD,relative.UTF8String,expected,count,measurement);if(!data){valid=NO;break;}
        if(package){
            const unsigned char *b=data.bytes;char hex[25];for(size_t i=0;i<12;i++)snprintf(hex+2*i,3,"%02x",b[i]);if(strcmp(hex,[file[@"header12"] UTF8String])){valid=NO;break;}
        }else if(![[sc_dlc_digest(data) lowercaseString] isEqual:file[@"sha256"]]){valid=NO;break;}
        if([file[@"path"] isEqual:@"Version.ini"]){
            if(!sc_dlc_parse_version(data.bytes,data.length,version)){valid=NO;break;}NSDictionary *v=tree[@"version"];
            if(strcmp(version->pack_version,[v[@"packversion"] UTF8String])||strcmp(version->assets_version,[v[@"assetsversion"] UTF8String])){valid=NO;break;}
            if(v[@"baseassetsversion"]&&strcmp(version->base_assets_version,[v[@"baseassetsversion"] UTF8String])){valid=NO;break;}hasVersion=YES;
        }
    }
    seen=0;found=0;valid=valid&&hasVersion&&sc_dlc_inventory(packFD,paths,directories,@"",&seen,&found)&&found==paths.count+directories.count&&
        sc_dlc_named_stable(packFD,root,pack.UTF8String,&before);
    close(packFD);return valid;
}
#include "PortPackDiscovery.h"

static bool sc_dlc_measure_failure(const char *stage,int error,const char *pack) {
    SHIMLOG("dlc-content failure stage=%{public}s errno=%d pack=%{public}s",stage,error,pack?pack:"-");
    return false;
}
static const char sc_dlc_native_pack_ids[149][6];
#define SC_CH_PACK_IDS sc_dlc_native_pack_ids
#ifndef SC_CONTENT_HEALTH_CORE_H
#define SC_CONTENT_HEALTH_CORE_H
// Local-presence reference only: no game save, ownership or resource mutation.
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/file.h>
#ifndef SC_CH_PACK_IDS
#error Define SC_CH_PACK_IDS to the existing 149-entry native pack-name table.
#endif
#define SC_CH_COUNT 149
#define SC_CH_LIMIT 4096
#define SC_CH_FILE "reference-v1.txt"
typedef struct { unsigned char ids[SC_CH_COUNT]; char manifest[65]; unsigned char schema; } SCCHReference;
typedef enum { SCCHAllow=0, SCCHGlobalInvalid=1, SCCHPackInvalid=2,
    SCCHReferenceInvalid=3, SCCHStorageFailure=4, SCCHMissing=5 } SCCHReason;
typedef struct { SCCHReason reason; unsigned char missing[SC_CH_COUNT]; size_t missing_count; } SCCHDecision;
static bool sc_ch_hash(const char *s) {
    if(!s||strlen(s)!=64)return false;
    for(size_t i=0;i<64;i++)if(!((s[i]>='0'&&s[i]<='9')||(s[i]>='a'&&s[i]<='f')))return false;
    return true;
}
static bool sc_ch_reference_valid(const SCCHReference *r) {
    if(!r||!sc_ch_hash(r->manifest))return false;
    for(size_t i=0;i<SC_CH_COUNT;i++)if(r->ids[i]>1)return false;
    return true;
}
static bool sc_ch_equal(const SCCHReference *a,const SCCHReference *b) {
    return !memcmp(a->ids,b->ids,SC_CH_COUNT)&&!strcmp(a->manifest,b->manifest);
}
// Schema2 detects incomplete/corrupted local records, not malicious replacement.
static bool sc_ch_completion_hash(const char *bytes,size_t length,char hex[65]) {
    if(length>=SC_CH_LIMIT)return false;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    if(!CC_SHA256(bytes,(CC_LONG)length,digest))return false;
    static const char digits[]="0123456789abcdef";
    for(size_t i=0;i<CC_SHA256_DIGEST_LENGTH;i++){hex[2*i]=digits[digest[i]>>4];hex[2*i+1]=digits[digest[i]&15];}
    hex[64]=0;return true;
}
static size_t sc_ch_encode(const SCCHReference *r,char out[SC_CH_LIMIT]) {
    if(!sc_ch_reference_valid(r))return 0;
    size_t count=0;for(size_t i=0;i<SC_CH_COUNT;i++)if(r->ids[i])count++;
    int n=snprintf(out,SC_CH_LIMIT,"SCLOCALPACKS 2\nmanifest=%s\ncount=%zu\n",r->manifest,count);
    if(n<=0||(size_t)n>=SC_CH_LIMIT)return 0;size_t used=(size_t)n;
    for(size_t i=0;i<SC_CH_COUNT;i++)if(r->ids[i]){
        size_t len=strlen(SC_CH_PACK_IDS[i]);if(used+len+1>=SC_CH_LIMIT)return 0;
        memcpy(out+used,SC_CH_PACK_IDS[i],len);used+=len;out[used++]='\n';
    }
    char hash[65];if(!sc_ch_completion_hash(out,used,hash))return 0;
    n=snprintf(out+used,SC_CH_LIMIT-used,"complete-sha256=%s\n",hash);
    if(n<=0||(size_t)n>=SC_CH_LIMIT-used)return 0;
    return used+(size_t)n;
}
static bool sc_ch_decode(const char *bytes,size_t length,SCCHReference *out) {
    static const char legacy[]="SCLOCALPACKS 1\nmanifest=";
    static const char current[]="SCLOCALPACKS 2\nmanifest=";
    if(!out)return false;memset(out,0,sizeof *out);
    if(!bytes||length>=SC_CH_LIMIT||length<sizeof(current)-1+65||memchr(bytes,0,length))return false;
    bool version2=!memcmp(bytes,current,sizeof(current)-1);
    if(!version2&&memcmp(bytes,legacy,sizeof(legacy)-1))return false;
    size_t p=sizeof(current)-1;memcpy(out->manifest,bytes+p,64);out->manifest[64]=0;p+=64;
    if(!sc_ch_hash(out->manifest)||bytes[p++]!='\n')return false;
    size_t count=0;
    if(version2){
        static const char label[]="count=";
        if(length-p<sizeof(label)||memcmp(bytes+p,label,sizeof(label)-1))return false;p+=sizeof(label)-1;
        size_t start=p;
        while(p<length&&bytes[p]>='0'&&bytes[p]<='9'){
            if(p-start>=3)return false;count=count*10+(size_t)(bytes[p++]-'0');
        }
        if(p==start||p==length||bytes[p++]!='\n'||count>SC_CH_COUNT||(p-start>2&&bytes[start]=='0'))return false;
    }
    int previous=-1;size_t seen=0;
    while(p<length&&(!version2||seen<count)){
        size_t start=p;while(p<length&&bytes[p]!='\n')p++;
        size_t len=p-start;if(p==length||len<4||len>5)return false;p++;
        int found=-1;for(int i=0;i<SC_CH_COUNT;i++)
            if(strlen(SC_CH_PACK_IDS[i])==len&&!memcmp(bytes+start,SC_CH_PACK_IDS[i],len)){found=i;break;}
        if(found<=previous)return false;out->ids[found]=1;previous=found;seen++;
    }
    if(version2){
        static const char footer[]="complete-sha256=";
        if(length-p!=sizeof(footer)-1+65||memcmp(bytes+p,footer,sizeof(footer)-1)||bytes[length-1]!='\n')return false;
        char hash[65];if(!sc_ch_completion_hash(bytes,p,hash)||memcmp(bytes+p+sizeof(footer)-1,hash,64))return false;
    }
    // Legacy records have no completeness proof; this labels format only.
    out->schema=version2?2:1;return true;
}
static SCCHDecision sc_ch_policy(bool measurement_ok,size_t imported_invalid,
                                 int reference_status,const SCCHReference *old,const SCCHReference *current) {
    SCCHDecision d={0};
    if(!measurement_ok||!sc_ch_reference_valid(current)){d.reason=SCCHGlobalInvalid;return d;}
    if(imported_invalid){d.reason=SCCHPackInvalid;return d;}
    if(reference_status<0||reference_status>1||(reference_status==1&&!sc_ch_reference_valid(old))){d.reason=SCCHReferenceInvalid;return d;}
    if(reference_status==1)for(size_t i=0;i<SC_CH_COUNT;i++)if(old->ids[i]&&!current->ids[i]){
        d.missing[i]=1;d.missing_count++;
    }
    if(d.missing_count)d.reason=SCCHMissing;
    return d;
}
// 0=absent, 1=present (including wrong type/symlink), -1=unreadable.
// Only a genuine ENOENT root/pack is intentional absence. No following links.
static int sc_ch_presence(int root,int root_error,const char *id) {
    if(root<0)return root_error==ENOENT?0:-1;
    struct stat s;if(fstatat(root,id,&s,AT_SYMLINK_NOFOLLOW)==0)return 1;
    return errno==ENOENT?0:-1;
}
static bool sc_ch_invalid_import(int full_presence,int delta_presence) {
    return full_presence!=0||delta_presence!=0;
}
static int sc_ch_open_directory(int parent,const char *name) {
    int fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if(fd>=0||errno!=ENOENT)return fd;
    if(mkdirat(parent,name,0700)&&errno!=EEXIST)return -1;
    fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if(fd>=0&&fsync(parent)){int e=errno;close(fd);errno=e;return -1;}
    return fd;
}
static int sc_ch_open_state(const char *home) {
    if(!home||home[0]!='/'){errno=EINVAL;return -1;}
    int a=open(home,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(a<0)return -1;
    const char *parts[]={"Library","Application Support","SimsContentHealth"};
    for(size_t i=0;i<3;i++){
        int b=sc_ch_open_directory(a,parts[i]);int e=errno;close(a);errno=e;if(b<0)return -1;a=b;
    }
    return a;
}
// Read never creates or repairs a malformed/symlink reference. Caller holds lock.
// 0=absent, 1=valid, -1=invalid/I/O error.
static int sc_ch_read_at(int dir,SCCHReference *out) {
    int fd=openat(dir,SC_CH_FILE,O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC);
    if(fd<0)return errno==ENOENT?0:-1;
    struct stat before,after;char bytes[SC_CH_LIMIT];size_t got=0;int result=-1;
    if(fstat(fd,&before)||!S_ISREG(before.st_mode)||before.st_nlink!=1||before.st_size<0||before.st_size>=SC_CH_LIMIT)goto done;
    while(got<(size_t)before.st_size){ssize_t n=read(fd,bytes+got,(size_t)before.st_size-got);
        if(n<0&&errno==EINTR)continue;if(n<=0)goto done;got+=(size_t)n;}
    if(fstat(fd,&after)||before.st_dev!=after.st_dev||before.st_ino!=after.st_ino||before.st_size!=after.st_size||
       before.st_mtimespec.tv_sec!=after.st_mtimespec.tv_sec||before.st_mtimespec.tv_nsec!=after.st_mtimespec.tv_nsec||
       before.st_ctimespec.tv_sec!=after.st_ctimespec.tv_sec||before.st_ctimespec.tv_nsec!=after.st_ctimespec.tv_nsec)goto done;
    result=sc_ch_decode(bytes,got,out)?1:-1;
done:;int e=errno;close(fd);errno=e;return result;
}
static int sc_ch_lock_at(int dir) {
    int fd=openat(dir,"reference.lock",O_RDWR|O_CREAT|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC,0600);
    if(fd<0)return -1;struct stat s;
    if(fstat(fd,&s)||!S_ISREG(s.st_mode)||s.st_nlink!=1||flock(fd,LOCK_EX|LOCK_NB)){
        int e=errno;close(fd);errno=e;return -1;
    }
    return fd;
}
static int sc_ch_read_locked(int dir,SCCHReference *out) {
    int lock=sc_ch_lock_at(dir);if(lock<0)return -1;
    int result=sc_ch_read_at(dir,out),e=errno;close(lock);errno=e;return result;
}
// Compare-and-replace under an advisory per-container lock. Never accept stale UI
// approval or silently reset an unreadable/changed reference. All buffers bounded.
static bool sc_ch_commit_at(int dir,int expected_status,const SCCHReference *expected,const SCCHReference *current) {
    if(expected_status<0||expected_status>1||(expected_status==1&&!sc_ch_reference_valid(expected)))return false;
    char bytes[SC_CH_LIMIT],temp[96]={0};size_t length=sc_ch_encode(current,bytes);if(!length)return false;
    int lock=sc_ch_lock_at(dir);if(lock<0)return false;
    SCCHReference actual={0};int status=sc_ch_read_at(dir,&actual);bool ok=false,owns_temp=false;int fd=-1;
    if(status<0||status!=expected_status||(status==1&&!sc_ch_equal(&actual,expected)))goto done;
    // Only a complete schema2 record may skip writing. Upgrade legacy records
    // solely here, after the existing lock and expected-reference comparison.
    if(status==1&&actual.schema==2&&sc_ch_equal(&actual,current)){ok=true;goto done;}
    // O_EXCL + random suffix, rather than replacing another writer's temporary.
    for(unsigned i=0;i<8;i++){
        snprintf(temp,sizeof temp,".reference-%ld-%08x.tmp",(long)getpid(),arc4random());
        fd=openat(dir,temp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
        if(fd>=0){owns_temp=true;break;}
        if(errno!=EEXIST)break;
    }
    if(fd<0)goto done;
    size_t sent=0;while(sent<length){ssize_t n=write(fd,bytes+sent,length-sent);
        if(n<0&&errno==EINTR)continue;if(n<=0)goto done;sent+=(size_t)n;}
    if(fsync(fd))goto done;
    if(close(fd)){fd=-1;goto done;}fd=-1;
    if(renameat(dir,temp,dir,SC_CH_FILE))goto done;owns_temp=false;
    // A failed directory sync is not reported as durable acceptance. If rename
    // happened, next run validates whichever complete reference survived.
    if(fsync(dir))goto done;ok=true;
done:;int e=errno;if(fd>=0)close(fd);if(owns_temp)unlinkat(dir,temp,0);close(lock);errno=e;return ok;
}
#endif

#include "PortPackCatalog.h"

static bool sc_dlc_measure(NSData *manifest,const char *expectedHash,int documents,int external,int bundle,bool dynamicPacks,SCDLCMeasurement *result) {
    memset(result,0,sizeof(*result));
    if(!manifest || !manifest.length || manifest.length>4*1024*1024 || !expectedHash)return sc_dlc_measure_failure("manifest-read",0,NULL);
    if(strcmp(sc_dlc_digest(manifest).UTF8String,expectedHash))return sc_dlc_measure_failure("manifest-hash",0,NULL);
    id object=[NSJSONSerialization JSONObjectWithData:manifest options:0 error:NULL];
    if(![object isKindOfClass:NSDictionary.class]||[object count]!=5)return sc_dlc_measure_failure("manifest-schema",0,NULL);
    NSDictionary *m=object;uint64_t schema=0;
    if(!sc_dlc_uint(m[@"schema_version"],&schema)||schema!=1||![m[@"content_only"] isKindOfClass:NSNumber.class]||CFGetTypeID((__bridge CFTypeRef)m[@"content_only"])!=CFBooleanGetTypeID()||![m[@"content_only"] boolValue]||!sc_dlc_string(m[@"base_game_version"])||!sc_dlc_sha_string(m[@"base_default_ini_sha256"]))return sc_dlc_measure_failure("manifest-schema",0,NULL);
    NSArray *packs=m[@"packs"];if(![packs isKindOfClass:NSArray.class]||packs.count>SC_DLC_PACK_LIMIT)return sc_dlc_measure_failure("manifest-schema",0,NULL);
    NSMutableSet *ids=[NSMutableSet new],*enums=[NSMutableSet new];
    for(id object in packs){
        if(![object isKindOfClass:NSDictionary.class]||[object count]!=4)return sc_dlc_measure_failure("tree-shape",0,NULL);NSDictionary *pack=object;uint64_t value=0;id name=pack[@"id"];
        if(!sc_dlc_string(name)||!sc_dlc_pack_id([name UTF8String])||[ids containsObject:name]||!sc_dlc_uint(pack[@"enum"],&value)||!value||value>UINT32_MAX||[enums containsObject:pack[@"enum"]])return sc_dlc_measure_failure("tree-shape",0,sc_dlc_string(name)&&sc_dlc_pack_id([name UTF8String])?[name UTF8String]:NULL);
        [ids addObject:name];[enums addObject:pack[@"enum"]];
        for(NSString *tree in @[@"full",@"delta"])if(pack[tree]!=NSNull.null && !sc_dlc_tree_shape(pack[tree],[tree isEqual:@"delta"]))return sc_dlc_measure_failure("tree-shape",0,[name UTF8String]);
        if(pack[@"full"]==NSNull.null && pack[@"delta"]==NSNull.null)return sc_dlc_measure_failure("tree-shape",0,[name UTF8String]);
    }
    // Validate the signed base metadata before comparing DLC delta revisions.
    int baseFD=sc_dlc_open_child(bundle,"GameData/Resources/Default.ini",false);struct stat baseStat;
    int baseError=baseFD<0?errno:0;int baseStatResult=baseFD>=0?fstat(baseFD,&baseStat):-1;
    if(baseFD>=0&&baseStatResult)baseError=errno;
    BOOL baseOK=baseFD>=0 && baseStatResult==0 && baseStat.st_size>0 && baseStat.st_size<=SC_DLC_META_LIMIT;if(baseFD>=0)close(baseFD);if(!baseOK)return sc_dlc_measure_failure("base-metadata",baseError,NULL);
    NSData *base=sc_dlc_read_at(bundle,"GameData/Resources/Default.ini",(uint64_t)baseStat.st_size,(size_t)baseStat.st_size,result);SCDLCVersion baseVersion;
    int baseReadError=base?0:errno;
    if(!base || ![sc_dlc_digest(base) isEqual:m[@"base_default_ini_sha256"]] || !sc_dlc_parse_version(base.bytes,base.length,&baseVersion) || strcmp(baseVersion.game_version,[m[@"base_game_version"] UTF8String]))return sc_dlc_measure_failure("base-metadata",baseReadError,NULL);
    int roots[4]={-1,-1,-1,-1},errors[4]={ENOENT,ENOENT,ENOENT,ENOENT};
    struct stat before[4];BOOL rootsStable=YES;
    for(size_t i=0;i<4;i++){
        int parent=i<2?documents:external;if(parent<0)continue;
        roots[i]=sc_dlc_open_child(parent,i%2?"Delta":"The Sims 4 Packs",true);errors[i]=roots[i]<0?errno:0;
        if(roots[i]<0&&errors[i]!=ENOENT)SHIMLOG("dlc-content failure stage=root-open root=%u errno=%d",(unsigned)i,errors[i]);
        if(roots[i]>=0&&fstat(roots[i],&before[i])){SHIMLOG("dlc-content failure stage=root-stability root=%u errno=%d",(unsigned)i,errno);rootsStable=NO;}
    }
    BOOL absent=YES;for(size_t i=0;i<4;i++)if(roots[i]>=0||errors[i]!=ENOENT)absent=NO;
    result->roots_absent=absent;
    for(NSDictionary *pack in packs){
        if(pack[@"full"]==NSNull.null){result->delta_only++;continue;}
        const char *identifier=[pack[@"id"] UTF8String];
        int fp=sc_ch_presence(roots[0],errors[0],identifier),dp=sc_ch_presence(roots[1],errors[1],identifier);
        // Bundle priority is per complete pair. A partial, invalid, or unreadable
        // bundled pair blocks fallback; external halves can never complete it.
        size_t selected=external>=0&&fp==0&&dp==0?2:0;
        if(selected){fp=sc_ch_presence(roots[2],errors[2],identifier);dp=sc_ch_presence(roots[3],errors[3],identifier);}
        SCDLCVersion f={0},d={0};BOOL valid=sc_dlc_validate_tree(roots[selected],pack[@"id"],pack[@"full"],&f,result);
        BOOL hasDelta=pack[@"delta"]!=NSNull.null;
        if(valid&&hasDelta)valid=sc_dlc_validate_tree(roots[selected+1],pack[@"id"],pack[@"delta"],&d,result)&&
            !strcmp(f.assets_version,d.base_assets_version)&&!strcmp(d.pack_version,baseVersion.game_version);
        if(!valid){
            if(!result->invalid)SHIMLOG("dlc-content failure stage=pack-content pack=%{public}s",identifier);
            result->invalid++;
            if(sc_ch_invalid_import(fp,dp))strlcpy(result->health_invalid_ids[result->health_invalid++],identifier,6);
            continue;
        }
        SCDLCCatalogEntry *entry=&result->entries[result->count++];strlcpy(entry->pack_id,identifier,sizeof entry->pack_id);
        entry->pack_enum=[pack[@"enum"] unsignedIntValue];entry->full_valid=true;entry->delta_valid=hasDelta;
        entry->external_content=selected==2;
        strlcpy(entry->full_assets_version,f.assets_version,sizeof entry->full_assets_version);
        strlcpy(entry->delta_assets_version,d.assets_version,sizeof entry->delta_assets_version);
    }
    if(dynamicPacks&&!sc_port_pack_discovery(roots,errors,external>=0,packs,baseVersion.game_version,result)){SHIMLOG("dlc-content failure stage=dynamic-discovery");rootsStable=NO;}
    for(size_t i=0;i<4;i++)if(roots[i]>=0){
        int parent=i<2?documents:external;
        if(rootsStable){bool stable=sc_dlc_named_stable(roots[i],parent,i%2?"Delta":"The Sims 4 Packs",&before[i]);
            if(!stable){
                SHIMLOG("dlc-content failure stage=root-stability root=%u errno=%d",(unsigned)i,errno);
                rootsStable=NO;}}
        close(roots[i]);
    }
    return rootsStable;
}
static void sc_dlc_setup_paths(void) {
    if(atomic_load_explicit(&sc_dlc_paths_ready,memory_order_acquire))return;
    SCPortContentRoot content;
    if(!sc_port_process_content_root(&content))return;
    @try {
        NSString *bundle=NSBundle.mainBundle.bundlePath;
        const char *b=bundle.fileSystemRepresentation,*d=content.path;
        if(!b||!d||!sc_dlc_native_prefix(b,sc_dlc_source_root,sizeof(sc_dlc_source_root))||strlen(b)>=sizeof(sc_dlc_bundle)||strlen(d)>=sizeof(sc_dlc_content_root))return;
        strlcpy(sc_dlc_bundle,b,sizeof(sc_dlc_bundle));strlcpy(sc_dlc_content_root,d,sizeof(sc_dlc_content_root));
        NSString *external=[NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        if(!external.fileSystemRepresentation||strlcpy(sc_dlc_external_root,external.fileSystemRepresentation,sizeof sc_dlc_external_root)>=sizeof sc_dlc_external_root)return;
        sc_dlc_bundled_content=content.bundled;
        if(!sc_port_content_mode(NSBundle.mainBundle.infoDictionary[@"PortToIosDynamicPacks"],&sc_dlc_dynamic_packs))return;
        int n=snprintf(sc_dlc_full_root,sizeof(sc_dlc_full_root),"%s/The Sims 4 Packs",d);if(n<=0||(size_t)n>=sizeof(sc_dlc_full_root))return;
        atomic_store_explicit(&sc_dlc_paths_ready,true,memory_order_release);
    } @finally {close(content.descriptor);}
}
static bool sc_dlc_catalog_prepare(void) {
    unsigned state=atomic_load_explicit(&sc_dlc_catalog_state,memory_order_acquire);if(state==2)return true;if(state)return false;
    if(!atomic_load_explicit(&sc_dlc_paths_ready,memory_order_acquire)){SHIMLOG("dlc-content failure stage=root-open root=paths errno=0");return false;}
    unsigned expected=0;if(!atomic_compare_exchange_strong(&sc_dlc_catalog_state,&expected,1))return expected==2;
    BOOL valid=NO;
    @autoreleasepool {
        SCPortContentRoot content;
        BOOL contentReady=sc_port_process_content_root(&content);
        int contentError=contentReady?0:errno;
        int bundle=open(sc_dlc_bundle,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        int bundleError=bundle<0?errno:0;
        int docs=contentReady?content.descriptor:-1;
        int external=sc_dlc_bundled_content?open(sc_dlc_external_root,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC):-1;
        int externalError=sc_dlc_bundled_content&&external<0?errno:0;
        if(!contentReady)SHIMLOG("dlc-content failure stage=root-open root=content errno=%d",contentError);
        if(bundle<0)SHIMLOG("dlc-content failure stage=root-open root=bundle errno=%d",bundleError);
        if(sc_dlc_bundled_content&&external<0)SHIMLOG("dlc-content failure stage=root-open root=external errno=%d",externalError);
        if(sc_dlc_bundled_content&&external<0&&docs>=0){close(docs);docs=-1;}
        if(contentReady&&strcmp(content.path,sc_dlc_content_root)){SHIMLOG("dlc-content failure stage=root-stability root=content errno=0");close(docs);docs=-1;}
        int manifestFD=sc_dlc_open_child(bundle,"GameData/SimsPackManifest.json",false);struct stat st;
        if(bundle>=0&&manifestFD<0)SHIMLOG("dlc-content failure stage=manifest-read errno=%d",errno);
        if(bundle>=0&&docs>=0&&manifestFD>=0){
            int statResult=fstat(manifestFD,&st);
            if(statResult||st.st_size<=0||st.st_size>4*1024*1024)SHIMLOG("dlc-content failure stage=manifest-read errno=%d",statResult?errno:0);
            if(!statResult&&st.st_size>0&&st.st_size<=4*1024*1024){
            size_t n=(size_t)st.st_size;NSMutableData *data=[NSMutableData dataWithLength:n];size_t got=0;
            int readError=0;while(got<n){ssize_t k=pread(manifestFD,(char *)data.mutableBytes+got,n-got,(off_t)got);if(k<0&&errno==EINTR)continue;if(k<=0){readError=k<0?errno:0;break;}got+=(size_t)k;}
            if(got!=n)SHIMLOG("dlc-content failure stage=manifest-read errno=%d",readError);
            // A freshly imported directory can settle its metadata during the
            // first scan. Retry once from a fresh measurement; every hash,
            // identity, version and before/after stability check still applies.
            for(unsigned attempt=0;got==n&&!valid&&attempt<2;attempt++)
                valid=sc_dlc_measure(data,SC_DLC_EXPECTED_MANIFEST_SHA256,docs,external,bundle,sc_dlc_dynamic_packs,&sc_dlc_measured);
            }
        }
        if(manifestFD>=0)close(manifestFD);if(bundle>=0)close(bundle);if(docs>=0)close(docs);if(external>=0)close(external);
    }
    if(!valid)memset(&sc_dlc_measured,0,sizeof(sc_dlc_measured));
    atomic_store_explicit(&sc_dlc_catalog_state,valid?2:3,memory_order_release);
    SHIMLOG("dlc-content measured=%d valid=%lu invalid=%lu delta_only=%lu roots_absent=%d files=%llu small_bytes=%llu",valid,(unsigned long)sc_dlc_measured.count,(unsigned long)sc_dlc_measured.invalid,(unsigned long)sc_dlc_measured.delta_only,sc_dlc_measured.roots_absent,(unsigned long long)sc_dlc_measured.files_checked,(unsigned long long)sc_dlc_measured.bytes_read);
    return valid;
}
static size_t sc_dlc_catalog_count(void) {return sc_dlc_catalog_prepare()?sc_dlc_measured.count:0;}
static const SCDLCCatalogEntry *sc_dlc_catalog_entry(size_t index) {return sc_dlc_catalog_prepare()&&index<sc_dlc_measured.count?&sc_dlc_measured.entries[index]:NULL;}
static bool sc_dlc_content_valid(const char *id) {
    if(!sc_dlc_pack_id(id)||!sc_dlc_catalog_prepare())return false;
    for(size_t i=0;i<sc_dlc_measured.count;i++)if(!strcmp(sc_dlc_measured.entries[i].pack_id,id))return true;return false;
}
static bool sc_dlc_redirect_pack(const char *path,char *out,size_t size) {
    if(!atomic_load_explicit(&sc_dlc_paths_ready,memory_order_acquire)||!sc_dlc_map_pack_path(path,sc_dlc_source_root,sc_dlc_full_root,out,size))return false;
    unsigned n=atomic_load(&sc_dlc_path_lines);while(n<8&&!atomic_compare_exchange_weak(&sc_dlc_path_lines,&n,n+1)){}
    if(n<8)SHIMLOG("dlc-path root=real-bundle-sibling result=sandbox-mapped");return true;
}

// Include after the content-catalog API/implementation. Root provides the fatal
// function and verifies the actual guard-release GOT binding after rebinding.
// No executable writes, profile dependency, native mount-bit writes or UI.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>
#include <string.h>

static void sc_dlc_native_fatal(const char *reason) __attribute__((noreturn));

#ifndef SC_DLC_NATIVE_MAIN_BASE
#include <mach/mach.h>
#include <mach-o/dyld.h>
static uintptr_t sc_dlc_native_image_base(void) {
    return (uintptr_t)_dyld_get_image_header(0);
}
static bool sc_dlc_native_safe_read(uintptr_t address, void *output, size_t length) {
    vm_size_t actual = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)address,
                            (vm_size_t)length, (vm_address_t)output, &actual) == KERN_SUCCESS && actual == length;
}
#define SC_DLC_NATIVE_MAIN_BASE() sc_dlc_native_image_base()
#define SC_DLC_NATIVE_READ(address, output, length) sc_dlc_native_safe_read(address, output, length)
#endif

typedef void *(*SCDLCNativePublisher)(void *registry);
typedef void (*SCDLCNativeEntitle)(void *registry, uint32_t pack, bool owned);
typedef void (*SCDLCNativeCatalogComplete)(void *registry);

#ifndef SC_DLC_NATIVE_PUBLISHER
#define SC_DLC_NATIVE_PUBLISHER(base) ((SCDLCNativePublisher)((base) + 0x2010dacu))
#define SC_DLC_NATIVE_ENTITLE(base) ((SCDLCNativeEntitle)((base) + 0x200f980u))
#define SC_DLC_NATIVE_COMPLETE(base) ((SCDLCNativeCatalogComplete)((base) + 0x20104c8u))
#endif

// Inline SCNativeDLCGuards.inc here when composing a standalone full shim.
// Exact ARM64 words from this Main identity; call span includes the reviewed static BL alias.
static const uint32_t sc_dlc_guard_publisher[] = {
    0x90005309u, 0xf943f928u, 0xf903f920u, 0xaa0803e0u, 0xd65f03c0u
};
static const uint32_t sc_dlc_guard_entitle[] = {
    0xd10103ffu, 0xa90157f6u, 0xa9024ff4u, 0xa9037bfdu, 0x9100c3fdu, 0xaa0203f4u,
    0xaa0003f3u, 0xb90007e1u, 0x91002015u, 0xf9400c09u, 0xaa1503e3u, 0xb40001e9u,
    0xaa1503e8u, 0xb940212au, 0x6b01015fu, 0x1a9fb7eau, 0x9a89b108u, 0xf86a5929u,
    0xb5ffff69u, 0xaa1503e3u, 0xeb15011fu, 0x540000a0u, 0xb9402109u, 0xaa0803e3u,
    0x6b01013fu, 0x540000edu, 0x910023e8u, 0x910013e2u, 0xaa1303e0u, 0xaa0303e1u,
    0x94000514u, 0xf94007e8u, 0x3940e109u, 0x5280008au, 0x7100029fu, 0x1a9f114au,
    0x121d7929u, 0x2a0a0129u, 0x3900e109u, 0xf9400e69u, 0xb40001e9u, 0xb94007e1u,
    0xaa1503e8u, 0xb940212au, 0x6b01015fu, 0x1a9fb7eau, 0x9a89b108u, 0xf86a5929u,
    0xb5ffff69u, 0xeb15011fu, 0x540000a0u, 0xb9402109u, 0xaa0803f5u, 0x6b09003fu,
    0x5400010au, 0x910023e8u, 0x910013e2u, 0xaa1303e0u, 0xaa1503e1u, 0x940004f7u,
    0xf94007e8u, 0xb94007e1u, 0x3940e109u, 0x5280010au, 0x7100029fu, 0x1a8a13eau,
    0x121c7929u, 0x2a0a0129u, 0x3900e109u, 0xaa1303e0u, 0x940001dbu, 0xa9437bfdu,
    0xa9424ff4u, 0xa94157f6u, 0x910103ffu, 0xd65f03c0u
};
static const uint32_t sc_dlc_guard_catalog_complete[] = {
    0x52800028u, 0x39010008u, 0xd65f03c0u
};
static const uint32_t sc_dlc_guard_ctor_thunk[] = {
    0x17fffe26u
};
static const uint32_t sc_dlc_guard_publish_call_span[] = {
    0xaa0003f4u, 0x94304dfcu, 0xaa1403e0u, 0x943bcb1du, 0x39c17fe8u
};
static const char sc_dlc_native_pack_ids[149][6] = {
    "SP01", "GP01", "EP01", "SP02", "FP01", "GP02", "SP03", "SP04", "EP02", "GP03", "SP05", "SP06",
    "SP07", "SP08", "SP09", "SP10", "GP04", "GP05", "GP06", "GP07", "GP08", "GP09", "GP10", "EP03",
    "EP04", "EP05", "EP06", "EP07", "EP08", "EP09", "EP10", "SP11", "SP12", "SP13", "SP14", "SP15",
    "SP16", "SP17", "SP18", "SP19", "SP20", "SP21", "SP22", "SP23", "SP24", "SP25", "SP26", "SP27",
    "SP28", "SP29", "SP30", "EP11", "EP12", "EP13", "EP14", "EP15", "EP16", "EP17", "EP18", "EP19",
    "EP20", "GP11", "GP12", "GP13", "GP14", "GP15", "GP16", "GP17", "GP18", "GP19", "GP20", "SP31",
    "SP32", "SP33", "SP34", "SP35", "SP36", "SP37", "SP38", "SP39", "SP40", "SP41", "SP42", "SP43",
    "SP44", "SP45", "SP46", "SP47", "SP48", "SP49", "SP50", "SP51", "SP52", "SP53", "SP54", "SP55",
    "SP56", "SP57", "SP58", "SP59", "SP60", "SP61", "SP62", "SP63", "SP64", "SP65", "SP66", "SP67",
    "SP68", "SP69", "SP70", "SP71", "SP72", "SP73", "SP74", "SP75", "SP76", "SP77", "SP78", "SP79",
    "SP80", "SP81", "SP82", "SP83", "SP84", "SP85", "SP86", "SP87", "SP88", "SP89", "SP90", "SP91",
    "SP92", "SP93", "SP94", "SP95", "SP96", "SP97", "SP98", "SP99", "EP21", "EP22", "EP23", "EP24",
    "EP25", "EP26", "EP27", "EP28", "EP29"
};


typedef struct {
    uintptr_t base;
    SCDLCNativePublisher publish;
    SCDLCNativeEntitle entitle;
    SCDLCNativeCatalogComplete complete;
    uint32_t ids[149];
    size_t count;
    bool catalog_measured, catalog_consistent;
} SCNativeDLCState;
static SCNativeDLCState sc_dlc_native_state;
static _Atomic(bool) sc_dlc_native_prepared;
static atomic_flag sc_dlc_native_publishing = ATOMIC_FLAG_INIT;

static bool sc_dlc_native_words_match(uintptr_t address, const void *expected, size_t length) {
    // Largest guard is the complete 304-byte native entitlement setter.
    uint8_t observed[512];
    return length <= sizeof observed && SC_DLC_NATIVE_READ(address, observed, length) && !memcmp(observed, expected, length);
}

static bool sc_dlc_native_uuid_matches(uintptr_t base) {
    const uint8_t expected[16] = {0x7e,0xb2,0x54,0x78,0xee,0xf2,0x3a,0x1d,0x94,0x69,0xbf,0xa4,0xa6,0xcb,0x31,0x76};
    uint32_t header[8];
    uint8_t commands[32768];
    if (!base || !SC_DLC_NATIVE_READ(base, header, sizeof header) ||
        header[0] != 0xfeedfacfu || header[1] != 0x0100000cu || header[3] != 2 ||
        !header[4] || header[4] > 128 || header[5] > sizeof commands ||
        !SC_DLC_NATIVE_READ(base + sizeof header, commands, header[5])) return false;
    size_t position = 0;
    bool found = false;
    for (uint32_t i = 0; i < header[4]; i++) {
        uint32_t type, length;
        if (position + 8 > header[5]) return false;
        memcpy(&type, commands + position, 4);
        memcpy(&length, commands + position + 4, 4);
        if (length < 8 || length > header[5] - position) return false;
        if (type == 0x1b) {
            if (found || length != 24 || memcmp(commands + position + 8, expected, sizeof expected)) return false;
            found = true;
        }
        position += length;
    }
    return found && position == header[5];
}

// ABI validation succeeds even when content is absent/invalid: such launches
// must still execute the original native publication and ordinary base game.
static bool sc_dlc_native_startup_prepare(void) {
    if (atomic_load_explicit(&sc_dlc_native_prepared, memory_order_acquire)) return true;
    uintptr_t base = SC_DLC_NATIVE_MAIN_BASE();
    if (!sc_dlc_native_uuid_matches(base) ||
        !sc_dlc_native_words_match(base + 0x13fc4c0u, sc_dlc_guard_publish_call_span, sizeof sc_dlc_guard_publish_call_span) ||
        !sc_dlc_native_words_match(base + 0x200fcb4u, sc_dlc_guard_ctor_thunk, sizeof sc_dlc_guard_ctor_thunk) ||
        !sc_dlc_native_words_match(base + 0x2010dacu, sc_dlc_guard_publisher, sizeof sc_dlc_guard_publisher) ||
        !sc_dlc_native_words_match(base + 0x200f980u, sc_dlc_guard_entitle, sizeof sc_dlc_guard_entitle) ||
        !sc_dlc_native_words_match(base + 0x20104c8u, sc_dlc_guard_catalog_complete, sizeof sc_dlc_guard_catalog_complete)) return false;
    SCNativeDLCState next = {0};
    next.base = base;
    next.publish = SC_DLC_NATIVE_PUBLISHER(base);
    next.entitle = SC_DLC_NATIVE_ENTITLE(base);
    next.complete = SC_DLC_NATIVE_COMPLETE(base);
    next.catalog_measured = sc_dlc_catalog_prepare();
    next.catalog_consistent = next.catalog_measured;
    if (next.catalog_measured) {
        size_t count = sc_dlc_catalog_count();
        if (count > 149) next.catalog_consistent = false;
        else for (size_t i = 0; i < count; i++) {
            const SCDLCCatalogEntry *entry = sc_dlc_catalog_entry(i);
            if (!entry || !entry->full_valid || !entry->delta_valid ||
                !entry->pack_enum || entry->pack_enum > 149 ||
                memcmp(entry->pack_id, sc_dlc_native_pack_ids[entry->pack_enum - 1], 6)) {
                next.catalog_consistent = false;
                break;
            }
            for (size_t j = 0; j < next.count; j++)
                if (next.ids[j] == entry->pack_enum) next.catalog_consistent = false;
            if (!next.catalog_consistent) break;
            next.ids[next.count++] = entry->pack_enum;
        }
    }
    if (!next.catalog_consistent) next.count = 0;
    sc_dlc_native_state = next;
    atomic_store_explicit(&sc_dlc_native_prepared, true, memory_order_release);
    return true;
}

// Call FIRST in sc_profile_guard_release, using that wrapper's own return PC.
// The one statically patched native call aliases guard_release only as a route;
// registry must NEVER be passed to the real C++ guard-release implementation.
static bool sc_dlc_publish_if_callsite(void *registry, uintptr_t caller) {
    uintptr_t base = SC_DLC_NATIVE_MAIN_BASE();
    if (!base || caller != base + 0x13fc4d0u) return false;
    if (!atomic_load_explicit(&sc_dlc_native_prepared, memory_order_acquire) ||
        sc_dlc_native_state.base != base || !sc_dlc_native_state.publish)
        sc_dlc_native_fatal("DLC native publication reached without validated startup preparation");
    if (atomic_flag_test_and_set_explicit(&sc_dlc_native_publishing, memory_order_acquire))
        sc_dlc_native_fatal("Reentrant native DLC registry construction/publication");
    if (registry && sc_dlc_native_state.count) {
        uint8_t object[72];
        if (((uintptr_t)registry & 7u) || !SC_DLC_NATIVE_READ((uintptr_t)registry, object, sizeof object))
            sc_dlc_native_fatal("DLC native constructor returned an unreadable registry");
        // Complete constructor, initialized allocator, explicit-self setters.
        // Build the entire local catalog before the original global publication.
        for (size_t i = 0; i < sc_dlc_native_state.count; i++)
            sc_dlc_native_state.entitle(registry, sc_dlc_native_state.ids[i], true);
        sc_dlc_native_state.complete(registry);
    }
    // Exactly once for empty/invalid/missing catalogs as well as valid imports.
    // Native old-pointer return is unused at this reviewed call site.
    (void)sc_dlc_native_state.publish(registry);
    atomic_flag_clear_explicit(&sc_dlc_native_publishing, memory_order_release);
    return true;
}

// Native collection integration for game 1.130. Compose after SCNativeDLCPublish.inc.
// Requires -fexceptions for cleanup on unwind. Shop offers are optional;
// native current-locale Product rows and the default entitlement DB are not.
// Root owns the four UI/import BL aliases and required import-binding preflight.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>
#include <string.h>
// Generated from verified 1.130.60.1230 __text; expected adapter call aliases included.
static const unsigned char sc_ui_guard_collection_callback[] = {
    0xff,0x03,0x01,0xd1,0xf4,0x4f,0x02,0xa9,0xfd,0x7b,0x03,0xa9,0xfd,0xc3,0x00,0x91,
    0xf3,0x03,0x00,0xaa,0x88,0xf8,0xff,0x97,0x40,0x08,0x00,0x34,0x81,0x3b,0x00,0xd0,
    0x21,0x80,0x36,0x91,0xe0,0x03,0x13,0xaa,0x22,0x00,0x80,0x52,0xec,0xcc,0xfc,0x97,
    0x80,0x07,0x00,0x34,0x60,0x06,0x40,0xf9,0xe1,0x17,0x00,0xd0,0x21,0xb0,0x0b,0x91,
    0x88,0x80,0xfe,0x97,0x08,0x00,0x40,0xb9,0x09,0x0d,0x00,0x51,0x3f,0x09,0x00,0x71,
    0x88,0x02,0x00,0x54,0x08,0x05,0x1f,0x12,0x09,0x08,0x40,0xb9,0x00,0x04,0x40,0xfd,
    0x0a,0x00,0x78,0x1e,0x1f,0x11,0x00,0x71,0x28,0x01,0x8a,0x1a,0x1f,0x09,0x00,0x71,
    0x81,0x01,0x00,0x54,0x60,0x0a,0x40,0xf9,0xab,0x7f,0xfe,0x97,0x60,0x0a,0x40,0xf9,
    0xc1,0x1b,0x00,0x90,0x21,0x10,0x05,0x91,0x07,0x80,0xfe,0x97,0x01,0x00,0x80,0x52,
    0x03,0x7f,0xfe,0x97,0x60,0x06,0x40,0xf9,0x91,0x31,0x03,0x94,0x20,0x00,0x00,0x14,
    0x80,0x51,0xc9,0x97,0xe0,0x03,0x00,0xb4,0x68,0x00,0x00,0xb0,0x08,0xc1,0x38,0x91,
    0x69,0x00,0x00,0xb0,0x29,0xa1,0x39,0x91,0xe8,0x27,0x01,0xa9,0x29,0x00,0x00,0xd0,
    0x29,0x21,0x1c,0x91,0xe9,0x03,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,
    0xe2,0x03,0x00,0x91,0xe1,0x03,0x13,0xaa,0x03,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,
    0xf4,0x03,0x00,0xaa,0xe8,0x0b,0x40,0xf9,0xa8,0x00,0x00,0xb4,0xe0,0x03,0x00,0x91,
    0x01,0x00,0x80,0xd2,0x02,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,0x60,0x0a,0x40,0xf9,
    0x89,0x7f,0xfe,0x97,0x60,0x0a,0x40,0xf9,0xc1,0x1b,0x00,0x90,0x21,0x10,0x05,0x91,
    0xe5,0x7f,0xfe,0x97,0xe1,0x03,0x14,0xaa,0xe1,0x7e,0xfe,0x97,0x20,0x00,0x80,0x52,
    0xfd,0x7b,0x43,0xa9,0xf4,0x4f,0x42,0xa9,0xff,0x03,0x01,0x91,0xc0,0x03,0x5f,0xd6,
    0x4d,0x7d,0x77,0x97,0xf3,0x03,0x00,0xaa,0xe8,0x0b,0x40,0xf9,0xa8,0x00,0x00,0xb4,
    0xe0,0x03,0x00,0x91,0x01,0x00,0x80,0xd2,0x02,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,
    0xe0,0x03,0x13,0xaa,0x90,0x30,0x03,0x94,0x43,0x7d,0x77,0x97,
};
static const unsigned char sc_ui_guard_collection_dispatch[] = {
    0xfc,0x6f,0xba,0xa9,0xfa,0x67,0x01,0xa9,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9,
    0xf4,0x4f,0x04,0xa9,0xfd,0x7b,0x05,0xa9,0xfd,0x43,0x01,0x91,0xff,0x03,0x09,0xd1,
    0xf6,0x03,0x00,0xaa,0xa8,0x2f,0x00,0x90,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,
    0xa8,0x03,0x1a,0xf8,0xe1,0x18,0x00,0x90,0x21,0x64,0x2d,0x91,0x60,0x69,0xfe,0x97,
};
static const unsigned char sc_ui_guard_view_state_loader[] = {
    0xfc,0x6f,0xba,0xa9,0xfa,0x67,0x01,0xa9,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9,
    0xf4,0x4f,0x04,0xa9,0xfd,0x7b,0x05,0xa9,0xfd,0x43,0x01,0x91,0xff,0x43,0x12,0xd1,
    0xf3,0x03,0x00,0x91,0xe8,0x8e,0x00,0xd0,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,
    0xa8,0x83,0x1a,0xf8,0x08,0xe0,0x41,0x39,0x48,0x02,0x00,0x37,0xf4,0x03,0x00,0xaa,
    0xba,0x0c,0x00,0x94,0xe0,0x01,0x00,0xb4,0x95,0x62,0x03,0x91,0x75,0x16,0x00,0xf9,
    0x37,0x8a,0xae,0x97,0x88,0xc6,0x41,0x79,0x48,0x04,0x00,0x34,0x09,0x00,0x80,0xd2,
    0x28,0x00,0x80,0x52,0xa8,0xfe,0xe9,0xc8,0x3f,0x01,0x00,0xf1,0xe1,0x00,0x00,0x54,
    0xbf,0x39,0x03,0xd5,0x80,0x76,0x00,0xf9,0x88,0xc2,0x01,0x79,0x2c,0x00,0x00,0x14,
    0x35,0x00,0x80,0x52,0x95,0x01,0x00,0x14,0x88,0x76,0x40,0xf9,0x1f,0x01,0x00,0xeb,
    0x80,0x02,0x00,0x54,0x88,0xc6,0x41,0x79,0x48,0x02,0x00,0xb4,0x29,0x00,0x80,0x52,
    0x03,0x00,0x00,0x14,0x08,0x05,0x00,0xf1,0xc0,0x01,0x00,0x54,0xaa,0xfe,0xdf,0xc8,
    0x5f,0x05,0x00,0xf1,0x68,0x01,0x00,0x54,0xaa,0xfe,0xdf,0xc8,0x4a,0xff,0xff,0xb5,
    0xa9,0xfe,0xea,0xc8,0x5f,0x01,0x00,0xf1,0xe1,0xfe,0xff,0x54,0xbf,0x39,0x03,0xd5,
    0x80,0x76,0x00,0xf9,0x28,0x00,0x80,0x52,0x88,0xc2,0x01,0x79,0x14,0x00,0x00,0x14,
    0x36,0x00,0x80,0x52,0xa8,0x02,0xf6,0xf8,0x08,0x05,0x00,0xd1,0x1f,0x0d,0x00,0xb1,
    0x88,0x01,0x00,0x54,0x88,0x76,0x40,0xf9,0x1f,0x01,0x00,0xeb,0xa1,0x00,0x00,0x54,
    0x88,0xc2,0x41,0x79,0x08,0x05,0x00,0x11,0x88,0xc2,0x01,0x79,0x08,0x00,0x00,0x14,
    0xf7,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x47,0x83,0xae,0x97,0xe0,0x03,0x17,0xaa,
    0xbf,0x39,0x03,0xd5,0x80,0x76,0x00,0xf9,0x96,0xc2,0x01,0x79,0xfa,0xd0,0xf8,0x97,
    0x08,0x00,0x40,0xf9,0x08,0x11,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xf5,0x03,0x00,0xaa,
    0xa1,0x76,0x00,0xf0,0x21,0x40,0x1a,0x91,0x60,0x62,0x01,0x91,0xbd,0x0c,0xa7,0x97,
    0x60,0x62,0x00,0x91,0x61,0x62,0x01,0x91,0xba,0x0c,0xa7,0x97,0x17,0x00,0x80,0xd2,
    0x7f,0xfe,0x01,0xa9,0xe8,0x00,0x80,0x52,0x68,0x9e,0x00,0x39,0x16,0x00,0x80,0x92,
    0xa8,0x6a,0x77,0x78,0xf7,0x0a,0x00,0x91,0xd6,0x06,0x00,0x91,0xa8,0xff,0xff,0x35,
    0xdf,0x1e,0x00,0x71,0xe9,0x01,0x00,0x54,0x60,0x62,0x00,0x91,0xe1,0x7e,0x7f,0x92,
    0x02,0x00,0x80,0x52,0xb2,0x0c,0xa7,0x97,0x60,0x0e,0x00,0xf9,0xc8,0x02,0x01,0x32,
    0x7f,0x22,0x04,0x29,0xe2,0x0a,0x00,0xd1,0xe1,0x03,0x15,0xaa,0x6b,0xc3,0x32,0x94,
    0x68,0x9e,0xc0,0x39,0x88,0x01,0xf8,0x36,0x76,0x22,0x00,0xb9,0x14,0x00,0x00,0x14,
    0x7f,0xfe,0x01,0xa9,0xe8,0x00,0x80,0x52,0x68,0x9e,0x00,0x39,0x60,0x62,0x00,0x91,
    0xe2,0x0a,0x00,0xd1,0xe1,0x03,0x15,0xaa,0x60,0xc3,0x32,0x94,0x68,0x9e,0xc0,0x39,
    0xc8,0xfe,0xff,0x37,0xe8,0x00,0x80,0x52,0x09,0x01,0x16,0x4b,0x69,0x9e,0x00,0x39,
    0xc9,0x00,0x38,0x37,0x29,0x1d,0x00,0x13,0x08,0x01,0x29,0x4b,0x69,0x62,0x00,0x91,
    0x28,0x45,0x28,0x8b,0x04,0x00,0x00,0x14,0x76,0x22,0x40,0xb9,0x68,0x0e,0x40,0xf9,
    0x08,0x45,0x36,0x8b,0x1f,0x01,0x00,0x79,0x69,0x9e,0x40,0x39,0x28,0x1d,0x00,0x13,
    0x6a,0x22,0x40,0xb9,0xeb,0x00,0x80,0x52,0x69,0x01,0x09,0x4b,0x1f,0x01,0x00,0x71,
    0x49,0xb1,0x89,0x1a,0x3f,0x01,0x00,0x71,0xf5,0x07,0x9f,0x1a,0x49,0x22,0x00,0x34,
    0x61,0x89,0x00,0xb0,0x21,0xa8,0x33,0x91,0x76,0x62,0x00,0x91,0x60,0x62,0x00,0x91,
    0x96,0x39,0xaf,0x97,0x68,0x9e,0xc0,0x39,0x69,0x0e,0x40,0xf9,0x1f,0x01,0x00,0x71,
    0x21,0xb1,0x96,0x9a,0x60,0x62,0x01,0x91,0x92,0xe7,0xad,0x97,0x60,0x62,0x01,0x91,
    0x21,0x00,0x80,0x52,0xc2,0x00,0x80,0x52,0x23,0x00,0x80,0x52,0x04,0x00,0x80,0x52,
    0x30,0xe8,0xad,0x97,0x20,0x15,0x00,0x34,0x60,0x62,0x01,0x91,0x7f,0xe8,0xad,0x97,
    0xf6,0x03,0x00,0xaa,0xe9,0x03,0x00,0xaa,0xf0,0x8e,0x00,0xd0,0x10,0x9a,0x40,0xf9,
    0x00,0x02,0x3f,0xd6,0xe8,0x03,0x00,0x91,0x09,0x3c,0x00,0x91,0x29,0xed,0x7c,0x92,
    0x17,0x01,0x09,0xcb,0xff,0x02,0x00,0x91,0x60,0x62,0x01,0x91,0xe1,0x03,0x17,0xaa,
    0xe2,0x03,0x16,0xaa,0xf7,0xe8,0xad,0x97,0x60,0x62,0x01,0x91,0xc1,0xe7,0xad,0x97,
    0x80,0x02,0x02,0x91,0xe1,0x03,0x17,0xaa,0xe2,0x03,0x16,0xaa,0x98,0xf4,0xc0,0x97,
    0xa0,0x02,0x00,0x34,0x28,0x00,0x80,0x52,0x88,0xe2,0x01,0x39,0x96,0xc2,0x40,0xb9,
    0x76,0x04,0x00,0x34,0x17,0x00,0x80,0xd2,0x98,0x5e,0x40,0xf9,0x05,0x00,0x00,0x14,
    0x1f,0x7b,0x37,0xf8,0xf7,0x06,0x00,0x91,0xff,0x02,0x16,0xeb,0x80,0x03,0x00,0x54,
    0x19,0x7b,0x77,0xf8,0x79,0xff,0xff,0xb4,0xe1,0x03,0x19,0xaa,0x39,0x0b,0x40,0xf9,
    0x80,0x52,0x03,0x91,0x02,0x03,0x80,0x52,0xa7,0x0c,0xa7,0x97,0x79,0xff,0xff,0xb5,
    0xf4,0xff,0xff,0x17,0x96,0xc2,0x40,0xb9,0x16,0x0b,0x00,0x34,0x17,0x00,0x80,0xd2,
    0x98,0x5e,0x40,0xf9,0x05,0x00,0x00,0x14,0x1f,0x7b,0x37,0xf8,0xf7,0x06,0x00,0x91,
    0xff,0x02,0x16,0xeb,0x20,0x0a,0x00,0x54,0x19,0x7b,0x77,0xf8,0x79,0xff,0xff,0xb4,
    0xe1,0x03,0x19,0xaa,0x39,0x0b,0x40,0xf9,0x80,0x52,0x03,0x91,0x02,0x03,0x80,0x52,
    0x95,0x0c,0xa7,0x97,0x79,0xff,0xff,0xb5,0xf4,0xff,0xff,0x17,0x9f,0xc6,0x00,0xb9,
    0x88,0x9a,0x40,0xb9,0x48,0x02,0x00,0x34,0x16,0x00,0x80,0x52,0x88,0x4a,0x40,0xf9,
    0x08,0xd9,0x76,0xf8,0x02,0x09,0x40,0xf9,0x62,0x06,0x00,0xf9,0x76,0x12,0x00,0xb9,
    0x68,0xc2,0x00,0x91,0x80,0xc2,0x02,0x91,0x61,0x22,0x00,0x91,0x64,0x22,0x00,0x91,
    0x03,0x00,0x80,0xd2,0x05,0x00,0x80,0xd2,0xe1,0x08,0xe0,0x97,0xd6,0x06,0x00,0x11,
    0x88,0x9a,0x40,0xb9,0xdf,0x02,0x08,0x6b,0x23,0xfe,0xff,0x54,0x00,0x00,0x80,0xd2,
    0xaf,0xcb,0x31,0x94,0xf6,0x03,0x00,0xaa,0xc1,0x76,0x00,0x90,0x21,0xec,0x1f,0x91,
    0x60,0x22,0x00,0x91,0x17,0x0c,0xa7,0x97,0x7f,0x22,0x00,0xf9,0x28,0x7b,0x00,0xf0,
    0x00,0xcd,0x40,0xfd,0x60,0x26,0x00,0xfd,0x7f,0x52,0x00,0xb9,0x77,0xc2,0x00,0x91,
    0xe0,0x92,0x00,0x91,0x61,0x22,0x00,0x91,0x0e,0x0c,0xa7,0x97,0x28,0x7b,0x00,0xf0,
    0x00,0xd1,0x40,0xfd,0x60,0x22,0x00,0xfd,0x7f,0x52,0x00,0xb9,0x68,0x9b,0x00,0xb0,
    0x08,0x81,0x27,0x91,0x68,0x1e,0x00,0xf9,0x61,0xc2,0x00,0x91,0xe0,0x03,0x16,0xaa,
    0x22,0x00,0x80,0x52,0x7e,0x5f,0x00,0x94,0x76,0x1e,0x40,0xf9,0xda,0x02,0x40,0xf9,
    0xf8,0x03,0x16,0xaa,0xda,0x00,0x00,0xb5,0xf8,0x03,0x16,0xaa,0x1a,0x8f,0x40,0xf8,
    0xfa,0xff,0xff,0xb4,0x02,0x00,0x00,0x14,0x76,0x1e,0x40,0xf9,0x79,0x42,0x40,0xb9,
    0xc8,0x5a,0x79,0xf8,0x5f,0x03,0x08,0xeb,0xe0,0x02,0x00,0x54,0x48,0x07,0x40,0xf9,
    0x03,0x11,0x41,0xa9,0x81,0x02,0x02,0x91,0x82,0xc2,0x02,0x91,0xe0,0x03,0x14,0xaa,
    0x49,0x05,0x00,0x94,0x5a,0x0b,0x40,0xf9,0x9a,0xfe,0xff,0xb5,0x1a,0x8f,0x40,0xf8,
    0xfa,0xff,0xff,0xb4,0xf1,0xff,0xff,0x17,0x9f,0xc6,0x00,0xb9,0x9f,0xe2,0x01,0x39,
    0x80,0x02,0x02,0x91,0x92,0x26,0x1a,0x94,0x68,0x9e,0xc0,0x39,0x69,0x0e,0x40,0xf9,
    0x1f,0x01,0x00,0x71,0x68,0x62,0x00,0x91,0x20,0xb1,0x88,0x9a,0x9b,0xdb,0xad,0x97,
    0x1a,0x00,0x00,0x14,0x39,0x03,0x00,0x34,0x18,0x00,0x80,0xd2,0x05,0x00,0x00,0x14,
    0xdf,0x7a,0x38,0xf8,0x18,0x07,0x00,0x91,0x1f,0x03,0x19,0xeb,0x40,0x01,0x00,0x54,
    0xda,0x7a,0x78,0xf8,0x7a,0xff,0xff,0xb4,0xe1,0x03,0x1a,0xaa,0x5a,0x0b,0x40,0xf9,
    0xe0,0x92,0x00,0x91,0x02,0x03,0x80,0x52,0x33,0x0c,0xa7,0x97,0x7a,0xff,0xff,0xb5,
    0xf4,0xff,0xff,0x17,0x68,0x42,0x40,0xb9,0x7f,0x46,0x00,0xb9,0x1f,0x09,0x00,0x71,
    0xc3,0x00,0x00,0x54,0x61,0x1e,0x40,0xf9,0x08,0x05,0x00,0x11,0x02,0x7d,0x7d,0xd3,
    0xe0,0x92,0x00,0x91,0x28,0x0c,0xa7,0x97,0x88,0xe2,0x41,0x39,0x68,0x0a,0x00,0x37,
    0x00,0x00,0x80,0xd2,0x56,0xcb,0x31,0x94,0xf6,0x03,0x00,0xaa,0xc1,0x76,0x00,0x90,
    0x21,0xec,0x1f,0x91,0x60,0x22,0x00,0x91,0xbe,0x0b,0xa7,0x97,0x7f,0x22,0x00,0xf9,
    0x28,0x7b,0x00,0xf0,0x00,0xcd,0x40,0xfd,0x60,0x26,0x00,0xfd,0x7f,0x52,0x00,0xb9,
    0x77,0xc2,0x00,0x91,0xe0,0x92,0x00,0x91,0x61,0x22,0x00,0x91,0xb5,0x0b,0xa7,0x97,
    0x28,0x7b,0x00,0xf0,0x00,0xd1,0x40,0xfd,0x60,0x22,0x00,0xfd,0x7f,0x52,0x00,0xb9,
    0x68,0x9b,0x00,0xb0,0x08,0x81,0x27,0x91,0x68,0x1e,0x00,0xf9,0x61,0xc2,0x00,0x91,
    0xe0,0x03,0x16,0xaa,0x22,0x00,0x80,0x52,0x25,0x5f,0x00,0x94,0x68,0x1e,0x40,0xf9,
    0x18,0x01,0x40,0xf9,0xf6,0x03,0x08,0xaa,0xd8,0x00,0x00,0xb5,0xf6,0x03,0x08,0xaa,
    0xd8,0x8e,0x40,0xf8,0xf8,0xff,0xff,0xb4,0x02,0x00,0x00,0x14,0x68,0x1e,0x40,0xf9,
    0x69,0x42,0x40,0xb9,0x08,0x79,0x69,0xf8,0x1f,0x03,0x08,0xeb,0x80,0x01,0x00,0x54,
    0x08,0x07,0x40,0xf9,0x03,0x11,0x41,0xa9,0x81,0x02,0x02,0x91,0x82,0xc2,0x02,0x91,
    0xe0,0x03,0x14,0xaa,0xf0,0x04,0x00,0x94,0x18,0x0b,0x40,0xf9,0x98,0xfe,0xff,0xb5,
    0xd8,0x8e,0x40,0xf8,0xf8,0xff,0xff,0xb4,0xf1,0xff,0xff,0x17,0xe0,0x03,0x14,0xaa,
    0x26,0xf9,0xff,0x97,0x28,0x00,0x80,0x52,0x88,0xe2,0x01,0x39,0x74,0x42,0x40,0xb9,
    0x54,0x03,0x00,0x34,0x16,0x00,0x80,0xd2,0x78,0x1e,0x40,0xf9,0x05,0x00,0x00,0x14,
    0x1f,0x7b,0x36,0xf8,0xd6,0x06,0x00,0x91,0xdf,0x02,0x14,0xeb,0x40,0x01,0x00,0x54,
    0x19,0x7b,0x76,0xf8,0x79,0xff,0xff,0xb4,0xe1,0x03,0x19,0xaa,0x39,0x0b,0x40,0xf9,
    0xe0,0x92,0x00,0x91,0x02,0x03,0x80,0x52,0xdf,0x0b,0xa7,0x97,0x79,0xff,0xff,0xb5,
    0xf4,0xff,0xff,0x17,0x68,0x42,0x40,0xb9,0x7f,0x46,0x00,0xb9,0x1f,0x09,0x00,0x71,
    0xc3,0x00,0x00,0x54,0x61,0x1e,0x40,0xf9,0x08,0x05,0x00,0x11,0x02,0x7d,0x7d,0xd3,
    0xe0,0x92,0x00,0x91,0xd4,0x0b,0xa7,0x97,0x60,0x62,0x01,0x91,0xe8,0xe6,0xad,0x97,
    0x68,0x9e,0x40,0x39,0x28,0x01,0x38,0x36,0x61,0x0e,0x40,0xf9,0xe1,0x00,0x00,0xb4,
    0x68,0x26,0x40,0xb9,0x08,0x79,0x40,0x92,0x08,0xf9,0x7f,0xd3,0x60,0x62,0x00,0x91,
    0x02,0x09,0x00,0x91,0xc8,0x0b,0xa7,0x97,0x60,0x16,0x40,0xf9,0x08,0x10,0x40,0x79,
    0x08,0x05,0x00,0x51,0x08,0x10,0x00,0x79,0x1f,0x3d,0x00,0x72,0xc1,0x02,0x00,0x54,
    0x1f,0x08,0x00,0xf9,0xbf,0x3b,0x03,0xd5,0x08,0x00,0x80,0x92,0x08,0x00,0xe8,0xf8,
    0x1f,0x05,0x00,0xf1,0x61,0x02,0x00,0x54,0xa8,0x83,0x5a,0xf8,0xe9,0x8e,0x00,0xd0,
    0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0xe1,0x01,0x00,0x54,
    0xe0,0x03,0x15,0xaa,0xbf,0x43,0x01,0xd1,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,
    0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xfa,0x67,0x41,0xa9,0xfc,0x6f,0xc6,0xa8,
    0xc0,0x03,0x5f,0xd6,0x08,0x00,0x80,0x92,0x08,0x00,0xe8,0xf8,0xef,0xff,0xff,0x17,
    0xc2,0x81,0xae,0x97,0xed,0xff,0xff,0x17,0x92,0xc0,0x32,0x94,0x30,0x00,0x00,0x14,
    0x2f,0x00,0x00,0x14,0x2e,0x00,0x00,0x14,0x1e,0x00,0x00,0x14,0x23,0x00,0x00,0x14,
    0x2b,0x00,0x00,0x14,0x21,0x00,0x00,0x14,0x20,0x00,0x00,0x14,0x1f,0x00,0x00,0x14,
    0x18,0x00,0x00,0x14,0x1d,0x00,0x00,0x14,0x1c,0x00,0x00,0x14,0x01,0x00,0x00,0x14,
    0xf4,0x03,0x00,0xaa,0x60,0x62,0x00,0x91,0x4a,0x0f,0xa7,0x97,0x60,0xa2,0x00,0x91,
    0x86,0x56,0xac,0x97,0xe0,0x03,0x14,0xaa,0x88,0xbf,0x32,0x94,0x13,0x00,0x00,0x14,
    0xf4,0x03,0x00,0xaa,0x60,0xa2,0x00,0x91,0x80,0x56,0xac,0x97,0xe0,0x03,0x14,0xaa,
    0x82,0xbf,0x32,0x94,0xf4,0x03,0x00,0xaa,0x60,0xa2,0x00,0x91,0x7b,0x56,0xac,0x97,
    0xe0,0x03,0x14,0xaa,0x7d,0xbf,0x32,0x94,0x02,0x00,0x00,0x14,0x07,0x00,0x00,0x14,
    0xf4,0x03,0x00,0xaa,0x60,0xc2,0x00,0x91,0x82,0x1f,0xd6,0x97,0x04,0x00,0x00,0x14,
    0x0b,0x00,0x00,0x14,0x01,0x00,0x00,0x14,0xf4,0x03,0x00,0xaa,0x60,0x62,0x01,0x91,
    0x93,0xe6,0xad,0x97,0x60,0x62,0x00,0x91,0x2e,0x0f,0xa7,0x97,0x60,0xa2,0x00,0x91,
    0x6a,0x56,0xac,0x97,0xe0,0x03,0x14,0xaa,0x6c,0xbf,0x32,0x94,0xf4,0x03,0x00,0xaa,
    0x61,0x00,0x00,0x35,0xe0,0x03,0x14,0xaa,0x68,0xbf,0x32,0x94,0xe0,0x03,0x14,0xaa,
    0x1a,0x0c,0xa7,0x97,
};
static const unsigned char sc_ui_guard_mtx_full_constructor[] = {
    0xff,0x43,0x01,0xd1,0xf8,0x5f,0x01,0xa9,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9,
    0xfd,0x7b,0x04,0xa9,0xfd,0x03,0x01,0x91,0xf3,0x03,0x00,0xaa,0x48,0x94,0x00,0xb0,
    0x08,0x41,0x1e,0x91,0x08,0x41,0x00,0x91,0x08,0x00,0x00,0xf9,0x08,0x20,0x00,0x91,
    0x08,0x81,0xff,0xb8,0xa8,0x96,0x00,0xb0,0x08,0xa1,0x10,0x91,0x08,0x00,0x00,0xf9,
    0x08,0xc1,0x01,0x91,0x08,0x08,0x00,0xf9,0x1f,0x30,0x00,0x79,0x1f,0x68,0x00,0x39,
    0xf7,0x03,0x00,0xaa,0xff,0x0e,0x02,0xf8,0xf4,0x03,0x00,0xaa,0x9f,0x8e,0x02,0xf8,
    0x1f,0x18,0x00,0xf9,0xe1,0x76,0x00,0x90,0x21,0x94,0x26,0x91,0xe0,0x3b,0x00,0x91,
    0x29,0x1f,0xa7,0x97,0x60,0xe2,0x00,0x91,0xe1,0x3b,0x00,0x91,0x26,0x1f,0xa7,0x97,
    0x7f,0x82,0x03,0xf8,0x41,0x77,0x00,0xb0,0x21,0xe0,0x11,0x91,0x60,0xe2,0x00,0x91,
    0x21,0x1f,0xa7,0x97,0x21,0x77,0x00,0xf0,0x21,0xc4,0x18,0x91,0xe0,0x37,0x00,0x91,
    0x1d,0x1f,0xa7,0x97,0x00,0xe4,0x00,0x6f,0xf5,0x03,0x13,0xaa,0xa0,0x0e,0x85,0x3c,
    0xbf,0x22,0x00,0xb9,0xa0,0x06,0x80,0x3d,0xa0,0x92,0x00,0x91,0xe1,0x37,0x00,0x91,
    0x15,0x1f,0xa7,0x97,0x68,0x42,0x01,0x91,0x68,0x56,0x05,0xa9,0x7f,0x32,0x00,0xf9,
    0x7f,0xa2,0x01,0x39,0x7f,0x72,0x00,0xb9,0x7f,0xf2,0x00,0x79,0x60,0x02,0x02,0x91,
    0xdf,0x24,0x1a,0x94,0xe0,0x33,0x00,0x91,0x01,0x00,0x80,0xd2,0x0a,0x1f,0xa7,0x97,
    0x7f,0x62,0x00,0xf9,0x48,0x7b,0x00,0xf0,0x00,0xcd,0x40,0xfd,0x60,0x66,0x00,0xfd,
    0x7f,0xd2,0x00,0xb9,0x60,0x52,0x03,0x91,0xe1,0x33,0x00,0x91,0x02,0x1f,0xa7,0x97,
    0x48,0x7b,0x00,0xf0,0x00,0xd1,0x40,0xfd,0x60,0x62,0x00,0xfd,0x7f,0xd2,0x00,0xb9,
    0x88,0x9b,0x00,0xb0,0x08,0x81,0x27,0x91,0x68,0x5e,0x00,0xf9,0x75,0x62,0x03,0x91,
    0xa8,0x82,0xff,0xf8,0x08,0x20,0xa0,0x52,0x68,0xe2,0x00,0xb9,0x7f,0x76,0x00,0xf9,
    0x60,0xc2,0x03,0x91,0x01,0x00,0x80,0xd2,0x22,0x00,0x80,0x52,0x8e,0x95,0xae,0x97,
    0xe0,0x03,0x15,0xaa,0x67,0x95,0xae,0x97,0x60,0x02,0x04,0x91,0x01,0x00,0x80,0x52,
    0x02,0x00,0x80,0x52,0x58,0x54,0xae,0x97,0x7f,0x8e,0x00,0xf9,0xe0,0x2f,0x00,0x91,
    0x01,0x00,0x80,0xd2,0xe8,0x1e,0xa7,0x97,0x76,0xa2,0x04,0x91,0x7f,0x4a,0x01,0xb9,
    0x00,0xe4,0x00,0x6f,0xc0,0x02,0x00,0xad,0x60,0x32,0x05,0x91,0xe1,0x2f,0x00,0x91,
    0xe1,0x1e,0xa7,0x97,0x76,0xda,0x12,0xa9,0x7f,0x9e,0x00,0xf9,0x7f,0x02,0x05,0x39,
    0x7f,0x4a,0x01,0xb9,0xe0,0x3f,0x00,0x91,0x01,0x00,0x80,0xd2,0xda,0x1e,0xa7,0x97,
    0x7f,0x7e,0x15,0xa9,0x60,0x82,0x05,0x91,0xe1,0x3f,0x00,0x91,0xd6,0x1e,0xa7,0x97,
    0x7f,0xb2,0x00,0xf9,0x7f,0xc2,0x05,0x39,0xe0,0x03,0x13,0xaa,0xfd,0x7b,0x44,0xa9,
    0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xf8,0x5f,0x41,0xa9,0xff,0x43,0x01,0x91,
    0xc0,0x03,0x5f,0xd6,0xd6,0x1f,0xa7,0x97,0xf6,0x03,0x00,0xaa,0x60,0x82,0x04,0x91,
    0xf1,0x21,0xd9,0x97,0x11,0x00,0x00,0x14,0x0f,0x00,0x00,0x14,0xf6,0x03,0x00,0xaa,
    0x60,0xc2,0x03,0x91,0xa4,0x95,0xae,0x97,0x0e,0x00,0x00,0x14,0xf6,0x03,0x00,0xaa,
    0x0c,0x00,0x00,0x14,0xf6,0x03,0x00,0xaa,0x10,0x00,0x00,0x14,0xf6,0x03,0x00,0xaa,
    0xe0,0x03,0x14,0xaa,0xe2,0x43,0xa7,0x97,0xe0,0x02,0x40,0xf9,0x20,0x02,0x00,0xb5,
    0x14,0x00,0x00,0x14,0xf6,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x10,0x6b,0xac,0x97,
    0x60,0xc2,0x02,0x91,0x14,0x33,0xd6,0x97,0x02,0x00,0x00,0x14,0xf6,0x03,0x00,0xaa,
    0x60,0x02,0x02,0x91,0x25,0x39,0x1a,0x94,0x60,0x22,0x01,0x91,0xae,0x16,0xb3,0x97,
    0xe0,0x03,0x14,0xaa,0xd2,0x43,0xa7,0x97,0xe0,0x02,0x40,0xf9,0xa0,0x00,0x00,0xb4,
    0x08,0x00,0x40,0xf9,0x08,0x05,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xff,0x02,0x00,0xf9,
    0xe0,0x03,0x16,0xaa,0xfa,0xd2,0x32,0x94,0xf6,0x03,0x00,0xaa,0xe0,0x03,0x14,0xaa,
    0xc7,0x43,0xa7,0x97,0xe0,0x02,0x40,0xf9,0xc0,0xfe,0xff,0xb5,0xf9,0xff,0xff,0x17,
    0xf6,0x03,0x00,0xaa,0xe0,0x02,0x40,0xf9,0x40,0xfe,0xff,0xb5,0xf5,0xff,0xff,0x17,
};
static const unsigned char sc_ui_guard_local_import[] = {
    0xff,0x83,0x02,0xd1,0xfc,0x6f,0x04,0xa9,0xfa,0x67,0x05,0xa9,0xf8,0x5f,0x06,0xa9,
    0xf6,0x57,0x07,0xa9,0xf4,0x4f,0x08,0xa9,0xfd,0x7b,0x09,0xa9,0xfd,0x43,0x02,0x91,
    0x08,0x00,0x43,0x39,0x1f,0x05,0x00,0x71,0xc1,0x09,0x00,0x54,0x08,0xa4,0x4c,0xa9,
    0x1f,0x01,0x09,0xeb,0x60,0x09,0x00,0x54,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,
    0xea,0x26,0x17,0x94,0x77,0xe2,0x4c,0xa9,0xff,0x02,0x18,0xeb,0x00,0x07,0x00,0x54,
    0xe8,0x23,0x40,0xb9,0x39,0x00,0x80,0x12,0x9a,0x00,0x80,0x52,0xdb,0x08,0x80,0x52,
    0x3c,0x9c,0x00,0x90,0x9c,0x43,0x09,0x91,0x93,0x78,0x00,0xf0,0x73,0x9a,0x1e,0x91,
    0x0e,0x00,0x00,0x14,0xe9,0x0f,0x40,0xf9,0x34,0xd9,0x68,0xf8,0x08,0x05,0x00,0x11,
    0xe8,0x23,0x00,0xb9,0x89,0x56,0x40,0xb9,0x99,0x2a,0x00,0xb9,0x9a,0x42,0x00,0xb9,
    0x29,0x01,0x1b,0x2a,0x89,0x56,0x00,0xb9,0x96,0x0e,0x00,0xf9,0xf7,0x22,0x00,0x91,
    0xff,0x02,0x18,0xeb,0x40,0x04,0x00,0x54,0xf6,0x02,0x40,0xf9,0xe9,0x27,0x40,0xb9,
    0x1f,0x01,0x09,0x6b,0x0b,0xfe,0xff,0x54,0xe8,0x2b,0x40,0xb9,0x3f,0x01,0x08,0x6b,
    0xc1,0x00,0x00,0x54,0xe8,0x23,0x00,0x91,0x00,0x41,0x00,0x91,0x21,0x05,0x00,0x11,
    0xca,0xba,0xc2,0x97,0xe9,0x27,0x40,0xb9,0x28,0x05,0x00,0x11,0xe8,0x27,0x00,0xb9,
    0x88,0x03,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xf5,0x03,0x00,0xaa,0x00,0x0b,0x80,0x52,
    0xe1,0x03,0x15,0xaa,0xe2,0x03,0x13,0xaa,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0x52,
    0x05,0x00,0x80,0xd2,0x06,0x00,0x80,0x52,0xb7,0x99,0xa7,0x97,0xf4,0x03,0x00,0xaa,
    0x9e,0x26,0x17,0x94,0xe9,0x0f,0x40,0xf9,0xea,0x23,0x80,0xb9,0x48,0x05,0x00,0x11,
    0xe8,0x23,0x00,0xb9,0x34,0x79,0x2a,0xf8,0xd7,0xff,0xff,0x17,0x36,0x79,0x00,0x94,
    0x40,0x01,0x00,0xb4,0xe1,0x23,0x00,0x91,0x02,0x00,0x80,0xd2,0xa8,0x8f,0x00,0x94,
    0xc0,0x00,0x00,0x34,0xa0,0x4d,0x33,0x94,0x80,0x00,0x00,0xb4,0x08,0x00,0x40,0xf9,
    0x08,0x41,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe0,0x23,0x00,0x91,0x61,0x32,0x17,0x94,
    0xfd,0x7b,0x49,0xa9,0xf4,0x4f,0x48,0xa9,0xf6,0x57,0x47,0xa9,0xf8,0x5f,0x46,0xa9,
    0xfa,0x67,0x45,0xa9,0xfc,0x6f,0x44,0xa9,0xff,0x83,0x02,0x91,0xc0,0x03,0x5f,0xd6,
    0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x56,0x32,0x17,0x94,0xe0,0x03,0x13,0xaa,
    0xbb,0x4c,0x33,0x94,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x51,0x32,0x17,0x94,
    0xe0,0x03,0x13,0xaa,0xb6,0x4c,0x33,0x94,0xf3,0x03,0x00,0xaa,0x82,0x78,0x00,0xf0,
    0x42,0x98,0x1e,0x91,0xe0,0x03,0x14,0xaa,0xe1,0x03,0x15,0xaa,0x03,0x00,0x80,0x52,
    0x04,0x00,0x80,0x52,0x05,0x00,0x80,0xd2,0x06,0x00,0x80,0x52,0xb4,0x99,0xa7,0x97,
    0xe0,0x23,0x00,0x91,0x43,0x32,0x17,0x94,0xe0,0x03,0x13,0xaa,0xa8,0x4c,0x33,0x94,
    0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x3e,0x32,0x17,0x94,0xe0,0x03,0x13,0xaa,
    0xa3,0x4c,0x33,0x94,
};
static const unsigned char sc_ui_guard_mtx_getter[] = {
    0x28,0x9e,0x00,0xf0,0x00,0x71,0x41,0xf9,0xc0,0x03,0x5f,0xd6,
};
static const unsigned char sc_ui_guard_catalog_getter[] = {
    0xe8,0x9d,0x00,0xf0,0x00,0xf1,0x41,0xf9,0xc0,0x03,0x5f,0xd6,
};
static const unsigned char sc_ui_guard_db_getter[] = {
    0x68,0x3a,0x00,0xf0,0x08,0x79,0x43,0xf9,0x28,0x03,0x00,0xb4,0x69,0x3a,0x00,0xf0,
    0x29,0x81,0x1b,0x91,0xeb,0x03,0x08,0xaa,0xea,0x03,0x09,0xaa,0x6c,0x11,0x40,0xf9,
    0x9f,0x01,0x00,0xeb,0x4a,0x31,0x8b,0x9a,0xec,0x37,0x9f,0x1a,0x6b,0x59,0x6c,0xf8,
    0x6b,0xff,0xff,0xb5,0x5f,0x01,0x09,0xeb,0xc0,0x00,0x00,0x54,0x4b,0x11,0x40,0xf9,
    0x7f,0x01,0x00,0xeb,0x68,0x00,0x00,0x54,0x40,0x15,0x40,0xf9,0xc0,0x03,0x5f,0xd6,
    0xea,0x03,0x08,0xaa,0x08,0x05,0x40,0xf9,0xc8,0xff,0xff,0xb5,0x48,0x11,0x40,0xf9,
    0x5f,0x01,0x09,0xeb,0x00,0x19,0x40,0xfa,0x00,0xff,0xff,0x54,0x00,0x00,0x80,0xd2,
    0xc0,0x03,0x5f,0xd6,
};
static const unsigned char sc_ui_guard_catalog_lookup[] = {
    0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91,0xf4,0x03,0x01,0xaa,
    0xf3,0x03,0x00,0xaa,0xe2,0x9d,0x00,0xb0,0x42,0x00,0x10,0x91,0x21,0x00,0x80,0x52,
    0x9e,0x76,0xae,0x97,0x68,0x42,0x07,0x91,0x94,0x02,0x40,0xf9,0x69,0x7e,0xc7,0x39,
    0x6a,0xea,0x40,0xf9,0x3f,0x01,0x00,0x71,0x40,0xb1,0x88,0x9a,0x61,0x00,0x80,0x52,
    0xa2,0xb8,0x93,0x52,0x82,0x23,0xb0,0x72,0x66,0x1d,0xae,0x97,0x69,0x6e,0x40,0xf9,
    0xe9,0x01,0x00,0xb4,0x88,0x82,0x00,0xaa,0x6b,0x22,0x03,0x91,0xea,0x03,0x0b,0xaa,
    0x2c,0x11,0x40,0xf9,0x9f,0x01,0x08,0xeb,0x4a,0x31,0x89,0x9a,0xec,0x37,0x9f,0x1a,
    0x29,0x59,0x6c,0xf8,0x69,0xff,0xff,0xb5,0x5f,0x01,0x0b,0xeb,0x80,0x00,0x00,0x54,
    0x49,0x11,0x40,0xf9,0x1f,0x01,0x09,0xeb,0x62,0x00,0x00,0x54,0x14,0x00,0x80,0xd2,
    0x02,0x00,0x00,0x14,0x54,0x15,0x40,0xf9,0xe0,0x03,0x13,0xaa,0xbf,0x76,0xae,0x97,
    0xe0,0x03,0x14,0xaa,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0xc0,0x03,0x5f,0xd6,
    0x88,0xfb,0xa6,0x97,0xf4,0x03,0x00,0xaa,0xe0,0x03,0x13,0xaa,0xb7,0x76,0xae,0x97,
    0xe0,0x03,0x14,0xaa,0xcf,0xae,0x32,0x94,0x82,0xfb,0xa6,0x97,
};
static const unsigned char sc_ui_guard_owned_predicate[] = {
    0xf8,0x5f,0xbc,0xa9,0xf6,0x57,0x01,0xa9,0xf4,0x4f,0x02,0xa9,0xfd,0x7b,0x03,0xa9,
    0xfd,0xc3,0x00,0x91,0xf4,0x03,0x02,0xaa,0xf5,0x03,0x01,0xaa,0xf3,0x03,0x00,0xaa,
    0xe2,0x00,0x00,0x94,0x40,0x02,0x00,0x34,0xe2,0x9d,0x00,0xf0,0x42,0x00,0x10,0x91,
    0xe0,0x03,0x13,0xaa,0x21,0x00,0x80,0x52,0x1b,0x7c,0xae,0x97,0xf6,0x03,0x14,0xaa,
    0xb4,0x00,0x00,0xb5,0x00,0x00,0x80,0xd2,0xae,0xbf,0x31,0x94,0xf6,0x03,0x00,0xaa,
    0xa0,0x00,0x00,0xb4,0xe0,0x03,0x16,0xaa,0xe1,0x03,0x15,0xaa,0x50,0x53,0x00,0x94,
    0x40,0x01,0x00,0x36,0x34,0x00,0x80,0x52,0x19,0x00,0x00,0x14,0x34,0x00,0x80,0x52,
    0xe0,0x03,0x14,0xaa,0xfd,0x7b,0x43,0xa9,0xf4,0x4f,0x42,0xa9,0xf6,0x57,0x41,0xa9,
    0xf8,0x5f,0xc4,0xa8,0xc0,0x03,0x5f,0xd6,0x69,0xa2,0x40,0xf9,0xe9,0x01,0x00,0xb4,
    0x6b,0xc2,0x04,0x91,0xaa,0x02,0x40,0xf9,0xe8,0x03,0x0b,0xaa,0x2c,0x11,0x40,0xf9,
    0x9f,0x01,0x0a,0xeb,0x08,0x31,0x89,0x9a,0xec,0x37,0x9f,0x1a,0x29,0x59,0x6c,0xf8,
    0x69,0xff,0xff,0xb5,0x1f,0x01,0x0b,0xeb,0x80,0x00,0x00,0x54,0x09,0x11,0x40,0xf9,
    0x5f,0x01,0x09,0xeb,0x42,0x01,0x00,0x54,0x14,0x00,0x80,0x52,0xe0,0x03,0x13,0xaa,
    0x35,0x7c,0xae,0x97,0xe0,0x03,0x14,0xaa,0xfd,0x7b,0x43,0xa9,0xf4,0x4f,0x42,0xa9,
    0xf6,0x57,0x41,0xa9,0xf8,0x5f,0xc4,0xa8,0xc0,0x03,0x5f,0xd6,0x17,0xe1,0x42,0xa9,
    0x02,0x00,0x00,0x14,0xf7,0x22,0x00,0x91,0xff,0x02,0x18,0xeb,0x60,0xfe,0xff,0x54,
    0xe8,0x02,0x40,0xf9,0x08,0x09,0x40,0xf9,0x01,0x41,0x00,0x91,0xe0,0x03,0x16,0xaa,
    0x23,0x53,0x00,0x94,0x80,0xfa,0x07,0x37,0xa8,0x02,0x40,0xf9,0xe9,0x02,0x40,0xf9,
    0x21,0x09,0x40,0xf9,0x29,0x0c,0x41,0xf8,0x1f,0x01,0x09,0xeb,0x40,0xfe,0xff,0x54,
    0xe0,0x03,0x13,0xaa,0xe2,0x03,0x14,0xaa,0xb2,0xff,0xff,0x97,0xc0,0xfd,0x07,0x36,
    0xc9,0xff,0xff,0x17,0xe6,0x00,0xa7,0x97,0x01,0x00,0x00,0x14,0xf4,0x03,0x00,0xaa,
    0xe0,0x03,0x13,0xaa,0x14,0x7c,0xae,0x97,0xe0,0x03,0x14,0xaa,0x2c,0xb4,0x32,0x94,
    0xdf,0x00,0xa7,0x97,
};
static const unsigned char sc_ui_guard_snapshot_upsert[] = {
    0xff,0x03,0x02,0xd1,0xfc,0x6f,0x02,0xa9,0xfa,0x67,0x03,0xa9,0xf8,0x5f,0x04,0xa9,
    0xf6,0x57,0x05,0xa9,0xf4,0x4f,0x06,0xa9,0xfd,0x7b,0x07,0xa9,0xfd,0xc3,0x01,0x91,
    0xf4,0x03,0x02,0xaa,0xf5,0x03,0x01,0xaa,0xf3,0x03,0x00,0xaa,0xbb,0xe7,0x26,0x94,
    0xf6,0x03,0x00,0xaa,0x60,0x00,0x00,0xb4,0xe0,0x03,0x16,0xaa,0x81,0xe5,0x26,0x94,
    0xf6,0x07,0x00,0xf9,0xbc,0x1a,0x40,0xb9,0x9f,0x07,0x00,0x71,0x8b,0x0e,0x00,0x54,
    0x18,0x00,0x80,0xd2,0x76,0x22,0x00,0x91,0x88,0x22,0x00,0x91,0xe8,0x03,0x00,0xf9,
    0xa8,0x0a,0x40,0xf9,0x19,0x79,0x78,0xf8,0x60,0x82,0x01,0x91,0x41,0x00,0x80,0x52,
    0x42,0x9d,0x00,0xd0,0x42,0x00,0x19,0x91,0x64,0x27,0xae,0x97,0x28,0x0f,0x40,0xf9,
    0xe8,0x0b,0x00,0xf9,0x69,0x0e,0x40,0xf9,0xe1,0x03,0x16,0xaa,0xe9,0x01,0x00,0xb4,
    0xf7,0x03,0x16,0xaa,0x2a,0x11,0x40,0xf9,0x5f,0x01,0x08,0xeb,0xf7,0x32,0x89,0x9a,
    0xea,0x37,0x9f,0x1a,0x29,0x59,0x6a,0xf8,0x69,0xff,0xff,0xb5,0xe1,0x03,0x16,0xaa,
    0xff,0x02,0x16,0xeb,0xa0,0x00,0x00,0x54,0xe9,0x12,0x40,0xf9,0xe1,0x03,0x17,0xaa,
    0x1f,0x01,0x09,0xeb,0xc2,0x00,0x00,0x54,0xe8,0x63,0x00,0x91,0xe2,0x43,0x00,0x91,
    0xe0,0x03,0x13,0xaa,0x79,0xb8,0xd5,0x97,0xf7,0x0f,0x40,0xf9,0xe0,0x16,0x40,0xf9,
    0x80,0x00,0x00,0xb4,0x08,0x50,0x41,0x39,0xc8,0x02,0x08,0x37,0x18,0x00,0x00,0x14,
    0x48,0x9a,0x00,0xb0,0x08,0x41,0x09,0x91,0x08,0x01,0x40,0xf9,0x00,0x01,0x3f,0xd6,
    0xfa,0x03,0x00,0xaa,0x00,0x0b,0x80,0x52,0xe1,0x03,0x1a,0xaa,0xc2,0x78,0x00,0xf0,
    0x42,0xcc,0x1a,0x91,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0x52,0x05,0x00,0x80,0xd2,
    0x06,0x00,0x80,0x52,0x6d,0xac,0xa6,0x97,0xfb,0x03,0x00,0xaa,0x54,0x39,0x16,0x94,
    0xe0,0x03,0x1b,0xaa,0xfb,0x16,0x00,0xf9,0x68,0x53,0x41,0x39,0x88,0x00,0x08,0x36,
    0x08,0x28,0x40,0xb9,0x1f,0x09,0x00,0x31,0x61,0x00,0x00,0x54,0xe1,0x03,0x19,0xaa,
    0x44,0x44,0x16,0x94,0xeb,0xaa,0xff,0x97,0xfb,0x03,0x00,0xaa,0xc0,0x01,0x00,0xb4,
    0x28,0x0f,0x40,0xf9,0xe8,0x0f,0x00,0xf9,0xe1,0x63,0x00,0x91,0xe0,0x03,0x1b,0xaa,
    0x70,0xb2,0xff,0x97,0xfa,0x03,0x00,0xaa,0x1f,0x04,0x00,0x31,0xc0,0x00,0x00,0x54,
    0x21,0x0f,0x40,0xf9,0xe0,0x03,0x1b,0xaa,0x22,0x00,0x80,0x52,0xc2,0xc4,0xff,0x97,
    0x1a,0x00,0x00,0x14,0x20,0x0f,0x40,0xf9,0x7c,0x1b,0xff,0x97,0xfa,0x03,0x00,0xaa,
    0x94,0x02,0x00,0xb4,0x5f,0x07,0x00,0x31,0x41,0x02,0x00,0x54,0x8a,0x0e,0x40,0xf9,
    0xca,0x02,0x00,0xb4,0x29,0x0f,0x40,0xf9,0xe8,0x03,0x40,0xf9,0x4b,0x11,0x40,0xf9,
    0x7f,0x01,0x09,0xeb,0x08,0x31,0x8a,0x9a,0xeb,0x37,0x9f,0x1a,0x4a,0x59,0x6b,0xf8,
    0x6a,0xff,0xff,0xb5,0xea,0x03,0x40,0xf9,0x1f,0x01,0x0a,0xeb,0x60,0x01,0x00,0x54,
    0x0a,0x11,0x40,0xf9,0x3f,0x01,0x0a,0xeb,0x03,0x01,0x00,0x54,0x1a,0x29,0x40,0xb9,
    0x5f,0x07,0x00,0x31,0xa0,0x00,0x00,0x54,0xe0,0x07,0x40,0xf9,0xe1,0x03,0x1a,0xaa,
    0x22,0x00,0x80,0x52,0x3d,0xe2,0x26,0x94,0x60,0x82,0x01,0x91,0x3f,0x27,0xae,0x97,
    0x18,0x07,0x00,0x91,0x1f,0x03,0x1c,0xeb,0x41,0xf2,0xff,0x54,0x20,0x00,0x80,0x52,
    0xfd,0x7b,0x47,0xa9,0xf4,0x4f,0x46,0xa9,0xf6,0x57,0x45,0xa9,0xf8,0x5f,0x44,0xa9,
    0xfa,0x67,0x43,0xa9,0xfc,0x6f,0x42,0xa9,0xff,0x03,0x02,0x91,0xc0,0x03,0x5f,0xd6,
    0xf4,0x03,0x00,0xaa,0xc2,0x78,0x00,0xd0,0x42,0xcc,0x1a,0x91,0xe0,0x03,0x1b,0xaa,
    0xe1,0x03,0x1a,0xaa,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0x52,0x05,0x00,0x80,0xd2,
    0x06,0x00,0x80,0x52,0x4b,0xac,0xa6,0x97,0x06,0x00,0x00,0x14,0x04,0x00,0x00,0x14,
    0x03,0x00,0x00,0x14,0xf3,0xab,0xa6,0x97,0x01,0x00,0x00,0x14,0xf4,0x03,0x00,0xaa,
    0x60,0x82,0x01,0x91,0x21,0x27,0xae,0x97,0xe0,0x03,0x14,0xaa,0x39,0x5f,0x32,0x94,
    0xec,0xab,0xa6,0x97,
};
static const unsigned char sc_ui_guard_refresh_event[] = {
    0xff,0x43,0x01,0xd1,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9,0xfd,0x7b,0x04,0xa9,
    0xfd,0x03,0x01,0x91,0xf4,0x03,0x02,0xaa,0xf5,0x03,0x01,0xaa,0xf3,0x03,0x00,0xaa,
    0x00,0x00,0x80,0xd2,0x5c,0xc8,0x31,0x94,0xc0,0x02,0x00,0xb4,0xe1,0x03,0x15,0xaa,
    0xe2,0x03,0x14,0xaa,0x3f,0x5d,0x00,0x94,0x40,0x02,0x00,0x34,0xe0,0x03,0x13,0xaa,
    0x6e,0xf8,0xff,0x97,0xe0,0x01,0x00,0x34,0xff,0x0b,0x00,0xb9,0xff,0x0b,0x00,0xf9,
    0xe0,0x23,0x00,0x91,0x01,0x00,0x80,0x52,0x49,0x0b,0x2e,0x94,0x40,0x79,0x00,0xd0,
    0x00,0x88,0x3b,0x91,0xe1,0x23,0x00,0x91,0x02,0x00,0x80,0xd2,0x7c,0x57,0x2c,0x94,
    0xe0,0x23,0x00,0x91,0x01,0x00,0x80,0x52,0x4a,0x0a,0x2e,0x94,0x20,0x00,0x80,0x52,
    0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,
    0xc0,0x03,0x5f,0xd6,0xb7,0x09,0xa7,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,
    0x40,0xe7,0xd7,0x97,0xe0,0x03,0x13,0xaa,0xfe,0xbc,0x32,0x94,
};
static const unsigned char sc_ui_guard_cd_getter[] = {
    0xa8,0xaf,0x00,0x90,0x00,0xc9,0x45,0xf9,0xc0,0x03,0x5f,0xd6,
};
static const unsigned char sc_ui_guard_locale_hash[] = {
    0x3f,0x04,0x00,0xf1,0x2b,0x01,0x00,0x54,0x08,0x00,0x01,0x8b,0x69,0x32,0x80,0x52,
    0x09,0x20,0xa0,0x72,0x4a,0x7c,0x09,0x1b,0x0b,0x14,0x40,0x38,0x42,0x01,0x0b,0x4a,
    0x1f,0x00,0x08,0xeb,0x83,0xff,0xff,0x54,0xe0,0x03,0x02,0xaa,0xc0,0x03,0x5f,0xd6,
};
static const unsigned char sc_ui_guard_call_16041cc[] = {
    0x92,0xa4,0x3d,0x94,
};
static const unsigned char sc_ui_guard_call_16045a8[] = {
    0x9e,0xa3,0x3d,0x94,
};
static const unsigned char sc_ui_guard_call_191a148[] = {
    0xa0,0x4d,0x33,0x94,
};
typedef struct { uintptr_t offset; const unsigned char *bytes; size_t length; } SCUIDLCGuard;
static const unsigned char sc_ui_guard_welcome_mark[]={0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91,0xf3,0x03,0x00,0xaa,0x95,0xff,0xff,0x97,0x60,0x01,0x00,0xb4,0x08,0x18,0x40,0xb9,0x1f,0x09,0x00,0x71,0x00,0x01,0x00,0x54,0x08,0x28,0x40,0xb9,0x08,0x01,0x00,0x32,0x08,0x28,0x00,0xb9,0x48,0x00,0x80,0x52,0x08,0x18,0x00,0xb9,0x28,0x00,0x80,0x52,0x68,0x62,0x00,0x39,0x1f,0x00,0x00,0xf1,0xe0,0x07,0x9f,0x1a,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_ui_guard_welcome_lookup[]={0xff,0x43,0x02,0xd1,0xf6,0x57,0x06,0xa9,0xf4,0x4f,0x07,0xa9,0xfd,0x7b,0x08,0xa9,0xfd,0x03,0x02,0x91,0x08,0xe4,0x41,0x39,0x68,0x08,0x00,0x37,0xf4,0x03,0x01,0xaa,0xf3,0x03,0x00,0xaa,0xe0,0x03,0x01,0xaa,0x73,0xd8,0xf8,0x97,0xe0,0x00,0x00,0x37,0xe0,0x03,0x14,0xaa,0xf0,0x03,0x00,0x94,0x80,0x00,0x00,0x37,0xe0,0x03,0x14,0xaa,0x21,0xd7,0xf8,0x97,0x00,0x07,0x00,0x34,0xe0,0x03,0x13,0xaa,0x29,0xf6,0xff,0x97,0xa0,0x06,0x00,0x34,0x68,0xc2,0x40,0xb9,0x89,0x0a,0xc8,0x9a,0x2a,0xd1,0x08,0x9b,0x69,0x5e,0x40,0xf9,0x35,0x79,0x6a,0xf8,0xd5,0x00,0x00,0xb4,0xaa,0x02,0x40,0xf9,0x5f,0x01,0x14,0xeb,0x40,0x06,0x00,0x54,0xb5,0x0a,0x40,0xf9,0x95,0xff,0xff,0xb5,0x35,0x79,0x68,0xf8,0xe0,0x23,0x00,0x91,0x43,0x91,0x16,0x94,0xe0,0x03,0x14,0xaa,0x61,0xd8,0xf8,0x97,0x60,0x01,0x00,0x37,0x60,0x8e,0x40,0xf9,0xc0,0x00,0x00,0xb4,0xe1,0x23,0x00,0x91,0xe2,0x03,0x14,0xaa,0x23,0x00,0x80,0x52,0xd1,0xc2,0x31,0x94,0x80,0x00,0x00,0x37,0xe0,0x03,0x14,0xaa,0x03,0xd7,0xf8,0x97,0x60,0x05,0x00,0x36,0xe3,0x0f,0x40,0xf9,0x61,0x02,0x02,0x91,0x62,0xc2,0x02,0x91,0xe0,0x03,0x13,0xaa,0xe4,0x03,0x14,0xaa,0x70,0xfc,0xff,0x97,0x28,0x00,0x80,0x52,0x68,0x62,0x00,0x39,0x68,0xc2,0x40,0xb9,0x89,0x0a,0xc8,0x9a,0x2a,0xd1,0x08,0x9b,0x69,0x5e,0x40,0xf9,0x35,0x79,0x6a,0xf8,0xd5,0x00,0x00,0xb4,0xaa,0x02,0x40,0xf9,0x5f,0x01,0x14,0xeb,0x80,0x00,0x00,0x54,0xb5,0x0a,0x40,0xf9,0x95,0xff,0xff,0xb5,0x35,0x79,0x68,0xf8,0x34,0x79,0x68,0xf8,0xe0,0x23,0x00,0x91,0x75,0x98,0x16,0x94,0xbf,0x02,0x14,0xeb,0x41,0x01,0x00,0x54,0x00,0x00,0x80,0xd2,0xfd,0x7b,0x48,0xa9,0xf4,0x4f,0x47,0xa9,0xf6,0x57,0x46,0xa9,0xff,0x43,0x02,0x91,0xc0,0x03,0x5f,0xd6,0x28,0x79,0x68,0xf8,0xbf,0x02,0x08,0xeb,0x00,0xfa,0xff,0x54,0xa8,0x0a,0x80,0xb9,0x69,0x4a,0x40,0xf9,0x20,0x79,0x68,0xf8,0xfd,0x7b,0x48,0xa9,0xf4,0x4f,0x47,0xa9,0xf6,0x57,0x46,0xa9,0xff,0x43,0x02,0x91,0xc0,0x03,0x5f,0xd6,0x69,0x5e,0x40,0xf9,0x68,0xc2,0x40,0xb9,0x34,0x79,0x68,0xf8,0xe0,0x23,0x00,0x91,0x5d,0x98,0x16,0x94,0xbf,0x02,0x14,0xeb,0x41,0xfe,0xff,0x54,0xe8,0xff,0xff,0x17,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x57,0x98,0x16,0x94,0xe0,0x03,0x13,0xaa,0x3c,0xb7,0x32,0x94};
static const unsigned char sc_ui_guard_welcome_writer[]={0xfc,0x6f,0xbb,0xa9,0xf8,0x5f,0x01,0xa9,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9,0xfd,0x7b,0x04,0xa9,0xfd,0x03,0x01,0x91,0xff,0xc3,0x11,0xd1,0xf3,0x03,0x00,0xaa,0xe8,0x8e,0x00,0xf0,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,0xa8,0x83,0x1b,0xf8,0x93,0xd6,0xf8,0x97,0x08,0x00,0x40,0xf9,0x08,0x11,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xf4,0x03,0x00,0xaa,0xc1,0x76,0x00,0x90,0x21,0x40,0x1a,0x91,0xe0,0xe3,0x00,0x91,0x56,0x12,0xa7,0x97,0xe0,0xa3,0x00,0x91,0xe1,0xe3,0x00,0x91,0x53,0x12,0xa7,0x97,0x16,0x00,0x80,0xd2,0xff,0xff,0x02,0xa9,0xe8,0x00,0x80,0x52,0xe8,0xdf,0x00,0x39,0x15,0x00,0x80,0x92,0x88,0x6a,0x76,0x78,0xd6,0x0a,0x00,0x91,0xb5,0x06,0x00,0x91,0xa8,0xff,0xff,0x35,0xbf,0x1e,0x00,0x71,0xe9,0x01,0x00,0x54,0xe0,0xa3,0x00,0x91,0xc1,0x7e,0x7f,0x92,0x02,0x00,0x80,0x52,0x4b,0x12,0xa7,0x97,0xe0,0x17,0x00,0xf9,0xa8,0x02,0x01,0x32,0xff,0x23,0x06,0x29,0xc2,0x0a,0x00,0xd1,0xe1,0x03,0x14,0xaa,0x04,0xc9,0x32,0x94,0xe8,0xdf,0xc0,0x39,0x88,0x01,0xf8,0x36,0xf5,0x33,0x00,0xb9,0x14,0x00,0x00,0x14,0xff,0xff,0x02,0xa9,0xe8,0x00,0x80,0x52,0xe8,0xdf,0x00,0x39,0xe0,0xa3,0x00,0x91,0xc2,0x0a,0x00,0xd1,0xe1,0x03,0x14,0xaa,0xf9,0xc8,0x32,0x94,0xe8,0xdf,0xc0,0x39,0xc8,0xfe,0xff,0x37,0xe8,0x00,0x80,0x52,0x09,0x01,0x15,0x4b,0xe9,0xdf,0x00,0x39,0xc9,0x00,0x38,0x37,0x29,0x1d,0x00,0x13,0x08,0x01,0x29,0x4b,0xe9,0xa3,0x00,0x91,0x28,0x45,0x28,0x8b,0x04,0x00,0x00,0x14,0xf5,0x33,0x40,0xb9,0xe8,0x17,0x40,0xf9,0x08,0x45,0x35,0x8b,0x1f,0x01,0x00,0x79,0xe9,0xdf,0x40,0x39,0x28,0x1d,0x00,0x13,0xea,0x33,0x40,0xb9,0xeb,0x00,0x80,0x52,0x69,0x01,0x09,0x4b,0x1f,0x01,0x00,0x71,0x49,0xb1,0x89,0x1a,0x89,0x02,0x00,0x34,0x61,0x89,0x00,0xd0,0x21,0xa8,0x33,0x91,0xe0,0xa3,0x00,0x91,0x32,0x3f,0xaf,0x97,0x75,0x62,0x03,0x91,0xf5,0x13,0x00,0xf9,0x50,0x8f,0xae,0x97,0xf4,0x03,0x00,0xaa,0x68,0xc6,0x41,0x79,0x68,0x04,0x00,0x34,0x09,0x00,0x80,0xd2,0x28,0x00,0x80,0x52,0xa8,0xfe,0xe9,0xc8,0x3f,0x01,0x00,0xf1,0x01,0x01,0x00,0x54,0xbf,0x39,0x03,0xd5,0x74,0x76,0x00,0xf9,0x68,0xc2,0x01,0x79,0x2b,0x00,0x00,0x14,0x13,0x00,0x80,0x52,0xa8,0x13,0x38,0x36,0x94,0x00,0x00,0x14,0x68,0x76,0x40,0xf9,0x1f,0x01,0x14,0xeb,0x80,0x02,0x00,0x54,0x68,0xc6,0x41,0x79,0x48,0x02,0x00,0xb4,0x29,0x00,0x80,0x52,0x03,0x00,0x00,0x14,0x08,0x05,0x00,0xf1,0xc0,0x01,0x00,0x54,0xaa,0xfe,0xdf,0xc8,0x5f,0x05,0x00,0xf1,0x68,0x01,0x00,0x54,0xaa,0xfe,0xdf,0xc8,0x4a,0xff,0xff,0xb5,0xa9,0xfe,0xea,0xc8,0x5f,0x01,0x00,0xf1,0xe1,0xfe,0xff,0x54,0xbf,0x39,0x03,0xd5,0x74,0x76,0x00,0xf9,0x28,0x00,0x80,0x52,0x68,0xc2,0x01,0x79,0x12,0x00,0x00,0x14,0x36,0x00,0x80,0x52,0xa8,0x02,0xf6,0xf8,0x08,0x05,0x00,0xd1,0x1f,0x0d,0x00,0xb1,0x48,0x01,0x00,0x54,0x68,0x76,0x40,0xf9,0x1f,0x01,0x14,0xeb,0xa1,0x00,0x00,0x54,0x68,0xc2,0x41,0x79,0x08,0x05,0x00,0x11,0x68,0xc2,0x01,0x79,0x06,0x00,0x00,0x14,0xe0,0x03,0x15,0xaa,0x5f,0x88,0xae,0x97,0xbf,0x39,0x03,0xd5,0x74,0x76,0x00,0xf9,0x76,0xc2,0x01,0x79,0xff,0xff,0x00,0xa9,0xc1,0x76,0x00,0x90,0x21,0x94,0x26,0x91,0xe0,0xe3,0x00,0x91,0xda,0x11,0xa7,0x97,0xf8,0x23,0x00,0x91,0x00,0x43,0x00,0x91,0xe1,0xe3,0x00,0x91,0xd6,0x11,0xa7,0x97,0xff,0x0f,0x00,0xf9,0x60,0x02,0x02,0x91,0x5a,0x2d,0x1a,0x94,0xf5,0xa3,0x40,0xa9,0x09,0x01,0x15,0x4b,0x14,0x00,0x09,0x6b,0xc9,0x04,0x00,0x54,0xea,0x1b,0x40,0xb9,0x4a,0x01,0x08,0x4b,0x9f,0x02,0x0a,0x6b,0x89,0x04,0x00,0x54,0x28,0x79,0x1f,0x53,0x3f,0x01,0x00,0x71,0x08,0x15,0x9f,0x1a,0x1f,0x01,0x00,0x6b,0x16,0x81,0x80,0x1a,0x00,0x43,0x00,0x91,0xe1,0x03,0x16,0xaa,0x02,0x00,0x80,0x52,0xc9,0x11,0xa7,0x97,0xf5,0x03,0x00,0xaa,0xe1,0xa3,0x40,0xa9,0xf7,0x03,0x00,0xaa,0x3f,0x00,0x08,0xeb,0xc0,0x00,0x00,0x54,0x17,0x01,0x01,0xcb,0xe0,0x03,0x15,0xaa,0xe2,0x03,0x17,0xaa,0x7f,0xc8,0x32,0x94,0xb7,0x02,0x17,0x8b,0xe0,0x03,0x17,0xaa,0xe1,0x03,0x14,0xaa,0x4c,0xc7,0x32,0x94,0xe1,0x07,0x40,0xf9,0xa1,0x00,0x00,0xb4,0xe8,0x1b,0x40,0xb9,0x02,0x01,0x01,0x4b,0x00,0x43,0x00,0x91,0x10,0x12,0xa7,0x97,0xe8,0x02,0x14,0x8b,0xf5,0xa3,0x00,0xa9,0xa8,0x02,0x16,0x8b,0xe8,0x0f,0x00,0xf9,0x09,0x00,0x00,0x14,0xa8,0x42,0x20,0x8b,0x06,0x00,0x00,0x14,0xe0,0x03,0x08,0xaa,0xe1,0x03,0x14,0xaa,0x3c,0xc7,0x32,0x94,0xf5,0xa3,0x40,0xa9,0x08,0x01,0x14,0x8b,0xe8,0x0b,0x00,0xf9,0x60,0x02,0x02,0x91,0xe1,0x03,0x15,0xaa,0xf0,0x2c,0x1a,0x94,0xe8,0xdf,0xc0,0x39,0xe9,0x17,0x40,0xf9,0x1f,0x01,0x00,0x71,0xe8,0xa3,0x00,0x91,0x21,0xb1,0x88,0x9a,0xe0,0xe3,0x00,0x91,0xb4,0xec,0xad,0x97,0xe0,0xe3,0x00,0x91,0x41,0x00,0x80,0x52,0x42,0x00,0x80,0x52,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0x52,0x52,0xed,0xad,0x97,0xf3,0x03,0x00,0xaa,0x00,0x01,0x00,0x34,0xe1,0x07,0x40,0xf9,0xe8,0x13,0x40,0xb9,0x02,0x01,0x01,0x4b,0xe0,0xe3,0x00,0x91,0x2f,0xee,0xad,0x97,0xe0,0xe3,0x00,0x91,0xed,0xec,0xad,0x97,0xe0,0xe3,0x00,0x91,0xfe,0xec,0xad,0x97,0xe1,0x07,0x40,0xf9,0xa1,0x00,0x00,0xb4,0xe8,0x0f,0x40,0xf9,0x02,0x01,0x01,0xcb,0x00,0x43,0x00,0x91,0xe2,0x11,0xa7,0x97,0xe0,0x13,0x40,0xf9,0x08,0x10,0x40,0x79,0x08,0x05,0x00,0x51,0x08,0x10,0x00,0x79,0x1f,0x3d,0x00,0x72,0xe1,0x03,0x00,0x54,0x1f,0x08,0x00,0xf9,0xbf,0x3b,0x03,0xd5,0x08,0x00,0x80,0x92,0x08,0x00,0xe8,0xf8,0x1f,0x05,0x00,0xf1,0x81,0x03,0x00,0x54,0xe8,0xdf,0x40,0x39,0x28,0x01,0x38,0x36,0xe1,0x17,0x40,0xf9,0xe1,0x00,0x00,0xb4,0xe8,0x37,0x40,0xb9,0x08,0x79,0x40,0x92,0x08,0xf9,0x7f,0xd3,0xe0,0xa3,0x00,0x91,0x02,0x09,0x00,0x91,0xcc,0x11,0xa7,0x97,0xa8,0x83,0x5b,0xf8,0xe9,0x8e,0x00,0xf0,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0xc1,0x01,0x00,0x54,0xe0,0x03,0x13,0xaa,0xff,0xc3,0x11,0x91,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xf8,0x5f,0x41,0xa9,0xfc,0x6f,0xc5,0xa8,0xc0,0x03,0x5f,0xd6,0x08,0x00,0x80,0x92,0x08,0x00,0xe8,0xf8,0xe6,0xff,0xff,0x17,0xd3,0x87,0xae,0x97,0xe4,0xff,0xff,0x17,0xa3,0xc6,0x32,0x94,0x02,0x00,0x00,0x14,0x01,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe1,0x03,0x00,0x34,0xe0,0x03,0x13,0xaa,0x5b,0x12,0xa7,0x97,0x12,0x00,0x00,0x14,0x01,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe0,0xa3,0x00,0x91,0x60,0x15,0xa7,0x97,0xe0,0x03,0x13,0xaa,0xa0,0xc5,0x32,0x94,0xf3,0x03,0x00,0xaa,0xe0,0xe3,0x00,0x91,0xbe,0xec,0xad,0x97,0x09,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe0,0x83,0x00,0x91,0x95,0x5c,0xac,0x97,0xe0,0xa3,0x00,0x91,0x55,0x15,0xa7,0x97,0xe0,0x03,0x13,0xaa,0x95,0xc5,0x32,0x94,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x62,0x36,0xa7,0x97,0xe0,0x83,0x00,0x91,0x8c,0x5c,0xac,0x97,0xe0,0xa3,0x00,0x91,0x4c,0x15,0xa7,0x97,0xe0,0x03,0x13,0xaa,0x8c,0xc5,0x32,0x94,0xf3,0x03,0x00,0xaa,0xe0,0x03,0x13,0xaa,0x89,0xc5,0x32,0x94};
static const unsigned char sc_ui_guard_welcome_call_context[]={0x63,0xcc,0x0a,0x94,0xe1,0x03,0x14,0xaa,0xd1,0xa0,0x3d,0x94};
static const SCUIDLCGuard sc_ui_dlc_guards[] = {
{0x164110cu,sc_ui_guard_welcome_mark,sizeof sc_ui_guard_welcome_mark},
{0x1640f70u,sc_ui_guard_welcome_lookup,sizeof sc_ui_guard_welcome_lookup},
{0x163d2f8u,sc_ui_guard_welcome_writer,sizeof sc_ui_guard_welcome_writer},
{0x1386df4u,sc_ui_guard_welcome_call_context,sizeof sc_ui_guard_welcome_call_context},

{0x2222a64u,sc_ui_guard_collection_callback,sizeof sc_ui_guard_collection_callback},
{0x2228708u,sc_ui_guard_collection_dispatch,sizeof sc_ui_guard_collection_dispatch},
{0x163e860u,sc_ui_guard_view_state_loader,sizeof sc_ui_guard_view_state_loader},
{0x1639f8cu,sc_ui_guard_mtx_full_constructor,sizeof sc_ui_guard_mtx_full_constructor},
{0x161b97cu,sc_ui_guard_local_import,sizeof sc_ui_guard_local_import},
{0x1639f80u,sc_ui_guard_mtx_getter,sizeof sc_ui_guard_mtx_getter},
{0x1641b88u,sc_ui_guard_catalog_getter,sizeof sc_ui_guard_catalog_getter},
{0x22b1aecu,sc_ui_guard_db_getter,sizeof sc_ui_guard_db_getter},
{0x16431f8u,sc_ui_guard_catalog_lookup,sizeof sc_ui_guard_catalog_lookup},
{0x1641becu,sc_ui_guard_owned_predicate,sizeof sc_ui_guard_owned_predicate},
{0x1656e88u,sc_ui_guard_snapshot_upsert,sizeof sc_ui_guard_snapshot_upsert},
{0x163f958u,sc_ui_guard_refresh_event,sizeof sc_ui_guard_refresh_event},
{0x1476b70u,sc_ui_guard_cd_getter,sizeof sc_ui_guard_cd_getter},
{0x1ca7d8u,sc_ui_guard_locale_hash,sizeof sc_ui_guard_locale_hash},
{0x1385ef8u,sc_ui_guard_call_16041cc,sizeof sc_ui_guard_call_16041cc},
{0x13862c8u,sc_ui_guard_call_16045a8,sizeof sc_ui_guard_call_16045a8},
{0x161bac0u,sc_ui_guard_call_191a148,sizeof sc_ui_guard_call_191a148},
};
typedef struct { uint32_t pack_enum; uint64_t product_id; char offer_id[128]; } SCUIDLCProduct;
static const SCUIDLCProduct sc_ui_dlc_product_map[] = {
{3u,UINT64_C(72389),"SIMS4.OFF.SOLP.0x0000000000011AC5"}, // EP01
{9u,UINT64_C(94463),"SIMS4.OFF.SOLP.0x00000000000170FF"}, // EP02
{24u,UINT64_C(120301),"SIMS4.OFF.SOLP.0x000000000001D5ED"}, // EP03
{25u,UINT64_C(160075),"SIMS4.OFF.SOLP.0x000000000002714B"}, // EP04
{26u,UINT64_C(189127),"SIMS4.OFF.SOLP.0x000000000002E2C7"}, // EP05
{27u,UINT64_C(197971),"SIMS4.OFF.SOLP.0x0000000000030553"}, // EP06
{28u,UINT64_C(206767),"SIMS4.OFF.SOLP.0x00000000000327AF"}, // EP07
{29u,UINT64_C(217363),"SIMS4.OFF.SOLP.0x0000000000035113"}, // EP08
{30u,UINT64_C(236199),"SIMS4.OFF.SOLP.0x0000000000039AA7"}, // EP09
{31u,UINT64_C(246596),"SIMS4.OFF.SOLP.0x000000000003C344"}, // EP10
{52u,UINT64_C(263654),"SIMS4.OFF.SOLP.0x00000000000405E6"}, // EP11
{53u,UINT64_C(294219),"SIMS4.OFF.SOLP.0x0000000000047D4B"}, // EP12
{54u,UINT64_C(318384),"SIMS4.OFF.SOLP.0x000000000004DBB0"}, // EP13
{55u,UINT64_C(324533),"SIMS4.OFF.SOLP.0x000000000004F3B5"}, // EP14
{56u,UINT64_C(370894),"SIMS4.OFF.SOLP.0x000000000005A8CE"}, // EP15
{57u,UINT64_C(407585),"SIMS4.OFF.SOLP.0x0000000000063821"}, // EP16
{58u,UINT64_C(417678),"SIMS4.OFF.SOLP.0x0000000000065F8E"}, // EP17
{59u,UINT64_C(413255),"SIMS4.OFF.SOLP.0x0000000000064E47"}, // EP18
{60u,UINT64_C(458305),"SIMS4.OFF.SOLP.0x000000000006FE41"}, // EP19
{61u,UINT64_C(487134),"SIMS4.OFF.SOLP.0x0000000000076EDE"}, // EP20
{141u,UINT64_C(491212),"SIMS4.OFF.SOLP.0x0000000000077ECC"}, // EP21
{5u,UINT64_C(75372),"SIMS4.OFF.SOLP.0x000000000001266C"}, // FP01
{2u,UINT64_C(72267),"SIMS4.OFF.SOLP.0x0000000000011A4B"}, // GP01
{6u,UINT64_C(93226),"SIMS4.OFF.SOLP.0x0000000000016C2A"}, // GP02
{10u,UINT64_C(114746),"SIMS4.OFF.SOLP.0x000000000001C03A"}, // GP03
{17u,UINT64_C(145261),"SIMS4.OFF.SOLP.0x000000000002376D"}, // GP04
{18u,UINT64_C(161936),"SIMS4.OFF.SOLP.0x0000000000027890"}, // GP05
{19u,UINT64_C(176243),"SIMS4.OFF.SOLP.0x000000000002B073"}, // GP06
{20u,UINT64_C(211216),"SIMS4.OFF.SOLP.0x0000000000033910"}, // GP07
{21u,UINT64_C(225000),"SIMS4.OFF.SOLP.0x0000000000036EE8"}, // GP08
{22u,UINT64_C(242113),"SIMS4.OFF.SOLP.0x000000000003B1C1"}, // GP09
{23u,UINT64_C(264705),"SIMS4.OFF.SOLP.0x0000000000040A01"}, // GP10
{62u,UINT64_C(294270),"SIMS4.OFF.SOLP.0x0000000000047D7E"}, // GP11
{63u,UINT64_C(298558),"SIMS4.OFF.SOLP.0x0000000000048E3E"}, // GP12
{1u,UINT64_C(91024),"SIMS4.OFF.SOLP.0x0000000000016390"}, // SP01
{4u,UINT64_C(92983),"SIMS4.OFF.SOLP.0x0000000000016B37"}, // SP02
{7u,UINT64_C(101222),"SIMS4.OFF.SOLP.0x0000000000018B66"}, // SP03
{8u,UINT64_C(105305),"SIMS4.OFF.SOLP.0x0000000000019B59"}, // SP04
{11u,UINT64_C(108967),"SIMS4.OFF.SOLP.0x000000000001A9A7"}, // SP05
{12u,UINT64_C(114766),"SIMS4.OFF.SOLP.0x000000000001C04E"}, // SP06
{13u,UINT64_C(120306),"SIMS4.OFF.SOLP.0x000000000001D5F2"}, // SP07
{14u,UINT64_C(131446),"SIMS4.OFF.SOLP.0x0000000000020176"}, // SP08
{15u,UINT64_C(142386),"SIMS4.OFF.SOLP.0x0000000000022C32"}, // SP09
{16u,UINT64_C(160040),"SIMS4.OFF.SOLP.0x0000000000027128"}, // SP10
{32u,UINT64_C(167906),"SIMS4.OFF.SOLP.0x0000000000028FE2"}, // SP11
{33u,UINT64_C(173310),"SIMS4.OFF.SOLP.0x000000000002A4FE"}, // SP12
{34u,UINT64_C(182790),"SIMS4.OFF.SOLP.0x000000000002CA06"}, // SP13
{35u,UINT64_C(191012),"SIMS4.OFF.SOLP.0x000000000002EA24"}, // SP14
{36u,UINT64_C(226463),"SIMS4.OFF.SOLP.0x000000000003749F"}, // SP15
{37u,UINT64_C(239917),"SIMS4.OFF.SOLP.0x000000000003A92D"}, // SP16
{38u,UINT64_C(251113),"SIMS4.OFF.SOLP.0x000000000003D4E9"}, // SP17
{39u,UINT64_C(260688),"SIMS4.OFF.SOLP.0x000000000003FA50"}, // SP18
{41u,UINT64_C(262283),"SIMS4.OFF.SOLP.0x000000000004008B"}, // SP20
{42u,UINT64_C(262284),"SIMS4.OFF.SOLP.0x000000000004008C"}, // SP21
{43u,UINT64_C(262285),"SIMS4.OFF.SOLP.0x000000000004008D"}, // SP22
{44u,UINT64_C(276630),"SIMS4.OFF.SOLP.0x0000000000043896"}, // SP23
{45u,UINT64_C(282899),"SIMS4.OFF.SOLP.0x0000000000045113"}, // SP24
{46u,UINT64_C(287673),"SIMS4.OFF.SOLP.0x00000000000463B9"}, // SP25
{47u,UINT64_C(288682),"SIMS4.OFF.SOLP.0x00000000000467AA"}, // SP26
{49u,UINT64_C(288856),"SIMS4.OFF.SOLP.0x0000000000046858"}, // SP28
{50u,UINT64_C(288857),"SIMS4.OFF.SOLP.0x0000000000046859"}, // SP29
{51u,UINT64_C(288858),"SIMS4.OFF.SOLP.0x000000000004685A"}, // SP30
{72u,UINT64_C(298237),"SIMS4.OFF.SOLP.0x0000000000048CFD"}, // SP31
{73u,UINT64_C(314234),"SIMS4.OFF.SOLP.0x000000000004CB7A"}, // SP32
{74u,UINT64_C(314235),"SIMS4.OFF.SOLP.0x000000000004CB7B"}, // SP33
{75u,UINT64_C(322023),"SIMS4.OFF.SOLP.0x000000000004E9E7"}, // SP34
{76u,UINT64_C(322024),"SIMS4.OFF.SOLP.0x000000000004E9E8"}, // SP35
{77u,UINT64_C(329554),"SIMS4.OFF.SOLP.0x0000000000050752"}, // SP36
{78u,UINT64_C(329555),"SIMS4.OFF.SOLP.0x0000000000050753"}, // SP37
{79u,UINT64_C(337459),"SIMS4.OFF.SOLP.0x0000000000052633"}, // SP38
{80u,UINT64_C(339055),"SIMS4.OFF.SOLP.0x0000000000052C6F"}, // SP39
{81u,UINT64_C(353856),"SIMS4.OFF.SOLP.0x0000000000056640"}, // SP40
{82u,UINT64_C(353857),"SIMS4.OFF.SOLP.0x0000000000056641"}, // SP41
{83u,UINT64_C(357555),"SIMS4.OFF.SOLP.0x00000000000574B3"}, // SP42
{84u,UINT64_C(357556),"SIMS4.OFF.SOLP.0x00000000000574B4"}, // SP43
{85u,UINT64_C(370084),"SIMS4.OFF.SOLP.0x000000000005A5A4"}, // SP44
{86u,UINT64_C(370085),"SIMS4.OFF.SOLP.0x000000000005A5A5"}, // SP45
{87u,UINT64_C(363017),"SIMS4.OFF.SOLP.0x0000000000058A09"}, // SP46
{88u,UINT64_C(390860),"SIMS4.OFF.SOLP.0x000000000005F6CC"}, // SP47
{89u,UINT64_C(390862),"SIMS4.OFF.SOLP.0x000000000005F6CE"}, // SP48
{90u,UINT64_C(374335),"SIMS4.OFF.SOLP.0x000000000005B63F"}, // SP49
{91u,UINT64_C(405600),"SIMS4.OFF.SOLP.0x0000000000063060"}, // SP50
{92u,UINT64_C(405601),"SIMS4.OFF.SOLP.0x0000000000063061"}, // SP51
{93u,UINT64_C(418260),"SIMS4.OFF.SOLP.0x00000000000661D4"}, // SP52
{94u,UINT64_C(418261),"SIMS4.OFF.SOLP.0x00000000000661D5"}, // SP53
{95u,UINT64_C(436410),"SIMS4.OFF.SOLP.0x000000000006A8BA"}, // SP54
{96u,UINT64_C(436401),"SIMS4.OFF.SOLP.0x000000000006A8B1"}, // SP55
{97u,UINT64_C(452575),"SIMS4.OFF.SOLP.0x000000000006E7DF"}, // SP56
{98u,UINT64_C(452576),"SIMS4.OFF.SOLP.0x000000000006E7E0"}, // SP57
{99u,UINT64_C(452648),"SIMS4.OFF.SOLP.0x000000000006E828"}, // SP58
{100u,UINT64_C(456053),"SIMS4.OFF.SOLP.0x000000000006F575"}, // SP59
{101u,UINT64_C(456054),"SIMS4.OFF.SOLP.0x000000000006F576"}, // SP60
{102u,UINT64_C(461439),"SIMS4.OFF.SOLP.0x0000000000070A7F"}, // SP61
{103u,UINT64_C(461440),"SIMS4.OFF.SOLP.0x0000000000070A80"}, // SP62
{104u,UINT64_C(465071),"SIMS4.OFF.SOLP.0x00000000000718AF"}, // SP63
{105u,UINT64_C(465072),"SIMS4.OFF.SOLP.0x00000000000718B0"}, // SP64
{106u,UINT64_C(472201),"SIMS4.OFF.SOLP.0x0000000000073489"}, // SP65
{107u,UINT64_C(472202),"SIMS4.OFF.SOLP.0x000000000007348A"}, // SP66
{108u,UINT64_C(472203),"SIMS4.OFF.SOLP.0x000000000007348B"}, // SP67
{109u,UINT64_C(503103),"SIMS4.OFF.SOLP.0x000000000007AD3F"}, // SP68
{110u,UINT64_C(491668),"SIMS4.OFF.SOLP.0x0000000000078094"}, // SP69
{111u,UINT64_C(503104),"SIMS4.OFF.SOLP.0x000000000007AD40"}, // SP70
{112u,UINT64_C(487306),"SIMS4.OFF.SOLP.0x0000000000076F8A"}, // SP71
{113u,UINT64_C(487307),"SIMS4.OFF.SOLP.0x0000000000076F8B"}, // SP72
{114u,UINT64_C(513711),"SIMS4.OFF.SOLP.0x000000000007D6AF"}, // SP73
{115u,UINT64_C(512912),"SIMS4.OFF.SOLP.0x000000000007D390"}, // SP74
{116u,UINT64_C(521750),"SIMS4.OFF.SOLP.0x000000000007F616"}, // SP75
{117u,UINT64_C(521751),"SIMS4.OFF.SOLP.0x000000000007F617"}, // SP76
{118u,UINT64_C(521752),"SIMS4.OFF.SOLP.0x000000000007F618"}, // SP77
{119u,UINT64_C(531965),"SIMS4.OFF.SOLP.0x0000000000081DFD"}, // SP78
{120u,UINT64_C(531966),"SIMS4.OFF.SOLP.0x0000000000081DFE"}, // SP79
{122u,UINT64_C(520185),"SIMS4.OFF.SOLP.0x000000000007EFF9"}, // SP81
{123u,UINT64_C(528638),"SIMS4.OFF.SOLP.0x00000000000810FE"}, // SP82
};

#ifndef SC_UI_DLC_BASE
#define SC_UI_DLC_BASE() (sc_dlc_native_state.base)
#define SC_UI_DLC_IDENTITY_OK(base) sc_dlc_native_uuid_matches(base)
#define SC_UI_DLC_READ(address,out,length) SC_DLC_NATIVE_READ(address,out,length)
#define SC_UI_DLC_SELECTED_COUNT() (sc_dlc_native_state.count)
#define SC_UI_DLC_SELECTED_ENUM(index) (sc_dlc_native_state.ids[index])
#endif

// 1.130's existing importer checks kind==1 before reading its borrowed vector.
typedef struct { unsigned char padding[0xc0]; uint8_t kind; unsigned char reserved[7]; const uint64_t *begin, *end; } SCUIDLCBorrowedView;
_Static_assert(offsetof(SCUIDLCBorrowedView,kind)==0xc0,"native input discriminator ABI");
_Static_assert(offsetof(SCUIDLCBorrowedView,begin)==0xc8,"native input begin ABI");
_Static_assert(offsetof(SCUIDLCBorrowedView,end)==0xd0,"native input end ABI");
_Static_assert(sizeof(SCUIDLCBorrowedView)==0xd8,"native borrowed view size");
typedef void (*SCUIDLCImport)(const SCUIDLCBorrowedView *);
typedef void (*SCUIDLCQuery)(uintptr_t,uintptr_t,uintptr_t);
typedef void (*SCUIDLCCollectionQuery)(uintptr_t);
typedef uintptr_t (*SCUIDLCGetter)(void);
typedef bool (*SCUIDLCLoadView)(void *);
#ifndef SC_UI_DLC_IMPORT
#define SC_UI_DLC_IMPORT(base) ((SCUIDLCImport)((base)+0x161b97cu))
#define SC_UI_DLC_CELEBRATION(base) ((SCUIDLCQuery)((base)+0x138b36cu))
#define SC_UI_DLC_PACKS(base) ((SCUIDLCQuery)((base)+0x138cc3cu))
#define SC_UI_DLC_LOAD_VIEW(base) ((SCUIDLCLoadView)((base)+0x163e860u))
#define SC_UI_DLC_CD_GETTER(base) ((SCUIDLCGetter)((base)+0x1476b70u))
#endif
#ifndef SC_UI_DLC_COLLECTION
#define SC_UI_DLC_COLLECTION(base) ((SCUIDLCCollectionQuery)((base)+0x2228708u))
#endif

typedef struct {
    uintptr_t base;
    uint64_t products[113];
    uint32_t enums[113];
    const char *offers[113];
    size_t count;
    bool selection_consistent;
    _Atomic(unsigned) attempts, imports, verified, skipped, reentrant, suppressed, loads;
    _Atomic(unsigned) last_rows, last_db_owned, last_ui_owned, last_reason, last_readiness, last_display_rows;
    _Atomic(unsigned) diagnostic_key, diagnostic_lines;
} SCUIDLCState;
static SCUIDLCState sc_ui_dlc_state;
static _Atomic(bool) sc_ui_dlc_prepared;
static atomic_flag sc_ui_dlc_busy = ATOMIC_FLAG_INIT;
static _Thread_local unsigned sc_ui_dlc_import_depth;
static _Thread_local unsigned sc_ui_dlc_scope_alias_hits;
// Diagnostics codes:0 ready;1 empty;2 busy/reentrant;3 object/loaded;4 rows;
//5 DB structure;6 helper alias absent;7 identity changed;8 not all owned;9 ABI;10 stronger native trial record.

static bool sc_ui_dlc_read(uintptr_t address,void *out,size_t length) {
    return address>=0x1000u && address<=UINTPTR_MAX-length &&
        SC_UI_DLC_READ(address,out,length);
}
static bool sc_ui_dlc_ptr(uintptr_t address,uintptr_t *out) {
    return sc_ui_dlc_read(address,out,sizeof *out);
}
static bool sc_ui_dlc_guard_bytes(uintptr_t base,const SCUIDLCGuard *guard) {
    unsigned char observed[128];
    for(size_t at=0;at<guard->length;at+=sizeof observed){
        size_t n=guard->length-at;if(n>sizeof observed)n=sizeof observed;
        if(!sc_ui_dlc_read(base+guard->offset+at,observed,n)||memcmp(observed,guard->bytes+at,n))return false;
    }
    return true;
}
static bool sc_ui_dlc_startup_prepare(void) {
    if(atomic_load_explicit(&sc_ui_dlc_prepared,memory_order_acquire))return true;
    uintptr_t base=SC_UI_DLC_BASE();
    if(!base||!SC_UI_DLC_IDENTITY_OK(base))return false;
    for(size_t i=0;i<sizeof sc_ui_dlc_guards/sizeof sc_ui_dlc_guards[0];i++)
        if(!sc_ui_dlc_guard_bytes(base,&sc_ui_dlc_guards[i]))return false;
    sc_ui_dlc_state.base=base;sc_ui_dlc_state.selection_consistent=true;
    size_t count=SC_UI_DLC_SELECTED_COUNT(),mapped=0;uint32_t seen[149]={0};
    if(count>149)sc_ui_dlc_state.selection_consistent=false;
    else for(size_t i=0;i<count;i++){
        uint32_t pack=SC_UI_DLC_SELECTED_ENUM(i);uint64_t product=0;const char *offer=NULL;
        if(!pack||pack>149){sc_ui_dlc_state.selection_consistent=false;break;}
        for(size_t j=0;j<i;j++)if(seen[j]==pack)sc_ui_dlc_state.selection_consistent=false;
        seen[i]=pack;if(!sc_ui_dlc_state.selection_consistent)break;
        for(size_t j=0;j<113;j++)if(sc_ui_dlc_product_map[j].pack_enum==pack){product=sc_ui_dlc_product_map[j].product_id;offer=sc_ui_dlc_product_map[j].offer_id;}
        // A newly discovered native content ID has no invented shop/UI record.
        // Preserve the existing mapped subset instead of disabling it globally.
        if(!product)continue;
        if(mapped>=113){sc_ui_dlc_state.selection_consistent=false;break;}
        sc_ui_dlc_state.enums[mapped]=pack;sc_ui_dlc_state.products[mapped]=product;sc_ui_dlc_state.offers[mapped]=offer;mapped++;
    }
    sc_ui_dlc_state.count=sc_ui_dlc_state.selection_consistent?mapped:0;
    atomic_store_explicit(&sc_ui_dlc_prepared,true,memory_order_release);return true;
}

// Native red/black nodes share left/right at0/8,key+20,value+28. Walks are
// bounded and do not dereference target pointers outside the safe-read adapter.
static bool sc_ui_dlc_tree_find(uintptr_t root,uint64_t key,uintptr_t *value,bool *present) {
    uintptr_t seen[64];size_t count=0;*value=0;if(present)*present=false;
    while(root){
        if(count==64||root&7)return false;
        for(size_t i=0;i<count;i++)if(seen[i]==root)return false;
        seen[count++]=root;unsigned char node[48];
        if(!sc_ui_dlc_read(root,node,sizeof node))return false;
        uint64_t found;memcpy(&found,node+0x20,8);
        if(found==key){if(present)*present=true;memcpy(value,node+0x28,8);return true;}
        memcpy(&root,node+(found<key?0:8),8);
    }
    return true;
}
static bool sc_ui_dlc_default_db(uintptr_t base,uintptr_t *db) {
    uintptr_t global=base+0x2a006e0u,root=0;*db=0;
    if(!sc_ui_dlc_ptr(global+0x10,&root))return false;
    if(!root)return true;
    bool present=false;if(!sc_ui_dlc_tree_find(root,0,db,&present))return false;
    if(present)return true;

    return true;
}

typedef struct {uintptr_t catalog,mtx,db;uint32_t locale_hash;bool loaded;} SCUIDLCObjects;
// Readiness subcodes:0 ready,1 catalog missing,2 MTX missing,3 defaultDB
// missing,4 memory read failed,5 finalMTXvptr mismatch,6 viewedstate unloaded,
//7 displayvector invalid,8 locale unreadable/invalid,9 DBtree invalid,
//10 originalviewloader returnedfalse,11 identities changed acrossloader.
static bool sc_ui_dlc_readiness_failure(unsigned detail) {
    atomic_store(&sc_ui_dlc_state.last_readiness,detail);return false;
}
static bool sc_ui_dlc_objects(SCUIDLCObjects *objects) {
    memset(objects,0,sizeof *objects);uintptr_t base=sc_ui_dlc_state.base;
    atomic_store(&sc_ui_dlc_state.last_readiness,0);
    if(!sc_ui_dlc_ptr(base+0x2a003e0u,&objects->catalog))return sc_ui_dlc_readiness_failure(4);
    if(!objects->catalog)return sc_ui_dlc_readiness_failure(1);
    if(!sc_ui_dlc_ptr(base+0x2a002e0u,&objects->mtx))return sc_ui_dlc_readiness_failure(4);
    if(!objects->mtx)return sc_ui_dlc_readiness_failure(2);
    if(!sc_ui_dlc_default_db(base,&objects->db))return sc_ui_dlc_readiness_failure(9);
    if(!objects->db)return sc_ui_dlc_readiness_failure(3);
    // Only the verified DB header through its root pointer at +0x18 is needed.
    unsigned char catalog[0x240],mtx[0xc0],db[0x20];
    if(!sc_ui_dlc_read(objects->catalog,catalog,sizeof catalog)||
       !sc_ui_dlc_read(objects->mtx,mtx,sizeof mtx)||
       !sc_ui_dlc_read(objects->db,db,sizeof db))return sc_ui_dlc_readiness_failure(4);
    uintptr_t vptr;memcpy(&vptr,mtx,8);
    if(vptr!=base+0x290e428u)return sc_ui_dlc_readiness_failure(5);
    objects->loaded=(mtx[0x78]&1u)!=0;
    uintptr_t first,last,capacity;memcpy(&first,catalog+0x1f8,8);memcpy(&last,catalog+0x200,8);memcpy(&capacity,catalog+0x208,8);
    // The native constructor's (0,0,0) is a valid offline state. Likewise an
    // allocated empty vector is valid. Reject malformed vectors, not absent
    // commerce data: 160b68c explicitly handles !194afb8 without rejecting packs.
    if((!first&&(last||capacity))||last<first||capacity<last||
       (first&7)||(last-first)%0x1d0||(capacity-first)%0x1d0||
       (capacity-first)/0x1d0>50000)return sc_ui_dlc_readiness_failure(7);
    unsigned char locale[3];uintptr_t locale_address=objects->catalog+0x1d0;
    if((signed char)catalog[0x1df]<0)memcpy(&locale_address,catalog+0x1d0,8);
    else if(catalog[0x1df]>15)return sc_ui_dlc_readiness_failure(8);
    if(!sc_ui_dlc_read(locale_address,locale,sizeof locale))return sc_ui_dlc_readiness_failure(8);
    uint32_t hash=0x811c9dc5u;
    for(size_t i=0;i<3;i++)hash=(hash*0x01000193u)^locale[i];
    objects->locale_hash=hash;
    if(!objects->loaded)atomic_store(&sc_ui_dlc_state.last_readiness,6);
    return true;
}
static bool sc_ui_dlc_same(const SCUIDLCObjects *a,const SCUIDLCObjects *b) {
    return a->catalog==b->catalog&&a->mtx==b->mtx&&a->db==b->db&&a->locale_hash==b->locale_hash;
}
static bool sc_ui_dlc_string(uintptr_t address,char output[128]) {
    unsigned char value[16];if(!sc_ui_dlc_read(address,value,sizeof value))return false;
    size_t length;uintptr_t text=address;
    if((signed char)value[15]<0){uint32_t n;memcpy(&n,value+8,4);length=n;memcpy(&text,value,8);}
    else {if(value[15]>15)return false;length=15-value[15];}
    if(length>=128||!sc_ui_dlc_read(text,output,length+1)||output[length])return false;
    return strlen(output)==length;
}
static bool sc_ui_dlc_measure(const SCUIDLCObjects *objects,unsigned *rows,unsigned *db_owned,unsigned *ui_owned,bool *blocked) {
    *rows=*db_owned=*ui_owned=0;*blocked=false;uintptr_t catalog_root,db_root;
    if(!sc_ui_dlc_ptr(objects->catalog+0xd8,&catalog_root)||!sc_ui_dlc_ptr(objects->db+0x18,&db_root))return false;
    uintptr_t local_begin,local_end;
    if(!sc_ui_dlc_ptr(objects->catalog+0x1f8,&local_begin)||!sc_ui_dlc_ptr(objects->catalog+0x200,&local_end))return false;
    if(local_end<local_begin||(local_end-local_begin)%0x1d0||(local_end-local_begin)/0x1d0>50000)return false;
    unsigned char local_owned[113]={0};bool local_found[113]={false};unsigned display_rows=0;
    for(uintptr_t row=local_begin;row<local_end;row+=0x1d0){
        char offer[128];if(!sc_ui_dlc_string(row,offer))return false;
        for(size_t i=0;i<sc_ui_dlc_state.count;i++)if(!strcmp(offer,sc_ui_dlc_state.offers[i])){
            if(local_found[i]||!sc_ui_dlc_read(row+0x156,&local_owned[i],1))return false;
            local_found[i]=true;display_rows++;
        }
    }
    atomic_store(&sc_ui_dlc_state.last_display_rows,display_rows);
    for(size_t i=0;i<sc_ui_dlc_state.count;i++){
        uint64_t id=sc_ui_dlc_state.products[i],key=id|((uint64_t)objects->locale_hash<<32);uintptr_t product=0,record=0;
        if(!sc_ui_dlc_tree_find(catalog_root,key,&product,NULL))return false;
        if(!product)continue;
        unsigned char p[0x130];if(!sc_ui_dlc_read(product,p,sizeof p))return false;
        uint64_t pid;uint32_t pack;memcpy(&pid,p+0x10,8);memcpy(&pack,p+0x12c,4);
        char offer[128];if(!sc_ui_dlc_string(product+0x18,offer))return false;
        if(pid!=id||pack!=sc_ui_dlc_state.enums[i]||strcmp(offer,sc_ui_dlc_state.offers[i]))continue;
        (*rows)++;
        if(!sc_ui_dlc_tree_find(db_root,id,&record,NULL))return false;
        if(!record)continue;
        unsigned char r[0x58];if(!sc_ui_dlc_read(record,r,sizeof r))return false;
        uint64_t rid;uint32_t trial;memcpy(&rid,r+0x18,8);memcpy(&trial,r+0x44,4);
        // Original19614b0 accepts non-trialNONE0/CONVERTED1; preserve any
        // stronger native record instead of rewriting it or trial mode.
        if(rid!=id)continue;
        if(trial>1){uint32_t version,presence;memcpy(&version,r+0x28,4);memcpy(&presence,r+0x54,4);
            if((presence&2u)&&version!=UINT32_C(0xfffffffe))*blocked=true;
            continue;
        }
        (*db_owned)++;
        // Given the verified existing current-locale row and this exact DB
        // record, original1949524's direct product branch returns true.
        // The legacy MTX queries filter on primary Product+100. Native194f7d4 sets it
        // before the optional display lookup and safely skips an absent offer.
        // Serializer160aeac falls back to the DB when194b61c has no offer row.
        // These counters do not prove that the newer AMP collection feed has
        // produced any rows; that feed uses RequestDataForEngagementLayout.
        // Existing commerce rows must still agree; never hide a stale row.
        if(p[0x100]&&(!local_found[i]||local_owned[i]))(*ui_owned)++;
    }
    return true;
}
static void sc_ui_dlc_record_counts(unsigned rows,unsigned db,unsigned owned,unsigned reason) {
    atomic_store(&sc_ui_dlc_state.last_rows,rows);atomic_store(&sc_ui_dlc_state.last_db_owned,db);
    atomic_store(&sc_ui_dlc_state.last_ui_owned,owned);atomic_store(&sc_ui_dlc_state.last_reason,reason);
}
typedef struct {unsigned saved_depth;bool locked;} SCUIDLCScope;
static void sc_ui_dlc_scope_cleanup(SCUIDLCScope *scope) {
    sc_ui_dlc_import_depth=scope->saved_depth;
    if(scope->locked)atomic_flag_clear_explicit(&sc_ui_dlc_busy,memory_order_release);
}
static void sc_ui_dlc_attempt(void) {
    atomic_fetch_add(&sc_ui_dlc_state.attempts,1);
    if(!sc_ui_dlc_state.count){atomic_fetch_add(&sc_ui_dlc_state.skipped,1);atomic_store(&sc_ui_dlc_state.last_reason,1);return;}
    if(sc_ui_dlc_import_depth||atomic_flag_test_and_set_explicit(&sc_ui_dlc_busy,memory_order_acquire)){
        atomic_fetch_add(&sc_ui_dlc_state.reentrant,1);atomic_store(&sc_ui_dlc_state.last_reason,2);return;
    }
    SCUIDLCScope scope __attribute__((cleanup(sc_ui_dlc_scope_cleanup)))={sc_ui_dlc_import_depth,true};
    SCUIDLCObjects before,after;unsigned rows=0,db=0,owned=0;bool blocked=false;
    if(!sc_ui_dlc_objects(&before)){atomic_fetch_add(&sc_ui_dlc_state.skipped,1);sc_ui_dlc_record_counts(0,0,0,3);return;}
    if(!before.loaded){
        // Original native getters1947b10/1947918 call this persistence loader
        // in their own UI callback before reading notification state. It may
        // initialize/save a missing view file by original native semantics.
        atomic_fetch_add(&sc_ui_dlc_state.loads,1);
        bool loaded=SC_UI_DLC_LOAD_VIEW(sc_ui_dlc_state.base)((void*)before.mtx);
        if(!loaded){atomic_store(&sc_ui_dlc_state.last_readiness,10);sc_ui_dlc_record_counts(0,0,0,3);return;}
        if(!sc_ui_dlc_objects(&after)||!sc_ui_dlc_same(&before,&after)){
            atomic_store(&sc_ui_dlc_state.last_readiness,11);sc_ui_dlc_record_counts(0,0,0,7);return;
        }
        if(!after.loaded){atomic_store(&sc_ui_dlc_state.last_readiness,6);sc_ui_dlc_record_counts(0,0,0,3);return;}
        before=after;
    }
    if(!sc_ui_dlc_measure(&before,&rows,&db,&owned,&blocked)){sc_ui_dlc_record_counts(rows,db,owned,5);return;}
    sc_ui_dlc_record_counts(rows,db,owned,blocked?10:0);
    if(blocked)return;
    if(rows!=sc_ui_dlc_state.count){atomic_store(&sc_ui_dlc_state.last_reason,4);return;}
    if(db==sc_ui_dlc_state.count&&owned==sc_ui_dlc_state.count)return;
    SCUIDLCBorrowedView view={0};view.kind=1;view.begin=sc_ui_dlc_state.products;view.end=view.begin+sc_ui_dlc_state.count;
    unsigned prior_hits=sc_ui_dlc_scope_alias_hits;
    sc_ui_dlc_import_depth=scope.saved_depth+1;
    atomic_fetch_add(&sc_ui_dlc_state.imports,1);
    SC_UI_DLC_IMPORT(sc_ui_dlc_state.base)(&view);
    // Do not broaden suppression beyond the synchronous original-import cascade.
    sc_ui_dlc_import_depth=scope.saved_depth;
    if(sc_ui_dlc_scope_alias_hits==prior_hits){atomic_store(&sc_ui_dlc_state.last_reason,6);return;}
    if(!sc_ui_dlc_objects(&after)||!sc_ui_dlc_same(&before,&after)||!after.loaded){atomic_store(&sc_ui_dlc_state.last_reason,7);return;}
    if(!sc_ui_dlc_measure(&after,&rows,&db,&owned,&blocked)){sc_ui_dlc_record_counts(rows,db,owned,5);return;}
    bool success=!blocked&&rows==sc_ui_dlc_state.count&&db==sc_ui_dlc_state.count&&owned==sc_ui_dlc_state.count;
    sc_ui_dlc_record_counts(rows,db,owned,success?0:(blocked?10:8));
    if(success)atomic_fetch_add(&sc_ui_dlc_state.verified,1);
}

// Call FIRST in the root uintptr_t-return guard bridge, with its own LR.
// Unrecognized callsites never call game functions or the original guard.
static void sc_ui_dlc_diagnostic(void) {
#ifdef SHIMLOG
    unsigned rows=atomic_load(&sc_ui_dlc_state.last_rows),db=atomic_load(&sc_ui_dlc_state.last_db_owned);
    unsigned owned=atomic_load(&sc_ui_dlc_state.last_ui_owned),reason=atomic_load(&sc_ui_dlc_state.last_reason);
    unsigned readiness=atomic_load(&sc_ui_dlc_state.last_readiness);
    unsigned key=(reason<<28)|(readiness<<24)|(rows<<16)|(db<<8)|owned;
    if(atomic_exchange(&sc_ui_dlc_state.diagnostic_key,key)!=key&&
       atomic_fetch_add(&sc_ui_dlc_state.diagnostic_lines,1)<32)
        SHIMLOG("dlc-ui selected=%lu products=%u db=%u collection-owned=%u reason=%u readiness=%u attempts=%u imports=%u verified=%u suppressed=%u reentrant=%u loads=%u optional-offers=%u",
          (unsigned long)sc_ui_dlc_state.count,rows,db,owned,reason,readiness,
          atomic_load(&sc_ui_dlc_state.attempts),atomic_load(&sc_ui_dlc_state.imports),
          atomic_load(&sc_ui_dlc_state.verified),atomic_load(&sc_ui_dlc_state.suppressed),atomic_load(&sc_ui_dlc_state.reentrant),atomic_load(&sc_ui_dlc_state.loads),atomic_load(&sc_ui_dlc_state.last_display_rows));
#endif
}
// Native acknowledgement persistence, rebased to the 1.130 manager layout.
// Original marker exactly once, then at most one original writer after validation.
// No direct target-state writes, no savewrapper1944860, no loader/import/replay.
__attribute__((noreturn)) static void sc_dlc_native_fatal(const char *reason);
typedef struct {
    unsigned status, dirty, loaded, lookup_guard, viewed, presence;
    uintptr_t record, current_manager;
    uint64_t record_product;
} SCWelcomeMarkSnapshot;
enum {
    SCWelcomeSampleFound=0, SCWelcomeSampleInvalidManager=1,
    SCWelcomeSampleReadFailed=2, SCWelcomeSampleWrongVptr=3,
    SCWelcomeSampleEmptyOrInvalidMap=4, SCWelcomeSampleMissingProduct=5,
    SCWelcomeSampleInvalidNode=6, SCWelcomeSampleInvalidIndex=7,
    SCWelcomeSampleProductMismatch=8, SCWelcomeSampleBudget=9
};
static _Atomic(unsigned) sc_welcome_mark_log_pairs;
static SCWelcomeMarkSnapshot sc_welcome_mark_sample(uintptr_t base,uintptr_t manager,uint64_t product) {
    SCWelcomeMarkSnapshot s={0};
    s.status=SCWelcomeSampleInvalidManager;
    if(!manager||(manager&7u)||manager>UINTPTR_MAX-0xc8u)return s;
    unsigned char header[0xc8];uintptr_t vptr=0,records=0,buckets=0;
    uint32_t count=0,bucket_count=0;
    s.status=SCWelcomeSampleReadFailed;
    if(!sc_ui_dlc_read(base+0x2a002e0u,&s.current_manager,8)||
       !sc_ui_dlc_read(manager,header,sizeof header))return s;
    memcpy(&vptr,header,8);
    s.dirty=header[0x18];s.loaded=header[0x78]&1u;s.lookup_guard=header[0x79]&1u;
    s.status=SCWelcomeSampleWrongVptr;
    if(vptr!=base+0x290e428u)return s;
    memcpy(&records,header+0x90,8);memcpy(&count,header+0x98,4);
    memcpy(&buckets,header+0xb8,8);memcpy(&bucket_count,header+0xc0,4);
    s.status=SCWelcomeSampleEmptyOrInvalidMap;
    if(!count||count>50000u||!bucket_count||bucket_count>65536u||
       records<0x1000u||buckets<0x1000u||(records&7u)||(buckets&7u)||
       records>UINTPTR_MAX-8u*count||buckets>UINTPTR_MAX-8u*(bucket_count+1u))return s;
    uintptr_t node=0,sentinel=0,seen[64];size_t depth=0;
    s.status=SCWelcomeSampleReadFailed;
    if(!sc_ui_dlc_read(buckets+8u*bucket_count,&sentinel,8)||
       !sc_ui_dlc_read(buckets+8u*(product%bucket_count),&node,8))return s;
    // Original19483b8..19483c0 treats buckets[bucket_count] as end sentinel.
    // It may be nonnull: never decode it as a node or follow its next field.
    while(node&&node!=sentinel){
        s.status=SCWelcomeSampleBudget;
        if(depth==64)return s;
        s.status=SCWelcomeSampleInvalidNode;
        if(node<0x1000u||(node&7u)||node>UINTPTR_MAX-0x18u)return s;
        for(size_t i=0;i<depth;i++)if(seen[i]==node)return s;
        seen[depth++]=node;
        unsigned char n[0x18];uint64_t key=0;int32_t index=0;
        s.status=SCWelcomeSampleReadFailed;
        if(!sc_ui_dlc_read(node,n,sizeof n))return s;
        memcpy(&key,n,8);memcpy(&index,n+8,4);memcpy(&node,n+0x10,8);
        if(key!=product)continue;
        s.status=SCWelcomeSampleInvalidIndex;
        if(index<0||(uint32_t)index>=count)return s;
        s.status=SCWelcomeSampleReadFailed;
        if(!sc_ui_dlc_read(records+8u*(uint32_t)index,&s.record,8))return s;
        s.status=SCWelcomeSampleInvalidNode;
        if(s.record<0x1000u||(s.record&7u)||s.record>UINTPTR_MAX-0x2cu)return s;
        unsigned char r[0x2c];
        s.status=SCWelcomeSampleReadFailed;
        if(!sc_ui_dlc_read(s.record,r,sizeof r))return s;
        memcpy(&s.record_product,r+0x10,8);memcpy(&s.viewed,r+0x18,4);
        memcpy(&s.presence,r+0x28,4);
        s.status=s.record_product==product?SCWelcomeSampleFound:SCWelcomeSampleProductMismatch;
        return s;
    }
    s.status=SCWelcomeSampleMissingProduct;return s;
}
static bool sc_welcome_product_is_selected(uint64_t product) {
    if(!sc_ui_dlc_state.selection_consistent||!sc_ui_dlc_state.count||sc_ui_dlc_state.count>113u)return false;
    for(size_t i=0;i<sc_ui_dlc_state.count;i++)if(sc_ui_dlc_state.products[i]==product){
        // The selected entry must still be one exact canonical enum/product pair.
        for(size_t j=0;j<113u;j++)
            if(sc_ui_dlc_product_map[j].product_id==product&&
               sc_ui_dlc_product_map[j].pack_enum==sc_ui_dlc_state.enums[i])return true;
        return false;
    }
    return false;
}
static _Thread_local bool sc_welcome_writer_active;
typedef struct {bool entered;int returned_errno;} SCWelcomeWriterScope;
static void sc_welcome_writer_scope_cleanup(SCWelcomeWriterScope *scope) {
    if(scope->entered){sc_welcome_writer_active=false;errno=scope->returned_errno;}
}
static uintptr_t sc_welcome_mark_persist(uintptr_t base,uintptr_t manager,uint64_t product) {
    int incoming_errno=errno;
    unsigned pair=atomic_load_explicit(&sc_welcome_mark_log_pairs,memory_order_relaxed);
    bool log_pair=false;
    while(pair<32u){
        if(atomic_compare_exchange_strong_explicit(&sc_welcome_mark_log_pairs,&pair,pair+1,
                                               memory_order_relaxed,memory_order_relaxed)){
            log_pair=true;break;
        }
    }
    if(log_pair){
        SCWelcomeMarkSnapshot s=sc_welcome_mark_sample(base,manager,product);
        SHIMLOG("welcome-persist begin pair=%u product=%llu manager=0x%llx status=%u loaded=%u dirty=%u guard=%u view=%u",
          pair,(unsigned long long)product,(unsigned long long)manager,
          s.status,s.loaded,s.dirty,s.lookup_guard,s.viewed);
    }
    errno=incoming_errno;
    // Native bool result is zero-extended w0; preserve the exact native x0.
    uintptr_t result=((uintptr_t (*)(uintptr_t,uint64_t))(base+0x164110cu))(manager,product);
    int returned_errno=errno;
    unsigned reason=1u;bool writer_called=false;uintptr_t writer_result=0;
    SCWelcomeMarkSnapshot acknowledged={0};
    acknowledged.status=SCWelcomeSampleInvalidManager;
    if(result==1u){
        reason=2u;
        if(sc_welcome_product_is_selected(product)){
            acknowledged=sc_welcome_mark_sample(base,manager,product);
            reason=3u;
            if(acknowledged.status==SCWelcomeSampleFound){
                reason=4u;
                if(acknowledged.current_manager==manager){
                    reason=5u;
                    if(acknowledged.loaded==1u){
                        reason=6u;
                        if(acknowledged.viewed==2u&&(acknowledged.presence&1u)){
                            reason=7u;
                            if(!acknowledged.lookup_guard){
                                reason=8u;
                                if(!sc_welcome_writer_active){
                                    uintptr_t current_manager=0;
                                    reason=9u;
                                    if(sc_ui_dlc_ptr(base+0x2a002e0u,&current_manager)&&current_manager==manager){
                                        SCWelcomeWriterScope scope __attribute__((cleanup(sc_welcome_writer_scope_cleanup)))={true,returned_errno};
                                        sc_welcome_writer_active=true;
                                        errno=returned_errno;writer_called=true;reason=0u;
                                        // Original serializer/path/lock. This writer never clears
                                        // manager+18; retain normal scheduler dirty/retry behavior.
                                        writer_result=((uintptr_t (*)(uintptr_t))(base+0x163d2f8u))(manager);
                                        sc_welcome_writer_active=false;scope.entered=false;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if(log_pair){
        SCWelcomeMarkSnapshot after=sc_welcome_mark_sample(base,manager,product);
        SHIMLOG("welcome-persist end pair=%u product=%llu return=%llu reason=%u writer-called=%u writer-open-result=%llu before-status=%u before-dirty=%u after-status=%u after-dirty=%u loaded=%u guard=%u view=%u",
          pair,(unsigned long long)product,(unsigned long long)result,reason,(unsigned)writer_called,
          (unsigned long long)writer_result,acknowledged.status,acknowledged.dirty,
          after.status,after.dirty,after.loaded,after.lookup_guard,after.viewed);
    }
    errno=returned_errno;return result;
}


static bool sc_ui_dlc_if_callsite(uintptr_t a0,uintptr_t a1,uintptr_t a2,uintptr_t caller,uintptr_t *result) {
    uintptr_t base=sc_ui_dlc_state.base;
    uintptr_t route_base=(uintptr_t)_dyld_get_image_header(0);
    if(route_base && caller==route_base+0x1386e00u){
        if(base!=route_base || !atomic_load_explicit(&sc_ui_dlc_prepared,memory_order_acquire))
            sc_dlc_native_fatal("welcome persistence alias reached before preparation");
        *result=sc_welcome_mark_persist(base,a0,(uint64_t)a1);return true;
    }
    if(!base||!atomic_load_explicit(&sc_ui_dlc_prepared,memory_order_acquire))return false;
    if(caller==base+0x161bac4u){
        if(sc_ui_dlc_import_depth){sc_ui_dlc_scope_alias_hits++;atomic_fetch_add(&sc_ui_dlc_state.suppressed,1);*result=0;}
        else *result=SC_UI_DLC_CD_GETTER(base)();
        return true;
    }
    // This exact caller is only the synchronous type2 Collection request.
    // Preserve the original request object and response/exception lifecycle;
    // other request types keep their original asynchronous dispatch unchanged.
    if(caller==base+0x2222b00u){
        sc_ui_dlc_attempt();sc_ui_dlc_diagnostic();
        SC_UI_DLC_COLLECTION(base)(a0);*result=0;return true;
    }
    SCUIDLCQuery query;
    if(caller==base+0x1385efcu)query=SC_UI_DLC_CELEBRATION(base);
    else if(caller==base+0x13862ccu)query=SC_UI_DLC_PACKS(base);
    else return false;
    sc_ui_dlc_attempt();sc_ui_dlc_diagnostic();query(a0,a1,a2);*result=0;return true;
}

// Bounded, read-only startup observations. Reuses the six existing frontend
// samples. No target calls, writes, paths, account data, or extra timers.
typedef struct {
    bool valid;
    uint8_t ready;
    unsigned found, installed, mounted, entitled, available;
} SCDLCRegistrySample;

static SCDLCRegistrySample sc_dlc_registry_sample(uintptr_t registry) {
    SCDLCRegistrySample result = {0};
    if (!registry || (registry & 7u) || registry > UINTPTR_MAX - 72) return result;
    uint64_t firstRoot = 0, finalRoot = 0;
    uint8_t finalReady = 0;
    if (!sc_offline_frontend_pointer(registry + 0x18, &firstRoot) ||
        !sc_offline_frontend_read(registry + 0x40, &result.ready, 1)) return result;
    uintptr_t pending[256], seen[256];
    bool keys[150] = {false};
    size_t pendingCount = 0, seenCount = 0;
    if (firstRoot) pending[pendingCount++] = firstRoot;
    while (pendingCount) {
        uintptr_t node = pending[--pendingCount];
        if (!node || (node & 7u) || node > UINTPTR_MAX - 64 || seenCount == 256) return result;
        for (size_t i = 0; i < seenCount; i++) if (seen[i] == node) return result;
        seen[seenCount++] = node;
        uint8_t bytes[64];
        if (!sc_offline_frontend_read(node, bytes, sizeof bytes)) return result;
        uint64_t children[2];
        uint32_t key;
        memcpy(children, bytes, sizeof children);
        memcpy(&key, bytes + 0x20, sizeof key);
        for (size_t i = 0; i < 2; i++) if (children[i]) {
            if (pendingCount == 256) return result;
            pending[pendingCount++] = children[i];
        }
        // Traverse both branches; the native comparator orders this tree in
        // descending order. Do not infer its search direction from STL names.
        bool selected = false;
        for (size_t i = 0; i < sc_dlc_native_state.count; i++)
            if (sc_dlc_native_state.ids[i] == key) { selected = true; break; }
        if (!selected) continue;
        if (!key || key >= 150 || keys[key]) return result;
        keys[key] = true;
        uint8_t flags = bytes[0x38];
        result.found++;
        result.installed += (flags & 1u) != 0;
        result.mounted += (flags & 2u) != 0;
        result.entitled += (flags & 4u) != 0;
        result.available += (flags & 7u) == 7u;
    }
    if (!sc_offline_frontend_pointer(registry + 0x18, &finalRoot) || finalRoot != firstRoot ||
        !sc_offline_frontend_read(registry + 0x40, &finalReady, 1) || finalReady != result.ready)
        return result;
    result.valid = true;
    return result;
}

static bool sc_dlc_simulation_identity(uintptr_t base) {
    static const uint8_t uuid[16] = {0x7c,0x69,0xd5,0x86,0x33,0xe4,0x3e,0x60,0x80,0xc4,0xe9,0x72,0xae,0x5f,0xcd,0xfc};
    static const uint8_t getter[12] = {0xe8,0x1a,0x00,0x90,0x00,0xa5,0x42,0xf9,0xc0,0x03,0x5f,0xd6};
    uint32_t header[8];
    if (!sc_offline_frontend_read(base, header, sizeof header) || header[0] != MH_MAGIC_64 ||
        header[1] != CPU_TYPE_ARM64 || header[3] != MH_DYLIB ||
        !header[4] || header[4] > 128 || header[5] > 32768 ||
        base > UINTPTR_MAX - sizeof header - header[5]) return false;
    size_t position = 0;
    bool matched = false;
    for (uint32_t i = 0; i < header[4]; i++) {
        uint32_t command[2];
        if (position + sizeof command > header[5] ||
            !sc_offline_frontend_read(base + sizeof header + position, command, sizeof command) ||
            command[1] < 8 || command[1] > header[5] - position) return false;
        if (command[0] == LC_UUID) {
            uint8_t observed[16];
            if (matched || command[1] != 24 ||
                !sc_offline_frontend_read(base + sizeof header + position + 8, observed, sizeof observed) ||
                memcmp(observed, uuid, sizeof uuid)) return false;
            matched = true;
        }
        position += command[1];
    }
    uint8_t observed[12];
    return matched && position == header[5] &&
        sc_offline_frontend_read(base + 0xc78820, observed, sizeof observed) &&
        !memcmp(observed, getter, sizeof getter);
}

static void sc_dlc_diagnostic_emit(unsigned sequence) {
    if (!atomic_load_explicit(&sc_dlc_native_prepared, memory_order_acquire)) return;
    uintptr_t base = sc_dlc_native_state.base;
    uint64_t mainRegistry = 0, mainVerify = 0, simRegistry = 0, simVerify = 0;
    bool mainRead = sc_offline_frontend_pointer(base + 0x2a707f0, &mainRegistry);
    SCDLCRegistrySample main = mainRead ? sc_dlc_registry_sample(mainRegistry) : (SCDLCRegistrySample){0};
    uintptr_t simulation = 0;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        const char *leaf = strrchr(name, '/');
        if (!leaf || strcmp(leaf + 1, "Simulation.dylib")) continue;
        uintptr_t candidate = (uintptr_t)_dyld_get_image_header(i);
        if (candidate && sc_dlc_simulation_identity(candidate)) { simulation = candidate; break; }
    }
    bool simRead = simulation && sc_offline_frontend_pointer(simulation + 0xfd4548, &simRegistry);
    SCDLCRegistrySample sim = simRead ? sc_dlc_registry_sample(simRegistry) : (SCDLCRegistrySample){0};
    if (!sc_offline_frontend_pointer(base + 0x2a707f0, &mainVerify) || mainVerify != mainRegistry) main.valid = false;
    if (simulation && (!sc_offline_frontend_pointer(simulation + 0xfd4548, &simVerify) || simVerify != simRegistry)) sim.valid = false;
    SHIMLOG("dlc-registry sample=%u selected=%lu main_valid=%d main_ready=%u main_found=%u main_installed=%u main_mounted=%u main_entitled=%u main_available_bits=%u sim_image=%d sim_valid=%d sim_ready=%u sim_found=%u sim_installed=%u sim_mounted=%u sim_entitled=%u sim_available_bits=%u shared_registry=%d",
        sequence, (unsigned long)sc_dlc_native_state.count,
        main.valid, main.ready, main.found, main.installed, main.mounted, main.entitled, main.available,
        simulation != 0, sim.valid, sim.ready, sim.found, sim.installed, sim.mounted, sim.entitled, sim.available,
        main.valid && sim.valid && mainRegistry == simRegistry);
}

// Include after native catalog/registry preparation definitions. UIKit bridge
// runs once before principal classes/game delegate creation; never resumes game.
typedef struct {
    BOOL prepared, allowed, removalAccepted;
    SCCHDecision decision;
    SCCHReference previous, current;
    int previousStatus;
} SCContentHealthState;
static SCContentHealthState sc_content_health;
static BOOL sc_content_health_prepare(void) {
    if(sc_content_health.prepared)return sc_content_health.allowed;
    sc_content_health.prepared=YES;
    @try {
        SCContentHealthState *s=&sc_content_health;
        strlcpy(s->current.manifest,SC_DLC_EXPECTED_MANIFEST_SHA256,sizeof s->current.manifest);
        BOOL measured=sc_dlc_catalog_prepare() && sc_dlc_native_state.catalog_measured &&
            sc_dlc_native_state.catalog_consistent && sc_dlc_native_state.count==sc_dlc_measured.count;
        for(size_t i=0;measured&&i<sc_dlc_native_state.count;i++){
            uint32_t key=sc_dlc_native_state.ids[i];
            if(!key||key>SC_CH_COUNT){measured=NO;break;}s->current.ids[key-1]=1;
        }
        // Do not read/write a reference to paper over invalid content evidence.
        if(!measured){s->decision.reason=SCCHGlobalInvalid;return NO;}
        if(sc_dlc_measured.health_invalid||sc_dlc_measured.unsupported){s->decision.reason=SCCHPackInvalid;return NO;}
        int dir=sc_ch_open_state(NSHomeDirectory().fileSystemRepresentation);
        if(dir<0){s->decision.reason=SCCHStorageFailure;return NO;}
        s->previousStatus=sc_ch_read_locked(dir,&s->previous);
        s->decision=sc_ch_policy(true,0,s->previousStatus,&s->previous,&s->current);
        if(s->decision.reason==SCCHAllow){
            if(sc_ch_commit_at(dir,s->previousStatus,&s->previous,&s->current))s->allowed=YES;
            else s->decision.reason=SCCHStorageFailure;
        }
        close(dir);
    } @catch (__unused NSException *error) {
        sc_content_health.decision.reason=SCCHStorageFailure;
    }
    SHIMLOG("content-health allowed=%d reason=%u missing=%lu imported-invalid=%lu",sc_content_health.allowed,
        (unsigned)sc_content_health.decision.reason,(unsigned long)sc_content_health.decision.missing_count,
        (unsigned long)sc_dlc_measured.health_invalid);
    return sc_content_health.allowed;
}
static NSString *sc_content_health_names(BOOL invalid) {
    NSMutableArray<NSString *> *names=[NSMutableArray new];size_t count=0;
    if(invalid){
        count=sc_dlc_measured.health_invalid;
        for(size_t i=0;i<count&&i<8;i++)[names addObject:[NSString stringWithUTF8String:sc_dlc_measured.health_invalid_ids[i]]];
    }else {
        count=sc_content_health.decision.missing_count;
        for(size_t i=0;i<SC_CH_COUNT&&names.count<8;i++)if(sc_content_health.decision.missing[i])
            [names addObject:[NSString stringWithUTF8String:sc_dlc_native_pack_ids[i]]];
    }
    NSString *value=[names componentsJoinedByString:@", "];
    if(count>names.count)value=[value stringByAppendingFormat:@" und %lu weitere",(unsigned long)(count-names.count)];
    return value;
}
static void sc_content_health_present(UIViewController *presenter);
static __weak UIViewController *sc_content_health_recovery_presenter;
static __weak UILabel *sc_content_health_status;
static __weak UIButton *sc_content_health_details;
static void sc_content_health_install_status(UIViewController *presenter) {
    if(sc_content_health_recovery_presenter==presenter&&sc_content_health_status)return;
    sc_content_health_recovery_presenter=presenter;
    presenter.view.backgroundColor=UIColor.systemBackgroundColor;
    UILabel *label=[UILabel new];label.numberOfLines=0;label.textAlignment=NSTextAlignmentCenter;
    label.font=[UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    label.adjustsFontForContentSizeCategory=YES;label.textColor=UIColor.labelColor;
    label.text=@"Spielstart angehalten\n\nDas Spiel wurde zum Schutz deiner Spielstände noch nicht gestartet. Öffne den Hinweis, um die Ursache zu prüfen. Behebe das Problem, schließe die App und starte sie neu.";
    UIButton *details=[UIButton buttonWithType:UIButtonTypeSystem];
    [details setTitle:@"Hinweis anzeigen" forState:UIControlStateNormal];
    __weak UIViewController *weakPresenter=presenter;
    [details addAction:[UIAction actionWithHandler:^(__unused UIAction *action){
        UIViewController *current=weakPresenter;if(current)sc_content_health_present(current);
    }] forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack=[[UIStackView alloc]initWithArrangedSubviews:@[label,details]];
    stack.axis=UILayoutConstraintAxisVertical;stack.spacing=20;stack.translatesAutoresizingMaskIntoConstraints=NO;
    // Bound the viewport, not the text height: larger accessibility text must
    // leave both the full reason and the existing recovery button reachable.
    UIScrollView *scroll=[UIScrollView new];scroll.translatesAutoresizingMaskIntoConstraints=NO;
    [presenter.view addSubview:scroll];[scroll addSubview:stack];
    UILayoutGuide *safe=presenter.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-24],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:24],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-48]
    ]];
    sc_content_health_status=label;sc_content_health_details=details;
}
static void sc_content_health_present(UIViewController *presenter) {
    if(sc_content_health.allowed||!presenter)return;
    sc_content_health_install_status(presenter);
    if(presenter.presentedViewController||sc_content_health.removalAccepted)return;
    SCCHReason reason=sc_content_health.decision.reason;
    NSString *title=@"Spielstart angehalten",*message=nil;
    if(reason==SCCHMissing){
        title=@"Zuvor vorhandene Packs fehlen";
        message=[NSString stringWithFormat:@"%@\n\nDiese Packs waren bei einem früheren geprüften Start lokal vorhanden. Das Spiel wurde noch nicht gestartet. Spielstände können Kleidung oder andere Inhalte verlieren, wenn du ohne diese Packs lädst und speicherst.\n\nStelle die Dateien wieder her und starte die App neu. Wenn du die Packs bewusst entfernt hast, kannst du genau diese Entfernung bestätigen.",sc_content_health_names(NO)];
    }else if(reason==SCCHPackInvalid&&sc_dlc_measured.unsupported){
        NSMutableArray<NSString *> *unsupported=[NSMutableArray new];
        for(size_t i=0;i<sc_dlc_measured.unsupported&&i<8;i++)[unsupported addObject:[NSString stringWithUTF8String:sc_dlc_measured.unsupported_ids[i]]];
        title=@"Neues Port-Profil erforderlich";
        message=[NSString stringWithFormat:@"Diese Pack-IDs kennt die enthaltene Spielversion nicht: %@.\n\nDie Ordner wurden erkannt, aber nicht geladen. Für diese Packs brauchst du ein passendes neueres Port-Profil mit einer kompatiblen Spielversion. Das Spiel wurde noch nicht gestartet; die Dateien und Spielstände bleiben erhalten.",[unsupported componentsJoinedByString:@", "]];
    }else if(reason==SCCHPackInvalid&&sc_dlc_measured.incompatible){
        NSMutableArray<NSString *> *versions=[NSMutableArray new];
        for(size_t i=0;i<sc_dlc_measured.incompatible&&i<8;i++)[versions addObject:[NSString stringWithFormat:@"%s benötigt Spielversion %s",sc_dlc_measured.incompatible_ids[i],sc_dlc_measured.incompatible_versions[i]]];
        title=@"Andere Spielversion erforderlich";
        message=[NSString stringWithFormat:@"%@.\n\nDieses Port-Profil enthält Spielversion 1.130.60.1230. Verwende ein aktualisiertes, zu diesen Pack-Dateien passendes Port-Profil oder passende Pack-Dateien für die enthaltene Spielversion. Das Spiel wurde noch nicht gestartet; die Dateien und Spielstände bleiben erhalten.",[versions componentsJoinedByString:@"; "]];
    }else if(reason==SCCHPackInvalid){
        message=[NSString stringWithFormat:@"Pack-Dateien sind unvollständig oder passen nicht zur geprüften Version: %@.\n\nDas Spiel wurde zum Schutz deiner Spielstände nicht gestartet. Prüfe die vollständigen Pack- und Delta-Dateien und starte die App neu.",sc_content_health_names(YES)];
    }else if(reason==SCCHGlobalInvalid){
        message=@"Die lokalen Pack-Dateien konnten nicht zuverlässig geprüft werden. Das Spiel wurde zum Schutz deiner Spielstände nicht gestartet. Prüfe die Einrichtung und starte die App neu.";
    }else if(reason==SCCHReferenceInvalid){
        message=@"Die gespeicherte lokale Pack-Referenz ist nicht lesbar oder hat ein unbekanntes Format. Sie wurde nicht überschrieben. Das Spiel wurde zum Schutz deiner Spielstände nicht gestartet. Prüfe die Einrichtung und starte die App neu.";
    }else {
        message=@"Die lokale Pack-Referenz konnte nicht sicher gelesen oder gespeichert werden. Das Spiel wurde zum Schutz deiner Spielstände nicht gestartet. Prüfe den freien Speicher und starte die App neu.";
    }
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Nicht starten" style:UIAlertActionStyleCancel handler:nil]];
    if(reason==SCCHMissing){
        [alert addAction:[UIAlertAction actionWithTitle:@"Entfernung bestätigen" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action){
            SCContentHealthState *s=&sc_content_health;
            // This exact clean snapshot remains the constructor's immutable one.
            // Reacquire the lock and compare the original reference: stale approval
            // cannot replace a reference another conforming writer has changed.
            BOOL saved=NO;
            if(!s->removalAccepted&&s->decision.reason==SCCHMissing){
                int dir=sc_ch_open_state(NSHomeDirectory().fileSystemRepresentation);
                if(dir>=0){saved=sc_ch_commit_at(dir,s->previousStatus,&s->previous,&s->current);close(dir);}
                s->removalAccepted=saved;
            }
            // The presenting alert is still dismissing inside this handler.
            // Update the persistent blocked host rather than presenting over it.
            sc_content_health_status.text=saved?
                @"Entfernung bestätigt\n\nDie bestätigte Pack-Auswahl wurde gespeichert. Schließe die App und starte sie neu. Prüfe betroffene Spielstände zuerst über eine Kopie und speichere sie in einem neuen Slot.":
                @"Pack-Referenz nicht gespeichert\n\nDie Referenz konnte nicht sicher aktualisiert werden. Das Spiel bleibt angehalten. Prüfe die Einrichtung, schließe die App und starte sie neu.";
            sc_content_health_details.hidden=saved;
            // Do not set allowed, construct a delegate, invoke lifecycle methods,
            // or start the game asynchronously. Restart is required after consent.
        }]];
    }
    [presenter presentViewController:alert animated:NO completion:nil];
}

static int sc_NSGetExecutablePath(char *buf, uint32_t *bufsize) {
    size_t len = strlen(g_virtual_exe);
    if (!bufsize) return -1;
    if (*bufsize <= len) { *bufsize = (uint32_t)(len + 1); return -1; }
    memcpy(buf, g_virtual_exe, len + 1);
    return 0;
}
// Darwin libproc accepts only [PROC_PIDPATHINFO_SIZE, PROC_PIDPATHINFO_MAXSIZE].
// The private proc_info header is absent from the iOS SDK; these ABI constants
// are MAXPATHLEN and4*MAXPATHLEN, verified in Apple's XNU/libproc source.
enum { SC_PIDPATH_MIN_BYTES=1024, SC_PIDPATH_MAX_BYTES=4096 };
static int (*real_proc_pidpath)(int, void *, uint32_t);
static int sc_proc_pidpath(int pid, void *buf, uint32_t size) {
    if (pid != getpid()) {
        if (real_proc_pidpath) return real_proc_pidpath(pid, buf, size);
        errno=ENOSYS;return 0; // libproc uses0, not-1, for failure.
    }
    if (size<SC_PIDPATH_MIN_BYTES) { errno=ENOMEM;return 0; }
    if (size>SC_PIDPATH_MAX_BYTES) { errno=EOVERFLOW;return 0; }
    if (!buf) { errno=EFAULT;return 0; }
    size_t length=strnlen(g_virtual_exe,sizeof g_virtual_exe);
    if (!length) { errno=ENOENT;return 0; }
    if (length==sizeof g_virtual_exe || length>=size) { errno=ENAMETOOLONG;return 0; }
    memcpy(buf,g_virtual_exe,length+1);
    return (int)length;
}

// Bounded filesystem diagnostics; real calls and path redirection are unchanged.
#ifndef SC_FILESYSTEM_DIAGNOSTICS_H
#define SC_FILESYSTEM_DIAGNOSTICS_H

// Include once in SimsCompat.m after SHIMLOG. Only diagnostic state is changed.
#include <stdatomic.h>
#include <stdint.h>
#include <stdbool.h>
#include <limits.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_LONG_LOCK_FREE == 2,
               "Filesystem diagnostic counters require lock-free 64-bit atomics");

enum sc_fsdiag_op { SC_FS_OPEN, SC_FS_FOPEN, SC_FS_STAT, SC_FS_ACCESS,
                    SC_FS_OPENDIR, SC_FS_LSTAT, SC_FS_OP_COUNT };
enum { SC_FS_INITIAL_SAMPLES = 64, SC_FS_NOVEL_SAMPLES = 16,
       SC_FS_PATH_BYTES = 256, SC_FS_SUMMARY_START = 128 };
struct sc_fsdiag_counts {
    _Atomic uint64_t success, failure, suppressed;
};
static struct sc_fsdiag_counts sc_fsdiag_counts[SC_FS_OP_COUNT];
static _Atomic uint64_t sc_fsdiag_initial_samples, sc_fsdiag_novel_samples;
// One bit for each (operation, errno 1..255). Other errno values share bucket 0.
// No path retention, hashing, allocation, clock reads, or unbounded table.
static _Atomic uint64_t sc_fsdiag_errors[SC_FS_OP_COUNT][4];

// Saturating rather than wrapping, including at UINT64_MAX. Relaxed ordering is
// sufficient: these independent diagnostic counters publish no application data.
static inline uint64_t sc_fsdiag_increment(_Atomic uint64_t *counter) {
    uint64_t old = atomic_load_explicit(counter, memory_order_relaxed);
    while (old != UINT64_MAX) {
        if (atomic_compare_exchange_weak_explicit(counter, &old, old + 1,
                memory_order_relaxed, memory_order_relaxed)) return old + 1;
    }
    return UINT64_MAX;
}
static inline bool sc_fsdiag_claim(_Atomic uint64_t *counter, uint64_t limit) {
    uint64_t old = atomic_load_explicit(counter, memory_order_relaxed);
    while (old < limit) {
        if (atomic_compare_exchange_weak_explicit(counter, &old, old + 1,
                memory_order_relaxed, memory_order_relaxed)) return true;
    }
    return false;
}
static const char *sc_fsdiag_name(enum sc_fsdiag_op op) {
    static const char *const names[] = { "open", "fopen", "stat", "access", "opendir", "lstat" };
    return names[op];
}

// Override these two sinks in host tests; production uses the existing log sinks.
#ifndef SC_FSDIAG_SAMPLE
#define SC_FSDIAG_SAMPLE(op, path, success, error, novel) \
    SHIMLOG("fs sample op=%{public}s result=%{public}s errno=%d novel=%d path=%{public}.*s", \
        sc_fsdiag_name(op), (success) ? "ok" : "FAIL", (error), (novel), \
        SC_FS_PATH_BYTES, (path) ? (path) : "(null)")
#endif
#ifndef SC_FSDIAG_SUMMARY
#define SC_FSDIAG_SUMMARY(op, success, failure, suppressed, triggerSuccess, milestone) \
    SHIMLOG("fs aggregate op=%{public}s success=%llu failure=%llu suppressed=%llu trigger=%{public}s milestone=%llu", \
        sc_fsdiag_name(op), (unsigned long long)(success), (unsigned long long)(failure), \
        (unsigned long long)(suppressed), (triggerSuccess) ? "ok" : "FAIL", \
        (unsigned long long)(milestone))
#endif

// Called only for interesting paths, after the real syscall. The caller restores
// its saved errno after this helper, including after either sink changes errno.
static void sc_fsdiag_note(enum sc_fsdiag_op op, const char *path, bool success, int error) {
    struct sc_fsdiag_counts *c = &sc_fsdiag_counts[op];
    uint64_t count = sc_fsdiag_increment(success ? &c->success : &c->failure);
    bool sample = sc_fsdiag_claim(&sc_fsdiag_initial_samples, SC_FS_INITIAL_SAMPLES);
    bool novel = false;
    // Once the extra budget fills, even failed hot paths skip the novelty bitset.
    if (!success && atomic_load_explicit(&sc_fsdiag_novel_samples, memory_order_relaxed) < SC_FS_NOVEL_SAMPLES) {
        unsigned bucket = error > 0 && error < 256 ? (unsigned)error : 0;
        uint64_t bit = UINT64_C(1) << (bucket & 63);
        uint64_t seen = atomic_fetch_or_explicit(&sc_fsdiag_errors[op][bucket >> 6], bit, memory_order_relaxed);
        if (!sample && !(seen & bit)) {
            novel = sc_fsdiag_claim(&sc_fsdiag_novel_samples, SC_FS_NOVEL_SAMPLES);
            sample = novel;
        }
    }
    if (sample) {
        // errno is diagnostic only on failure: successful libc calls may leave a
        // stale errno, which is nevertheless preserved exactly by the wrappers.
        SC_FSDIAG_SAMPLE(op, path, success, success ? 0 : error, novel);
    } else {
        sc_fsdiag_increment(&c->suppressed);
    }
    // An outcome reaches each power of two once. At most 57 summaries per
    // operation/outcome across a process lifetime, even if counters saturate.
    if (count >= SC_FS_SUMMARY_START && (count & (count - 1)) == 0) {
        SC_FSDIAG_SUMMARY(op,
            atomic_load_explicit(&c->success, memory_order_relaxed),
            atomic_load_explicit(&c->failure, memory_order_relaxed),
            atomic_load_explicit(&c->suppressed, memory_order_relaxed), success, count);
    }
}
#endif

static int sc_path_interesting(const char *p) {
    if (!p) return 0;
    if (!strncmp(p,"/usr",4)||!strncmp(p,"/System",7)||!strncmp(p,"/dev",4)||!strncmp(p,"/private/var/db",15)) return 0;
    return strstr(p,".app")||strstr(p,"/Data")||strstr(p,"res/")||strstr(p,"metallib")||strstr(p,".package")
         ||strstr(p,".cfg")||strstr(p,"Python")||strstr(p,".zip")||strstr(p,"Documents")||strstr(p,"..")||strstr(p,"Metal");
}
// Redirect the game's real-bundle "<...>/TheSims4.app/Contents/<x>" lookups into the writable virtual tree
// <container>/Documents/Contents/<x>. The game derives Data and the *.ini config paths from NSBundle (the real,
// read-only bundle), which never holds them; the seeded Documents/Contents symlinks (Data -> ../Data,
// res/Resources -> GameData) do. Without this the game finds no assets and renders a black screen.
static const char *sc_redirect(const char *path, char *buf, size_t bufsz) {
    if (!path || !g_docs_contents[0]) return path;
    if(sc_dlc_redirect_pack(path,buf,bufsz))return buf;
    const char *m = strstr(path, "/TheSims4.app/Contents/");
    if (!m) return path;
    const char *rest = m + (sizeof("/TheSims4.app/Contents/") - 1);   // text after the trailing slash
    int n = snprintf(buf, bufsz, "%s/%s", g_docs_contents, rest);
    return (n > 0 && (size_t)n < bufsz) ? buf : path;
}
static int (*real_open)(const char *, int, ...);
static int sc_open(const char *path, int flags, ...) {
    // open() is variadic; on Apple ARM64 the mode arg arrives on the stack, not in a register, so a fixed
    // third parameter would read garbage. Pull it with va_arg only when the call actually creates a file.
    mode_t mode = 0;
    if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = (mode_t)va_arg(ap, int); va_end(ap); }
    char _rb[PATH_MAX]; const char *rp = sc_redirect(path, _rb, sizeof _rb);
    int fd = real_open ? real_open(rp, flags, mode) : open(rp, flags, mode);
    int e = errno;   // logging below runs syscalls that clobber errno; preserve the real open()'s errno
    if (sc_path_interesting(path)) sc_fsdiag_note(SC_FS_OPEN, path, fd >= 0, e);
    errno = e;
    return fd;
}
static FILE *(*real_fopen)(const char *, const char *);
static FILE *sc_fopen(const char *path, const char *m) {
    char _rb[PATH_MAX]; const char *rp = sc_redirect(path, _rb, sizeof _rb);
    FILE *f = real_fopen ? real_fopen(rp, m) : fopen(rp, m);
    int e = errno;
    if (sc_path_interesting(path)) sc_fsdiag_note(SC_FS_FOPEN, path, f != NULL, e);
    errno = e;
    return f;
}
static int (*real_stat)(const char *, struct stat *);
static int sc_stat(const char *path, struct stat *st) {
    char _rb[PATH_MAX]; const char *rp = sc_redirect(path, _rb, sizeof _rb);
    int r = real_stat ? real_stat(rp, st) : stat(rp, st);
    int e = errno;
    if (sc_path_interesting(path)) sc_fsdiag_note(SC_FS_STAT, path, r == 0, e);
    errno = e;
    return r;
}
static int (*real_access)(const char *, int);
static int sc_access(const char *path, int m) {
    char _rb[PATH_MAX]; const char *rp = sc_redirect(path, _rb, sizeof _rb);
    int r = real_access ? real_access(rp, m) : access(rp, m);
    int e = errno;
    if (sc_path_interesting(path)) sc_fsdiag_note(SC_FS_ACCESS, path, r == 0, e);
    errno = e;
    return r;
}

static DIR *(*real_opendir)(const char *);
static DIR *sc_opendir(const char *path) {
    char _rb[PATH_MAX]; const char *rp = sc_redirect(path, _rb, sizeof _rb);
    DIR *d = real_opendir ? real_opendir(rp) : opendir(rp);
    int e = errno;
    if (sc_path_interesting(path)) sc_fsdiag_note(SC_FS_OPENDIR, path, d != NULL, e);
    errno = e;
    return d;
}
static int (*real_lstat)(const char *, struct stat *);
static int sc_lstat(const char *path, struct stat *st) {
    char _rb[PATH_MAX]; const char *rp = sc_redirect(path, _rb, sizeof _rb);
    int r = real_lstat ? real_lstat(rp, st) : lstat(rp, st);
    int e = errno;
    if (sc_path_interesting(path)) sc_fsdiag_note(SC_FS_LSTAT, path, r == 0, e);
    errno = e;
    return r;
}

#pragma mark - In-memory image base (libActivation's task_for_pid path returns NULL on iOS)

// libActivation finds the running image's in-memory mach_header via task_for_pid()+mach_vm_region_recurse()
// (one internal helper). On iOS task_for_pid() is blocked for the sandboxed app, so the helper passes task=0,
// the real call errors, and it returns a NULL base. That NULL is then used as `base + offset`, which segfaults
// BOTH the fat-arch matcher (crash #1) and the 5AOO integrity pass (crash #2: memcpy from 0x0+0x3780).
// mach_vm_region_recurse is imported only by that helper, so answering it with the main executable's real load
// address (image index 0) fixes every use at the root. We don't need the region's size/info — the helper only
// reads back the start address.
static kern_return_t sc_mach_vm_region_recurse(mach_port_t task, uint64_t *address, uint64_t *size,
                                               natural_t *depth, int *info, mach_msg_type_number_t *cnt) {
    (void)task; (void)info; (void)cnt;
    const struct mach_header *h = _dyld_get_image_header(0);   // index 0 == the main executable
    if (address) *address = (uint64_t)(uintptr_t)h;
    if (size)    *size    = 0x1000;
    if (depth)   *depth   = 0;
    SHIMLOG("mach_vm_region_recurse -> main-exe header %p (iOS image-base fix)", (const void *)h);
    return KERN_SUCCESS;
}

// EA installs a Mach exception handler via task_set_exception_ports: on any crash it reads the faulting thread,
// writes lastCrash.txt and exit(-1)s — so iOS never sees the crash and writes no .ips, hiding the fault address
// and register state. Neuter it (return success without installing) so the crash propagates to iOS ReportCrash,
// which writes a full .ips (faulting registers + backtrace). arm64: the 5 args are ignored.
static kern_return_t sc_task_set_exception_ports(mach_port_t task, unsigned int mask, mach_port_t port,
                                                 int behavior, int flavor) {
    (void)task; (void)mask; (void)port; (void)behavior; (void)flavor;
    SHIMLOG("task_set_exception_ports neutralised — letting iOS report the crash (for a real .ips)");
    return KERN_SUCCESS;
}

// NULL-mutex tolerance (bring-up): the game's early init (in applicationDidFinishLaunching) locks a mutex that was
// never created — x0=NULL in pthread_mutex_lock in the .ips (EXC_BAD_ACCESS at 0x0). Until the owning subsystem's
// init is understood, treat a NULL mutex as a successful no-op so bring-up proceeds and the NEXT fault is surfaced
// (every crash now yields a full iOS .ips). Logged a few times, then silent. Non-NULL mutexes pass straight through.
static int (*real_pthread_mutex_lock)(void *);
static int (*real_pthread_mutex_unlock)(void *);
static int (*real_pthread_mutex_trylock)(void *);
static void sc_note_nullmutex(const char *w){ static int n=0; if (n<5){ n++; SHIMLOG("%{public}s(NULL) tolerated (bring-up no-op)", w); } }
static int sc_pthread_mutex_lock(void *m){ if(!m){ sc_note_nullmutex("pthread_mutex_lock"); return 0; } return real_pthread_mutex_lock ? real_pthread_mutex_lock(m) : 0; }
static int sc_pthread_mutex_unlock(void *m){ if(!m) return 0; return real_pthread_mutex_unlock ? real_pthread_mutex_unlock(m) : 0; }
static int sc_pthread_mutex_trylock(void *m){ if(!m){ sc_note_nullmutex("pthread_mutex_trylock"); return 0; } return real_pthread_mutex_trylock ? real_pthread_mutex_trylock(m) : 0; }

#pragma mark - Fake PCI GPU (the game enumerates IOPCIDevice to identify the GPU; the simulator has none)

// The game calls IOServiceMatching("IOPCIDevice") + IOServiceGetMatchingServices, reads vendor-id/device-id, and
// matches GraphicsCards.sgr. The simulator has no IOPCIDevice, so it finds no GPU and crashes during the loading
// screen ("No GPU info"). We answer that one query with a fake Apple M1 (vendor 0x106B, device 0x0000 —
// a $cardLevelUber entry). A real device has a real GPU; this path only matters in the simulator.
typedef unsigned int sc_io_t;   // io_object_t / io_iterator_t / io_registry_entry_t == mach_port_t
#define SC_FAKE_ITER 0x5115A001u
#define SC_FAKE_GPU  0x5115A002u
#include <IOKit/IOReturn.h>
static _Atomic int g_fake_gpu_remaining;
static CFDataRef sc_u32le(uint32_t v){ uint8_t b[4]={(uint8_t)v,(uint8_t)(v>>8),(uint8_t)(v>>16),(uint8_t)(v>>24)}; return CFDataCreate(NULL,b,4); }
static CFMutableDictionaryRef sc_fake_gpu_props(void) {
    CFMutableDictionaryRef result=CFDictionaryCreateMutable(NULL,0,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
    if(!result)return NULL;
    CFDataRef values[5]={NULL,NULL,NULL,NULL,NULL};
    CFStringRef keys[5]={CFSTR("vendor-id"),CFSTR("device-id"),CFSTR("model"),CFSTR("VRAM,totalMB"),CFSTR("VRAM,totalbytes")};
    values[0]=sc_u32le(0x106B);if(!values[0])goto failed;
    values[1]=sc_u32le(0x0000);if(!values[1])goto failed;
    const char *model="Apple M1";
    values[2]=CFDataCreate(NULL,(const uint8_t *)model,strlen(model)+1);if(!values[2])goto failed;
    // Compatibility values only: no measured or enforced memory allowance.
    values[3]=sc_u32le(1536);if(!values[3])goto failed;
    values[4]=sc_u32le(1536u*1024u*1024u);if(!values[4])goto failed;
    for(unsigned i=0;i<5;i++){CFDictionarySetValue(result,keys[i],values[i]);CFRelease(values[i]);}
    return result;
failed:
    for(unsigned i=0;i<5;i++)if(values[i])CFRelease(values[i]);
    CFRelease(result);return NULL;
}
static kern_return_t (*real_IOServiceGetMatchingServices)(mach_port_t,CFDictionaryRef,sc_io_t*);
static kern_return_t sc_IOServiceGetMatchingServices(mach_port_t port, CFDictionaryRef match, sc_io_t *iter){
    if (match){
        CFTypeRef cls=CFDictionaryGetValue(match,CFSTR("IOProviderClass"));
        if (cls && CFGetTypeID(cls)==CFStringGetTypeID() && CFEqual(cls,CFSTR("IOPCIDevice"))){
            if (iter){ *iter=SC_FAKE_ITER; atomic_store_explicit(&g_fake_gpu_remaining,1,memory_order_relaxed); }
            CFRelease(match);   // IOServiceGetMatchingServices consumes one reference of the matching dict
            SHIMLOG("faked IOPCIDevice GPU query -> Apple 0x106B:0x0000 (Apple M1)");
            return 0;
        }
    }
    return real_IOServiceGetMatchingServices?real_IOServiceGetMatchingServices(port,match,iter):KERN_FAILURE;
}
static sc_io_t (*real_IOIteratorNext)(sc_io_t);
static sc_io_t sc_IOIteratorNext(sc_io_t it){
    if (it==SC_FAKE_ITER) return atomic_exchange_explicit(&g_fake_gpu_remaining,0,memory_order_relaxed)?SC_FAKE_GPU:0;
    return real_IOIteratorNext?real_IOIteratorNext(it):0;
}
static kern_return_t (*real_IORegistryEntryCreateCFProperties)(sc_io_t,CFMutableDictionaryRef*,CFAllocatorRef,uint32_t);
static kern_return_t sc_IORegistryEntryCreateCFProperties(sc_io_t e, CFMutableDictionaryRef *props, CFAllocatorRef a, uint32_t o){
    if (e==SC_FAKE_GPU){
        if(!props)return kIOReturnBadArgument;
        *props=sc_fake_gpu_props();
        return *props ? KERN_SUCCESS : kIOReturnNoMemory;
    }
    return real_IORegistryEntryCreateCFProperties?real_IORegistryEntryCreateCFProperties(e,props,a,o):KERN_FAILURE;
}
static CFTypeRef (*real_IORegistryEntryCreateCFProperty)(sc_io_t,CFStringRef,CFAllocatorRef,uint32_t);
static CFTypeRef sc_IORegistryEntryCreateCFProperty(sc_io_t e, CFStringRef key, CFAllocatorRef a, uint32_t o){
    if (e==SC_FAKE_GPU && key){
        if (CFEqual(key,CFSTR("vendor-id"))) return sc_u32le(0x106B);
        if (CFEqual(key,CFSTR("device-id"))) return sc_u32le(0x0000);
        if (CFEqual(key,CFSTR("model"))){ const char *m="Apple M1"; return CFDataCreate(NULL,(const uint8_t*)m,strlen(m)+1); }
        if (CFEqual(key,CFSTR("VRAM,totalMB"))) return sc_u32le(1536);
        if (CFEqual(key,CFSTR("VRAM,totalbytes"))) return sc_u32le(1536u*1024u*1024u);
        { char kb[160]={0}; CFStringGetCString(key,kb,sizeof kb,kCFStringEncodingUTF8);
          SHIMLOG("GPU prop queried (unhandled, returns nil): %{public}s", kb); }
        return NULL;
    }
    return real_IORegistryEntryCreateCFProperty?real_IORegistryEntryCreateCFProperty(e,key,a,o):NULL;
}
static kern_return_t (*real_IOObjectRelease)(sc_io_t);
static kern_return_t sc_IOObjectRelease(sc_io_t o){
    if (o==SC_FAKE_ITER||o==SC_FAKE_GPU) return 0;
    return real_IOObjectRelease?real_IOObjectRelease(o):KERN_FAILURE;
}

#ifndef SC_PYTHON_LOADER_PATH_H
#define SC_PYTHON_LOADER_PATH_H
#include <stddef.h>
#include <string.h>

/* bundle_dir is the initialized current main bundle directory, ending in '/'.
 * Return the original pointer unless this is an exact packaged extension path.
 * This is lexical mapping only: native dlopen still performs every load check. */
static const char *sc_python_extension_path(const char *bundle_dir, const char *path,
                                            char *out, size_t capacity) {
    static const char prefix[] = "Contents/Frameworks/lib-dynload/";
    static const char destination[] = "Frameworks/lib-dynload/";
    static const char *const modules[] = {
        "_posixsubprocess.dylib", "_scproxy.dylib", "_socket.dylib",
        "cython_utils.dylib", "pyexpat.dylib", "select.dylib", "unicodedata.dylib"
    };
    if (!path || !bundle_dir || !out) return path;
    size_t root_len = strlen(bundle_dir);
    if (!root_len || bundle_dir[root_len - 1] != '/' ||
        strncmp(path, bundle_dir, root_len)) return path;
    const char *rest = path + root_len;
    if (strncmp(rest, prefix, sizeof prefix - 1)) return path;
    const char *name = rest + sizeof prefix - 1;
    size_t index;
    for (index = 0; index < sizeof modules / sizeof *modules; ++index)
        if (!strcmp(name, modules[index])) break;
    if (index == sizeof modules / sizeof *modules) return path;
    size_t name_len = strlen(name);
    if (root_len > capacity || sizeof destination > capacity - root_len ||
        name_len > capacity - root_len - sizeof destination) return path;
    memcpy(out, bundle_dir, root_len);
    memcpy(out + root_len, destination, sizeof destination - 1);
    memcpy(out + root_len + sizeof destination - 1, name, name_len + 1);
    return out;
}
#endif

static char g_bundle_dir[PATH_MAX];
/* Include loader_path.h, dlfcn.h, limits.h, then this after g_bundle_dir.
 * Resolve real_dlopen before installing the game-image rebind. */
static void *(*real_dlopen)(const char *, int);
#ifndef SC_LOADER_SCOPE
#define SC_LOADER_SCOPE static
#endif
SC_LOADER_SCOPE void *sc_dlopen(const char *path, int flags) {
    char mapped[PATH_MAX];
    const char *resolved = sc_python_extension_path(g_bundle_dir, path, mapped, sizeof mapped);
    if (resolved == path) {
        /* dyld interprets @loader_path/@rpath using the calling image. Keep the
         * original return address for every path that this adapter does not map. */
        if (real_dlopen) {
            __attribute__((musttail)) return real_dlopen(path, flags);
        }
        __attribute__((musttail)) return dlopen(path, flags);
    }
    /* No call after dlopen: in particular, never consume its thread-local dlerror. */
    return real_dlopen ? real_dlopen(resolved, flags) : dlopen(resolved, flags);
}

static void sc_profile_startup_prepare(void);
static uintptr_t sc_profile_guard_release(uintptr_t a0, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4, uintptr_t a5, uintptr_t a6);
static void (*sc_real_guard_release)(uint64_t *);
// The DLC build aliases publication and three reviewed UI BL sites to this import.
// It is therefore essential, unlike an optional compatibility interposition.
// Insert after sc_profile_guard_release/sc_real_guard_release declarations.
static unsigned sc_dlc_main_guard_binding_count;

__attribute__((noreturn)) static void sc_dlc_native_fatal(const char *reason) {
    BOOL previousSync = sc_filelog_force_sync; sc_filelog_force_sync = YES;
    @try { SHIMLOG("dlc startup stopped: %{public}s", reason); sc_filelog_flush(); }
    @finally { sc_filelog_force_sync = previousSync; }
    if (real__Exit) real__Exit(78);
    _Exit(78);
}

static void sc_dlc_note_guard_binding(void **slot, const char *symbol) {
    uintptr_t base = (uintptr_t)_dyld_get_image_header(0);
    if ((uintptr_t)slot != base + 0x299d230 ||
        strcmp(symbol, "___cxa_guard_release") != 0) return;
    if (*slot == (void *)&sc_profile_guard_release)
        sc_dlc_main_guard_binding_count++;
}

static void sc_dlc_require_guard_binding(void) {
    const struct mach_header *header = _dyld_get_image_header(0);
    uintptr_t base = (uintptr_t)header;
    const uint8_t call[4] = {0x1d, 0xcb, 0x3b, 0x94};
    const uint8_t stub[12] = {0x70,0x35,0x00,0xd0,0x10,0x1a,0x41,0xf9,0x00,0x02,0x1f,0xd6};
    uint8_t observed[12] = {0};
    uintptr_t slot = 0;
    if (!header || !sc_main_uuid_ok(header) || !sc_real_guard_release ||
        sc_dlc_main_guard_binding_count != 1 ||
        sc_safe_read(base + 0x13fc4cc, observed, sizeof call) != KERN_SUCCESS ||
        memcmp(observed, call, sizeof call) != 0 ||
        sc_safe_read(base + 0x22ef140, observed, sizeof stub) != KERN_SUCCESS ||
        memcmp(observed, stub, sizeof stub) != 0 ||
        sc_safe_read(base + 0x299d230, &slot, sizeof slot) != KERN_SUCCESS ||
        slot != (uintptr_t)&sc_profile_guard_release) {
        sc_dlc_native_fatal("required native publication bridge unavailable");
    }
    SHIMLOG("dlc native publication bridge bound; original loader preserved");
}

typedef struct { const char *name; void *replacement; } sc_rebind_t;
static const sc_rebind_t kRebinds[] = {
    {"__cxa_guard_release", (void *)sc_profile_guard_release},
    {"dlopen", (void *)sc_dlopen},
    {"sysctl", (void *)sc_sysctl},
    {"system", (void *)sc_system}, {"popen", (void *)sc_popen}, {"pclose", (void *)sc_pclose},
    {"fork", (void *)sc_fork}, {"execv", (void *)sc_execv}, {"execvp", (void *)sc_execvp}, {"execve", (void *)sc_execve},
    {"getpwuid", (void *)sc_getpwuid}, {"getpwnam", (void *)sc_getpwnam},
    {"exit", (void *)sc_exit}, {"_exit", (void *)sc__exit}, {"_Exit", (void *)sc__Exit},
    {"_NSGetExecutablePath", (void *)sc_NSGetExecutablePath}, {"proc_pidpath", (void *)sc_proc_pidpath},
    {"open", (void *)sc_open}, {"fopen", (void *)sc_fopen}, {"stat", (void *)sc_stat}, {"access", (void *)sc_access},
    {"opendir", (void *)sc_opendir}, {"lstat", (void *)sc_lstat},
    {"AUGraphSetNodeInputCallback", (void *)sc_intro_AUGraphSetNodeInputCallback},
    {"AUGraphAddNode", (void *)sc_AUGraphAddNode},
    {"AUGraphOpen", (void *)sc_AUGraphOpen}, {"AUGraphInitialize", (void *)sc_AUGraphInitialize},
    {"AUGraphStart", (void *)sc_AUGraphStart}, {"AUGraphConnectNodeInput", (void *)sc_AUGraphConnectNodeInput},
    {"AUGraphStop", (void *)sc_AUGraphStop}, {"AUGraphNodeInfo", (void *)sc_AUGraphNodeInfo},
    {"AudioUnitGetProperty", (void *)sc_AudioUnitGetProperty}, {"AudioUnitSetProperty", (void *)sc_AudioUnitSetProperty},
    {"mach_vm_region_recurse", (void *)sc_mach_vm_region_recurse},
    {"task_set_exception_ports", (void *)sc_task_set_exception_ports},
    {"pthread_mutex_lock", (void *)sc_pthread_mutex_lock}, {"pthread_mutex_unlock", (void *)sc_pthread_mutex_unlock}, {"pthread_mutex_trylock", (void *)sc_pthread_mutex_trylock},
    {"IOServiceGetMatchingServices", (void *)sc_IOServiceGetMatchingServices}, {"IOIteratorNext", (void *)sc_IOIteratorNext},
    {"IORegistryEntryCreateCFProperties", (void *)sc_IORegistryEntryCreateCFProperties},
    {"IORegistryEntryCreateCFProperty", (void *)sc_IORegistryEntryCreateCFProperty}, {"IOObjectRelease", (void *)sc_IOObjectRelease},
};
static const void *g_self_header;

static void sc_rebind_section(const struct section_64 *sect, intptr_t slide, const struct nlist_64 *symtab,
                              const char *strtab, const uint32_t *indirect, int python_loader_image) {
    const uint32_t *idx = indirect + sect->reserved1;
    void **ptrs = (void **)((uintptr_t)slide + sect->addr);
    size_t n = sect->size / sizeof(void *);
    int unprotected = 0;
    for (size_t i = 0; i < n; i++) {
        uint32_t si = idx[i];
        if (si & (INDIRECT_SYMBOL_ABS | INDIRECT_SYMBOL_LOCAL)) continue;
        const char *name = strtab + symtab[si].n_un.n_strx;
        if (name[0] != '_') continue;
        if (!strcmp(name + 1,"__cxa_guard_release") && !sc_real_guard_release) continue;
        // dlopen resolves loader-relative names using its caller image. Only the
        // verified Python extension resolver needs this absolute-path adapter.
        if (!python_loader_image && !strcmp(name + 1, "dlopen")) continue;
        for (size_t r = 0; r < sizeof kRebinds / sizeof *kRebinds; r++) {
            if (strcmp(name + 1, kRebinds[r].name)) continue;
            if (!unprotected) {   // __DATA_CONST is read-only after fixups
                kern_return_t protection = vm_protect(mach_task_self(), (vm_address_t)ptrs, sect->size, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                if (protection != KERN_SUCCESS) {
                    SHIMLOG("rebind: data protection change failed code=%d", protection);
                    return;
                }
                unprotected = 1;
            }
            ptrs[i] = kRebinds[r].replacement;
            sc_dlc_note_guard_binding(ptrs + i, name);
            break;
        }
    }
}

static void sc_rebind_image(const struct mach_header *mh, intptr_t slide) {
    if ((const void *)mh == g_self_header) return;   // never our own image (the passwd fallbacks call the real functions)
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname || !g_bundle_dir[0]) return;
    if (strncmp(info.dli_fname, g_bundle_dir, strlen(g_bundle_dir))) return;   // game images only
    int python_loader_image = !strcmp(info.dli_fname + strlen(g_bundle_dir),
                                      "Frameworks/libpython370.dylib");
    const struct mach_header_64 *h = (const struct mach_header_64 *)mh;
    const struct load_command *lc = (const struct load_command *)(h + 1);
    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *st = NULL; const struct dysymtab_command *dst = NULL;
    for (uint32_t i = 0; i < h->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, SEG_LINKEDIT)) linkedit = (const void *)lc;
        else if (lc->cmd == LC_SYMTAB) st = (const void *)lc;
        else if (lc->cmd == LC_DYSYMTAB) dst = (const void *)lc;
    }
    if (!linkedit || !st || !dst || !dst->nindirectsyms) return;
    uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symtab = (const void *)(base + st->symoff);
    const char *strtab = (const char *)(base + st->stroff);
    const uint32_t *indirect = (const void *)(base + dst->indirectsymoff);
    lc = (const struct load_command *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *sg = (const void *)lc;
        if (strcmp(sg->segname, SEG_DATA) && strcmp(sg->segname, "__DATA_CONST") && strcmp(sg->segname, "__AUTH_CONST") && strcmp(sg->segname, "__AUTH")) continue;
        const struct section_64 *s = (const void *)(sg + 1);
        for (uint32_t j = 0; j < sg->nsects; j++) {
            uint32_t type = s[j].flags & SECTION_TYPE;
            if (type == S_LAZY_SYMBOL_POINTERS || type == S_NON_LAZY_SYMBOL_POINTERS)
                sc_rebind_section(&s[j], slide, symtab, strtab, indirect, python_loader_image);
        }
    }
    SHIMLOG("rebound subprocess/passwd calls in %{public}s", strrchr(info.dli_fname, '/') ? strrchr(info.dli_fname, '/') + 1 : info.dli_fname);
}

// Offline variant does not import ea_env.txt or synthesize launcher environment.
// Activation is absent from this package; virtual resource paths remain unchanged.

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/stdio.h>
#include <unistd.h>
// Only generated Contents entries are repaired. A real conflicting user entry
// is preserved; the caller blocks game bootstrap instead of selecting stale data.
static int sc_seed_open_directory(int parent,const char *name,BOOL followDirectoryLink) {
    int fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_CLOEXEC|(followDirectoryLink?0:O_NOFOLLOW));
    if(fd>=0||errno!=ENOENT)return fd;
    if(mkdirat(parent,name,0700)!=0)return -1;
    return openat(parent,name,O_RDONLY|O_DIRECTORY|O_CLOEXEC|(followDirectoryLink?0:O_NOFOLLOW));
}
static BOOL sc_seed_same(const struct stat *a,const struct stat *b) {
    return a->st_dev==b->st_dev&&a->st_ino==b->st_ino;
}
static BOOL sc_seed_entry_is(int parent,const char *name,int fd,BOOL followDirectoryLink) {
    struct stat named,opened;return fd>=0&&fstat(fd,&opened)==0&&
        fstatat(parent,name,&named,followDirectoryLink?0:AT_SYMLINK_NOFOLLOW)==0&&S_ISDIR(named.st_mode)&&sc_seed_same(&named,&opened);
}
static BOOL sc_ensure_link(int parent,const char *name,NSString *dest,BOOL optionalTarget) {
    const char *target=dest.fileSystemRepresentation;if(parent<0||!target)return NO;
    struct stat source,before,current;int status=fstatat(parent,target,&source,0);
    if(status!=0){if(!(optionalTarget&&errno==ENOENT))return NO;}
    else if(!S_ISDIR(source.st_mode))return NO;
    BOOL exists=fstatat(parent,name,&before,AT_SYMLINK_NOFOLLOW)==0;
    if(!exists&&errno!=ENOENT)return NO;
    if(exists){
        if(!S_ISLNK(before.st_mode)){SHIMLOG("seed: real entry %{public}s preserved; startup blocked",name);return NO;}
        char actual[PATH_MAX];ssize_t n=readlinkat(parent,name,actual,sizeof actual);
        if(n<0||n>=(ssize_t)sizeof actual)return NO;
        if((size_t)n==strlen(target)&&!memcmp(actual,target,(size_t)n))return YES;
    }
    char temporary[96]={0};BOOL owned=NO,ok=NO;
    for(unsigned i=0;i<8;i++){
        snprintf(temporary,sizeof temporary,".SimsLink-%ld-%08x.tmp",(long)getpid(),arc4random());
        if(symlinkat(target,parent,temporary)==0){owned=YES;break;}if(errno!=EEXIST)break;
    }
    if(!owned)return NO;
    if(exists){
        if(fstatat(parent,name,&current,AT_SYMLINK_NOFOLLOW)==0&&S_ISLNK(current.st_mode)&&sc_seed_same(&before,&current)&&
            renameat(parent,temporary,parent,name)==0){owned=NO;ok=YES;}
    }else if(renameatx_np(parent,temporary,parent,name,RENAME_EXCL)==0){owned=NO;ok=YES;}
    int error=errno;if(owned)unlinkat(parent,temporary,0);errno=error;return ok;
}
static BOOL sc_seed_stable(const struct stat *a,const struct stat *b) {
    return sc_seed_same(a,b)&&a->st_size==b->st_size&&a->st_mode==b->st_mode&&
        a->st_mtimespec.tv_sec==b->st_mtimespec.tv_sec&&a->st_mtimespec.tv_nsec==b->st_mtimespec.tv_nsec&&
        a->st_ctimespec.tv_sec==b->st_ctimespec.tv_sec&&a->st_ctimespec.tv_nsec==b->st_ctimespec.tv_nsec;
}
static BOOL sc_seed_named_identity(const struct stat *a,const struct stat *b) {
    return sc_seed_same(a,b)&&a->st_size==b->st_size&&a->st_mode==b->st_mode;
}
// Only generated regular executable copies are replaced. Fixed TheSims4.tmp
// is never removed. Descriptor-pinned O_EXCL staging owns only its own file.
static BOOL sc_sync_exe(NSString *src,int macos) {
    struct stat source,sourceName,before,opened,after,current;BOOL exists=NO,owned=NO,ok=NO;
    int input=-1,output=-1,target=-1;char name[96]={0};
    const char *sourcePath=src.fileSystemRepresentation;if(!sourcePath||macos<0)return NO;
    if(lstat(sourcePath,&sourceName)!=0||!S_ISREG(sourceName.st_mode))return NO;
    input=open(sourcePath,O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC);
    if(input<0||fstat(input,&source)!=0||source.st_size<=0||
       !sc_seed_named_identity(&sourceName,&source))goto done;
    if(fstatat(macos,"TheSims4",&current,AT_SYMLINK_NOFOLLOW)==0){
        exists=YES;if(!S_ISREG(current.st_mode)||current.st_nlink!=1)goto done;
        target=openat(macos,"TheSims4",O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC);
        if(target<0||fstat(target,&before)!=0||!sc_seed_named_identity(&current,&before))goto done;
        double difference=(double)source.st_mtimespec.tv_sec-(double)before.st_mtimespec.tv_sec+
            ((double)source.st_mtimespec.tv_nsec-(double)before.st_mtimespec.tv_nsec)/1e9;
        if(source.st_size==before.st_size&&fabs(difference)<1.0&&
           fstatat(macos,"TheSims4",&current,AT_SYMLINK_NOFOLLOW)==0&&
           sc_seed_named_identity(&before,&current)&&fstat(target,&after)==0&&
           sc_seed_stable(&before,&after)){ok=YES;goto done;}
    }else if(errno!=ENOENT)goto done;
    if(fstat(input,&opened)!=0||!sc_seed_stable(&source,&opened))goto done;
    for(unsigned i=0;i<8;i++){
        snprintf(name,sizeof name,".TheSims4-seed-%ld-%08x.tmp",(long)getpid(),arc4random());
        output=openat(macos,name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,source.st_mode&0777);
        if(output>=0){owned=YES;break;}if(errno!=EEXIST)break;
    }
    if(output<0)goto done;
    unsigned char buffer[65536];off_t remaining=source.st_size;
    while(remaining){
        size_t want=remaining>(off_t)sizeof buffer?sizeof buffer:(size_t)remaining;
        ssize_t n=read(input,buffer,want);if(n<0&&errno==EINTR)continue;if(n<=0)goto done;
        size_t sent=0;while(sent<(size_t)n){ssize_t wrote=write(output,buffer+sent,(size_t)n-sent);
            if(wrote<0&&errno==EINTR)continue;if(wrote<=0)goto done;sent+=(size_t)wrote;}
        remaining-=n;
    }
    ssize_t extra;do{extra=read(input,buffer,1);}while(extra<0&&errno==EINTR);
    if(extra!=0||fstat(input,&after)!=0||!sc_seed_stable(&source,&after))goto done;
    struct timespec times[2]={source.st_atimespec,source.st_mtimespec};
    if(futimens(output,times)!=0||fsync(output)!=0)goto done;
    if(close(output)!=0){output=-1;goto done;}output=-1;
    if(lstat(sourcePath,&current)!=0||!sc_seed_named_identity(&source,&current)||
       fstat(input,&after)!=0||!sc_seed_stable(&source,&after))goto done;
    if(exists){
        if(fstatat(macos,"TheSims4",&current,AT_SYMLINK_NOFOLLOW)!=0||!S_ISREG(current.st_mode)||
            current.st_nlink!=1||!sc_seed_named_identity(&before,&current)||
            fstat(target,&after)!=0||!sc_seed_stable(&before,&after))goto done;
        if(renameat(macos,name,macos,"TheSims4")!=0)goto done;
    }else if(renameatx_np(macos,name,macos,"TheSims4",RENAME_EXCL)!=0)goto done;
    owned=NO;ok=YES;
 done:;
    int error=errno;if(output>=0)close(output);if(owned)unlinkat(macos,name,0);if(target>=0)close(target);if(input>=0)close(input);errno=error;return ok;
}
#include "PortContentNamespace.h"
#include "PortDataValidation.h"
static BOOL sc_port_base_prepare(void) {
    SCPortContentRoot content={.descriptor=-1};int bundle=-1,data=-1;BOOL ok=NO;
    @try {
        if(!sc_port_process_content_root(&content)){
            g_port_base_reason=@"Die Basisdaten fehlen oder der Inhaltsordner ist nicht sicher lesbar.";return NO;
        }
        bundle=open(NSBundle.mainBundle.bundlePath.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        data=openat(content.descriptor,"Data",O_RDONLY|O_DIRECTORY|O_CLOEXEC|(content.bundled?O_NOFOLLOW:0));
        NSString *reason=nil;ok=sc_port_data_validate(bundle,data,&reason);g_port_base_reason=reason;
        if(ok)ok=sc_seed_entry_is(content.descriptor,"Data",data,!content.bundled)&&sc_port_same_directory(content.descriptor,AT_FDCWD,content.path);
    } @finally {if(data>=0)close(data);if(bundle>=0)close(bundle);if(content.descriptor>=0)close(content.descriptor);}
    return ok;
}

// Required namespace wiring; base asset inventory is checked separately.
// Delta is optional when absent; an existing Delta target must be a directory.
static BOOL sc_seed_contents(char *out,size_t outsz) {
    @autoreleasepool {
        NSString *home=NSHomeDirectory(),*docs=[home stringByAppendingPathComponent:@"Documents"];
        NSString *contents=[docs stringByAppendingPathComponent:@"Contents"],*macosPath=[contents stringByAppendingPathComponent:@"MacOS"];
        NSString *data=[docs stringByAppendingPathComponent:@"Data"],*exe=[macosPath stringByAppendingPathComponent:@"TheSims4"];
        const char *executablePath=exe.fileSystemRepresentation,*contentsPath=contents.fileSystemRepresentation,*homePath=home.fileSystemRepresentation;
        if(!executablePath||!contentsPath||!homePath||!out||!outsz||strlcpy(out,executablePath,outsz)>=outsz||
            strlcpy(g_docs_contents,contentsPath,sizeof g_docs_contents)>=sizeof g_docs_contents)return NO;
        int root=-1,documents=-1,C=-1,M=-1,D=-1,E=-1;BOOL ready=NO;struct stat delta;const char *stage="home";
        SCPortContentRoot content={.descriptor=-1};
        @try {
            root=open(homePath,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(root<0)return NO;
            stage="documents";documents=sc_seed_open_directory(root,"Documents",NO);if(documents<0)return NO;
            stage="import-folders";
            for(NSString *name in @[@"Data",@"Delta",@"The Sims 4 Packs"]){
                int visible=sc_seed_open_directory(documents,name.UTF8String,YES);if(visible<0)return NO;close(visible);
            }
            stage="content-root";if(!sc_port_process_content_root(&content))return NO;
            NSString *contentPath=[NSString stringWithUTF8String:content.path];
            data=[contentPath stringByAppendingPathComponent:@"Data"];
            NSString *deltaPath=[contentPath stringByAppendingPathComponent:@"Delta"];
            if(content.bundled){
                stage="content-catalog";sc_dlc_setup_paths();if(!sc_dlc_catalog_prepare())return NO;
                NSMutableArray *sources=[NSMutableArray new];
                for(size_t i=0;i<sc_dlc_measured.count;i++){
                    const SCDLCCatalogEntry *entry=&sc_dlc_measured.entries[i];
                    [sources addObject:@{@"id":[NSString stringWithUTF8String:entry->pack_id],
                        @"root":[NSString stringWithUTF8String:entry->external_content?sc_dlc_external_root:sc_dlc_content_root],
                        @"delta":@(entry->delta_valid)}];
                }
                NSString *generated=nil;stage="content-namespace";
                if(!sc_port_namespace_build(documents,docs,sources,&generated))return NO;
                NSString *fullPath=[generated stringByAppendingPathComponent:@"The Sims 4 Packs"];
                if(strlcpy(sc_dlc_full_root,fullPath.fileSystemRepresentation,sizeof sc_dlc_full_root)>=sizeof sc_dlc_full_root)return NO;
                deltaPath=[generated stringByAppendingPathComponent:@"Delta"];
            }
            stage="contents";C=sc_seed_open_directory(documents,"Contents",NO);if(C<0)return NO;
            stage="macos";M=sc_seed_open_directory(C,"MacOS",NO);if(M<0)return NO;
            stage="data";D=content.bundled?openat(content.descriptor,"Data",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC):
                sc_seed_open_directory(content.descriptor,"Data",YES);if(D<0)return NO;
            stage="delta";if(fstatat(content.descriptor,"Delta",&delta,AT_SYMLINK_NOFOLLOW)==0){
                // Legacy external data may use its existing directory alias;
                // bundled assets must remain real, descriptor-pinned directories.
                E=openat(content.descriptor,"Delta",O_RDONLY|O_DIRECTORY|O_CLOEXEC|(content.bundled?O_NOFOLLOW:0));if(E<0)return NO;
            }else if(errno!=ENOENT)return NO;
            stage="bundle";if(!g_bundle_dir[0])return NO;
            NSString *bundle=[NSString stringWithUTF8String:g_bundle_dir],*gameData=[bundle stringByAppendingPathComponent:@"GameData"];
            stage="legacy-data";struct stat oldData;
            if(fstatat(C,"Data",&oldData,AT_SYMLINK_NOFOLLOW)==0&&S_ISDIR(oldData.st_mode)){
                // Preserve the documented empty legacy-directory upgrade only.
                // AT_REMOVEDIR cannot remove a nonempty user data tree.
                if(unlinkat(C,"Data",AT_REMOVEDIR)!=0)return NO;
            }
            stage="executable";ready=sc_sync_exe([NSString stringWithUTF8String:_dyld_get_image_name(0)],M);
            stage="links";for(NSString *name in @[@"res",@"Resources",@"Python",@"Support"])
                ready=sc_ensure_link(C,name.UTF8String,[gameData stringByAppendingPathComponent:name],NO)&&ready;
            ready=sc_ensure_link(C,"Frameworks",[bundle stringByAppendingPathComponent:@"Frameworks"],NO)&&ready;
            ready=sc_ensure_link(C,"Data",content.bundled?data:@"../Data",NO)&&ready;
            ready=sc_ensure_link(C,"Delta",content.bundled?deltaPath:@"../Delta",YES)&&ready;
            stage="identity";BOOL deltaStable=E>=0?sc_seed_entry_is(content.descriptor,"Delta",E,!content.bundled):
                (fstatat(content.descriptor,"Delta",&delta,AT_SYMLINK_NOFOLLOW)!=0&&errno==ENOENT);
            ready=sc_seed_entry_is(root,"Documents",documents,NO)&&sc_seed_entry_is(documents,"Contents",C,NO)&&
                sc_seed_entry_is(C,"MacOS",M,NO)&&sc_seed_entry_is(content.descriptor,"Data",D,!content.bundled)&&
                sc_port_same_directory(content.descriptor,AT_FDCWD,content.path)&&deltaStable&&ready;
            NSArray *excluded=content.bundled?@[contents]:@[contents,data,deltaPath];
            for(NSString *path in excluded)
                [[NSURL fileURLWithPath:path]setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
        } @catch(__unused NSException *error){ready=NO;}
        @finally {if(content.descriptor>=0)close(content.descriptor);if(E>=0)close(E);if(D>=0)close(D);if(M>=0)close(M);if(C>=0)close(C);if(documents>=0)close(documents);if(root>=0)close(root);
            SHIMLOG("seed: required-paths-ready=%d stage=%{public}s bundled-content=%d optional-delta-may-be-absent=1",ready,stage,content.bundled);}
        return ready;
    }
}

__attribute__((constructor)) static void sc_install_rebinds(void) {
    sc_install_shader_resource_fallback();
    Dl_info me;
    if (dladdr((const void *)sc_install_rebinds, &me)) g_self_header = me.dli_fbase;
    real_sysctl = (int (*)(const int *, u_int, void *, size_t *, const void *, size_t))dlsym(RTLD_DEFAULT, "sysctl");
    unsigned activationImages = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *path = _dyld_get_image_name(i);
        if (path && strstr(path, "/libActivation.dylib")) activationImages++;
    }
    const uint8_t offlineEntry[12] = {0x1f,0xa8,0x00,0xb9,0x20,0x00,0x80,0x52,0xc0,0x03,0x5f,0xd6};
    uint8_t actualEntry[12] = {0};
    uint64_t mainBase = (uint64_t)(uintptr_t)_dyld_get_image_header(0);
    BOOL entryMatches = sc_main_uuid_ok(_dyld_get_image_header(0)) &&
        sc_safe_read(mainBase + 0x12d44a8ULL, actualEntry, sizeof actualEntry) == KERN_SUCCESS &&
        memcmp(actualEntry, offlineEntry, sizeof actualEntry) == 0;
    SHIMLOG("Offline v1.35: EA USB adapter removed; launch environment not imported; activationImages=%u localInitPatch=%d", activationImages, entryMatches);
    real__Exit = (void (*)(int))dlsym(RTLD_DEFAULT, "_Exit");
    real_getpwuid = (struct passwd *(*)(uid_t))dlsym(RTLD_DEFAULT, "getpwuid");
    real_getpwnam = (struct passwd *(*)(const char *))dlsym(RTLD_DEFAULT, "getpwnam");
    real_exit = (void (*)(int))dlsym(RTLD_DEFAULT, "exit");
    real__exit = (void (*)(int))dlsym(RTLD_DEFAULT, "_exit");
    const char *exe = _dyld_get_image_name(0);   // the main executable; its directory is the app bundle
    if (exe) { strlcpy(g_bundle_dir, exe, sizeof g_bundle_dir); char *sl = strrchr(g_bundle_dir, '/'); if (sl) sl[1] = 0; }
    g_seed_contents_ready=sc_seed_contents(g_virtual_exe, sizeof g_virtual_exe);
    g_port_base_ready=sc_port_base_prepare();
    g_german_userdata_ready = sc_german_userdata_prepare();
    sc_dlc_setup_paths();
    real_dlopen = (void *(*)(const char *, int))dlsym(RTLD_DEFAULT, "dlopen");
    real_open = (int (*)(const char *, int, ...))dlsym(RTLD_DEFAULT, "open");
    real_fopen = (FILE *(*)(const char *, const char *))dlsym(RTLD_DEFAULT, "fopen");
    real_stat = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "stat");
    real_access = (int (*)(const char *, int))dlsym(RTLD_DEFAULT, "access");
    real_opendir = (DIR *(*)(const char *))dlsym(RTLD_DEFAULT, "opendir");
    real_AUGraphAddNode = (OSStatus (*)(SCAUGraph, const AudioComponentDescription *, SCAUNode *))dlsym(RTLD_DEFAULT, "AUGraphAddNode");
    real_AUGraphOpen = (OSStatus (*)(SCAUGraph))dlsym(RTLD_DEFAULT, "AUGraphOpen");
    real_AUGraphInitialize = (OSStatus (*)(SCAUGraph))dlsym(RTLD_DEFAULT, "AUGraphInitialize");
    real_AUGraphStart = (OSStatus (*)(SCAUGraph))dlsym(RTLD_DEFAULT, "AUGraphStart");
    real_AUGraphConnectNodeInput = (OSStatus (*)(SCAUGraph, SCAUNode, uint32_t, SCAUNode, uint32_t))dlsym(RTLD_DEFAULT, "AUGraphConnectNodeInput");
    real_AUGraphStop = (OSStatus (*)(SCAUGraph))dlsym(RTLD_DEFAULT, "AUGraphStop");
    real_AUGraphNodeInfo = (OSStatus (*)(SCAUGraph, SCAUNode, AudioComponentDescription *, AudioUnit *))dlsym(RTLD_DEFAULT, "AUGraphNodeInfo");
    real_AudioUnitGetProperty = (OSStatus (*)(AudioUnit, uint32_t, uint32_t, uint32_t, void *, uint32_t *))dlsym(RTLD_DEFAULT, "AudioUnitGetProperty");
    real_AudioUnitSetProperty = (OSStatus (*)(AudioUnit, uint32_t, uint32_t, uint32_t, const void *, uint32_t))dlsym(RTLD_DEFAULT, "AudioUnitSetProperty");
    real_lstat = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "lstat");
    (void)sc_dlc_catalog_prepare();
    real_pthread_mutex_lock = (int (*)(void *))dlsym(RTLD_DEFAULT, "pthread_mutex_lock");
    real_pthread_mutex_unlock = (int (*)(void *))dlsym(RTLD_DEFAULT, "pthread_mutex_unlock");
    real_pthread_mutex_trylock = (int (*)(void *))dlsym(RTLD_DEFAULT, "pthread_mutex_trylock");
    real_proc_pidpath = (int (*)(int, void *, uint32_t))dlsym(RTLD_DEFAULT, "proc_pidpath");
    real_IOServiceGetMatchingServices = (kern_return_t (*)(mach_port_t,CFDictionaryRef,sc_io_t*))dlsym(RTLD_DEFAULT, "IOServiceGetMatchingServices");
    real_IOIteratorNext = (sc_io_t (*)(sc_io_t))dlsym(RTLD_DEFAULT, "IOIteratorNext");
    real_IORegistryEntryCreateCFProperties = (kern_return_t (*)(sc_io_t,CFMutableDictionaryRef*,CFAllocatorRef,uint32_t))dlsym(RTLD_DEFAULT, "IORegistryEntryCreateCFProperties");
    real_IORegistryEntryCreateCFProperty = (CFTypeRef (*)(sc_io_t,CFStringRef,CFAllocatorRef,uint32_t))dlsym(RTLD_DEFAULT, "IORegistryEntryCreateCFProperty");
    real_IOObjectRelease = (kern_return_t (*)(sc_io_t))dlsym(RTLD_DEFAULT, "IOObjectRelease");
    SHIMLOG("installing subprocess/passwd rebinds for images under %{public}s (virtual exe %{public}s)", g_bundle_dir, g_virtual_exe);
    sc_profile_startup_prepare();
    if (!sc_real_guard_release || !sc_dlc_native_startup_prepare() || !sc_ui_dlc_startup_prepare() || !sc_contact_pick_startup_prepare())
        sc_dlc_native_fatal("native publication/UI collection/contact-pick ABI or guard implementation unavailable");
    _dyld_register_func_for_add_image(sc_rebind_image);   // called now for every loaded image, later for each dlopen
    sc_dlc_require_guard_binding();
    (void)sc_scroll_context_startup_prepare();
}

// Include once after the SCInput implementation. Plain ARM64; no executable-memory writes.
#import <mach/mach.h>
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#include <stdatomic.h>
static _Atomic(uintptr_t) sc_local_name;
static NSMutableArray<NSData *> *sc_local_name_lifetime;
static _Atomic(BOOL) sc_profile_adapter_installed;
static _Atomic(unsigned) sc_profile_adapter_origin;
static uintptr_t *sc_profile_shadow;
static _Atomic(uintptr_t) sc_profile_base;
static void (*sc_real_guard_release)(uint64_t *);
static NSString *sc_profile_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SimsLocalProfile/profile.json"];
}
static NSString *sc_profile_valid_name(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *name=[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!name.length || name.length>80 || [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound) return nil;
    __block NSUInteger count=0;
    [name enumerateSubstringsInRange:NSMakeRange(0,name.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *s,NSRange r,NSRange e,BOOL *stop){(void)s;(void)r;(void)e;count++;if(count>40)*stop=YES;}];
    return count<=40 ? name : nil;
}
// Profile links retain the existing follow policy. Bound the resolved regular
// file before allocating NSData; a growing file cannot exceed this stack buffer.
static NSData *sc_profile_read_bounded(NSString *path) {
    int saved = errno;
    const char *name = path.fileSystemRepresentation;
    if (!name) { errno = saved; return nil; }
    int fd = open(name, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) { errno = saved; return nil; }
    struct stat before = {0}, after = {0};
    BOOL valid = fstat(fd, &before) == 0 && S_ISREG(before.st_mode) &&
        before.st_size > 0 && before.st_size <= 4096;
    unsigned char buffer[4097]; size_t length = 0;
    while (valid && length < sizeof buffer) {
        ssize_t count = pread(fd, buffer + length, sizeof buffer - length, (off_t)length);
        if (count < 0 && errno == EINTR) continue;
        if (count < 0) { valid = NO; break; }
        if (!count) break;
        length += (size_t)count;
    }
    valid = valid && length <= 4096 && length == (size_t)before.st_size &&
        fstat(fd, &after) == 0 && S_ISREG(after.st_mode) &&
        before.st_dev == after.st_dev && before.st_ino == after.st_ino &&
        before.st_size == after.st_size &&
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
        before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec &&
        before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec;
    close(fd);
    NSData *data = valid ? [NSData dataWithBytes:buffer length:length] : nil;
    errno = saved;
    return data;
}

static NSDictionary *sc_profile_load(void) {
    NSData *data=sc_profile_read_bounded(sc_profile_path());
    if (!data || data.length>4096) return nil;
    id obj=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *p=obj;
    if (p.count!=4 || ![p[@"version"] isEqual:@1] || ![p[@"kind"] isEqual:@"local"] || ![p[@"local_instance_uuid"] isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:p[@"local_instance_uuid"]] || ![sc_profile_valid_name(p[@"display_name"]) isEqual:p[@"display_name"]]) return nil;
    return p;
}
// Seed only a new local profile. Publishing with link() never replaces a
// profile already saved on the device, including a concurrent first save.
static BOOL sc_profile_seed_bundled(id value) {
    NSString *name=sc_profile_valid_name(value);
    if (!name) return NO;
    name=name.precomposedStringWithCanonicalMapping;
    if (!sc_profile_valid_name(name)) return NO;
    NSString *path=sc_profile_path();
    struct stat existing;
    if (lstat(path.fileSystemRepresentation,&existing)==0 || errno!=ENOENT) return NO;
    NSDictionary *profile=@{@"version":@1,@"kind":@"local",
        @"local_instance_uuid":NSUUID.UUID.UUIDString.lowercaseString,@"display_name":name};
    NSData *data=[NSJSONSerialization dataWithJSONObject:profile options:0 error:NULL];
    if (!data || data.length>4096) return NO;
    NSString *parent=path.stringByDeletingLastPathComponent;
    if (![NSFileManager.defaultManager createDirectoryAtPath:parent withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions:@0700} error:NULL]) return NO;
    NSString *temporary=[parent stringByAppendingPathComponent:
        [@".initial-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    int fd=open(temporary.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
    if (fd<0) return NO;
    BOOL ready=YES;size_t written=0;
    while (written<data.length) {
        ssize_t count=write(fd,(const unsigned char *)data.bytes+written,data.length-written);
        if (count<0 && errno==EINTR) continue;
        if (count<=0) {ready=NO;break;}
        written+=(size_t)count;
    }
    if (ready && fsync(fd)!=0) ready=NO;
    if (close(fd)!=0) ready=NO;
    BOOL published=ready && link(temporary.fileSystemRepresentation,path.fileSystemRepresentation)==0;
    unlink(temporary.fileSystemRepresentation);
    return published;
}
// Only the main-thread owner stages/publishes this process-lifetime history.
// Rollback removes its exact unpublished object, never a later owner's entry.
static void sc_profile_discard_name(NSMutableData *bytes, uintptr_t pointer) {
    if (!bytes || (pointer && atomic_load_explicit(&sc_local_name, memory_order_acquire) == pointer)) return;
    NSUInteger index = [sc_local_name_lifetime indexOfObjectIdenticalTo:bytes];
    if (sc_local_name_lifetime && index != NSNotFound) [sc_local_name_lifetime removeObjectAtIndex:index];
}
static NSMutableData *sc_profile_stage_name(NSString *name, uintptr_t *pointer) {
    if (pointer) *pointer = 0;
    if (!pointer || !NSThread.isMainThread || sc_local_name_lifetime.count >= 128) return nil;
    NSMutableData *bytes = nil; uintptr_t address = 0;
    @try {
        bytes = [[name dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        if (!bytes) return nil;
        uint8_t zero = 0; [bytes appendBytes:&zero length:1];
        address = (uintptr_t)bytes.bytes;
        if (!address) return nil;
        if (!sc_local_name_lifetime) sc_local_name_lifetime = [NSMutableArray new];
        if (!sc_local_name_lifetime) return nil;
        if (sc_local_name_lifetime.count >= 128) return nil;
        [sc_local_name_lifetime addObject:bytes];
        *pointer = address;
        return bytes;
    } @catch (__unused NSException *exception) {
        sc_profile_discard_name(bytes, address);
        return nil;
    }
}
static BOOL sc_profile_publish(NSString *name) {
    uintptr_t pointer = 0;
    NSMutableData *bytes = sc_profile_stage_name(name, &pointer);
    if (!bytes) return NO;
    atomic_store_explicit(&sc_local_name, pointer, memory_order_release);
    return YES;
}
static BOOL sc_profile_save_in_progress;
static BOOL sc_profile_save(NSString *value) {
    if (!NSThread.isMainThread || sc_profile_save_in_progress) return NO;
    sc_profile_save_in_progress = YES;
    NSMutableData *staged = nil; uintptr_t pointer = 0; BOOL published = NO;
    @try {
        NSString *name = sc_profile_valid_name(value);
        if (!name || sc_local_name_lifetime.count >= 128) return NO;
        __attribute__((objc_precise_lifetime)) NSString *path = sc_profile_path();
        NSDictionary *old = sc_profile_load();
        NSFileManager *manager = NSFileManager.defaultManager;
        if ([manager fileExistsAtPath:path] && !old) return NO;
        NSDictionary *profile = @{@"version":@1, @"kind":@"local", @"local_instance_uuid":old[@"local_instance_uuid"] ?: NSUUID.UUID.UUIDString.lowercaseString, @"display_name":name};
        NSData *data = [NSJSONSerialization dataWithJSONObject:profile options:0 error:NULL];
        if (!data) return NO;
        NSString *parent = path.stringByDeletingLastPathComponent;
        NSDictionary *attributes = @{NSFilePosixPermissions:@0700};
        const char *filesystemPath = path.fileSystemRepresentation;
        if (!filesystemPath) return NO;
        staged = sc_profile_stage_name(name, &pointer);
        if (!staged) return NO;
        if (![manager createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:attributes error:NULL] ||
            ![data writeToFile:path options:NSDataWritingAtomic error:NULL]) return NO;
        // No new storage/getter is needed after the successful disk commit.
        atomic_store_explicit(&sc_local_name, pointer, memory_order_release);
        published = YES;
        (void)chmod(filesystemPath, 0600); // Permission failures remain best effort.
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    } @finally {
        if (!published) sc_profile_discard_name(staged, pointer);
        sc_profile_save_in_progress = NO;
    }
}

static BOOL sc_profile_read(uintptr_t address,void *out,size_t length) {
    vm_size_t size=0;
    return vm_read_overwrite(mach_task_self(),(vm_address_t)address,(vm_size_t)length,(vm_address_t)out,&size)==KERN_SUCCESS && size==length;
}
static const char *sc_profile_getter(void *service) {
    (void)service;return (const char *)atomic_load_explicit(&sc_local_name,memory_order_acquire);
}
static void sc_profile_try_adapter(void) {
    if (sc_profile_adapter_installed || !atomic_load(&sc_local_name))return;
    const struct mach_header_64 *h=(const void *)_dyld_get_image_header(0);
    if (!h || h->magic!=MH_MAGIC_64 || h->cputype!=CPU_TYPE_ARM64)return;
    const uint8_t expectedUUID[16]={0x7e,0xb2,0x54,0x78,0xee,0xf2,0x3a,0x1d,0x94,0x69,0xbf,0xa4,0xa6,0xcb,0x31,0x76};
    BOOL uuidOK=NO;const uint8_t *p=(const uint8_t *)(h+1),*end=p+h->sizeofcmds;
    for(uint32_t i=0;i<h->ncmds;i++){if(p+8>end)return;const struct load_command *c=(const void *)p;if(c->cmdsize<8 || p+c->cmdsize>end)return;if(c->cmd==LC_UUID && c->cmdsize==sizeof(struct uuid_command))uuidOK=memcmp(((const struct uuid_command *)c)->uuid,expectedUUID,16)==0;p+=c->cmdsize;}
    if(!uuidOK)return;
    uintptr_t base=(uintptr_t)h;uint8_t b[12];
    const uint8_t localInit[12]={0x1f,0xa8,0x0,0xb9,0x20,0x0,0x80,0x52,0xc0,0x3,0x5f,0xd6};
    const uint8_t getter0[12]={0xe8,0x3,0x0,0xaa,0x0,0xc0,0x0,0x91,0x8,0xfd,0xc0,0x39};
    const uint8_t getter38[12]={0xe8,0x3,0x0,0xaa,0x0,0xc0,0x0,0x91,0x8,0xfd,0xc0,0x39};
    const uint8_t offline[4]={0x1f,0x20,0x3,0xd5};
    const uint8_t boundary[12]={0xe0,0x3,0x13,0xaa,0xd4,0x74,0x40,0x94,0xe8,0xff,0xff,0x17};
    if(!sc_profile_read(base+0x12d1dec,b,12)||memcmp(b,boundary,12))return;
    if(!sc_profile_read(base+0x12d44a8,b,12)||memcmp(b,localInit,12)||!sc_profile_read(base+0x12db530,b,12)||memcmp(b,getter0,12)||!sc_profile_read(base+0x12db588,b,12)||memcmp(b,getter38,12)||!sc_profile_read(base+0x12642b0,b,4)||memcmp(b,offline,4))return;
    uintptr_t service=base+0x29fa2f8, original=base+0x28ee000, observed=0;
    uintptr_t *table=sc_profile_shadow;
    if(!table){
    table=calloc(54,sizeof(uintptr_t));if(!table)return;
    if(!sc_profile_read(original-16,table,54*sizeof(uintptr_t)) || table[2]!=base+0x12db530 || table[2+7]!=base+0x12db588){free(table);return;}
    static const uintptr_t tableOffsets[54]={0x0,0x28ee218,0x12db530,0x12db5a4,0x12db5c0,0x12db5dc,0x12db5f0,0x12db4d8,0x12db54c,0x12db588,0x12db524,0x12db5f8,0x12db614,0x12dba50,0x12dba60,0x12d7464,0x12d44a8,0x12d7910,0x12d3fcc,0x12dbac0,0x12d19cc,0x12d9bb0,0x12db350,0x12d7920,0x12d8dd0,0x12db4d0,0x12dba70,0x12dba8c,0x12dbaa8,0x12dbab0,0x12d93f8,0x12d1458,0x12d1484,0x12d9f34,0x12d18a8,0x12dbac8,0x12d1460,0x12d1468,0x12d1470,0x12dbfb8,0x12d1478,0x12d5300,0x12d0f48,0x12d0f4c,0x12d0f60,0x12d7758,0x12d7778,0x12d3fc4,0x12db61c,0x12db6a0,0x12d7918,0x12dba48,0x12d9e94,0x12d1b74};
    for(size_t i=0;i<54;i++){uintptr_t expectedValue=tableOffsets[i] ? base+tableOffsets[i] : 0;if(table[i]!=expectedValue){free(table);return;}}
    table[2]=(uintptr_t)&sc_profile_getter;table[9]=(uintptr_t)&sc_profile_getter;
    sc_profile_shadow=table;atomic_store_explicit(&sc_profile_base,base,memory_order_release);
    }
    uint32_t sdkState=0;uint8_t constructed=0;
    if(!sc_profile_read(base+0x29fa230,&constructed,1) || !(constructed&1) || !sc_profile_read(service,&observed,sizeof observed)||observed!=original || !sc_profile_read(service+0xa8,&sdkState,4) || sdkState!=0)return;
    uintptr_t expected=original;
    if(!atomic_compare_exchange_strong_explicit((_Atomic(uintptr_t) *)service,&expected,(uintptr_t)(table+2),memory_order_release,memory_order_relaxed))return;
    // The singleton owns this one immutable shadow table for process lifetime; ABI RTTI/offset-to-top retained.
    atomic_store(&sc_profile_adapter_origin,2);sc_profile_adapter_installed=YES;SHIMLOG("local-profile presentation adapter installed");
}


// Exact callsite dispatch: contact aliases preserve up to seven integer arguments;
// existing UI aliases preserve x0/x1/x2 and pointer return.
// The ordinary C++ guard path preserves its one-argument void ABI; extra registers
// and return value are unused there. Only reviewed native UI callbacks import packs.
__attribute__((noinline)) static uintptr_t sc_profile_guard_release(uintptr_t a0, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4, uintptr_t a5, uintptr_t a6) {
    uintptr_t caller = (uintptr_t)__builtin_return_address(0), result = 0;
    if (sc_contact_pick_if_callsite(a0, a1, a2, a3, a4, a5, a6, caller, &result)) return result;
    if (sc_ui_dlc_if_callsite(a0, a1, a2, caller, &result)) return result;
    uint64_t *guard = (uint64_t *)a0;
    if (sc_dlc_publish_if_callsite(guard, caller)) {
        SHIMLOG("dlc-native publication original=1 selected=%lu measured=%d consistent=%d",
            (unsigned long)sc_dlc_native_state.count, sc_dlc_native_state.catalog_measured,
            sc_dlc_native_state.catalog_consistent);
        return 0;
    }
    uintptr_t base=atomic_load_explicit(&sc_profile_base,memory_order_acquire);
    if(base && (uintptr_t)guard==base+0x29fa230 && caller==base+0x12d1df4 && sc_profile_shadow && atomic_load_explicit(&sc_local_name,memory_order_acquire)){
        uintptr_t original=base+0x28ee000;
        if(*(const uint32_t *)(base+0x29fa2f8+0xa8)==0 && atomic_compare_exchange_strong_explicit((_Atomic(uintptr_t) *)(base+0x29fa2f8),&original,(uintptr_t)(sc_profile_shadow+2),memory_order_release,memory_order_relaxed)){atomic_store(&sc_profile_adapter_origin,1);sc_profile_adapter_installed=YES;}
    }
    // Integration must skip this binding entirely if original resolution failed.
    sc_real_guard_release(guard);
    return 0;
}
static unsigned sc_profile_adapter_install_origin(void) {return atomic_load_explicit(&sc_profile_adapter_origin,memory_order_acquire);}
static BOOL sc_profile_is_validated_shadow(uintptr_t vptr) {
    uintptr_t publishedBase=atomic_load_explicit(&sc_profile_base,memory_order_acquire);
    return publishedBase && atomic_load_explicit(&sc_profile_adapter_installed,memory_order_acquire) && sc_profile_shadow && vptr==(uintptr_t)(sc_profile_shadow+2);
}
static void sc_profile_startup_prepare(void) {
    sc_real_guard_release=(void(*)(uint64_t *))dlsym(RTLD_DEFAULT,"__cxa_guard_release");
    sc_profile_seed_bundled(NSBundle.mainBundle.infoDictionary[@"SimsLocalDisplayName"]);
    NSDictionary *profile=sc_profile_load();if(profile)sc_profile_publish(profile[@"display_name"]);
    sc_profile_try_adapter(); // Prebuild immutable table even while service is not constructed.
}

static id sc_text_game_view(SCBackingView *backing) {
    if(!NSThread.isMainThread)return nil;
    NSWindow *window=sc_input_game_window(backing.window);
    if(window.contentView.uiview!=backing)return nil;
    if(!window || ![window respondsToSelector:@selector(textFieldHasFocus)] || !((BOOL(*)(id,SEL))objc_msgSend)(window,@selector(textFieldHasFocus)))return nil;
    id view=window.contentView;
    if (![view respondsToSelector:@selector(insertText:replacementRange:)])return nil;
    return view;
}
static NSString *sc_keyboard_special_text(NSUInteger hid) {
    unichar c=0;
    if(hid>=58 && hid<=69)c=(unichar)(0xf704+hid-58);
    else switch(hid){case 40:c=0x0d;break;case 41:c=0x1b;break;case 42:c=0x7f;break;case 43:c=9;break;case 74:c=0xf729;break;case 75:c=0xf72c;break;case 76:c=0xf728;break;case 77:c=0xf72b;break;case 78:c=0xf72d;break;case 79:c=0xf703;break;case 80:c=0xf702;break;case 81:c=0xf701;break;case 82:c=0xf700;break;case 88:c=3;break;default:break;}
    return c ? [NSString stringWithCharacters:&c length:1] : nil;
}
static BOOL sc_keyboard_nonprinting_code(NSUInteger code) {
    switch(code){case 53:case 51:case 117:case 123:case 124:case 115:case 119:case 116:case 121:case 122:case 120:case 99:case 118:case 96:case 97:case 98:case 100:case 101:case 109:case 103:case 111:return YES;default:return NO;}
}
static BOOL sc_text_printable(NSString *text) {
    if(!text.length)return NO;
    for(NSUInteger i=0;i<text.length;i++){unichar c=[text characterAtIndex:i];if(c<0x20 || c==0x7f || (c>=0xf700 && c<=0xf8ff))return NO;}
    return YES;
}
static void sc_text_insert(id view,NSString *text) {
    if(view && sc_text_printable(text))((void(*)(id,SEL,id,NSRange))objc_msgSend)(view,@selector(insertText:replacementRange:),text,NSMakeRange(NSNotFound,0));
}
@implementation NSView (SCInterpretText)
- (void)interpretKeyEvents:(NSArray<NSEvent *> *)events {
    // Called by actual Sims4Window only on focused keyDown; no extra raw key events here.
    if(![self respondsToSelector:@selector(insertText:replacementRange:)])return;
    for(NSEvent *event in events){
        if(event.type!=10 || (event.modifierFlags&((1UL<<18)|(1UL<<20))))continue;
        SEL command=NULL;
        switch(event.keyCode){case 36:case 76:command=@selector(insertNewline:);break;case 48:command=@selector(insertTab:);break;case 126:command=@selector(moveUp:);break;case 125:command=@selector(moveDown:);break;default:break;}
        if(command){if([self respondsToSelector:@selector(doCommandBySelector:)])((void(*)(id,SEL,SEL))objc_msgSend)(self,@selector(doCommandBySelector:),command);}
        else if(!sc_keyboard_nonprinting_code(event.keyCode))sc_text_insert(self,event.characters);
    }
}
@end

// Presence only: physical events continue through UIKit. Never install a GCKeyboard key handler.
#import <GameController/GCKeyboard.h>
// SCKeyboardContextState inlined here by prepare.py.
// Main-thread-only state. Also compiled verbatim by the host event-sequence tests.
#include <stdbool.h>
#include <stdint.h>
typedef struct {
    uintptr_t window;
    bool focused, suppressed, manual, hardware, eligible, wantsProxy, showsButton;
} SCKeyboardContextState;
static void sc_keyboard_context_step(SCKeyboardContextState *s, uintptr_t window,
                                    bool focused, bool active, bool modal, bool hardware) {
    if (s->window != window || !focused) { s->suppressed=false; s->manual=false; }
    if (s->hardware != hardware || !active || modal) s->manual=false;
    s->window=window; s->focused=focused; s->hardware=hardware;
    s->eligible=window && focused && active && !modal;
    s->wantsProxy=s->eligible && (s->manual || (!hardware && !s->suppressed));
    s->showsButton=s->eligible && !s->wantsProxy;
}
static void sc_keyboard_context_dismiss(SCKeyboardContextState *s) {
    if (s->focused) s->suppressed=true;
    s->manual=false; s->wantsProxy=false; s->showsButton=s->eligible;
}
static void sc_keyboard_context_request(SCKeyboardContextState *s) {
    if (!s->eligible) return;
    s->manual=true; s->suppressed=false; s->wantsProxy=true; s->showsButton=false;
}

static void sc_keyboard_context_field_tap(SCKeyboardContextState *s) {
    s->suppressed=false; // Called only after an accepted game tap leaves real text focus.
}

@class SCKeyboardProfileControls;
@interface SCSoftwareKeyboard : UIView <UIKeyInput,UITextInputTraits>
@property(nonatomic,weak)SCBackingView *backing;
@property(nonatomic,strong)UIView *accessory;
@end
static BOOL sc_keyboard_can_insert(SCBackingView *backing);
@implementation SCSoftwareKeyboard
- (BOOL)canBecomeFirstResponder{return sc_keyboard_can_insert(self.backing);}
- (BOOL)hasText{return YES;}
- (UIView *)inputAccessoryView{return self.accessory;}
- (UITextAutocorrectionType)autocorrectionType{return UITextAutocorrectionTypeNo;}
- (UITextAutocapitalizationType)autocapitalizationType{return UITextAutocapitalizationTypeNone;}
- (UITextSpellCheckingType)spellCheckingType{return UITextSpellCheckingTypeNo;}
- (void)insertText:(NSString *)text {
    if(!sc_keyboard_can_insert(self.backing))return;
    id target=sc_text_game_view(self.backing);if(!target)return;
    if([text isEqualToString:@"\n"]){if([target respondsToSelector:@selector(doCommandBySelector:)])((void(*)(id,SEL,SEL))objc_msgSend)(target,@selector(doCommandBySelector:),@selector(insertNewline:));return;}
    sc_text_insert(target,text);
}
- (void)deleteBackward {
    if(!sc_keyboard_can_insert(self.backing))return;
    SCInputState *state=sc_input_backing_state(self.backing);NSTimeInterval t=NSProcessInfo.processInfo.systemUptime;
    sc_input_key(state,YES,42,0,@"\177",@"\177",t);sc_input_key(state,NO,42,0,@"\177",@"\177",t);
}
@end
@interface SCKeyboardProfileControls : NSObject {
    SCKeyboardContextState _context;
}
@property(nonatomic,weak)SCBackingView *backing;
@property(nonatomic,strong)SCSoftwareKeyboard *keyboard;
@property(nonatomic,strong)UIButton *button;
@property(nonatomic,strong)NSTimer *timer;
@property(nonatomic,weak)UIScene *pollingScene;
@property(nonatomic,strong)NSMutableArray *observers;
@property(nonatomic)NSUInteger attempts;
@property(nonatomic)BOOL asked, hadProxy, reconciling, suspended, sceneSuspended;
@property(nonatomic)NSUInteger proxyGeneration, transitionLines;
@property(nonatomic)uintptr_t tapIdentity;
@property(nonatomic)CGPoint tapStart;
@property(nonatomic)NSTimeInterval tapTime;
@property(nonatomic)BOOL tapMoved;
- (void)reconcile;
- (void)primaryTouch:(UITouch *)touch type:(NSUInteger)type accepted:(BOOL)accepted;
- (void)primarySample:(uintptr_t)identity point:(CGPoint)p timestamp:(NSTimeInterval)timestamp phase:(NSInteger)phase type:(NSUInteger)type accepted:(BOOL)accepted;
- (void)start;
- (void)refreshPolling;
- (void)updatePollingTimer;
- (BOOL)allowsInput;
@end
@implementation SCKeyboardProfileControls
- (UIViewController *)presenter {
    UIViewController *p=self.backing.window.rootViewController;while(p.presentedViewController)p=p.presentedViewController;return p;
}
- (BOOL)active {
    UIWindow *w=self.backing.window;
    return w && w.isKeyWindow && !w.hidden && !self.suspended && !self.sceneSuspended && UIApplication.sharedApplication.applicationState==UIApplicationStateActive && (!w.windowScene || w.windowScene.activationState==UISceneActivationStateForegroundActive);
}
- (BOOL)modal {
    UIViewController *root=self.backing.window.rootViewController;
    return root.presentedViewController!=nil || root.isBeingPresented || root.isBeingDismissed;
}
- (BOOL)hardware { return GCKeyboard.coalescedKeyboard!=nil; }
- (BOOL)allowsInput {
    return NSThread.isMainThread && [self active] && ![self modal] && sc_text_game_view(self.backing)!=nil;
}
- (void)cancelInput {sc_input_cancel(sc_input_backing_state(self.backing));}
- (void)stopProxy {
    BOOL owned=self.keyboard.isFirstResponder;if(self.hadProxy || owned)self.proxyGeneration++;self.hadProxy=NO;
    [self.keyboard resignFirstResponder];
    if(owned && [self active] && ![self modal])[self.backing becomeFirstResponder];
}
- (void)closeKeyboard {
    sc_keyboard_context_dismiss(&_context);[self stopProxy];[self reconcile];
}
- (void)makeKeyboard {
    if(self.keyboard)return;
    self.keyboard=[[SCSoftwareKeyboard alloc]initWithFrame:CGRectMake(0,0,1,1)];self.keyboard.backing=self.backing;[self.backing addSubview:self.keyboard];
    UIToolbar *tools=[[UIToolbar alloc]initWithFrame:CGRectMake(0,0,320,44)];
    tools.items=@[[[UIBarButtonItem alloc]initWithTitle:@"Inhalte …" style:UIBarButtonItemStylePlain target:self action:@selector(showContentGuide)],[[UIBarButtonItem alloc]initWithTitle:@"Profil …" style:UIBarButtonItemStylePlain target:self action:@selector(showProfile)],[[UIBarButtonItem alloc]initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],[[UIBarButtonItem alloc]initWithTitle:@"Fertig" style:UIBarButtonItemStyleDone target:self action:@selector(closeKeyboard)]];
    self.keyboard.accessory=tools;
}
- (void)showKeyboard {
    [self reconcile];if(!_context.eligible)return;
    sc_keyboard_context_request(&_context);[self reconcile];
}
- (void)reconcile {
    if(!NSThread.isMainThread || self.reconciling)return;
    self.reconciling=YES;
    SCKeyboardContextState before=_context;BOOL proxyBefore=self.keyboard.isFirstResponder;
    NSWindow *game=sc_input_game_window(self.backing.window);
    BOOL active=[self active],modal=[self modal];
    uintptr_t window=(uintptr_t)(__bridge void *)game;
    // Native focus is queried only on the foreground main thread, never while
    // a native modal owns input. Preserve the same session across suspension.
    BOOL focused=active && !modal ? (game.contentView.uiview==self.backing && sc_text_game_view(self.backing)!=nil) : (_context.window==window && _context.focused);
    sc_keyboard_context_step(&_context,window,focused,active,modal,[self hardware]);
    // A responder taken away by the user/system is not automatically stolen back.
    // Native modals/background suspend input without erasing the text-focus session.
    if(self.hadProxy && !self.keyboard.isFirstResponder && _context.eligible)sc_keyboard_context_dismiss(&_context);
    if(!_context.wantsProxy)[self stopProxy];
    else if(!self.keyboard.isFirstResponder){
        [self cancelInput];[self makeKeyboard];
        self.proxyGeneration++;self.hadProxy=[self.keyboard becomeFirstResponder];
        if(!self.hadProxy)sc_keyboard_context_dismiss(&_context); // No repeated responder attempts.
    }
    self.button.hidden=!_context.showsButton;
    if(self.transitionLines<64 && (before.window!=_context.window || before.focused!=_context.focused || before.hardware!=_context.hardware || before.eligible!=_context.eligible || before.suppressed!=_context.suppressed || proxyBefore!=self.keyboard.isFirstResponder || before.showsButton!=_context.showsButton)){
        self.transitionLines++;SHIMLOG("keyboard-context transition=%lu focus=%d hardware=%d eligible=%d proxy=%d button=%d suppressed=%d",(unsigned long)self.transitionLines,_context.focused,_context.hardware,_context.eligible,self.keyboard.isFirstResponder,_context.showsButton,_context.suppressed);
    }
    self.reconciling=NO;
}
- (void)primaryTouch:(UITouch *)touch type:(NSUInteger)type accepted:(BOOL)accepted {
    [self primarySample:(uintptr_t)(__bridge void *)touch point:[touch locationInView:self.backing] timestamp:touch.timestamp phase:touch.phase type:type accepted:accepted];
}
- (void)primarySample:(uintptr_t)identity point:(CGPoint)p timestamp:(NSTimeInterval)timestamp phase:(NSInteger)phase type:(NSUInteger)type accepted:(BOOL)accepted {
    if(type==1 && accepted){self.tapIdentity=identity;self.tapStart=p;self.tapTime=timestamp;self.tapMoved=NO;return;}
    if(self.tapIdentity!=identity)return;
    CGFloat dx=p.x-self.tapStart.x,dy=p.y-self.tapStart.y;
    if(dx*dx+dy*dy>100)self.tapMoved=YES;
    if(type!=2)return;
    BOOL deliberate=accepted && !self.tapMoved && phase==UITouchPhaseEnded && timestamp-self.tapTime<=0.6;self.tapIdentity=0;
    if(!deliberate)return;
    __weak typeof(self) weakSelf=self;dispatch_async(dispatch_get_main_queue(), ^{
        SCKeyboardProfileControls *c=weakSelf;if(![c allowsInput])return;
        // A completed game field tap is new user intent, even if the native
        // boolean remained true between two text fields or after Done.
        sc_keyboard_context_field_tap(&c->_context);[c reconcile];
    });
}
- (void)keyboardHidden {
    // Ignore stale hide notifications caused by our own responder changes or native UI.
    // When UIKit hides the keyboard while retaining the proxy, honor that dismissal.
    if(self.hadProxy && self.keyboard.isFirstResponder && [self allowsInput] && ![self hardware]){
        sc_keyboard_context_dismiss(&_context);[self stopProxy];[self reconcile];
    }
}
- (void)showContentGuide {
    if(![self active]||[self modal])return;
    UIViewController *presenter=[self presenter];
    if(!presenter||!presenter.view.window||presenter.isBeingPresented||presenter.isBeingDismissed||presenter.presentedViewController)return;
    sc_keyboard_context_dismiss(&_context);[self stopProxy];[self cancelInput];self.button.hidden=YES;
    PortContentGuidePresent(presenter,sc_port_guide_embedded());
}
- (void)showProfile {
    if(![self active] || [self modal])return;
    UIViewController *presenter=[self presenter];
    if(!presenter || !presenter.view.window || presenter.isBeingPresented || presenter.isBeingDismissed || presenter.presentedViewController)return;
    sc_keyboard_context_dismiss(&_context);[self stopProxy];[self cancelInput];self.button.hidden=YES;
    NSDictionary *old=sc_profile_load();
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"Profil" message:@"Name wird beim nächsten Spielstart übernommen. Später: im Textfeld die Tastatur öffnen und „Profil …“ wählen, oder die Tastaturtaste gedrückt halten." preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *field){field.placeholder=@"Name";field.text=old[@"display_name"];field.autocapitalizationType=UITextAutocapitalizationTypeWords;field.autocorrectionType=UITextAutocorrectionTypeNo;}];
    __weak typeof(self) weakSelf=self;
    __weak UIAlertController *weakAlert=a;
    __weak UIViewController *weakPresenter=presenter;
    [a addAction:[UIAlertAction actionWithTitle:@"Abbrechen" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Speichern" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action){
        UIAlertController *profileAlert=weakAlert;if(!profileAlert)return;
        if(sc_profile_save(profileAlert.textFields.firstObject.text)){sc_profile_try_adapter();return;}
        void (^presentError)(void)=^{
            SCKeyboardProfileControls *controls=weakSelf;UIViewController *owner=weakPresenter;
            if(!controls || ![controls active] || !owner || !owner.view.window || owner.isBeingPresented || owner.isBeingDismissed || owner.presentedViewController || [controls presenter]!=owner)return;
            UIAlertController *error=[UIAlertController alertControllerWithTitle:@"Name nicht gespeichert" message:@"Bitte verwende 1–40 Zeichen ohne Steuerzeichen. Falls das Speichern weiterhin fehlschlägt, starte das Spiel neu." preferredStyle:UIAlertControllerStyleAlert];
            [error addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [owner presentViewController:error animated:YES completion:nil];
        };
        UIViewController *owner=weakPresenter;
        // Never present on the action's own alert: UIKit dismisses it after the
        // selection. Explicit completion hands off only this known presentation.
        if(owner && owner.presentedViewController==profileAlert && profileAlert.presentingViewController==owner)
            [profileAlert dismissViewControllerAnimated:YES completion:presentError];
        else if(!profileAlert.presentingViewController)presentError();
    }]];[presenter presentViewController:a animated:YES completion:nil];
}
- (BOOL)profileAccessibilityAction:(UIAccessibilityCustomAction *)action {(void)action;[self showProfile];return YES;}
- (void)updatePollingTimer {
    if(!NSThread.isMainThread)return;
    // Keep polling through native modals: their dismissal has no native focus
    // notification. App/scene/key-window loss needs no polling to resume.
    if(![self active]){[self.timer invalidate];self.timer=nil;return;}
    if(self.timer)return;
    __weak typeof(self) weakSelf=self;
    self.timer=[NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(__unused NSTimer *timer){[weakSelf tick];}];
    self.timer.tolerance=0.01; // Preserve the nominal 100 ms focus interval.
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)refreshPolling {
    UIScene *scene=self.backing.window.windowScene;
    // A view may attach to an already-active different scene without a new
    // activation notification. Do not carry the previous scene's suspension.
    if(self.pollingScene!=scene){self.pollingScene=scene;self.sceneSuspended=NO;}
    [self updatePollingTimer];
    [self reconcile]; // Lifecycle changes update proxy ownership immediately.
}
- (void)tick {
    if(![self active]){[self refreshPolling];return;}
    [self reconcile];if(![self active]){[self updatePollingTimer];return;}
    // Profile disk reads/adapter retries stay at one-second cadence, separately from focus updates.
    if((self.attempts++%10)!=0)return;
    if(!atomic_load(&sc_local_name)){NSDictionary *p=sc_profile_load();if(p)sc_profile_publish(p[@"display_name"]);}
    if(self.attempts<=1200 && !sc_profile_adapter_installed)sc_profile_try_adapter();
    if(!self.asked && [self active] && [self presenter] && ![self modal]){self.asked=YES;if(!sc_profile_load())[self showProfile];}
}
- (void)start {
    if(self.observers){[self refreshPolling];return;}
    __weak typeof(self) weakSelf=self;
    self.observers=[NSMutableArray new];NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
    for(NSString *name in @[GCKeyboardDidConnectNotification,GCKeyboardDidDisconnectNotification,UIApplicationDidBecomeActiveNotification,UIApplicationWillResignActiveNotification,UIApplicationDidEnterBackgroundNotification,UIWindowDidBecomeKeyNotification,UIWindowDidResignKeyNotification,UIWindowDidBecomeVisibleNotification,UIWindowDidBecomeHiddenNotification,UISceneDidActivateNotification,UISceneWillDeactivateNotification]){
        id token=[center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note){
            SCKeyboardProfileControls *c=weakSelf;if(!c)return;
            BOOL windowEvent=[note.name isEqual:UIWindowDidBecomeKeyNotification] || [note.name isEqual:UIWindowDidResignKeyNotification] || [note.name isEqual:UIWindowDidBecomeVisibleNotification] || [note.name isEqual:UIWindowDidBecomeHiddenNotification];
            BOOL sceneEvent=[note.name isEqual:UISceneDidActivateNotification] || [note.name isEqual:UISceneWillDeactivateNotification];
            if((windowEvent && note.object!=c.backing.window) || (sceneEvent && note.object!=c.backing.window.windowScene))return;
            if([note.name isEqual:UIApplicationWillResignActiveNotification] || [note.name isEqual:UIApplicationDidEnterBackgroundNotification])c.suspended=YES;
            else if([note.name isEqual:UIApplicationDidBecomeActiveNotification])c.suspended=NO;
            if(sceneEvent){c.pollingScene=c.backing.window.windowScene;c.sceneSuspended=[note.name isEqual:UISceneWillDeactivateNotification];}
            [c refreshPolling];
        }];[self.observers addObject:token];
    }
    id token=[center addObserverForName:UIKeyboardWillHideNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note){
        // Defer until responder/modal/hardware ownership has settled.
        SCKeyboardProfileControls *c=weakSelf;NSUInteger generation=c.proxyGeneration;
        BOOL owned=c.hadProxy && c.keyboard.isFirstResponder;
        dispatch_async(dispatch_get_main_queue(), ^{SCKeyboardProfileControls *current=weakSelf;if(owned && current.proxyGeneration==generation)[current keyboardHidden];});
    }];[self.observers addObject:token];
    [self refreshPolling];
}
- (void)dealloc {[_timer invalidate];for(id token in _observers)[NSNotificationCenter.defaultCenter removeObserver:token];}
@end
static BOOL sc_keyboard_can_insert(SCBackingView *backing) {
    SCKeyboardProfileControls *c=objc_getAssociatedObject(backing,@selector(sc_keyboard_profile_attach));return [c allowsInput];
}
static void sc_keyboard_profile_attach(SCBackingView *backing) {
    if(!NSThread.isMainThread || !backing.window || sc_input_game_window(backing.window).contentView.uiview!=backing)return;
    SCKeyboardProfileControls *existing=objc_getAssociatedObject(backing,@selector(sc_keyboard_profile_attach));
    // Reattachment can happen after the new window was already made key.
    // Existing hot input callbacks do not add extra reconciles while polling.
    if(existing){if(!existing.timer)[existing refreshPolling];return;}
    SCKeyboardProfileControls *c=[SCKeyboardProfileControls new];c.backing=backing;
    UIButton *button=[UIButton buttonWithType:UIButtonTypeSystem];button.hidden=YES;button.backgroundColor=UIColor.secondarySystemBackgroundColor;button.tintColor=UIColor.secondaryLabelColor;button.layer.cornerRadius=8;
    [button setImage:[UIImage systemImageNamed:@"keyboard"] forState:UIControlStateNormal];button.accessibilityLabel=@"Tastatur öffnen";button.accessibilityHint=@"Mit externer Tastatur gegebenenfalls „Tastatur einblenden“ im Systemmenü wählen. Gedrückt halten für Profil.";
    [button addTarget:c action:@selector(showKeyboard) forControlEvents:UIControlEventTouchUpInside];
    [button addTarget:c action:@selector(cancelInput) forControlEvents:UIControlEventTouchDown | UIControlEventMenuActionTriggered];
    __weak SCKeyboardProfileControls *weakControls=c;
    UIAction *profile=[UIAction actionWithTitle:@"Profil …" image:[UIImage systemImageNamed:@"person.crop.circle"] identifier:nil handler:^(__unused UIAction *action){[weakControls showProfile];}];
    UIAction *content=[UIAction actionWithTitle:@"Dateien & Inhalte …" image:[UIImage systemImageNamed:@"folder"] identifier:nil handler:^(__unused UIAction *action){[weakControls showContentGuide];}];
    button.menu=[UIMenu menuWithTitle:@"" children:@[profile,content]];button.showsMenuAsPrimaryAction=NO;
    button.translatesAutoresizingMaskIntoConstraints=NO;[backing addSubview:button];
    [NSLayoutConstraint activateConstraints:@[[button.topAnchor constraintEqualToAnchor:backing.safeAreaLayoutGuide.topAnchor constant:8],[button.trailingAnchor constraintEqualToAnchor:backing.safeAreaLayoutGuide.trailingAnchor constant:-8],[button.heightAnchor constraintEqualToConstant:44],[button.widthAnchor constraintEqualToConstant:44]]];c.button=button;
    button.accessibilityCustomActions=@[[[UIAccessibilityCustomAction alloc]initWithName:@"Profil bearbeiten" target:c selector:@selector(profileAccessibilityAction:)]];
    objc_setAssociatedObject(backing,@selector(sc_keyboard_profile_attach),c,OBJC_ASSOCIATION_RETAIN_NONATOMIC);[c start];
}
static BOOL sc_keyboard_proxy_active(SCBackingView *backing) {
    if(!NSThread.isMainThread)return NO;
    SCKeyboardProfileControls *c=objc_getAssociatedObject(backing,@selector(sc_keyboard_profile_attach));return c.keyboard.isFirstResponder;
}
// Existing focus/touch callbacks may restore hardware input, but must not dismiss
// the software proxy or take first responder from a native modal.
static void sc_keyboard_restore_backing(SCBackingView *backing) {
    if(!NSThread.isMainThread || !backing.window.isKeyWindow || UIApplication.sharedApplication.applicationState!=UIApplicationStateActive || backing.window.rootViewController.presentedViewController)return;
    if(backing.window.windowScene && backing.window.windowScene.activationState!=UISceneActivationStateForegroundActive)return;
    if(!sc_keyboard_proxy_active(backing))[backing becomeFirstResponder];
}

static void sc_keyboard_game_primary_touch(SCBackingView *backing,UITouch *touch,NSUInteger type,BOOL accepted) {
    if(!NSThread.isMainThread)return;
    SCKeyboardProfileControls *c=objc_getAssociatedObject(backing,@selector(sc_keyboard_profile_attach));[c primaryTouch:touch type:type accepted:accepted];
}


static void sc_keyboard_game_primary_sample(SCBackingView *backing,uintptr_t identity,CGPoint point,NSTimeInterval timestamp,NSInteger phase,NSUInteger type,BOOL accepted) {
    if(!NSThread.isMainThread)return;
    SCKeyboardProfileControls *c=objc_getAssociatedObject(backing,@selector(sc_keyboard_profile_attach));[c primarySample:identity point:point timestamp:timestamp phase:phase type:type accepted:accepted];
}

// Same translation unit: after NSWindow, sc_safe_read/sc_main_uuid_ok and
// SCContactPickAPI.h. Source owns sc_contact_pick_changed() (main-async only).
#ifndef SC_PICK_PROVENANCE_H
#define SC_PICK_PROVENANCE_H
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <math.h>
typedef struct {
    uintptr_t scene,service,cameraObject,cameraManager,activeCamera;
} SCPickIdentities;
typedef struct {
    uint64_t generation,epoch;
    SCPickIdentities identities;
    int32_t x,y;
    float pose[16];
    bool valid;
} SCPickRequest;
typedef struct {
    uint64_t generation,epoch;
    SCPickIdentities identities;
    unsigned slot,headAfter;
    unsigned char result[80];
    float pose[16];
    bool valid;
} SCPickCommit;
static bool sc_pick_ids_equal(SCPickIdentities a,SCPickIdentities b) {
    return a.scene==b.scene&&a.service==b.service&&a.cameraObject==b.cameraObject&&
        a.cameraManager==b.cameraManager&&a.activeCamera==b.activeCamera;
}
// Event hover and idle polling quantize the same captured physical origin at
// different stages. The native input queue coalesces either exact pixel pair.
// Keep complete pairs: never mix axes or admit a nearby/old cursor position.
static bool sc_pick_origin_xy_matches(int32_t x,int32_t y,
    int32_t pollX,int32_t pollY,int32_t eventX,int32_t eventY) {
    return (x==pollX&&y==pollY)||(x==eventX&&y==eventY);
}
static bool sc_pick_pose_finite(const float pose[16]) {
    for(unsigned i=0;i<16;i++)if(!isfinite(pose[i]))return false;
    return true;
}
// Exact original commit loop: state8 skips; state7 copies; final copied7 wins.
// No head-minus-one guess and no uniqueness restriction on equal payloads.
static SCPickCommit sc_pick_plan(unsigned head,const uint32_t states[4],
    const unsigned char results[4][80],const float poses[4][16],
    const SCPickRequest requests[4],uint64_t generation,SCPickIdentities ids) {
    SCPickCommit out={0};
    if(head>=4||!generation)return out;
    unsigned cursor=head,last=4,count=0;
    while(count<4&&(states[cursor]==7||states[cursor]==8)) {
        if(states[cursor]==7)last=cursor;
        cursor=(cursor+1)&3;count++;
    }
    // A native ring of four completed entries would not have a terminating
    // slot after four clears until returning to the first (which is now0).
    if(last==4)return out;
    SCPickRequest req=requests[last];
    int32_t xy[2];memcpy(xy,results[last],sizeof xy);
    if(!req.valid||req.generation!=generation||!sc_pick_ids_equal(req.identities,ids)||
       req.x!=xy[0]||req.y!=xy[1]||!sc_pick_pose_finite(poses[last])||
       memcmp(req.pose,poses[last],sizeof req.pose))return out;
    out.valid=true;out.generation=generation;out.epoch=req.epoch;
    out.identities=ids;out.slot=last;out.headAfter=cursor;
    memcpy(out.result,results[last],sizeof out.result);
    memcpy(out.pose,poses[last],sizeof out.pose);
    return out;
}
static bool sc_pick_commit_matches(const SCPickCommit *p,uint64_t generation,
    SCPickIdentities ids,unsigned head,const unsigned char result[80],const SCPickRequest *request) {
    return p->valid&&p->generation==generation&&sc_pick_ids_equal(p->identities,ids)&&
        p->headAfter==head&&!memcmp(p->result,result,80)&&request->valid&&
        request->generation==generation&&request->epoch==p->epoch&&
        sc_pick_ids_equal(request->identities,ids)&&!memcmp(request->pose,p->pose,sizeof p->pose);
}
#endif

typedef struct { uintptr_t offset; size_t size; const unsigned char *bytes; } SCPickCodeGuard;
static const unsigned char sc_pick_guard_2238cb4[]={0x08,0x1e,0x80,0x52,0x09,0xe8,0x44,0xb9,0x28,0x01,0xa8,0x9b,0x09,0x39,0x41,0xb9,0x3f,0x05,0x00,0x71,0xc1,0x07,0x00,0x54,0xfc,0x6f,0xba,0xa9,0xfa,0x67,0x01,0xa9,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9,0xf4,0x4f,0x04,0xa9,0xfd,0x7b,0x05,0xa9,0xfd,0x43,0x01,0x91,0xff,0x43,0x1e,0xd1,0x14,0x81,0x04,0x91,0x88,0x92,0x43,0x39,0x88,0x05,0x00,0x37,0xf3,0x03,0x00,0xaa,0x08,0xc0,0x41,0x39,0x1f,0x05,0x00,0x71,0xe1,0x00,0x00,0x54,0x68,0x86,0x40,0xf9,0xa8,0x00,0x00,0xb4,0x88,0x5a,0x40,0xf9,0x1f,0x01,0x00,0xf1,0xfb,0x07,0x9f,0x1a,0x02,0x00,0x00,0x14,0x1b,0x00,0x80,0x52,0xc8,0x5e,0x00,0x90,0x08,0x21,0x3b,0x91,0x15,0x01,0x40,0xf9,0xe0,0x03,0x15,0xaa,0xa1,0x80,0x83,0x52,0xc1,0x06,0xb2,0x72,0x7c,0x88,0xe1,0x97,0x20,0x03,0x00,0xb4,0xf7,0x03,0x00,0xaa,0x7b,0x01,0x00,0x34,0xe0,0x03,0x15,0xaa,0x61,0x8a,0x8a,0x52,0x81,0xdc,0xad,0x72,0x8a,0x88,0xe1,0x97,0x40,0x02,0x00,0xb4,0x00,0x00,0x40,0xf9,0x01,0x00,0x80,0x52,0x24,0xc8,0xe1,0x97,0xf5,0x03,0x00,0xaa,0x08,0x00,0x00,0x14,0x60,0xea,0x44,0xb9,0x39,0xcd,0xff,0x97,0xe1,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x6a,0x88,0xe1,0x97,0xe0,0x00,0x00,0xb4,0x15,0x00,0x40,0xf9,0xb5,0x00,0x00,0xb4,0xf6,0x38,0xe1,0x97,0xf6,0x03,0x00,0xaa,0x76,0xbe,0x85,0x97,0x20,0x01,0x00,0x35,0xff,0x43,0x1e,0x91,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xfa,0x67,0x41,0xa9,0xfc,0x6f,0xc6,0xa8,0xc0,0x03,0x5f,0xd6,0xf8,0x03,0x13,0xaa,0x00,0x0f,0xc5,0x3c,0xf9,0x03,0x18,0xaa,0x21,0x0f,0xdf,0x3c,0x20,0xe4,0x20,0x4e,0x08,0x00,0x80,0x12,0x01,0x1c,0xa0,0x4e,0x01,0x1d,0x1c,0x4e,0x21,0x40,0x01,0x6e,0x20,0x1c,0x20,0x0e,0x01,0x08,0xa0,0x0e,0x20,0x1c,0x20,0x0e,0x08,0x00,0x66,0x9e,0x1f,0x05,0x00,0xb1,0x01,0x0e,0x00,0x54,0x18,0x00,0x80,0x52,0x19,0x00,0x80,0x52,0x9c,0x6a,0x44,0x29,0x68,0x0e,0x40,0xf9,0x00,0x0d,0xc0,0x3d,0x80,0x1e,0x80,0x3d,0x00,0x11,0xc0,0x3d,0x80,0x22,0x80,0x3d,0x00,0x15,0xc0,0x3d,0x80,0x26,0x80,0x3d,0x00,0x19,0xc0,0x3d,0x80,0x2a,0x80,0x3d,0xbf,0x83,0x18,0xf8,0xbf,0xff,0x36,0xa9,0xa1,0x63,0x02,0xd1,0xe0,0x03,0x16,0xaa,0x1d,0x44,0xe1,0x97,0xe0,0x03,0x16,0xaa,0x01,0x00,0x80,0x52,0xe2,0x03,0x15,0xaa,0x56,0x3d,0xe1,0x97,0xe1,0x02,0x40,0xf9,0xe0,0x03,0x16,0xaa,0xaf,0x3d,0xe1,0x97,0x61,0x0e,0x40,0xf9,0xe0,0x03,0x01,0x91,0x56,0x47,0xfe,0x97,0x00,0x10,0x2e,0x1e,0xe0,0x03,0x16,0xaa,0xe1,0x00,0x80,0x52,0x02,0x00,0x80,0x52,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0xd2,0x05,0x00,0x80,0x52,0xfe,0x47,0xe1,0x97,0x68,0x0e,0x40,0xf9,0x00,0x09,0x40,0xfd,0xe0,0x03,0x80,0x3d,0x60,0x1a,0xc0,0x3d,0x01,0xf8,0xa0,0x4e,0x82,0x66,0x01,0x4f,0x41,0xe4,0x21,0x6e,0x22,0x04,0x14,0x0e,0x21,0x1c,0x22,0x0e,0x28,0x00,0x66,0x9e,0x1f,0x05,0x00,0xb1,0x80,0x01,0x00,0x54,0xe1,0x2b,0xc0,0x3d,0x03,0xd4,0x21,0x4e,0xe2,0x07,0x52,0xad,0xe1,0x0f,0x01,0xad,0x00,0xd4,0x22,0x4e,0xe0,0x07,0x80,0x3d,0xe0,0x03,0x01,0x91,0xe1,0xc3,0x00,0x91,0xe2,0x83,0x00,0x91,0xe3,0x43,0x00,0x91,0x3f,0xb0,0xfe,0x97,0x00,0x10,0x26,0x1e,0xe1,0x03,0xc0,0x3d,0x00,0x08,0x21,0x1e,0x61,0xa2,0x40,0xbd,0x00,0x08,0x21,0x1e,0xe0,0x03,0x01,0x91,0x34,0xaf,0xfe,0x97,0x68,0x0e,0x40,0xf9,0x00,0x1d,0x40,0xbd,0x62,0x86,0x53,0x2d,0x00,0x08,0x21,0x1e,0x00,0x08,0x22,0x1e,0xe0,0x03,0x01,0x91,0x0e,0xb2,0xfe,0x97,0x88,0x03,0x19,0x0b,0x00,0x01,0x22,0x1e,0x48,0x03,0x18,0x0b,0x01,0x01,0x22,0x1e,0x21,0x40,0x21,0x1e,0x62,0x52,0x40,0xfd,0x20,0x04,0x0c,0x6e,0xe1,0x67,0x05,0x0f,0x21,0x40,0x61,0x1e,0x41,0xcc,0x20,0x0e,0xe0,0x03,0xc0,0x3d,0x00,0xdc,0x21,0x2e,0x01,0x04,0x04,0x4e,0x01,0x24,0x0c,0x6e,0xe1,0x0f,0x80,0x3d,0xe0,0x03,0x01,0x91,0xe1,0xc3,0x00,0x91,0x1b,0xb2,0xfe,0x97,0xe0,0x03,0x01,0x91,0x01,0x00,0x80,0x52,0x02,0x00,0x80,0xd2,0x96,0xb0,0xfe,0x97,0x61,0x16,0x40,0xf9,0x63,0x12,0x51,0x29,0xe2,0x03,0x01,0x91,0xe0,0x03,0x13,0xaa,0xe5,0x03,0x14,0xaa,0x06,0x00,0x80,0x52,0x95,0x72,0x11,0x94,0x48,0x00,0x80,0x52,0x88,0x1a,0x00,0xb9,0xa1,0x63,0x02,0xd1,0xe0,0x03,0x16,0xaa,0xdf,0x43,0xe1,0x97,0x5b,0x05,0x00,0x34,0xe0,0x03,0x13,0xaa,0xe1,0x03,0x14,0xaa,0x4e,0x00,0x00,0x94,0x31,0x00,0x00,0x14,0x7a,0x0e,0x40,0xf9,0x6b,0x38,0xe1,0x97,0xe1,0x03,0x01,0x91,0xa2,0x63,0x02,0xd1,0xe3,0xc3,0x00,0x91,0xd3,0x39,0xe1,0x97,0xe2,0x43,0x40,0xb9,0xa3,0x83,0x56,0xb8,0xe4,0x83,0x00,0x91,0xe5,0x43,0x00,0x91,0xe0,0x03,0x1a,0xaa,0xe1,0x03,0x19,0xaa,0xb3,0xb2,0xfe,0x97,0xf9,0x03,0x00,0xaa,0xe2,0x43,0x40,0xb9,0xa3,0x83,0x56,0xb8,0xa4,0x73,0x01,0xd1,0xa5,0x83,0x01,0xd1,0xe0,0x03,0x1a,0xaa,0xe1,0x03,0x18,0xaa,0xab,0xb2,0xfe,0x97,0x18,0x00,0x80,0x52,0xf9,0x03,0x00,0x34,0xf9,0x03,0x18,0xaa,0x60,0xef,0xff,0x34,0xe8,0x23,0x40,0xb9,0xa8,0x03,0xf8,0x37,0x09,0x00,0x80,0x52,0xea,0x43,0x40,0xb9,0x1f,0x01,0x0a,0x6b,0x4c,0x03,0x00,0x54,0xea,0x13,0x40,0xb9,0x0a,0x03,0xf8,0x37,0xa9,0x83,0x56,0xb8,0x5f,0x01,0x09,0x6b,0xe9,0xc7,0x9f,0x1a,0x14,0x00,0x00,0x14,0xc8,0x4a,0x42,0xb9,0x88,0xe2,0x00,0xb9,0xe0,0x03,0x15,0xaa,0xc8,0xaa,0xe1,0x97,0x68,0x7a,0x40,0xb9,0x88,0x00,0xf8,0x36,0x81,0x62,0x03,0x91,0xe0,0x03,0x16,0xaa,0xf1,0x4a,0xe1,0x97,0x28,0x00,0x80,0x52,0x88,0x92,0x03,0x39,0x68,0xea,0x44,0xb9,0x08,0x05,0x00,0x11,0x08,0x05,0x00,0x12,0x68,0xea,0x04,0xb9,0x46,0xff,0xff,0x17,0xf9,0x03,0x18,0xaa,0x5d,0xff,0xff,0x17,0x09,0x00,0x80,0x52,0xaa,0x43,0x5a,0xb8,0x6a,0x01,0xf8,0x37,0x0b,0x00,0x80,0x52,0xec,0x43,0x40,0xb9,0x5f,0x01,0x0c,0x6b,0x0c,0x01,0x00,0x54,0xac,0x03,0x5a,0xb8,0xcc,0x00,0xf8,0x37,0xab,0x83,0x56,0xb8,0x9f,0x01,0x0b,0x6b,0xeb,0xc7,0x9f,0x1a,0x02,0x00,0x00,0x14,0x0b,0x00,0x80,0x52,0x29,0x01,0x0b,0x2a,0x69,0xe9,0x07,0x36,0x59,0x01,0x08,0x4b,0xa8,0x03,0x5a,0xb8,0xe9,0x13,0x40,0xb9,0x18,0x01,0x09,0x4b,0x48,0xff,0xff,0x17};
static const unsigned char sc_pick_guard_2239534[]={0xfc,0x6f,0xba,0xa9,0xfa,0x67,0x01,0xa9,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9,0xf4,0x4f,0x04,0xa9,0xfd,0x7b,0x05,0xa9,0xfd,0x43,0x01,0x91,0xff,0x03,0x19,0xd1,0xf4,0x03,0x06,0xaa,0xfa,0x03,0x04,0xaa,0xf9,0x03,0x03,0xaa,0xf7,0x03,0x02,0xaa,0xf6,0x03,0x01,0xaa,0xf5,0x03,0x00,0xaa,0x08,0x2a,0x00,0xd0,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,0xa8,0x83,0x1a,0xf8,0xe5,0xaf,0x02,0xf9,0x1b,0x18,0xd0,0x97,0xf3,0x03,0x00,0xaa,0xfb,0x03,0x15,0xaa,0x68,0x0f,0x42,0xf8,0x18,0x29,0x40,0xf9,0xf8,0xab,0x02,0xf9,0xe0,0xc3,0x04,0x91,0xe1,0x03,0x17,0xaa,0x8f,0xf0,0xee,0x97,0xe1,0xb3,0x04,0x91,0xe2,0xa3,0x04,0x91,0xe0,0x03,0x18,0xaa,0x2b,0xfc,0xec,0x97,0xe0,0x83,0x15,0x91,0xf0,0x7c,0xee,0x97,0x08,0x37,0x5a,0x39,0x1f,0x01,0x00,0x71,0xe8,0xc3,0x04,0x91,0x01,0x11,0x9f,0x9a,0xe0,0x86,0x42,0xad,0x00,0xf8,0xa0,0x6e,0xe0,0x27,0x80,0x3d,0xe1,0x0f,0x80,0x3d,0xe8,0x2b,0x41,0xb9,0xff,0x17,0x00,0xf9,0xff,0x83,0x00,0x39,0xe0,0x83,0x15,0x91,0xe2,0x43,0x02,0x91,0x00,0xe4,0x00,0x2f,0x01,0xe4,0x00,0x2f,0xff,0x0f,0x00,0xf9,0xff,0x13,0x00,0xb9,0xff,0x07,0x00,0xf9,0xff,0x03,0x00,0xb9,0xe3,0xc3,0x00,0x91,0x05,0x01,0x1a,0x0a,0xe4,0x03,0x19,0xaa,0x06,0x01,0x80,0x52,0x07,0x00,0x80,0x52,0xf2,0x7c,0xee,0x97,0xa8,0xf2,0x41,0x39,0x09,0x12,0x80,0x52,0x0a,0x12,0x80,0x52,0x0a,0x10,0xa0,0x72,0x1f,0x01,0x00,0x71,0x48,0x11,0x89,0x1a,0xe8,0x7b,0x05,0xb9,0xa8,0xae,0x42,0x39,0x08,0x01,0x00,0x52,0xe8,0xa7,0x18,0x39,0x08,0x7b,0x5a,0x39,0xe8,0x03,0x18,0x39,0x68,0x03,0x40,0xf9,0x08,0x21,0x04,0x91,0x08,0xfd,0xdf,0x88,0x1f,0x01,0x00,0x71,0x6c,0x00,0x00,0x54,0xa0,0x12,0x40,0xf9,0x9e,0xfc,0xed,0x97,0xa0,0x12,0x40,0xf9,0xa1,0x42,0x40,0xf9,0xe3,0x83,0x15,0x91,0xe2,0x03,0x16,0xaa,0x04,0x00,0x80,0x52,0x05,0x00,0x80,0x52,0x06,0x00,0x80,0xd2,0xb3,0xfd,0xed,0x97,0xe0,0x03,0x13,0xaa,0x6c,0x20,0xd0,0x97,0xe0,0x03,0x13,0xaa,0x01,0x00,0x80,0x52,0xa1,0x1f,0xd0,0x97,0xe8,0x43,0x02,0x91,0xff,0xff,0x0a,0xa9,0x49,0x37,0x00,0x90,0x29,0x81,0x3c,0x91,0x2a,0x01,0x40,0xb9,0x4a,0x09,0x00,0x11,0x2a,0x01,0x00,0xb9,0xea,0xbb,0x00,0xb9,0xe9,0xd3,0x40,0xb9,0x29,0x01,0x01,0x12,0x00,0xe4,0x00,0x6f,0x00,0x41,0x86,0x3c,0x00,0x41,0x87,0x3c,0x00,0x41,0x84,0x3c,0x00,0x41,0x85,0x3c,0xe0,0x47,0x80,0x3d,0xf7,0x5f,0x0c,0xa9,0xe8,0xc3,0x04,0x91,0xff,0x53,0x00,0xf9,0xe8,0x4b,0x00,0xf9,0xf6,0x83,0x00,0xf9,0xe8,0x03,0x58,0x39,0x28,0x19,0x08,0x2a,0xe8,0xd3,0x00,0xb9,0xa8,0x3c,0x00,0xb0,0x08,0xc1,0x33,0x91,0x00,0x01,0x40,0xf9,0xe1,0x03,0x17,0xaa,0xc6,0xfe,0xff,0x97,0xf8,0xab,0x42,0xf9,0xe0,0x03,0x18,0xaa,0x21,0x00,0x80,0x52,0x22,0x00,0x80,0x52,0xe3,0x03,0x17,0xaa,0x04,0x00,0x80,0xd2,0x0a,0x11,0xed,0x97,0xe0,0x03,0x13,0xaa,0x41,0x00,0x80,0x52,0x39,0x1d,0xd0,0x97,0xe0,0x03,0x13,0xaa,0x21,0x00,0x80,0x52,0x1a,0x1d,0xd0,0x97,0xe0,0x03,0x13,0xaa,0x21,0x00,0x80,0x52,0xff,0x1e,0xd0,0x97,0xe0,0x03,0x13,0xaa,0x61,0x00,0x80,0x52,0x34,0x1f,0xd0,0x97,0xe0,0x03,0x13,0xaa,0x21,0x00,0x80,0x52,0x15,0x1f,0xd0,0x97,0xe0,0x03,0x13,0xaa,0x01,0x00,0x80,0x52,0x94,0x9c,0x74,0x97,0xe0,0x03,0x13,0xaa,0x01,0x00,0x80,0x52,0xed,0x1f,0xd0,0x97,0xe0,0x03,0x13,0xaa,0xe1,0x01,0x80,0x52,0x40,0x1d,0xd0,0x97,0x08,0x10,0x80,0x52,0xe8,0xbf,0x00,0xb9,0x17,0x0c,0x83,0x52,0xc1,0x02,0x17,0x8b,0x8e,0xe3,0xee,0x97,0xd9,0x12,0x41,0x91,0xc8,0x36,0x4c,0xf9,0xc9,0x6a,0x77,0xf8,0x08,0x01,0x09,0xcb,0x17,0xfd,0x44,0xd3,0xa8,0xf2,0x41,0x39,0x1f,0x05,0x00,0x71,0xe1,0x00,0x00,0x54,0x21,0x23,0x06,0x91,0x84,0xe3,0xee,0x97,0x29,0xa3,0x58,0xa9,0x08,0x01,0x09,0xcb,0x08,0xfd,0x44,0xd3,0x17,0x01,0x17,0x0b,0xfa,0xaf,0x42,0xf9,0x7a,0x04,0x00,0xb4,0xe0,0x02,0x63,0x1e,0x88,0x23,0x00,0xf0,0x01,0x65,0x45,0xfd,0x00,0x08,0x61,0x1e,0x1b,0x00,0x79,0x1e,0xf8,0x03,0x1a,0xaa,0x08,0x0f,0x41,0xf8,0x57,0x03,0x40,0xf9,0x08,0x01,0x17,0xcb,0x08,0xfd,0x42,0xd3,0x1f,0x01,0x1b,0x6b,0xc2,0x02,0x00,0x54,0x61,0x7f,0x7e,0xd3,0xe0,0x03,0x18,0xaa,0x02,0x00,0x80,0x52,0x70,0x9c,0x74,0x97,0xf7,0x03,0x00,0xaa,0x41,0x23,0x40,0xa9,0x3f,0x00,0x08,0xeb,0xa0,0x00,0x00,0x54,0x02,0x01,0x01,0xcb,0xe0,0x03,0x17,0xaa,0x28,0x53,0x00,0x94,0x41,0x03,0x40,0xf9,0xc1,0x00,0x00,0xb4,0x08,0x03,0x40,0xf9,0x08,0x01,0x01,0xcb,0x02,0x7d,0x7e,0x92,0xe0,0x03,0x18,0xaa,0xbc,0x9c,0x74,0x97,0x57,0x03,0x00,0xf9,0xe8,0x0a,0x1b,0x8b,0x48,0x0b,0x00,0xf9,0x57,0x07,0x00,0xf9,0x3a,0x17,0xd0,0x97,0xe0,0x47,0x00,0xf9,0xa0,0xae,0x40,0xbd,0x01,0x10,0x3c,0x1e,0x02,0x28,0x21,0x1e,0x00,0x18,0x22,0x1e,0x01,0x08,0x21,0x1e,0x02,0xe4,0x00,0x6f,0x02,0x04,0x04,0x6e,0x22,0x04,0x0c,0x6e,0xe2,0x1f,0x80,0x3d,0xa8,0x36,0x40,0xb9,0x09,0x10,0x40,0xb9,0x3f,0x01,0x08,0x6b,0x89,0x01,0x00,0x54,0x09,0x04,0x40,0xf9,0x28,0x11,0x08,0x8b,0x49,0x20,0x80,0x52,0x09,0x0d,0x00,0x79,0x09,0x01,0x40,0xb9,0x29,0x05,0x00,0x11,0x09,0x01,0x00,0xb9,0x09,0x54,0x40,0x79,0x09,0x09,0x00,0x79,0xe9,0xc3,0x01,0x91,0x09,0x05,0x00,0xf9,0xca,0x9c,0x74,0x97,0xb7,0x3c,0x00,0x90,0xf7,0x42,0x25,0x91,0xf8,0x4a,0x60,0x38,0xc6,0x9c,0x74,0x97,0xa8,0x00,0x80,0x52,0xe8,0x4a,0x20,0x38,0x88,0x34,0x00,0xb0,0x08,0xa1,0x2b,0x91,0xe8,0x6b,0x06,0xa9,0xe8,0x63,0x15,0x91,0xe9,0x43,0x02,0x91,0xe8,0x27,0x03,0xa9,0xe8,0x83,0x01,0x91,0xe9,0x43,0x15,0x91,0xe8,0x27,0x04,0xa9,0xe8,0x23,0x02,0x91,0xe8,0x57,0x05,0xa9,0xc1,0x32,0x4c,0xf9,0xc2,0x36,0x4c,0xf9,0xe0,0xc3,0x00,0x91,0xfe,0xdf,0xee,0x97,0xa8,0xf2,0x41,0x39,0x1f,0x05,0x00,0x71,0x81,0x00,0x00,0x54,0x21,0x8b,0x58,0xa9,0xe0,0xc3,0x00,0x91,0xf8,0xdf,0xee,0x97,0xe8,0x47,0x40,0xf9,0xa9,0x32,0x40,0xb9,0x0a,0x11,0x40,0xb9,0x5f,0x01,0x09,0x6b,0x49,0x00,0x00,0x54,0x15,0xe3,0xee,0x97,0xa8,0x9c,0x74,0x97,0xf8,0x4a,0x20,0x38,0xe8,0x47,0x40,0xf9,0xa9,0x36,0x40,0xb9,0x0a,0x11,0x40,0xb9,0x5f,0x01,0x09,0x6b,0x49,0x00,0x00,0x54,0x0d,0xe3,0xee,0x97,0x34,0x02,0x00,0x37,0x88,0x3c,0x00,0x90,0x08,0x21,0x3b,0x91,0x14,0x01,0x40,0xf9,0xa0,0xea,0x44,0xb9,0x5b,0xab,0xee,0x97,0xe1,0x03,0x00,0xaa,0xe0,0x03,0x14,0xaa,0x99,0x66,0xd0,0x97,0x01,0x00,0x40,0xf9,0xe0,0x03,0x13,0xaa,0x02,0x00,0x80,0x52,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0x52,0x05,0x00,0x80,0x52,0x06,0x00,0x80,0xd2,0xfe,0x2a,0xd0,0x97,0xe0,0x03,0x13,0xaa,0xb5,0x1f,0xd0,0x97,0xa8,0x83,0x5a,0xf8,0x09,0x2a,0x00,0xd0,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0x21,0x01,0x00,0x54,0xff,0x03,0x19,0x91,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xfa,0x67,0x41,0xa9,0xfc,0x6f,0xc6,0xa8,0xc0,0x03,0x5f,0xd6,0x3d,0x51,0x00,0x94,0x46,0x50,0x00,0x94};
static const unsigned char sc_pick_guard_2239ca8[]={0xfa,0x67,0xbb,0xa9,0xf8,0x5f,0x01,0xa9,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9,0xfd,0x7b,0x04,0xa9,0xfd,0x03,0x01,0x91,0xf4,0x03,0x00,0xaa,0x16,0x80,0x04,0x91,0x13,0x90,0x13,0x91,0x08,0xe4,0x44,0xb9,0x17,0x1e,0x80,0x52,0xd8,0x00,0x80,0x52,0x06,0x00,0x00,0x14,0x61,0x05,0x00,0x54,0xa9,0x1a,0x00,0xb9,0x08,0x05,0x00,0x11,0x08,0x05,0x00,0x12,0x68,0x02,0x00,0xb9,0x15,0x59,0xb7,0x9b,0xaa,0x1a,0x40,0xb9,0x09,0x01,0x80,0x52,0x5f,0x0d,0x00,0x71,0xed,0xfe,0xff,0x54,0x5f,0x15,0x00,0x71,0xc0,0xfe,0xff,0x54,0x5f,0x11,0x00,0x71,0x21,0x05,0x00,0x54,0x89,0x86,0x40,0xf9,0x49,0x03,0x00,0xb4,0xa8,0xd2,0x40,0xb9,0x1f,0x0d,0x00,0x71,0x88,0x01,0x00,0x54,0xb9,0xc2,0x02,0x91,0x20,0x5b,0x68,0xf8,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xc0,0x03,0x00,0x34,0xa8,0xd2,0x40,0xb9,0x08,0x05,0x00,0x11,0xa8,0xd2,0x00,0xb9,0x1f,0x11,0x00,0x71,0xe3,0xfe,0xff,0x54,0xbf,0x32,0x00,0xb9,0xb8,0x1a,0x00,0xb9,0x81,0x0e,0x40,0xf9,0xa2,0xc2,0x01,0x91,0xa4,0x82,0x00,0x91,0xe0,0x03,0x14,0xaa,0xe3,0x03,0x15,0xaa,0x15,0xfc,0xff,0x97,0x88,0xe6,0x44,0xb9,0xe9,0x00,0x80,0x52,0xd9,0xff,0xff,0x17,0x09,0x01,0x80,0x52,0xd7,0xff,0xff,0x17,0x5f,0x09,0x00,0x71,0x41,0x01,0x00,0x54,0xe0,0x03,0x14,0xaa,0xe1,0x03,0x15,0xaa,0xe2,0x03,0x13,0xaa,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xf8,0x5f,0x41,0xa9,0xfa,0x67,0xc5,0xa8,0x07,0x00,0x00,0x14,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xf8,0x5f,0x41,0xa9,0xfa,0x67,0xc5,0xa8,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_223a084[]={0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91,0xf3,0x03,0x00,0xaa,0xde,0x6f,0x11,0x94,0x0b,0x00,0x80,0x52,0x68,0x82,0x04,0x91,0x69,0xe2,0x44,0xb9,0x0a,0x1e,0x80,0x52,0x05,0x00,0x00,0x14,0x9f,0x19,0x00,0xb9,0x29,0x05,0x00,0x11,0x29,0x05,0x00,0x12,0x69,0xe2,0x04,0xb9,0x2c,0x21,0xaa,0x9b,0x8d,0x19,0x40,0xb9,0xbf,0x21,0x00,0x71,0x20,0xff,0xff,0x54,0xbf,0x1d,0x00,0x71,0x41,0x01,0x00,0x54,0x80,0x05,0x41,0xad,0x60,0x86,0x05,0xad,0x80,0x05,0x42,0xad,0x60,0x86,0x06,0xad,0x80,0x19,0xc0,0x3d,0x60,0x3e,0x80,0x3d,0x2b,0x00,0x80,0x52,0x6b,0x02,0x04,0x39,0xee,0xff,0xff,0x17,0x8b,0x01,0x00,0x36,0xbd,0xc5,0x8c,0x97,0x40,0x01,0x00,0xb4,0x08,0x00,0x40,0xf9,0x04,0x1d,0x40,0xf9,0x61,0x41,0x9f,0x52,0xc1,0xd6,0xa2,0x72,0xe2,0x03,0x13,0xaa,0xbd,0x6f,0x11,0x94,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0xc0,0x03,0x5f,0xd6,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_2238578[]={0x01,0xa0,0x02,0x39,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_2238580[]={0x08,0xa0,0x42,0x39,0x1f,0x05,0x00,0x71,0x01,0x02,0x00,0x54,0x08,0xec,0x44,0xb9,0x09,0x05,0x00,0x51,0x2a,0x05,0x00,0x12,0x09,0x80,0x04,0x91,0x0b,0x1e,0x80,0x52,0x4a,0x25,0xab,0x9b,0x4b,0x19,0x40,0xb9,0x7f,0x05,0x00,0x71,0x61,0x00,0x00,0x54,0x41,0x09,0x04,0x29,0xc0,0x03,0x5f,0xd6,0x0a,0x1e,0x80,0x52,0x09,0x25,0xaa,0x9b,0x2a,0x19,0x40,0xb9,0x4a,0x00,0x00,0x34,0xc0,0x03,0x5f,0xd6,0x21,0x09,0x04,0x29,0x2a,0x00,0x80,0x52,0x2a,0x19,0x00,0xb9,0x08,0x05,0x00,0x11,0x08,0x05,0x00,0x12,0x08,0xec,0x04,0xb9,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_21b9fec[]={0x08,0x84,0x5b,0x39,0x1f,0x05,0x00,0x71,0x61,0x00,0x00,0x54,0x00,0x40,0x40,0xf9,0x23,0xda,0x01,0x14,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_1c5918[]={0xf6,0x57,0xbd,0xa9,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9,0xfd,0x83,0x00,0x91,0xf3,0x03,0x02,0xaa,0xa3,0x02,0x00,0xb5,0xf4,0x03,0x00,0xaa,0x88,0x86,0x49,0xf8,0x08,0x61,0x40,0xf9,0x02,0xe0,0x03,0x91,0x03,0xc0,0x04,0x91,0xf5,0x03,0x00,0xaa,0xf6,0x03,0x01,0xaa,0xe4,0x03,0x13,0xaa,0x00,0x01,0x3f,0xd6,0xe3,0x03,0x15,0xaa,0x68,0x04,0x4d,0xf8,0x05,0x61,0x40,0xf9,0xe0,0x03,0x15,0xaa,0xe1,0x03,0x16,0xaa,0xe2,0x03,0x14,0xaa,0xe4,0x03,0x13,0xaa,0xfd,0x7b,0x42,0xa9,0xf4,0x4f,0x41,0xa9,0xf6,0x57,0xc3,0xa8,0xa0,0x00,0x1f,0xd6,0x68,0x00,0x40,0xf9,0x04,0x09,0x40,0xf9,0xe0,0x03,0x03,0xaa,0xe2,0x03,0x13,0xaa,0xfd,0x7b,0x42,0xa9,0xf4,0x4f,0x41,0xa9,0xf6,0x57,0xc3,0xa8,0x80,0x00,0x1f,0xd6};
static const unsigned char sc_pick_guard_1c5498[]={0xfc,0x6f,0xba,0xa9,0xfa,0x67,0x01,0xa9,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9,0xf4,0x4f,0x04,0xa9,0xfd,0x7b,0x05,0xa9,0xfd,0x43,0x01,0x91,0xff,0x43,0x11,0xd1,0xf3,0x03,0x04,0xaa,0xf9,0x03,0x03,0xaa,0xf7,0x03,0x02,0xaa,0xf4,0x03,0x01,0xaa,0xf5,0x03,0x00,0xaa,0xa8,0x32,0x01,0xf0,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,0xa8,0x03,0x1a,0xf8,0xf6,0x43,0x00,0x91,0xd8,0xc2,0x00,0x91,0xcc,0xf1,0xf8,0x97,0xf8,0x1f,0x00,0xf9,0xf8,0x63,0x01,0xa9,0xc8,0xc2,0x10,0x91,0xa9,0x0a,0x40,0xf9,0xe8,0x27,0x02,0xa9,0xff,0x33,0x00,0xb9,0xa8,0x62,0x45,0x39,0x1f,0x05,0x00,0x71,0xa1,0x06,0x00,0x54,0x20,0x6f,0x00,0x94,0xf8,0x03,0x00,0xaa,0x28,0x17,0x40,0x79,0x08,0x04,0x00,0x34,0x09,0x00,0x80,0xd2,0x28,0x00,0x80,0x52,0x28,0xff,0xe9,0xc8,0x3f,0x01,0x00,0xf1,0xa1,0x00,0x00,0x54,0xbf,0x39,0x03,0xd5,0x38,0x0b,0x00,0xf9,0x28,0x13,0x00,0x79,0x28,0x00,0x00,0x14,0x28,0x0b,0x40,0xf9,0x1f,0x01,0x18,0xeb,0x80,0x02,0x00,0x54,0x28,0x17,0x40,0x79,0x48,0x02,0x00,0xb4,0x29,0x00,0x80,0x52,0x03,0x00,0x00,0x14,0x08,0x05,0x00,0xf1,0xc0,0x01,0x00,0x54,0x2a,0xff,0xdf,0xc8,0x5f,0x05,0x00,0xf1,0x68,0x01,0x00,0x54,0x2a,0xff,0xdf,0xc8,0x4a,0xff,0xff,0xb5,0x29,0xff,0xea,0xc8,0x5f,0x01,0x00,0xf1,0xe1,0xfe,0xff,0x54,0xbf,0x39,0x03,0xd5,0x38,0x0b,0x00,0xf9,0x28,0x00,0x80,0x52,0x28,0x13,0x00,0x79,0x12,0x00,0x00,0x14,0x36,0x00,0x80,0x52,0x28,0x03,0xf6,0xf8,0x08,0x05,0x00,0xd1,0x1f,0x0d,0x00,0xb1,0x48,0x01,0x00,0x54,0x28,0x0b,0x40,0xf9,0x1f,0x01,0x18,0xeb,0xa1,0x00,0x00,0x54,0x28,0x13,0x40,0x79,0x08,0x05,0x00,0x11,0x28,0x13,0x00,0x79,0x06,0x00,0x00,0x14,0xe0,0x03,0x19,0xaa,0x32,0x68,0x00,0x94,0xbf,0x39,0x03,0xd5,0x38,0x0b,0x00,0xf9,0x36,0x13,0x00,0x79,0xf9,0x07,0x00,0xf9,0x1a,0x00,0x80,0x12,0x04,0x00,0x00,0x14,0x5f,0x03,0x14,0x6b,0xfa,0x03,0x14,0xaa,0xe0,0x0d,0x00,0x54,0xe8,0x12,0x40,0xb9,0x49,0x0b,0xc8,0x1a,0x29,0xe9,0x08,0x1b,0xea,0x06,0x40,0xf9,0x49,0x59,0x69,0xf8,0x09,0xff,0xff,0xb4,0x2b,0x01,0x40,0xb9,0x5f,0x03,0x0b,0x6b,0x80,0x00,0x00,0x54,0x29,0x09,0x40,0xf9,0x89,0xff,0xff,0xb5,0xf2,0xff,0xff,0x17,0x48,0x79,0x68,0xf8,0x3f,0x01,0x08,0xeb,0xe0,0xfd,0xff,0x54,0x3b,0x05,0x40,0xf9,0x7c,0x03,0x40,0xf9,0x06,0x00,0x00,0x14,0x01,0x00,0x80,0xd2,0x20,0x00,0x80,0x52,0x88,0x0b,0x42,0xa9,0x00,0x01,0x3f,0xd6,0x9c,0x03,0x40,0xf9,0x9f,0x03,0x1b,0xeb,0xa0,0xfc,0xff,0x54,0xa8,0x66,0x45,0x39,0x88,0x00,0x00,0x37,0xa8,0x62,0x45,0x39,0x1f,0x05,0x00,0x71,0x21,0x08,0x00,0x54,0xe8,0xa7,0x41,0xa9,0x1f,0x01,0x09,0xeb,0x22,0x01,0x00,0x54,0x09,0x81,0x00,0x91,0xe9,0x0f,0x00,0xf9,0x80,0x87,0x40,0xad,0x00,0x05,0x00,0xad,0xa8,0x72,0x45,0x39,0x1f,0x05,0x00,0x71,0xe1,0xfd,0xff,0x54,0x2d,0x00,0x00,0x14,0xe1,0x0b,0x40,0xf9,0x09,0x01,0x01,0xcb,0x29,0xfd,0x45,0xd3,0x2a,0x79,0x1f,0x53,0x3f,0x01,0x00,0x71,0x56,0x15,0x9f,0x1a,0x56,0x07,0x00,0x34,0xc1,0x7e,0x7b,0xd3,0xe0,0x17,0x40,0xf9,0xe3,0x33,0x40,0xb9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x02,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0xf8,0x03,0x00,0xaa,0xe1,0x23,0x41,0xa9,0xf9,0x03,0x18,0xaa,0x3f,0x00,0x08,0xeb,0xc0,0x00,0x00,0x54,0x19,0x01,0x01,0xcb,0xe0,0x03,0x18,0xaa,0xe2,0x03,0x19,0xaa,0x32,0xa8,0x84,0x94,0x19,0x03,0x19,0x8b,0x80,0x87,0x40,0xad,0x20,0x07,0x00,0xad,0xe1,0x0b,0x40,0xf9,0x41,0x01,0x00,0xb4,0xe8,0x1f,0x40,0xf9,0x1f,0x01,0x01,0xeb,0xe0,0x00,0x00,0x54,0xe8,0x03,0x42,0xa9,0x08,0x01,0x01,0xcb,0x09,0x00,0x40,0xf9,0x29,0x11,0x40,0xf9,0x02,0x7d,0x7b,0x92,0x20,0x01,0x3f,0xd6,0x28,0x83,0x00,0x91,0xf8,0x23,0x01,0xa9,0x08,0x17,0x16,0x8b,0xe8,0x13,0x00,0xf9,0xa8,0x72,0x45,0x39,0x1f,0x05,0x00,0x71,0x41,0xf8,0xff,0x54,0x88,0x73,0x40,0x39,0x1f,0x05,0x00,0x71,0xe1,0xf7,0xff,0x54,0x80,0x03,0x41,0xf8,0x20,0xf7,0xff,0xb4,0x08,0x00,0x40,0xf9,0x08,0x0d,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xb9,0xff,0xff,0x17,0x88,0x03,0x41,0xf8,0xe0,0x03,0x14,0xaa,0xe1,0x03,0x13,0xaa,0x68,0xf6,0xff,0xb4,0x09,0x01,0x40,0xf9,0x29,0x09,0x40,0xf9,0xe0,0x03,0x08,0xaa,0xe1,0x03,0x14,0xaa,0xe2,0x03,0x13,0xaa,0x20,0x01,0x3f,0xd6,0xae,0xff,0xff,0x17,0x18,0x00,0x80,0xd2,0xf9,0x03,0x18,0xaa,0x3f,0x00,0x08,0xeb,0x01,0xfa,0xff,0x54,0xd4,0xff,0xff,0x17,0xa8,0x62,0x45,0x39,0x1f,0x05,0x00,0x71,0xa1,0x01,0x00,0x54,0xe9,0x07,0x40,0xf9,0x28,0x11,0x40,0x79,0x08,0x05,0x00,0x51,0x28,0x11,0x00,0x79,0x1f,0x3d,0x00,0x72,0x01,0x08,0x00,0x54,0x3f,0x09,0x00,0xf9,0xbf,0x3b,0x03,0xd5,0x08,0x00,0x80,0x92,0x28,0x01,0xe8,0xf8,0x1f,0x05,0x00,0xf1,0xa1,0x07,0x00,0x54,0xf6,0x5f,0x41,0xa9,0x06,0x00,0x00,0x14,0xc8,0x0a,0x41,0xa9,0x40,0x00,0x80,0x52,0x01,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0xd6,0x82,0x00,0x91,0xdf,0x02,0x17,0xeb,0x20,0x03,0x00,0x54,0xc0,0x02,0x40,0xf9,0xe0,0x00,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe1,0x03,0x14,0xaa,0xe2,0x03,0x13,0xaa,0x00,0x01,0x3f,0xd6,0x05,0x00,0x00,0x14,0xc8,0x0a,0x41,0xa9,0xe0,0x03,0x14,0xaa,0xe1,0x03,0x13,0xaa,0x00,0x01,0x3f,0xd6,0xa8,0x72,0x45,0x39,0x1f,0x05,0x00,0x71,0xe1,0xfd,0xff,0x54,0xc8,0x32,0x40,0x39,0x1f,0x05,0x00,0x71,0x81,0xfd,0xff,0x54,0xc0,0x02,0x40,0xf9,0xc0,0xfc,0xff,0xb4,0x08,0x00,0x40,0xf9,0x08,0x11,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe6,0xff,0xff,0x17,0xe1,0x0b,0x40,0xf9,0x21,0x01,0x00,0xb4,0xe8,0x1f,0x40,0xf9,0x1f,0x01,0x01,0xeb,0xc0,0x00,0x00,0x54,0xe8,0x03,0x42,0xa9,0x02,0x01,0x01,0xcb,0x08,0x00,0x40,0xf9,0x08,0x11,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xa8,0x03,0x5a,0xf8,0xa9,0x32,0x01,0xf0,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0xe1,0x01,0x00,0x54,0xff,0x43,0x11,0x91,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xfa,0x67,0x41,0xa9,0xfc,0x6f,0xc6,0xa8,0xc0,0x03,0x5f,0xd6,0x08,0x00,0x80,0x92,0x28,0x01,0xe8,0xf8,0xc5,0xff,0xff,0x17,0xe0,0x07,0x40,0xf9,0x6b,0x67,0x00,0x94,0xc2,0xff,0xff,0x17,0x3b,0xa6,0x84,0x94,0x07,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0x01,0x01,0x00,0x34,0xe0,0x03,0x13,0xaa,0xf4,0xf1,0xf8,0x97,0x02,0x00,0x00,0x14,0x01,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe0,0x43,0x00,0x91,0xe6,0xe7,0xfc,0x97,0xe0,0x03,0x13,0xaa,0x39,0xa5,0x84,0x94};
static const unsigned char sc_pick_guard_16ba970[]={0xff,0x03,0x03,0xd1,0xf6,0x57,0x09,0xa9,0xf4,0x4f,0x0a,0xa9,0xfd,0x7b,0x0b,0xa9,0xfd,0xc3,0x02,0x91,0x08,0x8b,0x00,0xd0,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,0xa8,0x83,0x1d,0xf8,0x08,0x18,0x40,0xf9,0x1f,0x01,0x01,0xeb,0x61,0x04,0x00,0x54,0xf3,0x03,0x00,0xaa,0x08,0x38,0x41,0x39,0x1f,0x05,0x00,0x71,0xe1,0x03,0x00,0x54,0x61,0x82,0x01,0x91,0xe0,0x03,0x13,0xaa,0x50,0x00,0x00,0x94,0xe0,0x08,0x00,0x34,0x68,0x02,0x46,0xf8,0xe8,0x13,0x00,0xf9,0x68,0x82,0x46,0xb8,0xe8,0x2b,0x00,0xb9,0x60,0x86,0x43,0xad,0xe0,0x87,0x01,0xad,0x68,0x92,0x40,0xb9,0xe8,0x53,0x00,0xb9,0x60,0x2a,0xc0,0x3d,0xe0,0x1b,0x80,0x3d,0x68,0xc2,0x42,0x39,0xe8,0xc3,0x01,0x39,0x60,0x32,0x40,0xfd,0xe0,0x0b,0x00,0xfd,0x68,0x3e,0x41,0x39,0xe8,0x06,0x00,0x37,0x68,0x4a,0x40,0xb9,0xa8,0x02,0x00,0x34,0x60,0x22,0x40,0xf9,0x60,0x02,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe2,0x43,0x00,0x91,0xa1,0x52,0x9e,0x52,0x21,0x37,0xa7,0x72,0x2c,0x00,0x00,0x14,0x00,0x00,0x80,0x52,0xa8,0x83,0x5d,0xf8,0x09,0x8b,0x00,0xd0,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0xa1,0x05,0x00,0x54,0xfd,0x7b,0x4b,0xa9,0xf4,0x4f,0x4a,0xa9,0xf6,0x57,0x49,0xa9,0xff,0x03,0x03,0x91,0xc0,0x03,0x5f,0xd6,0x74,0x56,0x41,0xa9,0x9f,0x02,0x15,0xeb,0x40,0x02,0x00,0x54,0x68,0x16,0x40,0xf9,0xf6,0x03,0x00,0x91,0x80,0x02,0x40,0xf9,0xe0,0x23,0x00,0xa9,0x76,0x16,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe2,0x43,0x00,0x91,0xa1,0x52,0x9e,0x52,0x21,0x37,0xa7,0x72,0x00,0x01,0x3f,0xd6,0xe9,0x23,0x40,0xa9,0x68,0x16,0x00,0xf9,0xa0,0x00,0x00,0x35,0x94,0x42,0x00,0x91,0x9f,0x02,0x15,0xeb,0x41,0xfe,0xff,0x54,0x09,0x00,0x80,0xd2,0x60,0x22,0x40,0xf9,0x1f,0x00,0x09,0xeb,0x20,0x01,0x00,0x54,0x69,0x22,0x00,0xf9,0xe0,0x00,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x01,0x28,0x8e,0x52,0x81,0x12,0xad,0x72,0x02,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x20,0x00,0x80,0x52,0xa8,0x83,0x5d,0xf8,0x09,0x8b,0x00,0xd0,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0xa0,0xfa,0xff,0x54,0xb7,0xd1,0x30,0x94};
static const unsigned char sc_pick_guard_16baaf8[]={0xff,0x43,0x02,0xd1,0xf6,0x57,0x06,0xa9,0xf4,0x4f,0x07,0xa9,0xfd,0x7b,0x08,0xa9,0xfd,0x03,0x02,0x91,0xf3,0x03,0x01,0xaa,0x00,0x18,0x40,0xf9,0xe1,0x43,0x00,0x91,0x2b,0x5e,0x1f,0x94,0x60,0x05,0x00,0x34,0xe0,0x0b,0x40,0xfd,0x60,0x02,0x00,0xfd,0xe0,0x17,0xc0,0x3d,0x60,0x12,0x80,0x3d,0xf4,0x17,0x40,0xf9,0x34,0x04,0x00,0xb4,0xf5,0x03,0x00,0xaa,0xe0,0x0f,0xc0,0x3d,0x60,0x06,0x80,0x3d,0x88,0x0e,0x40,0xf9,0x68,0x16,0x00,0xf9,0x88,0x5a,0x40,0xb9,0x68,0x32,0x00,0xb9,0x28,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0xe0,0x03,0x14,0xaa,0x62,0x2e,0x1c,0x94,0x08,0x00,0x40,0xb9,0x09,0x10,0x40,0x39,0x3f,0xfd,0x01,0x71,0xe9,0x03,0x89,0x1a,0x29,0x1d,0x00,0x13,0x68,0x26,0x04,0x29,0xe0,0x03,0x14,0xaa,0x45,0xfe,0xb9,0x97,0xc0,0x02,0xa8,0x37,0x80,0x03,0xb0,0x37,0x40,0x04,0xb8,0x37,0x48,0x20,0xa0,0x52,0x1f,0x00,0x08,0x6a,0x80,0x06,0x00,0x54,0x48,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0x60,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0xe8,0x03,0x00,0xb5,0x05,0x00,0x00,0x14,0x7f,0x0a,0x00,0xb9,0x00,0xe4,0x00,0x6f,0x60,0x82,0x00,0xad,0x7f,0x32,0x00,0xb9,0xfd,0x7b,0x48,0xa9,0xf4,0x4f,0x47,0xa9,0xf6,0x57,0x46,0xa9,0xff,0x43,0x02,0x91,0xc0,0x03,0x5f,0xd6,0x68,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0x50,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0xe8,0x01,0x00,0xb5,0xf5,0xff,0xff,0x17,0xa8,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0x49,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x08,0x01,0x00,0xb5,0xee,0xff,0xff,0x17,0x88,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0x42,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x08,0xfd,0xff,0xb4,0xf3,0x07,0x00,0xf9,0x09,0x01,0x40,0xf9,0x29,0x1d,0x40,0xf9,0xe2,0x23,0x00,0x91,0xe0,0x03,0x08,0xaa,0x21,0xb5,0x8e,0x52,0x61,0xfd,0xb9,0x72,0x03,0x00,0x80,0xd2,0x20,0x01,0x3f,0xd6,0xe0,0x03,0x15,0xaa,0xfd,0x7b,0x48,0xa9,0xf4,0x4f,0x47,0xa9,0xf6,0x57,0x46,0xa9,0xff,0x43,0x02,0x91,0xc0,0x03,0x5f,0xd6,0x40,0x03,0xf0,0x37,0x08,0x00,0x88,0x52,0x28,0x00,0xa0,0x72,0x1f,0x00,0x08,0x6a,0xa0,0x03,0x00,0x54,0xa0,0x01,0x70,0x36,0x68,0x22,0x40,0xb9,0x68,0x01,0x00,0x35,0x8e,0x82,0x28,0x94,0x20,0x01,0x00,0xb4,0x60,0x06,0xc0,0x3d,0x01,0x04,0x14,0x5e,0xcf,0x81,0x28,0x94,0xa0,0x00,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x15,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x60,0x22,0x00,0xb9,0xc8,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0x7f,0x26,0x00,0xb9,0x1a,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x28,0xfb,0xff,0xb5,0xbf,0xff,0xff,0x17,0x28,0x01,0x80,0x52,0x68,0x0a,0x00,0xb9,0x13,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x48,0xfa,0xff,0xb5,0xb8,0xff,0xff,0x17,0x60,0x01,0x78,0x37,0x20,0x02,0xe0,0x37,0xe0,0x02,0x68,0x37,0xa0,0x03,0xd8,0x37,0x28,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0x08,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0xe8,0xf8,0xff,0xb5,0xad,0xff,0xff,0x17,0xe8,0x00,0x80,0x52,0x68,0x0a,0x00,0xb9,0x01,0x27,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x08,0xf8,0xff,0xb5,0xa6,0xff,0xff,0x17,0x08,0x01,0x80,0x52,0x68,0x0a,0x00,0xb9,0xfa,0x26,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x28,0xf7,0xff,0xb5,0x9f,0xff,0xff,0x17,0x88,0x01,0x80,0x52,0x68,0x0a,0x00,0xb9,0xf3,0x26,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x48,0xf6,0xff,0xb5,0x98,0xff,0xff,0x17,0x68,0x02,0x80,0x52,0x68,0x0a,0x00,0xb9,0xec,0x26,0xac,0x97,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x68,0xf5,0xff,0xb5,0x91,0xff,0xff,0x17};
static const unsigned char sc_pick_guard_2238c68[]={0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91,0x13,0x00,0x44,0x39,0x7f,0x06,0x00,0x71,0x41,0x01,0x00,0x54,0x00,0x84,0x45,0xad,0x20,0x04,0x00,0xad,0x00,0x34,0xc0,0x3d,0x20,0x08,0x80,0x3d,0x00,0x38,0xc0,0x3d,0x20,0x0c,0x80,0x3d,0x00,0x3c,0xc0,0x3d,0x20,0x10,0x80,0x3d,0xbb,0xff,0xff,0x97,0xe0,0x03,0x13,0xaa,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_16fa56c[]={0xe9,0x23,0xbd,0x6d,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9,0xfd,0x83,0x00,0x91,0x28,0x40,0x60,0x1e,0x09,0x40,0x60,0x1e,0xf3,0x03,0x00,0xaa,0x68,0xa9,0x00,0xf0,0x14,0x29,0x8f,0xb9,0x00,0x68,0x74,0xf8,0x20,0x02,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x01,0x41,0xf9,0x00,0x01,0x3f,0xd6,0xa0,0x01,0x00,0x34,0x60,0x6a,0x74,0xf8,0x08,0x00,0x40,0xf9,0x08,0xfd,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x00,0xc0,0x22,0x1e,0x29,0x09,0x60,0x1e,0x60,0x6a,0x74,0xf8,0x08,0x00,0x40,0xf9,0x08,0xfd,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x00,0xc0,0x22,0x1e,0x08,0x09,0x60,0x1e,0x20,0x41,0x60,0x1e,0x01,0x41,0x60,0x1e,0xfd,0x7b,0x42,0xa9,0xf4,0x4f,0x41,0xa9,0xe9,0x23,0xc3,0x6c,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_16fb564[]={0xe9,0x23,0xbd,0x6d,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9,0xfd,0x83,0x00,0x91,0x29,0x40,0x60,0x1e,0x08,0x40,0x60,0x1e,0xd7,0x05,0x3a,0x94,0xfd,0x03,0x1d,0xaa,0x8f,0xfc,0x39,0x94,0xf3,0x03,0x00,0xaa,0x43,0x07,0x3a,0x94,0x69,0x38,0x69,0x1e,0xe0,0x03,0x13,0xaa,0x81,0xfc,0x39,0x94,0x00,0x41,0x60,0x1e,0x21,0x41,0x60,0x1e,0xfd,0x7b,0x42,0xa9,0xf4,0x4f,0x41,0xa9,0xe9,0x23,0xc3,0x6c,0xc0,0x03,0x5f,0xd6,0xf4,0x03,0x00,0xaa,0xe0,0x03,0x13,0xaa,0x78,0xfc,0x39,0x94,0xe0,0x03,0x14,0xaa,0xbb,0xf9,0x39,0x94};
static const unsigned char sc_pick_guard_16fb92c[]={0xe9,0x23,0xbc,0x6d,0xf6,0x57,0x01,0xa9,0xf4,0x4f,0x02,0xa9,0xfd,0x7b,0x03,0xa9,0xfd,0xc3,0x00,0x91,0xf4,0x03,0x00,0xaa,0xe0,0x03,0x02,0xaa,0xb5,0xfb,0x39,0x94,0xf3,0x03,0x00,0xaa,0x68,0xa9,0x00,0xd0,0x15,0x29,0x8f,0xb9,0x88,0x6a,0x75,0xf8,0xe8,0x02,0x00,0xb4,0xe0,0x03,0x13,0xaa,0x02,0x08,0x3a,0x94,0xe0,0x03,0x14,0xaa,0x50,0x06,0x3a,0x94,0xe0,0x03,0x14,0xaa,0xb6,0x03,0x3a,0x94,0x29,0x40,0x60,0x1e,0x28,0x20,0x60,0x1e,0xc4,0x01,0x00,0x54,0x08,0x40,0x60,0x1e,0xe0,0x03,0x14,0xaa,0xe2,0x03,0x13,0xaa,0x47,0x04,0x3a,0x94,0x80,0x6a,0x75,0xf8,0x68,0xa9,0x00,0xd0,0x08,0x51,0x8f,0xb9,0x81,0x6a,0x68,0xb8,0x00,0x41,0x62,0x1e,0x21,0x41,0x62,0x1e,0x08,0x00,0x40,0xf9,0x08,0x4d,0x41,0xf9,0x00,0x01,0x3f,0xd6,0xe0,0x03,0x13,0xaa,0xfd,0x7b,0x43,0xa9,0xf4,0x4f,0x42,0xa9,0xf6,0x57,0x41,0xa9,0xe9,0x23,0xc4,0x6c,0x91,0xfb,0x39,0x14,0xf4,0x03,0x00,0xaa,0xe0,0x03,0x13,0xaa,0x8e,0xfb,0x39,0x94,0xe0,0x03,0x14,0xaa,0xd1,0xf8,0x39,0x94,0xf4,0x03,0x00,0xaa,0xe0,0x03,0x13,0xaa,0x89,0xfb,0x39,0x94,0xe0,0x03,0x14,0xaa,0xcc,0xf8,0x39,0x94};
static const unsigned char sc_pick_guard_153b5a8[]={0xff,0x03,0x02,0xd1,0xe9,0x23,0x04,0x6d,0xf6,0x57,0x05,0xa9,0xf4,0x4f,0x06,0xa9,0xfd,0x7b,0x07,0xa9,0xfd,0xc3,0x01,0x91,0xf5,0x03,0x01,0xaa,0xf3,0x03,0x00,0xaa,0x3f,0x08,0x00,0x71,0x68,0x01,0x00,0x54,0xa8,0x52,0x7d,0xd3,0x29,0x40,0x80,0x52,0x89,0x00,0xa0,0x72,0x28,0x25,0xc8,0x1a,0x08,0x09,0x40,0x92,0x29,0x00,0x80,0x52,0x28,0x21,0xc8,0x1a,0x69,0x56,0x44,0x39,0x28,0x01,0x08,0x2a,0x68,0x56,0x04,0x39,0x28,0x00,0x80,0x52,0x69,0x96,0x40,0xb9,0x08,0x21,0xd5,0x1a,0x28,0x01,0x08,0x2a,0x68,0x96,0x00,0xb9,0x60,0x06,0x13,0x2d,0x7f,0x82,0x02,0x39,0xe1,0x03,0x00,0xad,0xfa,0xff,0xbb,0x97,0xe0,0x03,0x00,0xb4,0xf4,0x03,0x00,0xaa,0xe1,0x03,0x40,0xad,0x20,0x04,0x0c,0x6e,0x08,0xb8,0xa1,0x0e,0xe8,0x17,0x00,0xfd,0xf5,0x33,0x00,0xb9,0xa2,0xc3,0x06,0x94,0x68,0x82,0x42,0x39,0xe8,0xf3,0x00,0x39,0x68,0x96,0x40,0xb9,0xe0,0xa3,0x06,0x29,0x68,0x52,0x43,0x39,0x1f,0x05,0x00,0x71,0x21,0x01,0x00,0x54,0x00,0xd9,0x21,0x0e,0x61,0x0a,0x4e,0x6d,0x02,0xcc,0x21,0x0e,0xe0,0x67,0x01,0x0f,0x40,0xd4,0x20,0x0e,0x00,0x98,0x21,0x0e,0x00,0xb8,0xa1,0x0e,0xe0,0x17,0x00,0xfd,0x88,0x02,0x40,0xf9,0x08,0x1d,0x40,0xf9,0xe2,0xa3,0x00,0x91,0xe0,0x03,0x14,0xaa,0x41,0x92,0x8b,0x52,0x01,0x92,0xb1,0x72,0x03,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0xfd,0x7b,0x47,0xa9,0xf4,0x4f,0x46,0xa9,0xf6,0x57,0x45,0xa9,0xe9,0x23,0x44,0x6d,0xff,0x03,0x02,0x91,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_153b950[]={0xff,0x03,0x02,0xd1,0xf6,0x57,0x05,0xa9,0xf4,0x4f,0x06,0xa9,0xfd,0x7b,0x07,0xa9,0xfd,0xc3,0x01,0x91,0xe1,0x83,0x00,0xad,0xf3,0x03,0x00,0xaa,0x3b,0xff,0xbb,0x97,0x00,0x11,0x00,0xb4,0x68,0xe2,0x41,0x39,0x48,0x08,0x00,0x36,0x68,0x5e,0x43,0x39,0x1f,0x05,0x00,0x71,0x61,0x10,0x00,0x54,0xe1,0x83,0x40,0xad,0x20,0x04,0x0c,0x6e,0x00,0xb8,0xa1,0x0e,0x02,0xa4,0x20,0x0f,0x60,0x82,0xc6,0x3c,0x40,0x84,0xe0,0x6e,0x01,0xd8,0x61,0x4e,0x23,0x68,0x61,0x0e,0x61,0xc0,0x20,0x1e,0x08,0x3c,0x18,0x4e,0x08,0x09,0x00,0xd1,0x00,0x10,0x2e,0x1e,0x20,0x20,0x20,0x1e,0x00,0x99,0x44,0xba,0x88,0x0e,0x00,0x54,0xf5,0x03,0x00,0xaa,0x60,0x04,0x04,0x4e,0xe3,0x0b,0x80,0x3d,0x60,0x24,0x0c,0x6e,0xe2,0x03,0x00,0xad,0x60,0x00,0x80,0x52,0x4a,0xb8,0x06,0x94,0xf4,0x03,0x00,0xaa,0x80,0x00,0x80,0x52,0x47,0xb8,0x06,0x94,0x80,0x02,0x27,0x1e,0x00,0x1c,0x0c,0x4e,0x00,0xd8,0x21,0x0e,0x01,0x04,0x04,0x4e,0x01,0x24,0x0c,0x6e,0xe2,0x07,0xc0,0x3d,0x40,0xf8,0xa0,0x6e,0x40,0xf4,0x20,0x4e,0x00,0xe4,0x21,0x6e,0x01,0x04,0x0c,0x4e,0x20,0x1c,0xa0,0x4e,0x08,0x00,0x26,0x1e,0x68,0x00,0x00,0x34,0x28,0x00,0x80,0x52,0x68,0x82,0x02,0x39,0x60,0x72,0x40,0xfd,0xe1,0x0b,0xc0,0x3d,0x00,0xdc,0x21,0x2e,0xe1,0x67,0x01,0x0f,0x00,0xd4,0x21,0x0e,0x00,0x98,0x21,0x0e,0x00,0xb8,0xa1,0x0e,0xe0,0x1f,0x00,0xfd,0xe0,0x03,0x15,0xaa,0xa8,0x02,0x40,0xf9,0x08,0x1d,0x40,0xf9,0xe2,0xe3,0x00,0x91,0x61,0x5f,0x87,0x52,0xa1,0xf8,0xac,0x72,0x03,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x40,0x00,0x80,0x52,0x26,0xb8,0x06,0x94,0x00,0x09,0x00,0x34,0xe0,0x03,0xc0,0x3d,0x60,0x82,0x86,0x3c,0x45,0x00,0x00,0x14,0x68,0x96,0x40,0xb9,0xc8,0x04,0x00,0x34,0x60,0x4e,0x40,0xfd,0xe2,0x87,0x40,0xad,0x41,0x04,0x0c,0x6e,0x20,0xd4,0xa0,0x0e,0x01,0xc0,0x20,0x1e,0x02,0x04,0x0c,0x5e,0x03,0x10,0x3e,0x1e,0x40,0x20,0x23,0x1e,0x03,0x10,0x2e,0x1e,0x22,0xa4,0x23,0x1e,0x42,0x94,0x23,0x1e,0x69,0x03,0x00,0x54,0x01,0x04,0x04,0x4e,0x01,0x24,0x0c,0x6e,0xe1,0x03,0x80,0x3d,0xf5,0x03,0x00,0xaa,0x60,0x00,0x80,0x52,0x0e,0xb8,0x06,0x94,0xf4,0x03,0x00,0xaa,0x80,0x00,0x80,0x52,0x0b,0xb8,0x06,0x94,0xe8,0x03,0x00,0xaa,0xe0,0x03,0x15,0xaa,0x80,0x02,0x27,0x1e,0x00,0x1d,0x0c,0x4e,0x00,0xd8,0x21,0x0e,0x01,0x04,0x04,0x4e,0x01,0x24,0x0c,0x6e,0xe2,0x03,0xc0,0x3d,0x40,0xf8,0xa0,0x6e,0x40,0xf4,0x20,0x4e,0x00,0xe4,0x21,0x6e,0x01,0x04,0x0c,0x4e,0x20,0x1c,0xa0,0x4e,0x08,0x00,0x26,0x1e,0x68,0x00,0x00,0x34,0x28,0x00,0x80,0x52,0x68,0x82,0x02,0x39,0xf4,0x03,0x00,0xaa,0xe1,0x83,0x40,0xad,0x20,0x04,0x0c,0x6e,0x00,0xb8,0xa1,0x0e,0xe0,0x1f,0x00,0xfd,0x68,0x52,0x43,0x39,0x1f,0x05,0x00,0x71,0x21,0x01,0x00,0x54,0x00,0xd8,0x21,0x0e,0x61,0x0a,0x4e,0x6d,0x02,0xcc,0x21,0x0e,0xe0,0x67,0x01,0x0f,0x40,0xd4,0x20,0x0e,0x00,0x98,0x21,0x0e,0x00,0xb8,0xa1,0x0e,0xe0,0x1f,0x00,0xfd,0x6e,0xc2,0x06,0x94,0xe0,0x43,0x00,0xb9,0x68,0x82,0x42,0x39,0xe8,0x13,0x01,0x39,0xe0,0x03,0x14,0xaa,0x88,0x02,0x40,0xf9,0x08,0x1d,0x40,0xf9,0xe2,0xe3,0x00,0x91,0x21,0x87,0x94,0x52,0x41,0x2b,0xb2,0x72,0x03,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x68,0x5a,0x43,0x39,0xc8,0x00,0x00,0x36,0xfd,0x7b,0x47,0xa9,0xf4,0x4f,0x46,0xa9,0xf6,0x57,0x45,0xa9,0xff,0x03,0x02,0x91,0xc0,0x03,0x5f,0xd6,0x28,0x00,0x80,0x52,0x68,0x5a,0x03,0x39,0xe0,0xe3,0x00,0x91,0xa1,0x93,0x00,0xd1,0xc9,0xc3,0x06,0x94,0x60,0x12,0x40,0xf9,0xe1,0xe3,0x00,0x91,0xa2,0x93,0x00,0xd1,0x99,0xbd,0x06,0x94,0x7f,0x82,0x02,0x39,0xe0,0x3b,0x40,0xbd,0x00,0xd8,0x21,0x5e,0xa1,0xc3,0x5d,0xbc,0x21,0xd8,0x21,0x5e,0x60,0x06,0x13,0x2d,0xfd,0x7b,0x47,0xa9,0xf4,0x4f,0x46,0xa9,0xf6,0x57,0x45,0xa9,0xff,0x03,0x02,0x91,0xc0,0x03,0x5f,0xd6};
// Native global-poll conversion contract, separate from event/UI Down.
static const unsigned char sc_pick_guard_1701340[]={0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91,0xf3,0x03,0x01,0xaa,0xf4,0x03,0x00,0xaa,0x48,0xa9,0x00,0xb0,0x00,0x0d,0x47,0xf9,0x86,0xf3,0x39,0x94,0x08,0x00,0x78,0x1e,0x88,0x02,0x00,0xb9,0x28,0x00,0x78,0x1e,0x68,0x02,0x00,0xb9,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_16ff864[]={0xef,0x3b,0xb9,0x6d,0xed,0x33,0x01,0x6d,0xeb,0x2b,0x02,0x6d,0xe9,0x23,0x03,0x6d,0xf6,0x57,0x04,0xa9,0xf4,0x4f,0x05,0xa9,0xfd,0x7b,0x06,0xa9,0xfd,0x83,0x01,0x91,0xc0,0x06,0x00,0xb4,0xf5,0x03,0x00,0xaa,0x00,0x04,0x40,0xf9,0x60,0x06,0x00,0xb4,0xf3,0x03,0x02,0xaa,0xf4,0x03,0x01,0xaa,0x20,0x00,0x40,0xbd,0x00,0xa4,0x20,0x0f,0x00,0xd8,0x61,0x5e,0x41,0x00,0x40,0xbd,0x21,0xa4,0x20,0x0f,0x21,0xd8,0x61,0x5e,0x02,0xe4,0x00,0x2f,0x03,0xe4,0x00,0x2f,0x4b,0xf6,0x39,0x94,0x09,0x40,0x60,0x1e,0x28,0x40,0x60,0x1e,0x4b,0x40,0x60,0x1e,0x6c,0x40,0x60,0x1e,0xa0,0x06,0x40,0xf9,0x2d,0xf6,0x39,0x94,0xfd,0x03,0x1d,0xaa,0xe5,0xec,0x39,0x94,0xf6,0x03,0x00,0xaa,0x99,0xf7,0x39,0x94,0x0d,0x40,0x60,0x1e,0x2e,0x40,0x60,0x1e,0x4f,0x40,0x60,0x1e,0x6a,0x40,0x60,0x1e,0xe0,0x03,0x16,0xaa,0xd4,0xec,0x39,0x94,0xa0,0x06,0x40,0xf9,0xc1,0xf7,0x39,0x94,0x00,0x02,0x00,0x34,0xa0,0x06,0x40,0xf9,0x20,0x41,0x60,0x1e,0x01,0x41,0x60,0x1e,0x62,0x41,0x60,0x1e,0x83,0x41,0x60,0x1e,0x3a,0xf6,0x39,0x94,0x09,0x40,0x60,0x1e,0x28,0x40,0x60,0x1e,0xa0,0x06,0x40,0xf9,0xa0,0x41,0x60,0x1e,0xc1,0x41,0x60,0x1e,0xe2,0x41,0x60,0x1e,0x43,0x41,0x60,0x1e,0x32,0xf6,0x39,0x94,0x6a,0x40,0x60,0x1e,0x28,0x01,0x78,0x1e,0x88,0x02,0x00,0xb9,0x40,0x39,0x68,0x1e,0x08,0x00,0x78,0x1e,0x68,0x02,0x00,0xb9,0xfd,0x7b,0x46,0xa9,0xf4,0x4f,0x45,0xa9,0xf6,0x57,0x44,0xa9,0xe9,0x23,0x43,0x6d,0xeb,0x2b,0x42,0x6d,0xed,0x33,0x41,0x6d,0xef,0x3b,0xc7,0x6c,0xc0,0x03,0x5f,0xd6,0xf3,0x03,0x00,0xaa,0xe0,0x03,0x16,0xaa,0xb2,0xec,0x39,0x94,0xe0,0x03,0x13,0xaa,0xf5,0xe9,0x39,0x94};
static const unsigned char sc_pick_guard_153a3ec[]={0xf6,0x57,0xbd,0xa9,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9,0xfd,0x83,0x00,0x91,0xf3,0x03,0x02,0xaa,0xf4,0x03,0x01,0xaa,0xf5,0x03,0x00,0xaa,0xe0,0x03,0x01,0xaa,0xe1,0x03,0x02,0xaa,0x94,0xc9,0x06,0x94,0xa0,0x12,0x40,0xf9,0xe1,0x03,0x14,0xaa,0xe2,0x03,0x13,0xaa,0x64,0xc3,0x06,0x94,0xa8,0x52,0x43,0x39,0x1f,0x05,0x00,0x71,0x01,0x02,0x00,0x54,0x80,0x02,0x40,0xbd,0x00,0xd8,0x21,0x5e,0xa1,0x0a,0x5c,0x2d,0xa3,0x12,0x5d,0x2d,0x20,0x0c,0x00,0x1f,0x01,0x10,0x2c,0x1e,0x00,0x28,0x21,0x1e,0x08,0x00,0x30,0x1e,0x88,0x02,0x00,0xb9,0x60,0x02,0x40,0xbd,0x00,0xd8,0x21,0x5e,0x40,0x10,0x00,0x1f,0x00,0x28,0x21,0x1e,0x08,0x00,0x30,0x1e,0x68,0x02,0x00,0xb9,0xfd,0x7b,0x42,0xa9,0xf4,0x4f,0x41,0xa9,0xf6,0x57,0xc3,0xa8,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_16fa7ac[]={0x68,0xa9,0x00,0xf0,0x08,0x29,0x8f,0xb9,0x00,0x68,0x68,0xf8,0x80,0x00,0x00,0xb4,0x08,0x00,0x40,0xf9,0x01,0x01,0x41,0xf9,0x20,0x00,0x1f,0xd6,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_pick_guard_153bc58[]={0x00,0x44,0x44,0x39,0xc0,0x03,0x5f,0xd6};
static const SCPickCodeGuard sc_pick_code_guards[]={{0x1e92410,1080,sc_pick_guard_2238cb4},{0x22da810,1236,sc_pick_guard_2239534},{0x1e92e24,292,sc_pick_guard_2239ca8},{0x1e931b8,176,sc_pick_guard_223a084},{0x2ede24,8,sc_pick_guard_2238578},{0x1e91cb0,104,sc_pick_guard_2238580},{0x1e1c91c,24,sc_pick_guard_21b9fec},{0x1c5918,136,sc_pick_guard_1c5918},{0x1c5498,1152,sc_pick_guard_1c5498},{0x16ba970,392,sc_pick_guard_16ba970},{0x16baaf8,656,sc_pick_guard_16baaf8},{0x1e923c4,76,sc_pick_guard_2238c68},{0x146f760,132,sc_pick_guard_16fa56c},{0x14706ac,100,sc_pick_guard_16fb564},{0x1470a00,204,sc_pick_guard_16fb92c},{0x12c48cc,264,sc_pick_guard_153b5a8},{0x12c4c1c,684,sc_pick_guard_153b950},{0x1475dac,60,sc_pick_guard_1701340},{0x14744fc,300,sc_pick_guard_16ff864},{0x12c3738,144,sc_pick_guard_153a3ec},{0x146f998,32,sc_pick_guard_16fa7ac},{0x12c4f14,8,sc_pick_guard_153bc58}};

static BOOL sc_contact_pick_ui_startup_prepare(void);

@interface SCContactPickTicket:NSObject
@property(nonatomic,weak) NSWindow *window;
@property uint64_t generation;
@property CGPoint origin,screenOrigin;
@property int32_t pixelX,pixelY,pollPixelX,pollPixelY;
@end
@implementation SCContactPickTicket @end
static uintptr_t sc_pick_base;
static _Atomic(uint64_t) sc_pick_active_generation;
static os_unfair_lock sc_pick_lock=OS_UNFAIR_LOCK_INIT;
static uint64_t sc_pick_generation,sc_pick_epoch;
static struct {
    SCPickIdentities identities;
    int32_t x,y,eventX,eventY;
    SCPickRequest requests[4];
    SCPickCommit completed;
} sc_pick_state;
static __thread SCPickCommit sc_pick_commit_plan;
static unsigned sc_pick_arm_logs;
static _Atomic(unsigned) sc_pick_off_main_logs;
static BOOL sc_pick_observer_main(const char *stage) {
    if(NSThread.isMainThread)return YES;
    if(atomic_fetch_add_explicit(&sc_pick_off_main_logs,1,memory_order_relaxed)<4)
        SHIMLOG("pick-contact observer off-main stage=%s",stage);
    return NO;
}
#ifndef SC_PICK_ORIGINAL_SUBMIT
#define SC_PICK_ORIGINAL_SUBMIT(a,b,c,d,e,f,g) ((void(*)(uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t))(sc_pick_base+0x22da810))(a,b,c,d,e,f,g)
#define SC_PICK_ORIGINAL_UPDATE(a) ((void(*)(uintptr_t))(sc_pick_base+0x1e92e24))(a)
#define SC_PICK_ORIGINAL_DISPATCH(target,a,b,c,d) ((void(*)(uintptr_t,uint32_t,uintptr_t,uintptr_t))(target))(a,b,c,d)
#endif
#ifndef SC_PICK_FLIP_EXPECTED
#define SC_PICK_FLIP_EXPECTED (sc_pick_base+0x14706ac)
#define SC_PICK_BACKING_EXPECTED (sc_pick_base+0x146f760)
#endif
#ifndef SC_PICK_ABSOLUTE
static BOOL sc_pick_absolute(NSWindow *window) {
    SCInputNativeTrace t=sc_input_trace_native(window);
    return t.reason==0&&!t.locked&&!t.relative&&!sc_input_virtual_cursor(NULL);
}
#define SC_PICK_ABSOLUTE(window) sc_pick_absolute(window)
#endif

static BOOL sc_pick_read(uintptr_t address,void *output,size_t size) {
    return address>=4096&&size<=UINTPTR_MAX-address&&
        sc_safe_read(address,output,size)==KERN_SUCCESS;
}
// 0=validated active,1=validated native-inapplicable,2=unknown/invalid.

// Bounded per-contact diagnostics: main-thread only; no idle/frame polling.
// These counters are advisory and never authorize a contact.
static struct {
    uint64_t generation;
    unsigned request, stamped, precommit, planned, dispatch, before, after, published, completed;
    uint32_t requestIndex,requestState,head,states[4];
    int32_t requestXY[2];
} sc_pick_diag;
static unsigned sc_pick_diag_logs;
static void sc_pick_diag_finish(uint64_t generation) {
    if(!NSThread.isMainThread||!generation||sc_pick_diag.generation!=generation||
       atomic_load_explicit(&sc_pick_active_generation,memory_order_acquire)!=generation||
       sc_pick_diag_logs>=128)return;
    SCPickIdentities ids;int32_t expected[2];unsigned stamps=0;BOOL complete=NO;
    os_unfair_lock_lock(&sc_pick_lock);
    ids=sc_pick_state.identities;expected[0]=sc_pick_state.x;expected[1]=sc_pick_state.y;
    for(unsigned i=0;i<4;i++)if(sc_pick_state.requests[i].valid)stamps|=1u<<i;
    complete=sc_pick_state.completed.valid;
    os_unfair_lock_unlock(&sc_pick_lock);
    uint32_t indices[4]={UINT32_MAX,UINT32_MAX,UINT32_MAX,UINT32_MAX};
    uint32_t states[4]={UINT32_MAX,UINT32_MAX,UINT32_MAX,UINT32_MAX};
    int32_t xy[4][2]={{0}};unsigned reads=0;
    if(sc_pick_read(ids.service+0x4e0,indices,sizeof indices))reads|=1;
    for(unsigned i=0;i<4;i++){
        uintptr_t slot=ids.service+0x120+i*0xf0;
        if(sc_pick_read(slot+0x18,&states[i],4)&&sc_pick_read(slot+0x20,xy[i],8))reads|=2u<<i;
    }
    uintptr_t secondary=0,primary=0,table=0,owner=0;uint8_t activity=255,suppressed=255,queued=255,valid=255;
    uint32_t held=UINT32_MAX;BOOL pm=NO;
    if(sc_pick_read(sc_pick_base+0x2a6ab20,&secondary,8)&&secondary>=8){
        primary=secondary-8;
        pm=sc_pick_read(primary,&table,8)&&table==sc_pick_base+0x2911338&&
            sc_pick_read(primary+8,&table,8)&&table==sc_pick_base+0x29113a8&&
            sc_pick_read(primary+0x30,&owner,8)&&owner==ids.service;
        if(pm){sc_pick_read(primary+0x4e,&activity,1);sc_pick_read(primary+0x4f,&suppressed,1);sc_pick_read(primary+0x48,&held,4);}
    }
    sc_pick_read(ids.service+0xa8,&queued,1);sc_pick_read(ids.service+0x100,&valid,1);
    sc_pick_diag_logs++;
    SHIMLOG("pick-contact-summary generation=%llu expected=%d,%d request=%u stamped=%u precommit=%u planned=%u dispatch=%u before=%u after=%u published=%u completed=%u last_request=%u:%u:%d,%d last_precommit=%u:%u,%u,%u,%u live_completed=%d stamps=%x reads=%x indices=%u,%u,%u,%u states=%u,%u,%u,%u xy=%d,%d/%d,%d/%d,%d/%d,%d pm=%d active=%u suppression=%u held=%u queue=%u cache=%u",
        (unsigned long long)generation,expected[0],expected[1],sc_pick_diag.request,sc_pick_diag.stamped,
        sc_pick_diag.precommit,sc_pick_diag.planned,sc_pick_diag.dispatch,sc_pick_diag.before,sc_pick_diag.after,
        sc_pick_diag.published,sc_pick_diag.completed,sc_pick_diag.requestIndex,sc_pick_diag.requestState,
        sc_pick_diag.requestXY[0],sc_pick_diag.requestXY[1],sc_pick_diag.head,sc_pick_diag.states[0],sc_pick_diag.states[1],
        sc_pick_diag.states[2],sc_pick_diag.states[3],complete,stamps,reads,indices[0],indices[1],indices[2],indices[3],
        states[0],states[1],states[2],states[3],xy[0][0],xy[0][1],xy[1][0],xy[1][1],xy[2][0],xy[2][1],xy[3][0],xy[3][1],
        pm,activity,suppressed,held,queued,valid);
}

static unsigned sc_pick_id_snapshot(SCPickIdentities *out) {
    memset(out,0,sizeof *out);uintptr_t table=0;uint8_t enabled=0,queue=0;
    if(!sc_pick_base||!sc_pick_read(sc_pick_base+0x2a6f978,&out->scene,8))return 2;
    if(!out->scene)return 1;
    if(!sc_pick_read(out->scene,&table,8)||table!=sc_pick_base+0x2968e98||
       !sc_pick_read(out->scene+0x6e1,&enabled,1))return 2;
    if(!enabled)return 1;
    if(!sc_pick_read(out->scene+0x80,&out->service,8))return 2;
    if(!out->service)return 1;
    if(!sc_pick_read(out->service+0xa8,&queue,1))return 2;
    if(!queue)return 1;
    if(!sc_pick_read(out->service+0x18,&out->cameraObject,8)||!out->cameraObject)return 2;
    if(!sc_pick_read(sc_pick_base+0x2a6ab58,&out->cameraManager,8))return 2;
    if(out->cameraManager&&(!sc_pick_read(out->cameraManager,&table,8)||
       table!=sc_pick_base+0x28f09a0||!sc_pick_read(out->cameraManager+0x28,&out->activeCamera,8)))return 2;
    // Verify the owner chain after reading, without interpreting unknown camera classes.
    uintptr_t scene=0,service=0,camera=0,manager=0,active=0;uint8_t queueAfter=0,enabledAfter=0;
    if(!sc_pick_read(sc_pick_base+0x2a6f978,&scene,8)||scene!=out->scene||
       !sc_pick_read(scene+0x80,&service,8)||service!=out->service||
       !sc_pick_read(service+0x18,&camera,8)||camera!=out->cameraObject||
       !sc_pick_read(scene+0x6e1,&enabledAfter,1)||!enabledAfter||
       !sc_pick_read(service+0xa8,&queueAfter,1)||!queueAfter||
       !sc_pick_read(sc_pick_base+0x2a6ab58,&manager,8)||manager!=out->cameraManager||
       (manager&&(!sc_pick_read(manager+0x28,&active,8)||active!=out->activeCamera)))return 2;
    return 0;
}
static BOOL sc_pick_pixels(NSWindow *window,CGPoint point,int32_t *x,int32_t *y) {
    if(!NSThread.isMainThread||!window)return NO;
    Class cls=NSClassFromString(@"Sims4Window");
    SEL flip=NSSelectorFromString(@"flippedLocationInWindow:");
    SEL backing=NSSelectorFromString(@"OSXGetPointToBacking:");
    if(object_getClass(window)!=cls||
       (uintptr_t)class_getMethodImplementation(cls,flip)!=SC_PICK_FLIP_EXPECTED||
       (uintptr_t)class_getMethodImplementation(cls,backing)!=SC_PICK_BACKING_EXPECTED)return NO;
    typedef CGPoint(*Convert)(id,SEL,CGPoint);
    CGPoint p=((Convert)objc_msgSend)(window,flip,point);
    p=((Convert)objc_msgSend)(window,backing,p);
    if(p.y<0)return NO; // Original mouseDown rejects negative converted Y.
    // Original Window narrows double to float, Canvas FCVTZS truncates to int.
    float px=(float)p.x,py=(float)p.y;
    if(!isfinite(px)||!isfinite(py)||(double)px<INT32_MIN||(double)px>INT32_MAX||
       (double)py<INT32_MIN||(double)py>INT32_MAX)return NO;
    int32_t input[2]={(int32_t)px,(int32_t)py};
    ptrdiff_t offset=0;uintptr_t canvas=0,table=0;uint8_t transformed=0;
    if(!sc_input_trace_ivar(cls,"mpCanvas","^v",8,&offset)||
       !sc_pick_read((uintptr_t)(__bridge void *)window+(uintptr_t)offset,&canvas,8)||
       !canvas||!sc_pick_read(canvas,&table,8)||table!=sc_pick_base+0x28ed7b0||
       !sc_pick_read(canvas+0xd4,&transformed,1))return NO;
    if(transformed){
        float scale[2],translation[2];
        if(!sc_pick_read(canvas+0xe0,scale,8)||
           !sc_pick_read(canvas+0xe8,translation,8))return NO;
        for(unsigned i=0;i<2;i++){
            if(!isfinite(scale[i])||!isfinite(translation[i]))return NO;
            float product=(float)input[i]*scale[i];
            float shifted=product+translation[i];
            float rounded=floorf(shifted+0.5f);
            if(!isfinite(rounded)||(double)rounded<INT32_MIN||(double)rounded>INT32_MAX)return NO;
            input[i]=(int32_t)rounded;
        }
    }
    *x=input[0];*y=input[1];return YES;
}
// Exact expected coordinates of native153a3ec polling. Event/UI Down keeps
// sc_pick_pixels unchanged. screenOrigin is the captured global Cocoa point,
// supplied explicitly before neutral hover publishes that point to the poll.
#ifndef SC_PICK_POLL_HIDPI_EXPECTED
#define SC_PICK_POLL_HIDPI_EXPECTED (sc_pick_base+0x146f998)
#endif
static BOOL sc_pick_poll_truncate(double value,int32_t *out) {
    // Native FCVTZS is toward zero. Refuse nonfinite/saturating inputs rather
    // than turning an out-of-range point into an apparently valid pixel.
    if(!isfinite(value)||value<INT32_MIN||value>INT32_MAX)return NO;
    *out=(int32_t)value;return YES;
}
static BOOL sc_pick_poll_pixels(NSWindow *window,CGPoint screenOrigin,int32_t *x,int32_t *y) {
    if(!NSThread.isMainThread||!window||!x||!y)return NO;
    Class cls=NSClassFromString(@"Sims4Window");
    SEL hidpi=NSSelectorFromString(@"getUseHiDpi");
    Method method=class_getInstanceMethod(cls,hidpi);
    if(object_getClass(window)!=cls||!method||
       (uintptr_t)method_getImplementation(method)!=SC_PICK_POLL_HIDPI_EXPECTED||
       strcmp(method_getTypeEncoding(method),"B16@0:8")||
       class_getMethodImplementation(cls,@selector(convertRectFromScreen:))!=class_getMethodImplementation(NSWindow.class,@selector(convertRectFromScreen:))||
       class_getMethodImplementation(cls,@selector(convertRectToBacking:))!=class_getMethodImplementation(NSWindow.class,@selector(convertRectToBacking:)))return NO;
    NSView *content=window.contentView;
    if(!content||class_getMethodImplementation(object_getClass(content),@selector(frame))!=class_getMethodImplementation(NSView.class,@selector(frame)))return NO;
    int32_t input[2];
    //1701368/1370: truncate GLOBAL screen points before any rectangle/backing
    // conversion. Half-points must not follow the event Down's later truncation.
    if(!sc_pick_poll_truncate(screenOrigin.x,&input[0])||
       !sc_pick_poll_truncate(screenOrigin.y,&input[1]))return NO;
    CGRect pointRect=[window convertRectFromScreen:CGRectMake(input[0],input[1],0,0)];
    CGRect frame=content.frame;
    ptrdiff_t offset=0;uintptr_t canvas=0,table=0,getter=0;uint8_t hidpiFlag=0,transformed=0;
    // getUseHiDpi16fa7ac follows this exact canvas to slot200. Original getter
    //153bc58 reads byte111; guard its code and slot, then read that flag only.
    if(!sc_input_trace_ivar(cls,"mpCanvas","^v",8,&offset)||
       !sc_pick_read((uintptr_t)(__bridge void *)window+(uintptr_t)offset,&canvas,8)||
       !canvas||!sc_pick_read(canvas,&table,8)||table!=sc_pick_base+0x28ed7b0||
       !sc_pick_read(table+0x200,&getter,8)||getter!=sc_pick_base+0x12c4f14||
       !sc_pick_read(canvas+0x111,&hidpiFlag,1)||hidpiFlag>1)return NO;
    if(hidpiFlag){
        pointRect=[window convertRectToBacking:pointRect];
        frame=[window convertRectToBacking:frame];
    }
    //16ff978/984 quantizes backing X and backing-frame-height minus backing Y.
    if(!isfinite(frame.size.height)||frame.size.height<0||
       !sc_pick_poll_truncate(pointRect.origin.x,&input[0])||
       !sc_pick_poll_truncate(frame.size.height-pointRect.origin.y,&input[1])||
       !sc_pick_read(canvas+0xd4,&transformed,1))return NO;
    if(transformed){
        float scale[2],translation[2];
        if(!sc_pick_read(canvas+0xe0,scale,8)||!sc_pick_read(canvas+0xe8,translation,8))return NO;
        for(unsigned i=0;i<2;i++){
            if(!isfinite(scale[i])||!isfinite(translation[i]))return NO;
            float product=(float)input[i]*scale[i];
            float shifted=product+translation[i];
            float rounded=floorf(shifted+0.5f);
            if(!isfinite(rounded)||(double)rounded<INT32_MIN||(double)rounded>INT32_MAX)return NO;
            input[i]=(int32_t)rounded;
        }
    }
    *x=input[0];*y=input[1];return YES;
}

static SCContactPickDisposition sc_contact_pick_arm(NSWindow *window,CGPoint origin,CGPoint screenOrigin,id *ticket) {
    if(ticket)*ticket=nil;
    if(!ticket||!NSThread.isMainThread)return SCContactPickReject;
    SCPickIdentities ids;unsigned applicability=sc_pick_id_snapshot(&ids);
    if(applicability==1)return SCContactPickNativeBypass;
    if(applicability!=0)return SCContactPickReject;
    if(!SC_PICK_ABSOLUTE(window))return SCContactPickReject;
    int32_t x,y,pollX,pollY;
    if(!sc_pick_pixels(window,origin,&x,&y)||!sc_pick_poll_pixels(window,screenOrigin,&pollX,&pollY))return SCContactPickReject;
    SCContactPickTicket *t=[SCContactPickTicket new];t.window=window;t.origin=origin;t.screenOrigin=screenOrigin;
    t.pixelX=x;t.pixelY=y;t.pollPixelX=pollX;t.pollPixelY=pollY;
    os_unfair_lock_lock(&sc_pick_lock);
    // Only one contact may own the native hover/poll origin at a time.
    if(atomic_load_explicit(&sc_pick_active_generation,memory_order_relaxed)){
        os_unfair_lock_unlock(&sc_pick_lock);return SCContactPickReject;
    }
    t.generation=++sc_pick_generation;if(!t.generation)t.generation=++sc_pick_generation;
    memset(&sc_pick_diag,0,sizeof sc_pick_diag);sc_pick_diag.generation=t.generation;
    memset(&sc_pick_state,0,sizeof sc_pick_state);sc_pick_state.identities=ids;
    sc_pick_state.x=pollX;sc_pick_state.y=pollY;sc_pick_state.eventX=x;sc_pick_state.eventY=y;
    atomic_store_explicit(&sc_pick_active_generation,t.generation,memory_order_release);
    os_unfair_lock_unlock(&sc_pick_lock);*ticket=t;
    if(sc_pick_arm_logs++<32)SHIMLOG("pick-contact arm generation=%llu pixel=%d,%d event_pixel=%d,%d",(unsigned long long)t.generation,pollX,pollY,x,y);
    return SCContactPickWait;
}
static void sc_contact_pick_disarm(id ticket) {
    if(![ticket isKindOfClass:SCContactPickTicket.class])return;
    uint64_t g=((SCContactPickTicket *)ticket).generation;
    sc_pick_diag_finish(g);
    os_unfair_lock_lock(&sc_pick_lock);
    if(g&&atomic_load_explicit(&sc_pick_active_generation,memory_order_relaxed)==g){
        atomic_store_explicit(&sc_pick_active_generation,0,memory_order_release);
        memset(&sc_pick_state,0,sizeof sc_pick_state);
    }
    os_unfair_lock_unlock(&sc_pick_lock);
}
// PickManager's getter enriches entity fields. Only invariant XY and ray bytes
// can be compared directly to raw cache; never require forged middle fields.
static BOOL sc_pick_consumer_matches(uintptr_t service,const unsigned char result[80]) {
    uintptr_t secondary=0,primary=0,table=0,owner=0,verify=0;uint8_t active=0;
    if(!sc_pick_read(sc_pick_base+0x2a6ab20,&secondary,8)||secondary<8)return NO;
    primary=secondary-8;
    if(!sc_pick_read(primary,&table,8)||table!=sc_pick_base+0x2911338||
       !sc_pick_read(primary+8,&table,8)||table!=sc_pick_base+0x29113a8||
       !sc_pick_read(primary+0x30,&owner,8)||owner!=service||
       !sc_pick_read(primary+0x4e,&active,1)||active!=1)return NO;
    unsigned char xy[8],ray[16];
    if(!sc_pick_read(primary+0x60,xy,sizeof xy)||!sc_pick_read(primary+0xa0,ray,sizeof ray)||
       memcmp(xy,result,8)||memcmp(ray,result+0x40,16))return NO;
    return sc_pick_read(sc_pick_base+0x2a6ab20,&verify,8)&&verify==secondary&&
       sc_pick_read(primary+0x30,&owner,8)&&owner==service;
}
static BOOL sc_contact_pick_ready(id ticket,NSWindow *window,CGPoint origin,CGPoint screenOrigin) {
    if(!NSThread.isMainThread||![ticket isKindOfClass:SCContactPickTicket.class])return NO;
    SCContactPickTicket *t=ticket;uint64_t g=t.generation;
    if(!g||t.window!=window||!CGPointEqualToPoint(t.origin,origin)||!CGPointEqualToPoint(t.screenOrigin,screenOrigin)||
       atomic_load_explicit(&sc_pick_active_generation,memory_order_acquire)!=g)return NO;
    if(!SC_PICK_ABSOLUTE(window))return NO;
    SCPickIdentities ids;if(sc_pick_id_snapshot(&ids)!=0)return NO;
    int32_t x,y,pollX,pollY;
    if(!sc_pick_pixels(window,origin,&x,&y)||x!=t.pixelX||y!=t.pixelY||
       !sc_pick_poll_pixels(window,screenOrigin,&pollX,&pollY)||pollX!=t.pollPixelX||pollY!=t.pollPixelY)return NO;
    os_unfair_lock_lock(&sc_pick_lock);SCPickCommit p=sc_pick_state.completed;
    BOOL okay=p.valid&&p.generation==g&&sc_pick_ids_equal(p.identities,ids)&&
        atomic_load_explicit(&sc_pick_active_generation,memory_order_relaxed)==g;
    os_unfair_lock_unlock(&sc_pick_lock);
    if(!okay)return NO;
    unsigned char raw[80];uint8_t valid=0;SCPickIdentities after;
    return sc_pick_read(ids.service+0x100,&valid,1)&&valid==1&&
        sc_pick_read(ids.service+0xb0,raw,sizeof raw)&&!memcmp(raw,p.result,80)&&
        sc_pick_consumer_matches(ids.service,raw)&&sc_pick_id_snapshot(&after)==0&&sc_pick_ids_equal(ids,after);
}
static void sc_pick_observe_request(uintptr_t service,uint64_t generation) {
    if(!generation||!sc_pick_observer_main("request"))return;
    if(sc_pick_diag.generation==generation)sc_pick_diag.request++;
    SCPickIdentities ids;if(sc_pick_id_snapshot(&ids)!=0||ids.service!=service)return;
    uint32_t index=4;unsigned char slot[0xf0];
    if(!sc_pick_read(service+0x4e8,&index,4)||index>=4||
       !sc_pick_read(service+0x120+index*0xf0,slot,sizeof slot))return;
    uint32_t state=0;int32_t xy[2];float pose[16];
    memcpy(&state,slot+0x18,4);memcpy(xy,slot+0x20,8);memcpy(pose,slot+0x70,64);
    if(sc_pick_diag.generation==generation){sc_pick_diag.requestIndex=index;sc_pick_diag.requestState=state;memcpy(sc_pick_diag.requestXY,xy,8);}
    if(state!=1||!sc_pick_pose_finite(pose))return;
    uint32_t verify=4;if(!sc_pick_read(service+0x4e8,&verify,4)||verify!=index)return;
    os_unfair_lock_lock(&sc_pick_lock);
    if(atomic_load_explicit(&sc_pick_active_generation,memory_order_relaxed)!=generation){
        os_unfair_lock_unlock(&sc_pick_lock);return;
    }
    if(
       sc_pick_ids_equal(sc_pick_state.identities,ids)&&
       sc_pick_origin_xy_matches(xy[0],xy[1],sc_pick_state.x,sc_pick_state.y,
                                 sc_pick_state.eventX,sc_pick_state.eventY)){
        SCPickRequest r={0};r.valid=true;r.generation=generation;r.epoch=++sc_pick_epoch;
        r.identities=ids;r.x=xy[0];r.y=xy[1];memcpy(r.pose,pose,64);
        sc_pick_state.requests[index]=r;
        if(sc_pick_diag.generation==generation)sc_pick_diag.stamped++;
    }else memset(&sc_pick_state.requests[index],0,sizeof(SCPickRequest));
    os_unfair_lock_unlock(&sc_pick_lock);
}
static void sc_pick_observe_precommit(uintptr_t service,uint64_t generation) {
    memset(&sc_pick_commit_plan,0,sizeof sc_pick_commit_plan);
    if(!generation||!sc_pick_observer_main("precommit"))return;
    if(sc_pick_diag.generation==generation)sc_pick_diag.precommit++;
    SCPickIdentities ids;if(sc_pick_id_snapshot(&ids)!=0||ids.service!=service)return;
    uint32_t head=4,states[4],verify=4;unsigned char ring[4][0xf0],results[4][80];float poses[4][16];
    if(!sc_pick_read(service+0x4e0,&head,4)||head>=4||
       !sc_pick_read(service+0x120,ring,sizeof ring))return;
    for(unsigned i=0;i<4;i++){memcpy(&states[i],ring[i]+0x18,4);memcpy(results[i],ring[i]+0x20,80);memcpy(poses[i],ring[i]+0x70,64);}
    if(!sc_pick_read(service+0x4e0,&verify,4)||verify!=head)return;
    os_unfair_lock_lock(&sc_pick_lock);
    if(atomic_load_explicit(&sc_pick_active_generation,memory_order_relaxed)==generation)
        sc_pick_commit_plan=sc_pick_plan(head,states,results,poses,sc_pick_state.requests,generation,ids);
    if(sc_pick_diag.generation==generation){sc_pick_diag.head=head;memcpy(sc_pick_diag.states,states,sizeof states);if(sc_pick_commit_plan.valid)sc_pick_diag.planned++;}
    os_unfair_lock_unlock(&sc_pick_lock);
}
static BOOL sc_pick_plan_current(SCPickCommit *p) {
    uint64_t generation=atomic_load_explicit(&sc_pick_active_generation,memory_order_acquire);
    if(!NSThread.isMainThread||!p->valid||p->generation!=generation)return NO;
    SCPickIdentities ids;if(sc_pick_id_snapshot(&ids)!=0)return NO;
    uint32_t head=4;unsigned char result[80];uint8_t valid=0;
    if(!sc_pick_read(ids.service+0x100,&valid,1)||valid!=1||
       !sc_pick_read(ids.service+0x4e0,&head,4)||!sc_pick_read(ids.service+0xb0,result,80))return NO;
    os_unfair_lock_lock(&sc_pick_lock);
    BOOL matches=sc_pick_commit_matches(p,generation,ids,head,result,&sc_pick_state.requests[p->slot]);
    os_unfair_lock_unlock(&sc_pick_lock);return matches;
}
static BOOL sc_contact_pick_if_callsite(uintptr_t a0,uintptr_t a1,uintptr_t a2,uintptr_t a3,uintptr_t a4,uintptr_t a5,uintptr_t a6,uintptr_t caller,uintptr_t *result) {
    if(!sc_pick_base)return NO;
    uint64_t generation=atomic_load_explicit(&sc_pick_active_generation,memory_order_acquire);
    if(caller==sc_pick_base+0x1e926f0){
        // Exact original seven integer arguments; native return is unused.
        SC_PICK_ORIGINAL_SUBMIT(a0,a1,a2,a3,a4,a5,a6);
        if(generation)sc_pick_observe_request(a0,generation);
        *result=0;return YES;
    }
    if(caller==sc_pick_base+0x1e931cc){
        SC_PICK_ORIGINAL_UPDATE(a0);
        if(generation)sc_pick_observe_precommit(a0,generation);
        *result=0;return YES;
    }
    if(caller==sc_pick_base+0x1e93250){
        // The replaced instruction was MOV x3,0. a3 at entry is unspecified;
        // explicitly recreate zero. RET patch prevents duplicate taildispatch.
        if((uint32_t)a1!=0x16b6fa0b||a4!=sc_pick_base+0x1c5918)
            sc_dlc_native_fatal("pick completion bridge target/event mismatch");
        SCPickCommit p=sc_pick_commit_plan;sc_pick_commit_plan.valid=false;
        BOOL before=generation&&a2==p.identities.service&&sc_pick_plan_current(&p);
        BOOL diagnostic=NSThread.isMainThread&&generation&&sc_pick_diag.generation==generation;
        if(diagnostic){sc_pick_diag.dispatch++;if(before)sc_pick_diag.before++;}
        SC_PICK_ORIGINAL_DISPATCH(a4,a0,(uint32_t)a1,a2,0);
        BOOL after=before&&sc_pick_plan_current(&p);
        BOOL published=after&&sc_pick_consumer_matches(a2,p.result);
        if(diagnostic&&sc_pick_diag.generation==generation){if(after)sc_pick_diag.after++;if(published)sc_pick_diag.published++;}
        if(published){
            os_unfair_lock_lock(&sc_pick_lock);
            if(atomic_load_explicit(&sc_pick_active_generation,memory_order_relaxed)==p.generation){
                sc_pick_state.completed=p;
                if(sc_pick_diag.generation==generation)sc_pick_diag.completed++;
            }
            os_unfair_lock_unlock(&sc_pick_lock);
            // Source callback's contract is enqueue-only (one async main hop).
            sc_contact_pick_changed();
        }
        *result=0;return YES;
    }
    return NO;
}
static BOOL sc_contact_pick_startup_prepare(void) {
    sc_pick_base=0;
    const struct mach_header *header=_dyld_get_image_header(0);
    uintptr_t base=(uintptr_t)header;
    if(!base||!sc_main_uuid_ok(header))return NO;
    for(size_t i=0;i<sizeof sc_pick_code_guards/sizeof sc_pick_code_guards[0];i++){
        const SCPickCodeGuard *g=&sc_pick_code_guards[i];unsigned char bytes[4096];
        if(g->size>sizeof bytes||!sc_pick_read(base+g->offset,bytes,g->size)||memcmp(bytes,g->bytes,g->size))return NO;
    }
    sc_pick_base=base;return sc_contact_pick_ui_startup_prepare();
}

// Compose immediately after SCContactPickNative.inc. The caller owns lifecycle,
// geometry, arbitration and paired primary input. This query emits no input.
// Exact unchanged native spans from Main; validate once after UUID validation.
typedef struct {uintptr_t offset;size_t size;const unsigned char *bytes;} SCUIContactGuard;
static const unsigned char sc_ui_contact_guard_0[]={0xff,0x43,0x01,0xd1,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9,0xfd,0x7b,0x04,0xa9,0xfd,0x03,0x01,0x91,0xf4,0x03,0x02,0xaa,0xf3,0x03,0x00,0xaa,0x00,0x00,0x80,0x52,0x08,0x10,0x8b,0x52,0xc8,0x50,0xa8,0x72,0x3f,0x00,0x08,0x6b,0xad,0x02,0x00,0x54,0xa8,0x39,0x8c,0x52,0x68,0x22,0xa9,0x72,0x3f,0x00,0x08,0x6b,0x2d,0x07,0x00,0x54,0x48,0x5f,0x87,0x52,0xa8,0xf8,0xac,0x72,0x3f,0x00,0x08,0x6b,0x6c,0x0c,0x00,0x54,0xc8,0x39,0x8c,0x52,0x68,0x22,0xa9,0x72,0x3f,0x00,0x08,0x6b,0xa0,0x0a,0x00,0x54,0x48,0x02,0x83,0x52,0x88,0x37,0xab,0x72,0x3f,0x00,0x08,0x6b,0xe1,0x20,0x00,0x54,0x88,0x02,0x40,0x39,0x88,0x1b,0x00,0x36,0x00,0x00,0x80,0x52,0x03,0x01,0x00,0x14,0xc8,0x12,0x93,0x52,0xc8,0xbe,0xb3,0x72,0x3f,0x00,0x08,0x6b,0x4c,0x06,0x00,0x54,0xe8,0x17,0x8e,0x52,0x28,0x19,0xb0,0x72,0x3f,0x00,0x08,0x6b,0xc0,0x10,0x00,0x54,0x48,0x92,0x8b,0x52,0x08,0x92,0xb1,0x72,0x3f,0x00,0x08,0x6b,0xc0,0x06,0x00,0x54,0x28,0x87,0x94,0x52,0x48,0x2b,0xb2,0x72,0x3f,0x00,0x08,0x6b,0x61,0x1e,0x00,0x54,0x80,0x02,0x40,0xfd,0x60,0x12,0x00,0xfd,0xe9,0x63,0x00,0x91,0x68,0xd6,0x42,0xa9,0xe8,0x27,0x00,0xa9,0xe9,0x03,0x00,0x91,0x69,0x16,0x00,0xf9,0x76,0x1e,0x40,0xf9,0xbf,0x02,0x16,0xeb,0x20,0x15,0x00,0x54,0xa0,0x02,0x40,0xf9,0xe0,0x0f,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x21,0x87,0x94,0x52,0x41,0x2b,0xb2,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x60,0x14,0x00,0x35,0xff,0x0f,0x00,0xf9,0xb5,0x42,0x00,0x91,0xbf,0x02,0x16,0xeb,0x81,0xfe,0xff,0x54,0x64,0x00,0x00,0x14,0x28,0x10,0x8b,0x52,0xc8,0x50,0xa8,0x72,0x3f,0x00,0x08,0x6b,0x20,0x04,0x00,0x54,0x28,0x4e,0x9d,0x52,0x48,0xb1,0xa8,0x72,0x3f,0x00,0x08,0x6b,0xa0,0x03,0x00,0x54,0xe8,0xb0,0x82,0x52,0x48,0x0c,0xa9,0x72,0x3f,0x00,0x08,0x6b,0x20,0x03,0x00,0x54,0xce,0x00,0x00,0x14,0xe8,0x12,0x93,0x52,0xc8,0xbe,0xb3,0x72,0x3f,0x00,0x08,0x6b,0xa0,0x0d,0x00,0x54,0xa8,0x02,0x87,0x52,0x88,0xa4,0xb4,0x72,0x3f,0x00,0x08,0x6b,0x00,0x02,0x00,0x54,0x28,0x72,0x88,0x52,0xc8,0x25,0xa8,0x72,0x3f,0x00,0x08,0x6b,0x41,0x18,0x00,0x54,0x80,0x02,0x40,0xfd,0x60,0x12,0x00,0xfd,0xe0,0x03,0x13,0xaa,0xe2,0x03,0x14,0xaa,0x55,0x01,0x00,0x94,0x20,0x00,0x80,0x52,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xe0,0x03,0x13,0xaa,0xe2,0x03,0x14,0xaa,0x23,0x00,0x80,0x52,0xb8,0x00,0x00,0x94,0x20,0x00,0x80,0x52,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x68,0x5f,0x87,0x52,0xa8,0xf8,0xac,0x72,0x3f,0x00,0x08,0x6b,0xa0,0x03,0x00,0x54,0x08,0x28,0x8e,0x52,0x88,0x12,0xad,0x72,0x3f,0x00,0x08,0x6b,0xa1,0x14,0x00,0x54,0x68,0x72,0x40,0xb9,0x88,0x0f,0x00,0x34,0x14,0x00,0x80,0x52,0x35,0x00,0x80,0x52,0x03,0x00,0x00,0x14,0x94,0x06,0x00,0x11,0xe8,0x0e,0x00,0x34,0xb6,0x22,0xd4,0x1a,0xdf,0x02,0x08,0x6a,0x80,0xff,0xff,0x54,0xff,0xff,0x01,0x29,0xf4,0x0b,0x00,0xb9,0x60,0x12,0x40,0xfd,0xe0,0x03,0x00,0xfd,0xff,0x53,0x00,0x39,0xe2,0x03,0x00,0x91,0xe0,0x03,0x13,0xaa,0x21,0x72,0x88,0x52,0xc1,0x25,0xa8,0x72,0x29,0x01,0x00,0x94,0x68,0x72,0x40,0xb9,0x08,0x01,0x36,0x0a,0x68,0x72,0x00,0xb9,0xee,0xff,0xff,0x17,0xe9,0x63,0x00,0x91,0x68,0xd6,0x42,0xa9,0xe8,0x27,0x00,0xa9,0xe9,0x03,0x00,0x91,0x69,0x16,0x00,0xf9,0x76,0x1e,0x40,0xf9,0xbf,0x02,0x16,0xeb,0xa0,0x08,0x00,0x54,0xa0,0x02,0x40,0xf9,0xe0,0x0f,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x61,0x5f,0x87,0x52,0xa1,0xf8,0xac,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xe0,0x07,0x00,0x35,0xff,0x0f,0x00,0xf9,0xb5,0x42,0x00,0x91,0xbf,0x02,0x16,0xeb,0x81,0xfe,0xff,0x54,0x14,0x00,0x80,0xd2,0x3a,0x00,0x00,0x14,0x80,0x02,0x40,0xfd,0x60,0x12,0x00,0xfd,0xe9,0x63,0x00,0x91,0x68,0xd6,0x42,0xa9,0xe8,0x27,0x00,0xa9,0xe9,0x03,0x00,0x91,0x69,0x16,0x00,0xf9,0x76,0x1e,0x40,0xf9,0xbf,0x02,0x16,0xeb,0xa0,0x04,0x00,0x54,0xa0,0x02,0x40,0xf9,0xe0,0x0f,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe1,0x17,0x8e,0x52,0x21,0x19,0xb0,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x60,0x03,0x00,0x37,0xff,0x0f,0x00,0xf9,0xb5,0x42,0x00,0x91,0xbf,0x02,0x16,0xeb,0x81,0xfe,0xff,0x54,0x16,0x00,0x00,0x14,0xe9,0x63,0x00,0x91,0x68,0xd6,0x42,0xa9,0xe8,0x27,0x00,0xa9,0xe9,0x03,0x00,0x91,0x69,0x16,0x00,0xf9,0x76,0x1e,0x40,0xf9,0xbf,0x02,0x16,0xeb,0xe0,0x01,0x00,0x54,0xa0,0x02,0x40,0xf9,0xe0,0x0f,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe1,0x12,0x93,0x52,0xc1,0xbe,0xb3,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xa0,0x00,0x00,0x37,0xff,0x0f,0x00,0xf9,0xb5,0x42,0x00,0x91,0xbf,0x02,0x16,0xeb,0x81,0xfe,0xff,0x54,0xe8,0x03,0x40,0xf9,0x68,0x16,0x00,0xf9,0x20,0x00,0x80,0x52,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x68,0x16,0x00,0xf9,0x73,0xe2,0x01,0x91,0x0e,0x00,0x00,0x14,0xf4,0x0f,0x40,0xf9,0xe8,0x03,0x40,0xf9,0x68,0x16,0x00,0xf9,0x60,0x8e,0x47,0xf8,0x20,0x01,0x00,0xb4,0x9f,0x02,0x00,0xeb,0xe0,0x00,0x00,0x54,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x01,0x28,0x8e,0x52,0x81,0x12,0xad,0x72,0x02,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x74,0x02,0x00,0xf9,0x20,0x00,0x80,0x52,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x68,0x96,0x40,0xb9,0x28,0x03,0x00,0x35,0x00,0x00,0x80,0x52,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x29,0x08,0x40,0xf9,0x09,0x01,0x00,0xf9,0x60,0x92,0x02,0x91,0x02,0x03,0x80,0x52,0x6f,0x2f,0x79,0x97,0x68,0x96,0x40,0xb9,0x08,0x05,0x00,0x51,0x68,0x96,0x00,0xb9,0x88,0x02,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe2,0x03,0x00,0x91,0xe0,0x03,0x14,0xaa,0xa1,0x02,0x87,0x52,0x81,0xa4,0xb4,0x72,0x00,0x01,0x3f,0xd6,0x00,0x00,0x80,0x52,0x68,0x96,0x40,0xb9,0x08,0x02,0x00,0x34,0x68,0x46,0x40,0xf9,0x09,0x01,0x40,0xf9,0x89,0x00,0x00,0xb5,0x0a,0x21,0x00,0x91,0x49,0x85,0x40,0xf8,0xe9,0xff,0xff,0xb4,0x34,0x05,0x40,0xf9,0xff,0x7f,0x00,0xa9,0x29,0x01,0x40,0xb9,0xe9,0x03,0x00,0xb9,0x01,0x01,0x40,0xf9,0x61,0xfc,0xff,0xb5,0x01,0x8d,0x40,0xf8,0xe1,0xff,0xff,0xb4,0xe0,0xff,0xff,0x17,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_ui_contact_guard_1[]={0xff,0x83,0x01,0xd1,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9,0xf4,0x4f,0x04,0xa9,0xfd,0x7b,0x05,0xa9,0xfd,0x43,0x01,0x91,0xf4,0x03,0x02,0xaa,0xf3,0x03,0x00,0xaa,0x08,0x87,0x94,0x52,0x48,0x2b,0xb2,0x72,0x3f,0x00,0x08,0x6b,0x6d,0x04,0x00,0x54,0x28,0x87,0x94,0x52,0x48,0x2b,0xb2,0x72,0x3f,0x00,0x08,0x6b,0x20,0x01,0x00,0x54,0x28,0x72,0x88,0x52,0xc8,0x25,0xa8,0x72,0x3f,0x00,0x08,0x6b,0xc0,0x07,0x00,0x54,0x68,0x5f,0x87,0x52,0xa8,0xf8,0xac,0x72,0x3f,0x00,0x08,0x6b,0x21,0x02,0x00,0x54,0xe0,0x03,0x13,0xaa,0xe2,0x03,0x14,0xaa,0x23,0x00,0x80,0x52,0x52,0xff,0xff,0x97,0xf4,0x03,0x00,0xaa,0x60,0x3e,0x40,0xf9,0x20,0x01,0x00,0xb4,0x9f,0x02,0x00,0xeb,0xe0,0x00,0x00,0x54,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x01,0x28,0x8e,0x52,0x81,0x12,0xad,0x72,0x02,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x74,0x3e,0x00,0xf9,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xe8,0x17,0x8e,0x52,0x28,0x19,0xb0,0x72,0x3f,0x00,0x08,0x6b,0x20,0x08,0x00,0x54,0x48,0x92,0x8b,0x52,0x08,0x92,0xb1,0x72,0x3f,0x00,0x08,0x6b,0x61,0xfe,0xff,0x54,0x69,0x72,0x40,0xb9,0x88,0x0a,0x40,0xb9,0x29,0x25,0xc8,0x1a,0xe9,0xfd,0x07,0x37,0xea,0x63,0x00,0x91,0x69,0xd6,0x42,0xa9,0xe9,0xab,0x00,0xa9,0xea,0x23,0x00,0x91,0x6a,0x16,0x00,0xf9,0x76,0x1e,0x40,0xf9,0xbf,0x02,0x16,0xeb,0x80,0x10,0x00,0x54,0xa0,0x02,0x40,0xf9,0xe0,0x0f,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x41,0x92,0x8b,0x52,0x01,0x92,0xb1,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xe0,0x0f,0x00,0x35,0xff,0x0f,0x00,0xf9,0xb5,0x42,0x00,0x91,0xbf,0x02,0x16,0xeb,0x81,0xfe,0xff,0x54,0x08,0x00,0x80,0xd2,0x7a,0x00,0x00,0x14,0x75,0x22,0x01,0x91,0x88,0x0a,0x40,0xb9,0xa0,0x7a,0x68,0xf8,0x60,0x07,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x21,0x72,0x88,0x52,0xc1,0x25,0xa8,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x68,0x5a,0x40,0xf9,0x17,0x01,0x40,0xf9,0xf6,0x03,0x08,0xaa,0x97,0x00,0x00,0xb5,0xf6,0x03,0x08,0xaa,0xd7,0x8e,0x40,0xf8,0xf7,0xff,0xff,0xb4,0x69,0xba,0x40,0xb9,0x18,0x79,0x69,0xf8,0xff,0x02,0x18,0xeb,0xe0,0x07,0x00,0x54,0xe0,0x02,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x21,0x72,0x88,0x52,0xc1,0x25,0xa8,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xf7,0x06,0x40,0xf9,0xd7,0xfe,0xff,0xb5,0xd7,0x8e,0x40,0xf8,0xf7,0xff,0xff,0xb4,0xf3,0xff,0xff,0x17,0xe9,0x63,0x00,0x91,0x68,0xd6,0x42,0xa9,0xe8,0xa7,0x00,0xa9,0xe9,0x23,0x00,0x91,0x69,0x16,0x00,0xf9,0x76,0x1e,0x40,0xf9,0xbf,0x02,0x16,0xeb,0xe0,0x01,0x00,0x54,0xa0,0x02,0x40,0xf9,0xe0,0x0f,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe1,0x17,0x8e,0x52,0x21,0x19,0xb0,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xa0,0x00,0x00,0x37,0xff,0x0f,0x00,0xf9,0xb5,0x42,0x00,0x91,0xbf,0x02,0x16,0xeb,0x81,0xfe,0xff,0x54,0xe8,0x07,0x40,0xf9,0x68,0x16,0x00,0xf9,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xe9,0x63,0x00,0x91,0x68,0xda,0x42,0xa9,0xe8,0xa7,0x00,0xa9,0xe9,0x23,0x00,0x91,0x69,0x16,0x00,0xf9,0x77,0x1e,0x40,0xf9,0xdf,0x02,0x17,0xeb,0xa0,0x01,0x00,0x54,0xc0,0x06,0x41,0xf8,0xe0,0x0f,0x00,0xf9,0x08,0x00,0x40,0xf9,0x08,0x09,0x40,0xf9,0x21,0x72,0x88,0x52,0xc1,0x25,0xa8,0x72,0xe2,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xff,0x0f,0x00,0xf9,0xdf,0x02,0x17,0xeb,0xc1,0xfe,0xff,0x54,0xe8,0x07,0x40,0xf9,0x68,0x16,0x00,0xf9,0x88,0x0a,0x40,0xb9,0xbf,0x7a,0x28,0xf8,0x29,0x00,0x80,0x52,0x28,0x21,0xc8,0x1a,0x69,0x72,0x40,0xb9,0x28,0x01,0x28,0x6a,0x68,0x72,0x00,0xb9,0xa1,0xef,0xff,0x54,0x74,0xba,0x40,0xb9,0x34,0x02,0x00,0x34,0x15,0x00,0x80,0xd2,0x76,0x5a,0x40,0xf9,0x05,0x00,0x00,0x14,0xdf,0x7a,0x35,0xf8,0xb5,0x06,0x00,0x91,0xbf,0x02,0x14,0xeb,0x40,0x01,0x00,0x54,0xc1,0x7a,0x75,0xf8,0x61,0xff,0xff,0xb4,0x37,0x04,0x40,0xf9,0x60,0x32,0x03,0x91,0x02,0x02,0x80,0x52,0x00,0x2e,0x79,0x97,0xe1,0x03,0x17,0xaa,0x77,0xff,0xff,0xb5,0xf4,0xff,0xff,0x17,0x7f,0xbe,0x00,0xb9,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x69,0x16,0x00,0xf9,0x69,0x0e,0x08,0x8b,0x35,0x8d,0x44,0xf8,0x09,0x00,0x00,0x14,0xe8,0x0f,0x40,0xf9,0xe9,0x07,0x40,0xf9,0x8a,0x0a,0x40,0xb9,0x69,0x16,0x00,0xf9,0x69,0x0e,0x0a,0x8b,0x35,0x8d,0x44,0xf8,0xbf,0x02,0x08,0xeb,0xe0,0x01,0x00,0x54,0x28,0x01,0x00,0xf9,0x68,0x02,0x40,0xf9,0x08,0x19,0x40,0xf9,0xe0,0x03,0x13,0xaa,0xe1,0x03,0x15,0xaa,0x00,0x01,0x3f,0xd6,0x15,0x01,0x00,0xb4,0xa8,0x02,0x40,0xf9,0x08,0x09,0x40,0xf9,0xe0,0x03,0x15,0xaa,0x01,0x28,0x8e,0x52,0x81,0x12,0xad,0x72,0x02,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x88,0x0a,0x40,0xb9,0x29,0x00,0x80,0x52,0x28,0x21,0xc8,0x1a,0x69,0x72,0x40,0xb9,0x28,0x01,0x08,0x2a,0x68,0x72,0x00,0xb9,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_ui_contact_guard_2[]={0xff,0x83,0x01,0xd1,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9,0xf4,0x4f,0x04,0xa9,0xfd,0x7b,0x05,0xa9,0xfd,0x43,0x01,0x91,0xf4,0x03,0x02,0xaa,0xf5,0x03,0x01,0xaa,0xf3,0x03,0x00,0xaa,0x00,0x08,0x40,0xf9,0xe0,0x00,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x3d,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x60,0x00,0x00,0xb4,0x08,0x00,0x41,0x39,0x88,0x0c,0x00,0x36,0x00,0x00,0x80,0x52,0x08,0x72,0x88,0x52,0xc8,0x25,0xa8,0x72,0xbf,0x02,0x08,0x6b,0x4c,0x02,0x00,0x54,0x88,0x02,0x87,0x52,0x88,0xa4,0xb4,0x72,0xbf,0x02,0x08,0x6b,0x6c,0x03,0x00,0x54,0x08,0x87,0x94,0x52,0x48,0x2b,0xb2,0x72,0xbf,0x02,0x08,0x6b,0xcc,0x21,0x00,0x54,0xe8,0x17,0x8e,0x52,0x28,0x19,0xb0,0x72,0xbf,0x02,0x08,0x6b,0x20,0x1f,0x00,0x54,0x48,0x92,0x8b,0x52,0x08,0x92,0xb1,0x72,0xbf,0x02,0x08,0x6b,0xc0,0x22,0x00,0x54,0x48,0x00,0x00,0x14,0xa8,0x39,0x8c,0x52,0x68,0x22,0xa9,0x72,0xbf,0x02,0x08,0x6b,0x8d,0x0a,0x00,0x54,0xa8,0xf8,0x89,0x52,0x08,0xe8,0xab,0x72,0xbf,0x02,0x08,0x6b,0x0c,0x1c,0x00,0x54,0xc8,0x39,0x8c,0x52,0x68,0x22,0xa9,0x72,0xbf,0x02,0x08,0x6b,0xa1,0x19,0x00,0x54,0x09,0x00,0x00,0x14,0x88,0x15,0x81,0x52,0x68,0xd7,0xa6,0x72,0xbf,0x02,0x08,0x6b,0x4c,0x13,0x00,0x54,0xa8,0x02,0x87,0x52,0x88,0xa4,0xb4,0x72,0xbf,0x02,0x08,0x6b,0x81,0x0f,0x00,0x54,0x80,0x02,0x40,0xb9,0x67,0x02,0x00,0x94,0x1f,0x4c,0x00,0x71,0xa2,0x00,0x00,0x54,0x28,0x00,0x80,0x52,0xe8,0x00,0xa0,0x72,0x08,0x25,0xc0,0x1a,0x48,0x20,0x00,0x37,0xc8,0x39,0x8c,0x52,0x68,0x22,0xa9,0x72,0xbf,0x02,0x08,0x6b,0xa9,0x00,0x80,0x52,0x29,0x05,0x89,0x1a,0xe9,0x03,0x00,0xb9,0xe0,0x0b,0x00,0xb9,0xff,0x33,0x00,0x39,0xff,0x13,0x00,0xb9,0xff,0x53,0x00,0x39,0x89,0x22,0x40,0x39,0x2a,0x01,0x1e,0x12,0x8b,0x36,0x40,0x39,0x0c,0x08,0x80,0x52,0x7f,0x01,0x00,0x71,0x8b,0x11,0x9f,0x1a,0x2b,0x05,0x01,0x33,0x6a,0x01,0x0a,0x2a,0x2a,0x01,0x1f,0x33,0xea,0x13,0x00,0x39,0x69,0x00,0x10,0x36,0x29,0x01,0x1f,0x53,0x69,0x1d,0x00,0x35,0xbf,0x02,0x08,0x6b,0x61,0x01,0x00,0x54,0x26,0xb7,0x80,0x97,0x20,0x01,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x21,0x40,0xf9,0x61,0x30,0x86,0x52,0xa1,0x37,0xa1,0x72,0x02,0x00,0x80,0xd2,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x60,0x0a,0x40,0xf9,0x82,0x32,0x40,0x39,0x83,0x06,0x40,0xb9,0x08,0x00,0x40,0xf9,0x08,0x31,0x40,0xf9,0xe1,0x03,0x00,0x91,0x00,0x01,0x3f,0xd6,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xe8,0x03,0x00,0xaa,0x00,0x00,0x80,0x52,0x09,0x72,0x88,0x52,0xc9,0x25,0xa8,0x72,0xbf,0x02,0x09,0x6b,0x4d,0x06,0x00,0x54,0xa9,0x39,0x8c,0x52,0x69,0x22,0xa9,0x72,0xbf,0x02,0x09,0x6b,0x4c,0x0f,0x00,0x54,0x08,0x4e,0x9d,0x52,0x48,0xb1,0xa8,0x72,0xbf,0x02,0x08,0x6b,0x0c,0x01,0x00,0x54,0x28,0x72,0x88,0x52,0xc8,0x25,0xa8,0x72,0xbf,0x02,0x08,0x6b,0xc0,0x16,0x00,0x54,0x28,0x10,0x8b,0x52,0xc8,0x50,0xa8,0x72,0x07,0x00,0x00,0x14,0x28,0x4e,0x9d,0x52,0x48,0xb1,0xa8,0x72,0xbf,0x02,0x08,0x6b,0x20,0x0c,0x00,0x54,0xe8,0xb0,0x82,0x52,0x48,0x0c,0xa9,0x72,0xbf,0x02,0x08,0x6b,0xc1,0xfb,0xff,0x54,0x36,0x10,0x8b,0x52,0xd6,0x50,0xa8,0x72,0xbf,0x02,0x16,0x6b,0x61,0x01,0x00,0x54,0xee,0xb6,0x80,0x97,0x20,0x01,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x21,0x40,0xf9,0x61,0x30,0x86,0x52,0xa1,0x37,0xa1,0x72,0x02,0x00,0x80,0xd2,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0xbf,0x02,0x16,0x6b,0xe2,0x17,0x9f,0x1a,0x60,0x0a,0x40,0xf9,0x08,0x00,0x40,0xf9,0x03,0x35,0x40,0xf9,0xe1,0x03,0x14,0xaa,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0x60,0x00,0x1f,0xd6,0x89,0x02,0x87,0x52,0x89,0xa4,0xb4,0x72,0xbf,0x02,0x09,0x6b,0x2d,0x0f,0x00,0x54,0x89,0x15,0x81,0x52,0x69,0xd7,0xa6,0x72,0xbf,0x02,0x09,0x6b,0xec,0x03,0x00,0x54,0xa9,0x02,0x87,0x52,0x89,0xa4,0xb4,0x72,0xbf,0x02,0x09,0x6b,0x60,0x25,0x00,0x54,0x88,0xdd,0x97,0x52,0x68,0x54,0xba,0x72,0xbf,0x02,0x08,0x6b,0x81,0xf6,0xff,0x54,0x80,0x02,0x40,0xb9,0xe8,0x01,0x00,0x94,0x20,0xf6,0xff,0x34,0xa8,0x00,0x80,0x52,0xe8,0x03,0x00,0xb9,0xe0,0x0b,0x00,0xb9,0xff,0x33,0x00,0x39,0xff,0x13,0x00,0xb9,0xff,0x53,0x00,0x39,0x48,0x00,0x80,0x52,0xe8,0x13,0x00,0x39,0xbd,0xb6,0x80,0x97,0xa0,0x21,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x21,0x40,0xf9,0x61,0x30,0x86,0x52,0xa1,0x37,0xa1,0x72,0x02,0x00,0x80,0xd2,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x04,0x01,0x00,0x14,0xa8,0x15,0x81,0x52,0x68,0xd7,0xa6,0x72,0xbf,0x02,0x08,0x6b,0x00,0x02,0x00,0x54,0xa8,0x65,0x88,0x52,0xc8,0xcd,0xa7,0x72,0xbf,0x02,0x08,0x6b,0xc1,0xf2,0xff,0x54,0x60,0x0a,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x55,0x40,0xf9,0x82,0x12,0x00,0x91,0xe1,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xe1,0x03,0x00,0xaa,0x62,0x66,0x40,0x39,0xe0,0x03,0x13,0xaa,0x30,0x01,0x00,0x94,0x62,0x00,0x00,0x14,0x00,0x00,0x80,0x52,0x28,0x00,0x80,0x52,0x68,0x72,0x00,0x39,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x88,0x02,0x40,0x79,0x1f,0xfd,0x01,0x71,0x01,0x1c,0x00,0x54,0x20,0x00,0x80,0x52,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xa9,0xf8,0x89,0x52,0x09,0xe8,0xab,0x72,0xbf,0x02,0x09,0x6b,0x8c,0x02,0x00,0x54,0xc9,0x39,0x8c,0x52,0x69,0x22,0xa9,0x72,0xbf,0x02,0x09,0x6b,0x60,0x1c,0x00,0x54,0xc8,0x0d,0x8a,0x52,0x68,0x32,0xa9,0x72,0xbf,0x02,0x08,0x6b,0x81,0xed,0xff,0x54,0xff,0x03,0x00,0xb9,0xff,0x07,0x00,0xf9,0xe0,0x1f,0x00,0xf0,0x00,0x4c,0x05,0x91,0xe1,0x03,0x00,0x91,0x02,0x00,0x80,0xd2,0x1e,0xfa,0xfe,0x97,0xe0,0x03,0x00,0x91,0x01,0x00,0x80,0x52,0xec,0xac,0x00,0x94,0x38,0x00,0x00,0x14,0xc8,0xf8,0x89,0x52,0x08,0xe8,0xab,0x72,0xbf,0x02,0x08,0x6b,0x40,0x04,0x00,0x54,0x08,0x28,0x8e,0x52,0x88,0x12,0xad,0x72,0xbf,0x02,0x08,0x6b,0x21,0xeb,0xff,0x54,0xe0,0x03,0x13,0xaa,0x01,0x00,0x80,0x52,0x3f,0x01,0x00,0x94,0x2c,0x00,0x00,0x14,0x68,0x6e,0x40,0x39,0x1f,0x05,0x00,0x71,0x21,0x05,0x00,0x54,0x80,0x0a,0x40,0xbd,0xff,0x13,0x00,0x39,0x88,0x00,0x80,0x52,0xe8,0x03,0x00,0xb9,0x81,0x02,0x40,0xfd,0x21,0xd8,0x21,0x0e,0xe1,0x07,0x00,0xfd,0xe0,0x13,0x00,0xbd,0xff,0xff,0x02,0x29,0xae,0x00,0x00,0x14,0x48,0x92,0x8b,0x52,0x08,0x92,0xb1,0x72,0xbf,0x02,0x08,0x6b,0x20,0x02,0x00,0x54,0x28,0x87,0x94,0x52,0x48,0x2b,0xb2,0x72,0xbf,0x02,0x08,0x6b,0xc0,0x0b,0x00,0x54,0x28,0xf2,0x80,0x52,0x68,0xd3,0xb3,0x72,0xbf,0x02,0x08,0x6b,0x81,0xe7,0xff,0x54,0x00,0x00,0x80,0x52,0x7f,0x72,0x00,0x39,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x37,0x72,0x88,0x52,0xd7,0x25,0xa8,0x72,0x88,0x0a,0x40,0xb9,0x29,0x00,0x80,0x52,0x36,0x21,0xc8,0x1a,0xbf,0x02,0x17,0x6b,0x60,0x01,0x00,0x54,0x69,0x32,0x40,0xb9,0x29,0x01,0x16,0x0a,0x09,0x01,0x00,0x34,0x00,0x00,0x80,0x52,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x58,0x92,0x8b,0x52,0x18,0x92,0xb1,0x72,0xbf,0x02,0x18,0x6b,0x49,0x00,0x80,0x52,0x29,0x05,0x89,0x1a,0x0a,0x05,0x00,0x51,0x5f,0x11,0x00,0x71,0x08,0x31,0x9f,0x1a,0xe9,0x03,0x00,0xb9,0x80,0x02,0x40,0xfd,0x00,0xd8,0x21,0x0e,0xe0,0x07,0x00,0xfd,0xff,0x23,0x02,0x29,0xff,0x1b,0x00,0xb9,0x88,0x32,0x40,0x39,0x09,0x01,0x1e,0x12,0x09,0x01,0x1f,0x33,0x09,0x05,0x01,0x33,0xe9,0x13,0x00,0x39,0x60,0x0a,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x31,0x40,0xf9,0xe1,0x03,0x00,0x91,0x02,0x00,0x80,0x52,0x03,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,0xf4,0x03,0x00,0xaa,0xbf,0x02,0x18,0x6b,0x21,0x09,0x00,0x54,0x1a,0xb6,0x80,0x97,0x20,0x01,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x21,0x40,0xf9,0x61,0x30,0x86,0x52,0xa1,0x37,0xa1,0x72,0x02,0x00,0x80,0xd2,0x03,0x00,0x80,0x52,0x04,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x8d,0x61,0xcb,0x97,0xc0,0x08,0x00,0xb4,0x68,0x02,0x40,0xf9,0x08,0x81,0x5e,0xf8,0x09,0x00,0x40,0xf9,0x29,0x09,0x40,0xf9,0x61,0x02,0x08,0x8b,0x20,0x01,0x3f,0xd6,0x68,0x26,0x46,0x29,0x08,0x01,0x16,0x2a,0x9f,0x02,0x00,0x71,0xca,0x12,0x9f,0x1a,0x29,0x01,0x0a,0x2a,0x68,0x26,0x06,0x29,0x29,0x07,0x00,0x34,0x01,0xb6,0x80,0x97,0xe0,0x06,0x00,0xb4,0x08,0x00,0x40,0xf9,0x08,0x1d,0x40,0xf9,0x81,0xc7,0x9a,0x52,0xc1,0xb6,0xa8,0x72,0x02,0x00,0x80,0xd2,0x03,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0x2f,0x00,0x00,0x14,0x28,0x00,0x80,0x52,0xe8,0x03,0x00,0xb9,0x80,0x02,0x40,0xfd,0x00,0xd8,0x21,0x0e,0xe0,0x07,0x00,0xfd,0xff,0x1b,0x00,0xb9,0xff,0x0b,0x00,0xf9,0x88,0x22,0x40,0x39,0x09,0x01,0x1e,0x12,0x09,0x01,0x1f,0x33,0x09,0x05,0x01,0x33,0xe9,0x13,0x00,0x39,0x68,0x32,0x40,0xb9,0xa8,0x09,0x00,0x34,0x68,0x36,0x40,0xb9,0x60,0x0a,0x40,0xf9,0x68,0x09,0x00,0x35,0x08,0x00,0x40,0xf9,0x08,0x55,0x40,0xf9,0x82,0x12,0x00,0x91,0xe1,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0xe1,0x03,0x00,0xaa,0xe0,0x03,0x13,0xaa,0x02,0x00,0x80,0x52,0x6d,0x00,0x00,0x94,0x68,0x72,0x40,0x39,0x1f,0x05,0x00,0x71,0xa1,0xf3,0xff,0x54,0x60,0x0a,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x31,0x40,0xf9,0xe1,0x03,0x00,0x91,0x02,0x00,0x80,0x52,0x03,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,0x95,0xff,0xff,0x17,0xbf,0x02,0x17,0x6b,0x01,0x01,0x00,0x54,0x68,0x32,0x40,0xb9,0x09,0x01,0x16,0x0a,0xa9,0x00,0x00,0x34,0x08,0x01,0x36,0x0a,0x69,0x36,0x40,0xb9,0x29,0x01,0x36,0x0a,0x68,0x26,0x06,0x29,0x74,0x00,0x00,0x36,0x28,0x00,0x80,0x52,0x04,0x00,0x00,0x14,0x68,0x36,0x40,0xb9,0x1f,0x01,0x00,0x71,0xe8,0x07,0x9f,0x1a,0xe0,0x03,0x13,0xaa,0xe1,0x03,0x14,0xaa,0xf4,0x03,0x08,0xaa,0xe2,0x03,0x08,0xaa,0x4e,0x00,0x00,0x94,0xe0,0x03,0x13,0xaa,0xe1,0x03,0x14,0xaa,0x90,0x00,0x00,0x94,0xe0,0x03,0x14,0xaa,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xff,0x13,0x00,0x39,0xa9,0x03,0x80,0x52,0xe9,0x03,0x00,0xb9,0xe8,0x0b,0x00,0xb9,0xff,0x33,0x00,0x39,0x60,0x0a,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x31,0x40,0xf9,0xe1,0x03,0x00,0x91,0x02,0x00,0x80,0x52,0x03,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x81,0x02,0x40,0xb9,0xe0,0x03,0x08,0xaa,0xa7,0x56,0x00,0x94,0xa0,0xc5,0xff,0x35,0x89,0xfe,0xff,0x17,0x60,0x0a,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x31,0x40,0xf9,0xe1,0x03,0x00,0x91,0x02,0x00,0x80,0x52,0x03,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,0xe1,0x03,0x00,0xaa,0x60,0x00,0x00,0x36,0x36,0x00,0x80,0x52,0x04,0x00,0x00,0x14,0x68,0x36,0x40,0xb9,0x1f,0x01,0x00,0x71,0xf6,0x07,0x9f,0x1a,0xe0,0x03,0x13,0xaa,0xe2,0x03,0x16,0xaa,0x1c,0x00,0x00,0x94,0xe0,0x03,0x13,0xaa,0xe1,0x03,0x16,0xaa,0x5e,0x00,0x00,0x94,0x68,0x32,0x40,0xb9,0x48,0x01,0x00,0x34,0x68,0x36,0x40,0xb9,0x08,0x01,0x00,0x34,0x60,0x0a,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x55,0x40,0xf9,0x82,0x12,0x00,0x91,0xe1,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x40,0xcd,0xff,0x34,0xe0,0x03,0x16,0xaa,0xfd,0x7b,0x45,0xa9,0xf4,0x4f,0x44,0xa9,0xf6,0x57,0x43,0xa9,0xf8,0x5f,0x42,0xa9,0xff,0x83,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x60,0xab,0x79,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x03,0x00,0x91,0xe9,0x88,0xaa,0x97,0xe0,0x03,0x13,0xaa,0xa7,0x5e,0x05,0x94,0xff,0x43,0x01,0xd1,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9,0xfd,0x7b,0x04,0xa9,0xfd,0x03,0x01,0x91,0xf5,0x03,0x02,0xaa,0xf3,0x03,0x01,0xaa,0xf4,0x03,0x00,0xaa,0x08,0x6c,0x40,0x39,0x1f,0x01,0x01,0x6b,0x81,0x00,0x00,0x54,0x88,0x66,0x40,0x39,0x1f,0x01,0x15,0x6b,0x40,0x04,0x00,0x54,0xff,0x0b,0x00,0xb9,0xff,0x0b,0x00,0xf9,0xe1,0x1f,0x00,0xd0,0x21,0xd0,0x05,0x91,0xe0,0x23,0x00,0x91,0xd7,0xad,0x00,0x94,0xe1,0x03,0x13,0xaa,0xbd,0xac,0x00,0x94,0xe1,0x1f,0x00,0xd0,0x21,0xf4,0x05,0x91,0xe0,0x23,0x00,0x91,0xd1,0xad,0x00,0x94,0xe1,0x03,0x15,0xaa,0xb7,0xac,0x00,0x94,0xe0,0x1f,0x00,0xd0,0x00,0x1c,0x06,0x91,0xe1,0x23,0x00,0x91,0x02,0x00,0x80,0xd2,0xf5,0xf8,0xfe,0x97,0x50,0xb5,0x80,0x97,0x40,0x01,0x00,0xb4,0xf3,0x1b,0x00,0x39,0xf5,0x1f,0x00,0x39,0x08,0x00,0x40,0xf9,0x08,0x1d,0x40,0xf9,0xe2,0x1b,0x00,0x91,0x01,0x31,0x93,0x52,0x21,0x59,0xa3,0x72,0x03,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0xe0,0x23,0x00,0x91,0x01,0x00,0x80,0x52,0xb8,0xab,0x00,0x94,0x93,0x6e,0x00,0x39,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0xaf,0x88,0xaa,0x97,0xe0,0x03,0x13,0xaa,0x6d,0x5e,0x05,0x94,0x20,0xab,0x79,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0xa9,0x88,0xaa,0x97,0xe0,0x03,0x13,0xaa,0x67,0x5e,0x05,0x94,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0xa4,0x88,0xaa,0x97,0xe0,0x03,0x13,0xaa,0x62,0x5e,0x05,0x94,0xff,0x43,0x01,0xd1,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9,0xfd,0x7b,0x04,0xa9,0xfd,0x03,0x01,0x91,0xf4,0x03,0x01,0xaa,0xf3,0x03,0x00,0xaa,0x9a,0x60,0xcb,0x97,0xa0,0x05,0x00,0xb4,0x68,0x66,0x40,0x39,0x1f,0x01,0x14,0x6b,0x40,0x05,0x00,0x54,0xf5,0x03,0x00,0xaa,0x74,0x66,0x00,0x39,0x1e,0xb5,0x80,0x97,0xc0,0x02,0x00,0xb4,0xf4,0x7f,0x00,0x39,0x08,0x00,0x40,0xf9,0x08,0x1d,0x40,0xf9,0xe2,0x7f,0x00,0x91,0x21,0x8b,0x97,0x52,0xe1,0x20,0xa2,0x72,0x03,0x00,0x80,0xd2,0x00,0x01,0x3f,0xd6,0xff,0x03,0x00,0xb9,0xff,0x07,0x00,0xf9,0xe0,0x03,0x00,0x91,0xe1,0x03,0x14,0xaa,0x71,0xac,0x00,0x94,0xe0,0x1f,0x00,0xd0,0x00,0xa0,0x05,0x91,0xe1,0x03,0x00,0x91,0x02,0x00,0x80,0xd2,0xaf,0xf8,0xfe,0x97,0xe0,0x03,0x00,0x91,0x01,0x00,0x80,0x52,0x7d,0xab,0x00,0x94,0x74,0x01,0x00,0x34,0x68,0x66,0x40,0x39,0x1f,0x05,0x00,0x71,0xa1,0x01,0x00,0x54,0x68,0x6a,0x40,0x39,0x1f,0x05,0x00,0x71,0xe1,0x01,0x00,0x54,0x68,0x26,0x42,0xa9,0x3f,0x01,0x00,0xf1,0x13,0x01,0x89,0x9a,0x0c,0x00,0x00,0x14,0xe0,0x03,0x15,0xaa,0xa8,0x02,0x40,0xf9,0x08,0x19,0x40,0xf9,0x41,0x01,0x80,0x52,0x00,0x01,0x3f,0xd6,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0x13,0x00,0x80,0xd2,0x66,0x60,0xcb,0x97,0x20,0xff,0xff,0xb4,0x08,0x00,0x40,0xf9,0x08,0x15,0x40,0xf9,0x41,0x01,0x80,0x52,0xe2,0x03,0x13,0xaa,0x00,0x01,0x3f,0xd6,0xfd,0x7b,0x44,0xa9,0xf4,0x4f,0x43,0xa9,0xf6,0x57,0x42,0xa9,0xff,0x43,0x01,0x91,0xc0,0x03,0x5f,0xd6,0xce,0xaa,0x79,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x03,0x00,0x91,0x57,0x88,0xaa,0x97,0xe0,0x03,0x13,0xaa,0x15,0x5e,0x05,0x94};
static const unsigned char sc_ui_contact_guard_3[]={0xff,0x43,0x03,0xd1,0xf8,0x5f,0x09,0xa9,0xf6,0x57,0x0a,0xa9,0xf4,0x4f,0x0b,0xa9,0xfd,0x7b,0x0c,0xa9,0xfd,0x03,0x03,0x91,0xf3,0x03,0x00,0xaa,0x08,0x33,0x00,0x90,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,0xa8,0x83,0x1c,0xf8,0x00,0x70,0x40,0xf9,0xa0,0x1d,0x00,0xb4,0xf4,0x03,0x01,0xaa,0x28,0x00,0x40,0xb9,0x09,0x05,0x00,0x51,0x3f,0x0d,0x00,0x71,0xe8,0x0d,0x00,0x54,0x69,0xa2,0x48,0x39,0x3f,0x05,0x00,0x71,0x81,0x0c,0x00,0x54,0x1f,0x11,0x00,0x71,0x81,0x00,0x00,0x54,0x68,0x2e,0x48,0x39,0x1f,0x05,0x00,0x71,0xe1,0x1b,0x00,0x54,0x08,0x00,0x40,0xf9,0x08,0x91,0x40,0xf9,0xe1,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x68,0x32,0x41,0xb9,0xe9,0x11,0x80,0x52,0x08,0x01,0x09,0x6a,0x01,0x03,0x00,0x54,0xbf,0x83,0x1a,0xf8,0xc8,0x00,0x80,0x52,0xa8,0x03,0x1b,0xb8,0xc8,0x1e,0x00,0xd0,0x08,0xbd,0x14,0x91,0xa8,0x83,0x1b,0xf8,0x60,0x72,0x40,0xf9,0xa1,0x1e,0x00,0xf0,0x21,0xf4,0x3b,0x91,0x62,0xa2,0x04,0x91,0xa3,0x63,0x01,0xd1,0x24,0x00,0x80,0x52,0x73,0x84,0x9b,0x97,0xa8,0x03,0x5b,0x38,0xa8,0x00,0x30,0x36,0xa0,0x83,0x5a,0xf8,0xa2,0x83,0x5b,0xf8,0xa1,0x63,0x01,0xd1,0x6a,0x68,0x98,0x97,0x68,0x32,0x41,0xb9,0xe9,0x11,0x80,0x52,0x08,0x01,0x09,0x6a,0x00,0x08,0x00,0x54,0xbf,0x83,0x1a,0xf8,0x49,0x00,0x80,0x52,0xa9,0x03,0x1b,0xb8,0x29,0x1f,0x00,0x90,0x20,0xb5,0xc2,0x3d,0xa0,0x83,0x9b,0x3c,0x61,0x9e,0x40,0xf9,0x60,0x96,0x40,0xf9,0xff,0x27,0x00,0xf9,0xff,0x53,0x00,0xb9,0xff,0x17,0x00,0xf9,0xff,0x33,0x00,0xb9,0xff,0x07,0x00,0xf9,0x1f,0x29,0x00,0x71,0xe6,0x17,0x9f,0x1a,0xff,0x13,0x00,0xb9,0x03,0x1c,0x00,0x90,0x63,0xa4,0x3e,0x91,0xe2,0x23,0x01,0x91,0xa4,0x63,0x01,0xd1,0x25,0x00,0x80,0x52,0x92,0x6c,0x98,0x97,0xe8,0x53,0x40,0xb9,0xe9,0x11,0x80,0x52,0x08,0x01,0x09,0x0a,0x1f,0x29,0x00,0x71,0x61,0x01,0x00,0x54,0xe0,0x27,0x40,0xf9,0xe1,0x2f,0x40,0xf9,0xe2,0x23,0x00,0x91,0xf8,0x73,0x98,0x97,0xc0,0x00,0x00,0x34,0xe9,0x13,0x40,0xb9,0xe8,0x11,0x80,0x52,0x29,0x01,0x08,0x0a,0x3f,0x05,0x00,0x71,0x01,0x15,0x00,0x54,0x33,0x00,0x80,0x52,0xe8,0x43,0x40,0x39,0xa8,0x00,0x30,0x36,0xe0,0x07,0x40,0xf9,0xe2,0x0f,0x40,0xf9,0xe1,0x23,0x00,0x91,0x3a,0x68,0x98,0x97,0xe8,0xc3,0x40,0x39,0xa8,0x00,0x30,0x36,0xe0,0x17,0x40,0xf9,0xe2,0x1f,0x40,0xf9,0xe1,0xa3,0x00,0x91,0x34,0x68,0x98,0x97,0xe8,0x43,0x41,0x39,0xa8,0x00,0x30,0x36,0xe0,0x27,0x40,0xf9,0xe2,0x2f,0x40,0xf9,0xe1,0x23,0x01,0x91,0x2e,0x68,0x98,0x97,0xa8,0x03,0x5b,0x38,0xa8,0x00,0x30,0x36,0xa0,0x83,0x5a,0xf8,0xa2,0x83,0x5b,0xf8,0xa1,0x63,0x01,0xd1,0x28,0x68,0x98,0x97,0x33,0x0f,0x00,0x36,0x00,0x00,0x80,0x52,0xa8,0x83,0x5c,0xf8,0x09,0x33,0x00,0x90,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0x20,0x10,0x00,0x54,0x7a,0xca,0x04,0x94,0xf5,0x03,0x02,0xaa,0x1f,0x15,0x00,0x71,0x04,0x19,0x5d,0x7a,0x61,0x08,0x00,0x54,0x68,0x22,0x48,0x39,0x1f,0x05,0x00,0x71,0xc1,0x01,0x00,0x54,0x88,0x0a,0x40,0xb9,0x08,0xfd,0x01,0x51,0x1f,0x41,0x00,0x31,0x48,0x01,0x00,0x54,0x08,0x00,0x40,0xf9,0x08,0x91,0x40,0xf9,0xe1,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x08,0x00,0x80,0x52,0x69,0x22,0x48,0x39,0x20,0x00,0x80,0x52,0x09,0x08,0x00,0x36,0x43,0x00,0x00,0x14,0xf6,0x03,0x03,0xaa,0x08,0x00,0x40,0xf9,0x08,0x91,0x40,0xf9,0xe1,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x88,0x02,0x40,0xb9,0x1f,0x15,0x00,0x71,0x61,0x06,0x00,0x54,0xbf,0x83,0x1a,0xb8,0xbf,0x03,0x1b,0xf8,0x80,0x0a,0x40,0xb9,0xe1,0x03,0x16,0xaa,0x0d,0x15,0x79,0x97,0x18,0x66,0xff,0x97,0xf6,0x03,0x00,0xaa,0x81,0x1b,0x00,0xf0,0x21,0x30,0x16,0x91,0xa0,0x63,0x01,0xd1,0xa1,0x18,0x00,0x94,0xe1,0x03,0x16,0xaa,0x9d,0x17,0x00,0x94,0xc1,0x1e,0x00,0xb0,0x21,0x64,0x06,0x91,0xa0,0x63,0x01,0xd1,0x9b,0x18,0x00,0x94,0x81,0x12,0x40,0x39,0x8c,0x17,0x00,0x94,0xff,0x4b,0x00,0xb9,0xff,0x2b,0x00,0xf9,0xc0,0x1e,0x00,0xd0,0x00,0x40,0x15,0x91,0xa1,0x63,0x01,0xd1,0xe2,0x23,0x01,0x91,0x03,0x00,0x80,0xd2,0x22,0x64,0xfe,0x97,0xe8,0x4b,0x40,0xb9,0x1f,0x09,0x00,0x71,0xf6,0x17,0x9f,0x1a,0xf7,0x43,0x41,0x39,0xe0,0x23,0x01,0x91,0x01,0x00,0x80,0x52,0x86,0x16,0x00,0x94,0xa0,0x63,0x01,0xd1,0x01,0x00,0x80,0x52,0x83,0x16,0x00,0x94,0xc8,0x02,0x17,0x0a,0x69,0x22,0x48,0x39,0x20,0x00,0x80,0x52,0xc9,0x01,0x00,0x36,0x11,0x00,0x00,0x14,0x1f,0x19,0x00,0x71,0xa1,0x03,0x00,0x54,0x68,0x26,0x42,0xb9,0x89,0x0a,0x40,0xb9,0x1f,0x01,0x09,0x6b,0x21,0xf7,0xff,0x54,0x7f,0x26,0x02,0xb9,0xb7,0xff,0xff,0x17,0x08,0x00,0x80,0x52,0x69,0x22,0x48,0x39,0x20,0x00,0x80,0x52,0xa9,0x00,0x00,0x37,0x88,0x00,0x00,0x37,0x68,0x06,0x42,0xb9,0x1f,0x01,0x00,0x71,0xe0,0x07,0x9f,0x1a,0x88,0x02,0x40,0xb9,0x1f,0x15,0x00,0x71,0x21,0x04,0x00,0x54,0x00,0x04,0x00,0x34,0xf5,0x03,0x00,0x37,0x88,0x0a,0x40,0xb9,0x68,0x26,0x02,0xb9,0xa8,0x83,0x5c,0xf8,0x09,0x33,0x00,0x90,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0xa0,0x03,0x00,0x54,0x9c,0xff,0xff,0x17,0x08,0x00,0x40,0xf9,0x08,0x91,0x40,0xf9,0xe1,0x03,0x14,0xaa,0x00,0x01,0x3f,0xd6,0x00,0x04,0x01,0x53,0xa8,0x83,0x5c,0xf8,0x09,0x33,0x00,0x90,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0x20,0x02,0x00,0x54,0x90,0xff,0xff,0x17,0x20,0x00,0x80,0x52,0xa8,0x83,0x5c,0xf8,0x09,0x33,0x00,0x90,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0x20,0x01,0x00,0x54,0x88,0xff,0xff,0x17,0x00,0x00,0x80,0x52,0xa8,0x83,0x5c,0xf8,0x09,0x33,0x00,0x90,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0x21,0xf0,0xff,0x54,0xfd,0x7b,0x4c,0xa9,0xf4,0x4f,0x4b,0xa9,0xf6,0x57,0x4a,0xa9,0xf8,0x5f,0x49,0xa9,0xff,0x43,0x03,0x91,0xc0,0x03,0x5f,0xd6,0xe0,0x27,0x40,0xf9,0xe1,0x2f,0x40,0xf9,0xe9,0x53,0x40,0xb9,0x28,0x01,0x08,0x0a,0x1f,0x29,0x00,0x71,0xe4,0x17,0x9f,0x1a,0xc2,0x1e,0x00,0xd0,0x42,0x20,0x15,0x91,0xe3,0xa3,0x00,0x91,0x54,0x69,0x98,0x97,0x20,0x01,0x00,0x34,0xe8,0x33,0x40,0xb9,0xe9,0x11,0x80,0x52,0x08,0x01,0x09,0x0a,0x1f,0x09,0x00,0x71,0x81,0x00,0x00,0x54,0xe8,0xe3,0x40,0x39,0x1f,0x05,0x00,0x71,0xe0,0xe8,0xff,0x54,0x13,0x00,0x80,0x52,0xe8,0x43,0x40,0x39,0x68,0xe9,0x37,0x36,0x46,0xff,0xff,0x17,0x0b,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xa0,0x63,0x01,0xd1,0x89,0xd1,0x94,0x97,0xe0,0x03,0x13,0xaa,0xe2,0xc8,0x04,0x94,0x05,0x00,0x00,0x14,0x04,0x00,0x00,0x14,0x03,0x00,0x00,0x14,0x02,0x00,0x00,0x14,0x01,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xc1,0x02,0x00,0x34,0xe0,0x03,0x13,0xaa,0x8d,0x15,0x79,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x01,0x91,0x16,0xf3,0xa9,0x97,0x0e,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x77,0xd1,0x94,0x97,0xe0,0xa3,0x00,0x91,0x75,0xd1,0x94,0x97,0xe0,0x23,0x01,0x91,0x73,0xd1,0x94,0x97,0xa0,0x63,0x01,0xd1,0x71,0xd1,0x94,0x97,0xe0,0x03,0x13,0xaa,0xca,0xc8,0x04,0x94,0x01,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xa0,0x63,0x01,0xd1,0x06,0xf3,0xa9,0x97,0xe0,0x03,0x13,0xaa,0xc4,0xc8,0x04,0x94};
static const unsigned char sc_ui_contact_guard_4[]={0xff,0x43,0x04,0xd1,0xfc,0x6f,0x0d,0xa9,0xf6,0x57,0x0e,0xa9,0xf4,0x4f,0x0f,0xa9,0xfd,0x7b,0x10,0xa9,0xfd,0x03,0x04,0x91,0xf3,0x03,0x00,0xaa,0x08,0x33,0x00,0x90,0x08,0xa1,0x40,0xf9,0x08,0x01,0x40,0xf9,0xa8,0x83,0x1c,0xf8,0x00,0x70,0x40,0xf9,0x00,0x10,0x00,0xb4,0xf4,0x03,0x02,0xaa,0xf5,0x03,0x01,0xaa,0x68,0xc2,0x44,0x39,0x1f,0x71,0x19,0x72,0xc1,0x02,0x00,0x54,0xff,0x37,0x00,0xf9,0xc8,0x00,0x80,0x52,0xe8,0x73,0x00,0xb9,0xc8,0x1e,0x00,0xd0,0x08,0xbd,0x14,0x91,0xe8,0x3f,0x00,0xf9,0xa1,0x1e,0x00,0xf0,0x21,0xf4,0x3b,0x91,0x62,0xa2,0x04,0x91,0xe3,0xa3,0x01,0x91,0x24,0x00,0x80,0x52,0xd7,0x82,0x9b,0x97,0xe8,0xc3,0x41,0x39,0xa8,0x00,0x30,0x36,0xe0,0x37,0x40,0xf9,0xe2,0x3f,0x40,0xf9,0xe1,0xa3,0x01,0x91,0xce,0x66,0x98,0x97,0x68,0xc2,0x44,0x39,0x1f,0x71,0x19,0x72,0xc0,0x0c,0x00,0x54,0x68,0x02,0x40,0xf9,0x08,0x69,0x40,0xf9,0xe0,0x03,0x13,0xaa,0x00,0x01,0x3f,0xd6,0xff,0x37,0x00,0xf9,0xf6,0xa3,0x01,0x91,0xff,0x47,0x00,0xf9,0xff,0x57,0x00,0xf9,0xa1,0x02,0x40,0xbd,0x21,0xd8,0x21,0x5e,0x01,0x08,0x21,0x1e,0x28,0x00,0x30,0x1e,0x69,0x00,0x80,0x52,0xe9,0x73,0x00,0xb9,0xe8,0x7b,0x00,0xb9,0x81,0x02,0x40,0xbd,0x21,0xd8,0x21,0x5e,0x00,0x08,0x21,0x1e,0x08,0x00,0x30,0x1e,0xe9,0x93,0x00,0xb9,0xe8,0x9b,0x00,0xb9,0x48,0x00,0x80,0x52,0xe8,0xb3,0x00,0xb9,0x28,0x1f,0x00,0x90,0x00,0xb5,0xc2,0x3d,0xe0,0x83,0x8b,0x3c,0x68,0x32,0x41,0xb9,0x61,0x9e,0x40,0xf9,0x60,0x96,0x40,0xf9,0xff,0x27,0x00,0xf9,0xff,0x53,0x00,0xb9,0xff,0x17,0x00,0xf9,0xff,0x33,0x00,0xb9,0xff,0x07,0x00,0xf9,0xff,0x13,0x00,0xb9,0xf3,0x11,0x80,0x52,0x08,0x01,0x13,0x0a,0x1f,0x29,0x00,0x71,0xe6,0x17,0x9f,0x1a,0x03,0x1c,0x00,0x90,0x63,0x60,0x3e,0x91,0xe2,0x23,0x01,0x91,0xe4,0xa3,0x01,0x91,0x65,0x00,0x80,0x52,0xe0,0x6a,0x98,0x97,0xe8,0x53,0x40,0xb9,0x08,0x01,0x13,0x0a,0x1f,0x29,0x00,0x71,0x61,0x01,0x00,0x54,0xe0,0x27,0x40,0xf9,0xe1,0x2f,0x40,0xf9,0xe2,0x23,0x00,0x91,0x47,0x72,0x98,0x97,0xc0,0x00,0x00,0x34,0xe9,0x13,0x40,0xb9,0xe8,0x11,0x80,0x52,0x29,0x01,0x08,0x0a,0x3f,0x05,0x00,0x71,0x01,0x08,0x00,0x54,0x33,0x00,0x80,0x52,0xe8,0x43,0x40,0x39,0xa8,0x00,0x30,0x36,0xe0,0x07,0x40,0xf9,0xe2,0x0f,0x40,0xf9,0xe1,0x23,0x00,0x91,0x89,0x66,0x98,0x97,0xe8,0xc3,0x40,0x39,0xa8,0x00,0x30,0x36,0xe0,0x17,0x40,0xf9,0xe2,0x1f,0x40,0xf9,0xe1,0xa3,0x00,0x91,0x83,0x66,0x98,0x97,0xe8,0x43,0x41,0x39,0xa8,0x00,0x30,0x36,0xe0,0x27,0x40,0xf9,0xe2,0x2f,0x40,0xf9,0xe1,0x23,0x01,0x91,0x7d,0x66,0x98,0x97,0xe8,0xc3,0x42,0x39,0xc8,0x00,0x30,0x36,0xe0,0x57,0x40,0xf9,0xe2,0x5f,0x40,0xf9,0xc1,0x02,0x01,0x91,0x77,0x66,0x98,0x97,0xff,0x57,0x00,0xf9,0xff,0xb3,0x00,0xb9,0xe8,0x43,0x42,0x39,0xc8,0x00,0x30,0x36,0xe0,0x47,0x40,0xf9,0xe2,0x4f,0x40,0xf9,0xc1,0x82,0x00,0x91,0x6f,0x66,0x98,0x97,0xff,0x47,0x00,0xf9,0xff,0x93,0x00,0xb9,0xe8,0xc3,0x41,0x39,0xa8,0x00,0x30,0x36,0xe0,0x37,0x40,0xf9,0xe2,0x3f,0x40,0xf9,0xe1,0xa3,0x01,0x91,0x67,0x66,0x98,0x97,0xd3,0x01,0x00,0x36,0x00,0x00,0x80,0x52,0xa8,0x83,0x5c,0xf8,0x09,0x33,0x00,0x90,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0xc1,0x01,0x00,0x54,0xfd,0x7b,0x50,0xa9,0xf4,0x4f,0x4f,0xa9,0xf6,0x57,0x4e,0xa9,0xfc,0x6f,0x4d,0xa9,0xff,0x43,0x04,0x91,0xc0,0x03,0x5f,0xd6,0x20,0x00,0x80,0x52,0xa8,0x83,0x5c,0xf8,0x09,0x33,0x00,0x90,0x29,0xa1,0x40,0xf9,0x29,0x01,0x40,0xf9,0x3f,0x01,0x08,0xeb,0x80,0xfe,0xff,0x54,0xac,0xc8,0x04,0x94,0xe0,0x27,0x40,0xf9,0xe1,0x2f,0x40,0xf9,0xe9,0x53,0x40,0xb9,0x28,0x01,0x08,0x0a,0x1f,0x29,0x00,0x71,0xe4,0x17,0x9f,0x1a,0xc2,0x1e,0x00,0xd0,0x42,0x20,0x15,0x91,0xe3,0xa3,0x00,0x91,0x0b,0x68,0x98,0x97,0x20,0x01,0x00,0x34,0xe8,0x33,0x40,0xb9,0xe9,0x11,0x80,0x52,0x08,0x01,0x09,0x0a,0x1f,0x09,0x00,0x71,0x81,0x00,0x00,0x54,0xe8,0xe3,0x40,0x39,0x1f,0x05,0x00,0x71,0xe0,0xf5,0xff,0x54,0x13,0x00,0x80,0x52,0xe8,0x43,0x40,0x39,0x68,0xf6,0x37,0x36,0xae,0xff,0xff,0x17,0x0a,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe0,0xa3,0x01,0x91,0x40,0xd0,0x94,0x97,0xe0,0x03,0x13,0xaa,0x99,0xc7,0x04,0x94,0x04,0x00,0x00,0x14,0x03,0x00,0x00,0x14,0x02,0x00,0x00,0x14,0x95,0xc7,0x04,0x94,0xf3,0x03,0x00,0xaa,0x01,0x02,0x00,0x34,0xe0,0x03,0x13,0xaa,0x45,0x14,0x79,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x33,0xd0,0x94,0x97,0xe0,0xa3,0x00,0x91,0x31,0xd0,0x94,0x97,0xe0,0x23,0x01,0x91,0x2f,0xd0,0x94,0x97,0xc0,0x02,0x01,0x91,0x2d,0xd0,0x94,0x97,0xc0,0x82,0x00,0x91,0x2b,0xd0,0x94,0x97,0xe0,0xa3,0x01,0x91,0x29,0xd0,0x94,0x97,0xe0,0x03,0x13,0xaa,0x82,0xc7,0x04,0x94};
static const unsigned char sc_ui_contact_guard_5[]={0xff,0xc3,0x00,0xd1,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9,0xfd,0x83,0x00,0x91,0xf3,0x03,0x00,0xaa,0x1f,0x08,0x00,0xb9,0xc8,0x3f,0x00,0xf0,0x08,0x81,0x32,0x91,0x08,0x00,0x00,0xf9,0x08,0xe1,0x00,0x91,0x08,0x3c,0x00,0xf9,0x01,0x08,0x00,0xf9};
static const unsigned char sc_ui_contact_guard_6[]={0x68,0x02,0x40,0xf9,0x08,0x81,0x5e,0xf8,0x09,0x00,0x40,0xf9,0x29,0x01,0x40,0xf9,0x61,0x02,0x08,0x8b,0xf4,0x03,0x00,0xaa,0x02,0x01,0x80,0x52,0x20,0x01,0x3f,0xd6};
static const unsigned char sc_ui_contact_guard_7[]={0x08,0x00,0x40,0xf9,0x08,0x01,0x5e,0xf8,0x00,0x00,0x08,0x8b,0x2f,0xfd,0xff,0x17};
static const unsigned char sc_ui_contact_guard_8[]={0xf3,0x03,0x00,0xaa,0xe8,0x3e,0x00,0xd0,0x08,0x21,0x1a,0x91,0x09,0x21,0x01,0x91,0x08,0x24,0x00,0xa9};
static const unsigned char sc_ui_contact_guard_9[]={0x68,0x4a,0x40,0xf9,0x09,0x21,0x00,0x91,0x1f,0x01,0x00,0xf1,0xe0,0x03,0x89,0x9a,0x4b,0xe1,0xca,0x97};
static const SCUIContactGuard sc_ui_contact_guards[]={{0x21b5c54,1180,sc_ui_contact_guard_0},{0x21b633c,940,sc_ui_contact_guard_1},{0x2196b18,2704,sc_ui_contact_guard_2},{0x21bc5ec,1280,sc_ui_contact_guard_3},{0x21bcca0,852,sc_ui_contact_guard_4},{0x2196158,48,sc_ui_contact_guard_5},{0x2196534,32,sc_ui_contact_guard_6},{0x2197650,16,sc_ui_contact_guard_7},{0x21b4d48,20,sc_ui_contact_guard_8},{0x21b71e8,20,sc_ui_contact_guard_9}};

static BOOL sc_contact_ui_code_valid;
typedef struct {uintptr_t offset,value;BOOL relative;} SCContactUIPointerGuard;
static const SCContactUIPointerGuard sc_contact_ui_pointer_guards[]={
    {0x2991ca0-24,0x78,NO},{0x2991cd8-32,(uintptr_t)-0x78,NO},
    {0x2991cd8-16,(uintptr_t)-0x78,NO},
    {0x2991ca0+0x10,0x2196b18,YES},{0x2991cd8+0x10,0x2197650,YES},
    {0x2992688+0x10,0x21b5c54,YES},{0x29926d0,0x21b56d0,YES},
    {0x2992748+0x60,0x21bc5ec,YES},{0x2992748+0xa8,0x21bcca0,YES},
    {0x2992748+0xd0,0x21bd29c,YES}
};
typedef struct {
    uintptr_t handler,routerInterface,router,manager,movie,extensionInterface,extensionObject;
    uint32_t extensionType;
    int32_t x,y;
} SCContactUIOwner;
static BOOL sc_contact_pick_ui_startup_prepare(void) {
    sc_contact_ui_code_valid=NO;
    if(!sc_pick_base)return NO;
    for(size_t i=0;i<sizeof sc_ui_contact_guards/sizeof sc_ui_contact_guards[0];i++){
        const SCUIContactGuard *g=&sc_ui_contact_guards[i];unsigned char bytes[4096];
        if(g->size>sizeof bytes||!sc_pick_read(sc_pick_base+g->offset,bytes,g->size)||
           memcmp(bytes,g->bytes,g->size))return NO;
    }
    for(size_t i=0;i<sizeof sc_contact_ui_pointer_guards/sizeof sc_contact_ui_pointer_guards[0];i++){
        const SCContactUIPointerGuard *g=&sc_contact_ui_pointer_guards[i];uintptr_t value=0;
        if(!sc_pick_read(sc_pick_base+g->offset,&value,8)||
           value!=g->value+(g->relative?sc_pick_base:0))return NO;
    }
    sc_contact_ui_code_valid=YES;return YES;
}
static BOOL sc_contact_ui_ticket(id ticket,NSWindow *window,CGPoint origin,int32_t *x,int32_t *y) {
    if(!NSThread.isMainThread||!sc_contact_ui_code_valid||
       ![ticket isKindOfClass:SCContactPickTicket.class])return NO;
    SCContactPickTicket *t=ticket;
    if(!t.generation||t.window!=window||!CGPointEqualToPoint(t.origin,origin)||
       atomic_load_explicit(&sc_pick_active_generation,memory_order_acquire)!=t.generation||
       !SC_PICK_ABSOLUTE(window)||!sc_pick_pixels(window,origin,x,y)||
       *x!=t.pixelX||*y!=t.pixelY)return NO;
    SCPickIdentities ids;if(sc_pick_id_snapshot(&ids)!=0)return NO;
    os_unfair_lock_lock(&sc_pick_lock);
    BOOL okay=atomic_load_explicit(&sc_pick_active_generation,memory_order_relaxed)==t.generation&&
        sc_pick_ids_equal(sc_pick_state.identities,ids);
    os_unfair_lock_unlock(&sc_pick_lock);return okay;
}
static BOOL sc_contact_ui_owner(int32_t x,int32_t y,SCContactUIOwner *out) {
    memset(out,0,sizeof *out);uintptr_t secondary=0,table=0,owner=0;uint32_t held=0,xy[2];
    uint8_t initialized=0,over=0,enabled=0;
    if(!sc_pick_read(sc_pick_base+0x2a6aaf8,&secondary,8)||secondary<8)return NO;
    out->handler=secondary-8;
    if(!sc_pick_read(out->handler,&table,8)||table!=sc_pick_base+0x2992688||
       !sc_pick_read(secondary,&table,8)||table!=sc_pick_base+0x29926d0||
       !sc_pick_read(out->handler+0x70,&held,4)||held||
       !sc_pick_read(out->handler+0x20,xy,8)||xy[0]!=(uint32_t)x||xy[1]!=(uint32_t)y||
       !sc_pick_read(out->handler+0x78,&out->routerInterface,8)||out->routerInterface<0x78+4096)return NO;
    // InputRouter registers its virtual input interface at primary+0x78.
    // Its slot10 thunk (258a1bc) applies vtable[-32]=-0x78 before 258973c.
    out->router=out->routerInterface-0x78;
    // No capture may convert a retained hover result into apparent fresh UI ownership.
    for(unsigned i=0;i<5;i++)if(!sc_pick_read(out->handler+0x48+i*8,&owner,8)||owner)return NO;
    if(!sc_pick_read(out->routerInterface,&table,8)||table!=sc_pick_base+0x2991cd8||
       !sc_pick_read(out->router,&table,8)||table!=sc_pick_base+0x2991ca0||
       !sc_pick_read(out->router+0x18,&initialized,1)||initialized!=1||
       !sc_pick_read(out->router+0x1b,&over,1)||over!=1||
       !sc_pick_read(out->router+0x30,&held,4)||held||
       !sc_pick_read(out->router+0x34,&held,4)||held||
       !sc_pick_read(out->router+0x10,&out->manager,8)||!out->manager||
       !sc_pick_read(out->manager,&table,8)||table!=sc_pick_base+0x2992748||
       !sc_pick_read(out->manager+0x228,&enabled,1)||enabled!=1||
       !sc_pick_read(out->manager+0xe0,&out->movie,8)||!out->movie||
       !sc_pick_read(out->manager+0x128,&out->extensionInterface,8)||!out->extensionInterface||
       !sc_pick_read(out->manager+0x130,&out->extensionType,4)||
       !sc_pick_read(out->manager+0x138,&out->extensionObject,8)||!out->extensionObject)return NO;
    unsigned kind=out->extensionType&0x8f;
    // The preceding ordinary hover initializes this native cached Extensions value.
    // Require an existing object so classification cannot enter its lazy initializer.
    if(kind!=8&&kind!=10)return NO;
    out->x=x;out->y=y;return YES;
}
#ifndef SC_CONTACT_UI_ORIGINAL_HIT
#define SC_CONTACT_UI_ORIGINAL_HIT(manager,x,y) \
    (((BOOL(*)(uintptr_t,const int32_t *,const int32_t *))(sc_pick_base+0x21bcca0))(manager,x,y))
#endif
static BOOL sc_contact_pick_ui_owned(id ticket,NSWindow *window,CGPoint origin) {
    int32_t x,y;SCContactUIOwner before,after;
    if(!sc_contact_ui_ticket(ticket,window,origin,&x,&y)||!sc_contact_ui_owner(x,y,&before))return NO;
    // Call the exact original native explicit-point UI hit test. It excludes
    // background layers using the same isLayer rule as ordinary UI mouse dispatch.
    if(!SC_CONTACT_UI_ORIGINAL_HIT(before.manager,&x,&y))return NO;
    int32_t verifyX,verifyY;
    return sc_contact_ui_ticket(ticket,window,origin,&verifyX,&verifyY)&&verifyX==x&&verifyY==y&&
        sc_contact_ui_owner(x,y,&after)&&!memcmp(&before,&after,sizeof before);
}



typedef struct {uintptr_t offset;size_t size;const unsigned char *bytes;} SCScrollCodeGuard;
static const unsigned char sc_scroll_guard_0[]={0x28,0x08,0x40,0xb9,0xe9,0x11,0x80,0x52,0x08,0x01,0x09,0x0a,0x1f,0x1d,0x00,0x71,0x6d,0x01,0x00,0x54,0x09,0x21,0x00,0x51,0x3f,0x0d,0x00,0x71,0xc2,0x01,0x00,0x54,0x48,0x20,0x40,0xb9,0x1f,0x55,0x00,0x72,0x00,0x03,0x00,0x54,0x08,0x05,0x00,0x51,0x48,0x20,0x00,0xb9,0xe0,0x03,0x02,0xaa,0xbf,0xd4,0xfb,0x17,0x1f,0x19,0x00,0x71,0xc0,0x01,0x00,0x54,0x1f,0x1d,0x00,0x71,0x01,0x02,0x00,0x54,0x40,0x60,0x00,0xd1,0xec,0x31,0x04,0x14,0x1f,0x2d,0x00,0x71,0x81,0x01,0x00,0x54,0x40,0xf8,0x7e,0x92,0x08,0x20,0x40,0xb9,0x1f,0x55,0x00,0x72,0x00,0x01,0x00,0x54,0x08,0x05,0x00,0x51,0x08,0x20,0x00,0xb9,0xb0,0xd4,0xfb,0x17,0x48,0x18,0x40,0xb9,0x08,0x05,0x00,0x71,0x48,0x18,0x00,0xb9,0x40,0x00,0x00,0x54,0xc0,0x03,0x5f,0xd6,0xe0,0x03,0x02,0xaa,0x4c,0xf6,0x01,0x14};
static const unsigned char sc_scroll_guard_1[]={0xff,0x43,0x03,0xd1,0xfa,0x67,0x08,0xa9,0xf8,0x5f,0x09,0xa9,0xf6,0x57,0x0a,0xa9,0xf4,0x4f,0x0b,0xa9,0xfd,0x7b,0x0c,0xa9,0xfd,0x03,0x03,0x91,0xf3,0x03,0x03,0xaa,0xf6,0x03,0x02,0xaa,0xf7,0x03,0x01,0xaa,0x08,0x04,0x40,0xf9,0x15,0x0d,0x40,0xf9,0xb4,0x2a,0x40,0xf9,0x99,0xe6,0x40,0xf9,0xa0,0xb6,0x41,0xf9,0xe1,0x03,0x02,0xaa,0x06,0xf7,0x01,0x94,0xf8,0x03,0x00,0xaa,0xe0,0x07,0x00,0xf9,0x08,0x18,0x40,0xb9,0x09,0x05,0x00,0x11,0x09,0x18,0x00,0xb9,0x49,0x01,0x80,0x52,0xe9,0x33,0x00,0xb9,0xff,0x83,0x03,0xa9,0x09,0x04,0x40,0xf9,0x29,0xa1,0x01,0x91,0x1f,0x00,0x09,0xeb,0x80,0x00,0x00,0x54,0x08,0x09,0x00,0x11,0x08,0x1b,0x00,0xb9,0x04,0x00,0x00,0x14,0xff,0x23,0x00,0xf9,0x88,0x01,0x80,0x52,0xe8,0x33,0x00,0xb9,0xff,0x53,0x00,0xb9,0xfa,0x43,0x01,0x91,0xf9,0x2f,0x00,0xf9,0x28,0x23,0x40,0xb9,0x08,0x05,0x00,0x11,0x09,0x08,0xae,0x12,0x08,0x01,0x09,0x0a,0x28,0x23,0x00,0xb9,0xff,0x63,0x00,0xb9,0xff,0x37,0x00,0xf9,0xe0,0x43,0x01,0x91,0xe1,0xc3,0x00,0x91,0x73,0x60,0x00,0x94,0xe8,0x33,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0xe3,0x02,0x00,0x54,0x88,0x00,0x48,0x37,0xe0,0xc3,0x00,0x91,0x2b,0x5c,0x00,0x94,0x13,0x00,0x00,0x14,0xe1,0x1f,0x40,0xf9,0x29,0x00,0x40,0xb9,0x29,0x05,0x00,0x71,0x29,0x00,0x00,0xb9,0x01,0x01,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe8,0x33,0x40,0xb9,0xe9,0xc3,0x00,0x91,0x3f,0xfd,0x00,0xa9,0x3f,0x81,0x01,0xf8,0xe9,0x43,0x80,0x12,0x08,0x01,0x09,0x0a,0xe8,0x33,0x00,0xb9,0x08,0x1b,0x40,0xb9,0x08,0x05,0x00,0x71,0x08,0x1b,0x00,0xb9,0x61,0x00,0x00,0x54,0xe0,0x03,0x18,0xaa,0x5d,0xf4,0x01,0x94,0xff,0x33,0x00,0xb9,0xff,0x1f,0x00,0xf9,0xe8,0x02,0x40,0xf9,0x09,0x21,0x40,0xf9,0xe8,0x23,0x00,0x91,0xe1,0x43,0x01,0x91,0xe2,0xc3,0x00,0x91,0xe0,0x03,0x17,0xaa,0x20,0x01,0x3f,0xd6,0xe8,0x23,0x40,0x39,0xe8,0x00,0x00,0x36,0xe1,0xc3,0x00,0x91,0xe0,0x03,0x15,0xaa,0xe2,0x03,0x13,0xaa,0xdc,0xf9,0xff,0x97,0x34,0x00,0x80,0x52,0x8c,0x00,0x00,0x14,0xe8,0x16,0x40,0xf9,0x09,0x79,0x40,0xb9,0x29,0x61,0x00,0x51,0x3f,0x11,0x00,0x71,0x28,0x09,0x00,0x54,0x08,0xc1,0x41,0x39,0xe8,0x08,0x28,0x37,0x18,0x00,0x80,0xd2,0xe8,0x32,0x40,0xf9,0x68,0x01,0x00,0xb4,0x09,0xd5,0x40,0x79,0x29,0x01,0x48,0x36,0x09,0xb5,0x41,0x39,0x00,0x09,0x09,0x8b,0x08,0x00,0x40,0xf9,0x08,0x19,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x08,0x20,0x01,0xd1,0x1f,0x00,0x00,0xf1,0xf8,0x03,0x88,0x9a,0xa0,0xb6,0x41,0xf9,0xe1,0x03,0x16,0xaa,0x9f,0xf6,0x01,0x94,0xe0,0x17,0x00,0xf9,0x08,0x18,0x40,0xb9,0x08,0x05,0x00,0x11,0x08,0x18,0x00,0xb9,0x08,0x0f,0x40,0xf9,0x00,0x61,0x03,0x91,0xe1,0xa3,0x00,0x91,0x22,0x00,0x80,0x52,0x94,0x0d,0x02,0x94,0xa0,0x07,0x00,0xb4,0x08,0xb4,0x41,0x39,0x16,0x08,0x08,0x8b,0xc8,0x02,0x40,0xf9,0x08,0x3d,0x40,0xf9,0xe0,0x03,0x16,0xaa,0x21,0x00,0x80,0x52,0x00,0x01,0x3f,0xd6,0xc8,0x0a,0x40,0xf9,0x48,0x00,0x00,0xb5,0xc8,0x06,0x40,0xf9,0x09,0x05,0x00,0xd1,0x1f,0x01,0x40,0xf2,0x16,0x01,0x89,0x9a,0xf6,0x05,0x00,0xb4,0xc8,0x22,0x40,0xb9,0x09,0x05,0x00,0x11,0x14,0x08,0xae,0x12,0x28,0x01,0x14,0x0a,0xc8,0x22,0x00,0xb9,0x16,0x01,0x00,0x37,0x29,0x55,0x00,0x12,0xc9,0x00,0x00,0x34,0x08,0x05,0x00,0x51,0xc8,0x22,0x00,0xb9,0xe0,0x03,0x16,0xaa,0x6e,0xd2,0xfb,0x97,0xc8,0x22,0x40,0xb9,0x89,0x01,0x80,0x52,0xe9,0x0b,0x00,0xb9,0xff,0x5b,0x01,0xa9,0x08,0x05,0x00,0x11,0x08,0x01,0x14,0x0a,0xc8,0x22,0x00,0xb9,0xe0,0xc3,0x00,0x91,0xe1,0x23,0x00,0x91,0xef,0x72,0x00,0x94,0xe0,0x23,0x00,0x91,0xba,0x5b,0x00,0x94,0xe1,0xc3,0x00,0x91,0xe0,0x03,0x15,0xaa,0xe2,0x03,0x13,0xaa,0x8f,0xf9,0xff,0x97,0x34,0x00,0x80,0x52,0x1d,0x00,0x00,0x14,0x88,0xc2,0x42,0x39,0x1f,0x05,0x00,0x71,0x81,0x06,0x00,0x54,0x9f,0xc2,0x02,0x39,0x81,0xe2,0x02,0x91,0xe0,0x03,0x14,0xaa,0x4f,0xe3,0x00,0x94,0x88,0x82,0x4b,0xb8,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0x43,0x05,0x00,0x54,0x08,0x03,0x48,0x37,0x80,0xe2,0x02,0x91,0xa6,0x5b,0x00,0x94,0x88,0x82,0x4b,0xb8,0x25,0x00,0x00,0x14,0x88,0xc2,0x42,0x39,0x1f,0x05,0x00,0x71,0x41,0x00,0x00,0x54,0x9f,0xc2,0x02,0x39,0x68,0x22,0x40,0x39,0xa8,0x00,0x30,0x36,0x62,0x0a,0x40,0xf9,0xe1,0x03,0x13,0xaa,0x76,0xfd,0xff,0x97,0x7f,0x02,0x00,0xf9,0x14,0x00,0x80,0x52,0x7f,0x0a,0x00,0xb9,0xe0,0x17,0x40,0xf9,0x08,0x18,0x40,0xb9,0x08,0x05,0x00,0x71,0x08,0x18,0x00,0xb9,0xc1,0x03,0x00,0x54,0xdd,0xf3,0x01,0x94,0x1c,0x00,0x00,0x14,0xf5,0x03,0x14,0xaa,0xa1,0x0e,0x4c,0xf8,0x29,0x00,0x40,0xb9,0x29,0x05,0x00,0x71,0x29,0x00,0x00,0xb9,0x01,0x01,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x88,0x82,0x4b,0xb8,0xbf,0x7e,0x00,0xa9,0xbf,0x0a,0x00,0xf9,0xe9,0x43,0x80,0x12,0x08,0x01,0x09,0x0a,0x08,0x69,0x1b,0x12,0x88,0x82,0x0b,0xb8,0x68,0x22,0x40,0x39,0xa8,0x00,0x30,0x36,0x62,0x0a,0x40,0xf9,0xe1,0x03,0x13,0xaa,0x54,0xfd,0xff,0x97,0x7f,0x02,0x00,0xf9,0x14,0x00,0x80,0x52,0x7f,0x0a,0x00,0xb9,0xe8,0x33,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0x03,0x02,0x00,0x54,0x88,0x00,0x48,0x37,0xe0,0xc3,0x00,0x91,0x6f,0x5b,0x00,0x94,0x0c,0x00,0x00,0x14,0xe1,0x1f,0x40,0xf9,0x28,0x00,0x40,0xb9,0x08,0x05,0x00,0x71,0x28,0x00,0x00,0xb9,0xe1,0x00,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe0,0x43,0x01,0x91,0x59,0x15,0x01,0x94,0xe0,0x03,0x14,0xaa,0xfd,0x7b,0x4c,0xa9,0xf4,0x4f,0x4b,0xa9,0xf6,0x57,0x4a,0xa9,0xf8,0x5f,0x49,0xa9,0xfa,0x67,0x48,0xa9,0xff,0x43,0x03,0x91,0xc0,0x03,0x5f,0xd6,0x4c,0xab,0xe0,0x97,0x4b,0xab,0xe0,0x97,0x4a,0xab,0xe0,0x97,0x49,0xab,0xe0,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x35,0xd6,0xfb,0x97,0x07,0x00,0x00,0x14,0x0d,0x00,0x00,0x14,0x04,0x00,0x00,0x14,0x42,0xab,0xe0,0x97,0x41,0xab,0xe0,0x97,0x09,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe0,0xa3,0x00,0x91,0xe2,0xd1,0xfb,0x97,0x06,0x00,0x00,0x14,0x3b,0xab,0xe0,0x97,0x3a,0xab,0xe0,0x97,0x39,0xab,0xe0,0x97,0x01,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0xe0,0xc3,0x00,0x91,0x24,0xd6,0xfb,0x97,0xe0,0x43,0x01,0x91,0x37,0x15,0x01,0x94,0xe0,0x03,0x13,0xaa,0x7d,0x5e,0x6c,0x94,0xf3,0x03,0x00,0xaa,0x40,0x43,0x00,0x91,0x1d,0xd6,0xfb,0x97,0x40,0x23,0x00,0x91,0x76,0xd5,0xfb,0x97,0xe0,0xc3,0x00,0x91,0x19,0xd6,0xfb,0x97,0xe0,0x23,0x00,0x91,0xcd,0xd1,0xfb,0x97,0xe0,0x03,0x13,0xaa,0x72,0x5e,0x6c,0x94};
static const unsigned char sc_scroll_guard_2[]={0xff,0x03,0x05,0xd1,0xfc,0x6f,0x0e,0xa9,0xfa,0x67,0x0f,0xa9,0xf8,0x5f,0x10,0xa9,0xf6,0x57,0x11,0xa9,0xf4,0x4f,0x12,0xa9,0xfd,0x7b,0x13,0xa9,0xfd,0xc3,0x04,0x91,0xf6,0x03,0x05,0xaa,0xf8,0x03,0x04,0xaa,0xf4,0x03,0x02,0xaa,0xf7,0x03,0x01,0xaa,0x08,0x04,0x40,0xf9,0x15,0x0d,0x40,0xf9,0xb3,0x2a,0x40,0xf9,0x7a,0xe6,0x40,0xf9,0xa0,0xb6,0x41,0xf9,0xe1,0x03,0x03,0xaa,0x86,0xf4,0x01,0x94,0xf9,0x03,0x00,0xaa,0xe0,0x33,0x00,0xf9,0x08,0x18,0x40,0xb9,0x09,0x05,0x00,0x11,0x09,0x18,0x00,0xb9,0x49,0x01,0x80,0x52,0xe9,0x83,0x00,0xb9,0xff,0x83,0x08,0xa9,0x09,0x04,0x40,0xf9,0x29,0xa1,0x01,0x91,0x1f,0x00,0x09,0xeb,0x80,0x00,0x00,0x54,0x08,0x09,0x00,0x11,0x28,0x1b,0x00,0xb9,0x04,0x00,0x00,0x14,0xff,0x4b,0x00,0xf9,0x88,0x01,0x80,0x52,0xe8,0x83,0x00,0xb9,0xbf,0x03,0x18,0xb8,0xbb,0x03,0x02,0xd1,0xba,0x83,0x18,0xf8,0x48,0x23,0x40,0xb9,0x08,0x05,0x00,0x11,0x09,0x08,0xae,0x12,0x08,0x01,0x09,0x0a,0x48,0x23,0x00,0xb9,0xbf,0x03,0x19,0xb8,0xbf,0x83,0x19,0xf8,0xa0,0x03,0x02,0xd1,0xe1,0x03,0x02,0x91,0xf3,0x5d,0x00,0x94,0xe8,0x83,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0xe3,0x02,0x00,0x54,0x88,0x00,0x48,0x37,0xe0,0x03,0x02,0x91,0xab,0x59,0x00,0x94,0x13,0x00,0x00,0x14,0xe1,0x47,0x40,0xf9,0x29,0x00,0x40,0xb9,0x29,0x05,0x00,0x71,0x29,0x00,0x00,0xb9,0x01,0x01,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe8,0x83,0x40,0xb9,0xe9,0x03,0x02,0x91,0x3f,0xfd,0x00,0xa9,0x3f,0x81,0x01,0xf8,0xe9,0x43,0x80,0x12,0x08,0x01,0x09,0x0a,0xe8,0x83,0x00,0xb9,0x28,0x1b,0x40,0xb9,0x08,0x05,0x00,0x71,0x28,0x1b,0x00,0xb9,0x61,0x00,0x00,0x54,0xe0,0x03,0x19,0xaa,0xdd,0xf1,0x01,0x94,0xff,0x4f,0x00,0xf9,0xff,0x7f,0x08,0xa9,0xff,0x93,0x00,0xb9,0xfa,0x03,0x02,0x91,0xe1,0x03,0x02,0x91,0xa2,0x03,0x02,0xd1,0xe0,0x03,0x17,0xaa,0x03,0x00,0x80,0x52,0x7d,0xfc,0xff,0x97,0xe8,0x93,0x40,0xb9,0x1f,0x11,0x00,0x72,0xe0,0x08,0x00,0x54,0x19,0x00,0x80,0x52,0xe9,0x43,0x40,0xf9,0x3f,0x09,0x00,0xf1,0xea,0x27,0x9f,0x1a,0xa0,0x1a,0x00,0x54,0x49,0x01,0x09,0x0a,0x69,0x1a,0x00,0x37,0xff,0x63,0x00,0xb9,0xff,0x37,0x00,0xf9,0xff,0x43,0x00,0xb9,0xff,0x27,0x00,0xf9,0xe8,0x23,0x00,0x91,0xe0,0x03,0x02,0x91,0xe2,0x83,0x01,0x91,0xe1,0x03,0x13,0xaa,0x03,0x00,0x80,0x52,0x27,0x01,0x00,0x94,0xe8,0x23,0x40,0x39,0xc8,0x06,0x00,0x36,0x56,0x08,0x00,0xb4,0xff,0xff,0x02,0xa9,0xd9,0x7e,0x40,0x93,0xff,0x1f,0x00,0xf9,0xe0,0xa3,0x00,0x91,0xe1,0xa3,0x00,0x91,0xe2,0x03,0x19,0xaa,0x7d,0x27,0x01,0x94,0xf6,0x00,0x00,0x34,0xe8,0x17,0x40,0xf9,0x1f,0x01,0x00,0xb9,0x1f,0x05,0x00,0xf9,0x08,0x81,0x00,0x91,0x39,0x07,0x00,0xf1,0x81,0xff,0xff,0x54,0x19,0x00,0x80,0xd2,0xfb,0x03,0x16,0xaa,0xe8,0x17,0x40,0xf9,0x02,0x01,0x19,0x8b,0xe0,0x03,0x15,0xaa,0xe1,0x03,0x18,0xaa,0x40,0xf9,0xff,0x97,0x18,0x83,0x00,0x91,0x39,0x83,0x00,0x91,0x7b,0x07,0x00,0xf1,0x01,0xff,0xff,0x54,0x88,0x01,0x80,0x52,0xe8,0x0b,0x00,0xb9,0xff,0x5f,0x01,0xa9,0xd7,0x00,0x00,0xb4,0xe8,0x22,0x40,0xb9,0x08,0x05,0x00,0x11,0x09,0x08,0xae,0x12,0x08,0x01,0x09,0x0a,0xe8,0x22,0x00,0xb9,0xe5,0x17,0x40,0xf9,0xe1,0x83,0x01,0x91,0xe2,0x23,0x00,0x91,0xe3,0x03,0x01,0x91,0xe0,0x03,0x13,0xaa,0xe4,0x03,0x16,0xaa,0x06,0x00,0x80,0x52,0x24,0xdf,0x00,0x94,0xe8,0x0b,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0x83,0x08,0x00,0x54,0x08,0x07,0x48,0x37,0xe0,0x23,0x00,0x91,0x41,0x59,0x00,0x94,0x40,0x00,0x00,0x14,0x19,0x00,0x80,0x52,0x92,0x00,0x00,0x14,0x7f,0xc2,0x02,0x39,0x74,0xe2,0x02,0x91,0xe0,0x03,0x13,0xaa,0xe1,0x03,0x14,0xaa,0xdb,0xe0,0x00,0x94,0x88,0x02,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0xe3,0x0b,0x00,0x54,0xa8,0x03,0x48,0x37,0xe0,0x03,0x14,0xaa,0x32,0x59,0x00,0x94,0x42,0x00,0x00,0x14,0x88,0x01,0x80,0x52,0xe8,0x0b,0x00,0xb9,0xff,0x5f,0x01,0xa9,0xd7,0x00,0x00,0xb4,0xe8,0x22,0x40,0xb9,0x08,0x05,0x00,0x11,0x09,0x08,0xae,0x12,0x08,0x01,0x09,0x0a,0xe8,0x22,0x00,0xb9,0xe1,0x83,0x01,0x91,0xe2,0x23,0x00,0x91,0xe3,0x03,0x01,0x91,0xe0,0x03,0x13,0xaa,0x04,0x00,0x80,0x52,0x05,0x00,0x80,0xd2,0x06,0x00,0x80,0x52,0xfc,0xde,0x00,0x94,0xe8,0x0b,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0xc3,0x03,0x00,0x54,0x88,0x11,0x48,0x37,0xe0,0x23,0x00,0x91,0x19,0x59,0x00,0x94,0x1a,0x00,0x00,0x14,0x61,0x0e,0x4c,0xf8,0x29,0x00,0x40,0xb9,0x29,0x05,0x00,0x71,0x29,0x00,0x00,0xb9,0x21,0x07,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x31,0x00,0x00,0x14,0xe1,0x0b,0x40,0xf9,0x28,0x00,0x40,0xb9,0x08,0x05,0x00,0x71,0x28,0x00,0x00,0xb9,0xe1,0x00,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe0,0xa3,0x00,0x91,0x2e,0x18,0x01,0x94,0x68,0xc2,0x42,0x39,0x1f,0x05,0x00,0x71,0xe1,0x01,0x00,0x54,0x7f,0xc2,0x02,0x39,0x74,0xe2,0x02,0x91,0xe0,0x03,0x13,0xaa,0xe1,0x03,0x14,0xaa,0x99,0xe0,0x00,0x94,0x88,0x02,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0xa3,0x03,0x00,0x54,0x88,0x01,0x48,0x37,0xe0,0x03,0x14,0xaa,0xf0,0x58,0x00,0x94,0x88,0x02,0x40,0xb9,0x18,0x00,0x00,0x14,0xb4,0x00,0x00,0xb4,0xe1,0x03,0x01,0x91,0xe0,0x03,0x15,0xaa,0xe2,0x03,0x14,0xaa,0xc2,0xf6,0xff,0x97,0x39,0x00,0x80,0x52,0x14,0x00,0x00,0x14,0x61,0x0e,0x4c,0xf8,0x29,0x00,0x40,0xb9,0x29,0x05,0x00,0x71,0x29,0x00,0x00,0xb9,0x01,0x01,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x88,0x02,0x40,0xb9,0x7f,0x7e,0x00,0xa9,0x7f,0x0a,0x00,0xf9,0xe9,0x43,0x80,0x12,0x08,0x01,0x09,0x0a,0x19,0x00,0x80,0x52,0x08,0x69,0x1b,0x12,0x88,0x02,0x00,0xb9,0xe8,0x43,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0x03,0x02,0x00,0x54,0x88,0x00,0x48,0x37,0xe0,0x03,0x01,0x91,0xcd,0x58,0x00,0x94,0x0c,0x00,0x00,0x14,0xe1,0x27,0x40,0xf9,0x28,0x00,0x40,0xb9,0x08,0x05,0x00,0x71,0x28,0x00,0x00,0xb9,0xe1,0x00,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe8,0x63,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0x03,0x02,0x00,0x54,0x88,0x00,0x48,0x37,0xe0,0x83,0x01,0x91,0xba,0x58,0x00,0x94,0x0c,0x00,0x00,0x14,0xe1,0x37,0x40,0xf9,0x28,0x00,0x40,0xb9,0x08,0x05,0x00,0x71,0x28,0x00,0x00,0xb9,0xe1,0x00,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe8,0x93,0x40,0xb9,0x09,0x0d,0x1f,0x12,0x3f,0x29,0x00,0x71,0x03,0x02,0x00,0x54,0x88,0x00,0x48,0x37,0x40,0x43,0x00,0x91,0xa7,0x58,0x00,0x94,0x0c,0x00,0x00,0x14,0xe1,0x4f,0x40,0xf9,0x28,0x00,0x40,0xb9,0x08,0x05,0x00,0x71,0x28,0x00,0x00,0xb9,0xe1,0x00,0x00,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xa0,0x03,0x02,0xd1,0x91,0x12,0x01,0x94,0xe0,0x03,0x19,0xaa,0xfd,0x7b,0x53,0xa9,0xf4,0x4f,0x52,0xa9,0xf6,0x57,0x51,0xa9,0xf8,0x5f,0x50,0xa9,0xfa,0x67,0x4f,0xa9,0xfc,0x6f,0x4e,0xa9,0xff,0x03,0x05,0x91,0xc0,0x03,0x5f,0xd6,0xe1,0x0b,0x40,0xf9,0x28,0x00,0x40,0xb9,0x08,0x05,0x00,0x71,0x28,0x00,0x00,0xb9,0xa1,0xf1,0xff,0x54,0x68,0x14,0x01,0x90,0x08,0xa1,0x01,0x91,0x00,0x01,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0x35,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x86,0xff,0xff,0x17,0x77,0xa8,0xe0,0x97,0x76,0xa8,0xe0,0x97,0x75,0xa8,0xe0,0x97,0x74,0xa8,0xe0,0x97,0x73,0xa8,0xe0,0x97,0x72,0xa8,0xe0,0x97,0x71,0xa8,0xe0,0x97,0x70,0xa8,0xe0,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x5c,0xd3,0xfb,0x97,0x20,0x00,0x00,0x14,0x6b,0xa8,0xe0,0x97,0x6a,0xa8,0xe0,0x97,0x69,0xa8,0xe0,0x97,0x68,0xa8,0xe0,0x97,0xf3,0x03,0x00,0xaa,0xe0,0x23,0x00,0x91,0x54,0xd3,0xfb,0x97,0x16,0x00,0x00,0x14,0x14,0x00,0x00,0x14,0x62,0xa8,0xe0,0x97,0x61,0xa8,0xe0,0x97,0x01,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0x12,0x00,0x00,0x14,0x5d,0xa8,0xe0,0x97,0xf3,0x03,0x00,0xaa,0x13,0x00,0x00,0x14,0xf3,0x03,0x00,0xaa,0x60,0x43,0x00,0x91,0x47,0xd3,0xfb,0x97,0x60,0x23,0x00,0x91,0xa0,0xd2,0xfb,0x97,0xe0,0x03,0x02,0x91,0x43,0xd3,0xfb,0x97,0xe0,0x83,0x01,0x91,0xf7,0xce,0xfb,0x97,0xe0,0x03,0x13,0xaa,0x9c,0x5b,0x6c,0x94,0xf3,0x03,0x00,0xaa,0xe0,0xa3,0x00,0x91,0x88,0x17,0x01,0x94,0xe0,0x03,0x01,0x91,0x3a,0xd3,0xfb,0x97,0xe0,0x83,0x01,0x91,0x38,0xd3,0xfb,0x97,0xe0,0x03,0x02,0x91,0xeb,0xf0,0xfb,0x97,0xa0,0x03,0x02,0xd1,0x49,0x12,0x01,0x94,0xe0,0x03,0x13,0xaa,0x8f,0x5b,0x6c,0x94};
static const unsigned char sc_scroll_guard_3[]={0x00,0x0c,0x40,0xf9,0x08,0x00,0x40,0xf9,0x05,0xe1,0x40,0xf9,0xa0,0x00,0x1f,0xd6};
static const unsigned char sc_scroll_guard_4[]={0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91,0x08,0x20,0x00,0x91,0x09,0x00,0x80,0x12,0x08,0x01,0xe9,0xb8,0x1f,0x05,0x00,0x71,0xe1,0x01,0x00,0x54,0xf4,0x03,0x00,0xaa,0x00,0x0c,0x40,0xf9,0x08,0x00,0x40,0xf9,0x08,0xed,0x40,0xf9,0x00,0x01,0x3f,0xd6,0x80,0x01,0x00,0xb4,0xf3,0x03,0x00,0xaa,0x6f,0x3d,0x00,0x94,0xe0,0x03,0x14,0xaa,0x88,0x02,0x40,0xf9,0x08,0x05,0x40,0xf9,0x00,0x01,0x3f,0xd6,0xe0,0x03,0x13,0xaa,0xd0,0x15,0x01,0x94,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0xc0,0x03,0x5f,0xd6,0xe0,0x03,0x14,0xaa,0x88,0x02,0x40,0xf9,0x01,0x05,0x40,0xf9,0xfd,0x7b,0x41,0xa9,0xf4,0x4f,0xc2,0xa8,0x20,0x00,0x1f,0xd6,0xdf,0x91,0xdd,0x97};
static const unsigned char sc_scroll_guard_5[]={0x2a,0x10,0x40,0xf9,0x49,0x09,0x40,0xb9,0xeb,0x11,0x80,0x52,0x2b,0x01,0x0b,0x0a,0x7f,0x19,0x00,0x71,0x81,0x02,0x00,0x54,0x48,0x41,0x00,0x91,0x49,0x00,0x30,0x36,0x08,0x01,0x40,0xf9,0x14,0x01,0x40,0xf9};
static const unsigned char sc_scroll_guard_6[]={0x08,0x20,0x00,0x91,0x29,0x00,0x80,0x52,0x08,0x01,0xe9,0xb8,0xc0,0x03,0x5f,0xd6};
static const unsigned char sc_scroll_guard_7[]={0x48,0x00,0x01,0xd0,0x08,0x81,0x14,0x91,0x08,0x00,0x00,0xf9,0x08,0x61,0x09,0x91,0x08,0x7c,0x01,0xa9,0xfb,0x03,0x00,0xaa,0x7f,0x0f,0x03,0xf8};
static const unsigned char sc_scroll_guard_8[]={0x73,0x00,0x00,0xb4,0xe0,0x03,0x13,0xaa,0xa5,0xc8,0x9b,0x97,0x80,0x72,0x40,0xf9,0x40,0x00,0x00,0xb4,0x24,0x8b,0x9b,0x97,0x93,0x72,0x00,0xf9};
static const unsigned char sc_scroll_guard_9[]={0x00,0x04,0x45,0xad,0x02,0x30,0xc0,0x3d,0x08,0xd0,0x40,0xb9,0x28,0x30,0x00,0xb9,0x21,0x88,0x00,0xad,0x20,0x00,0x80,0x3d,0xc0,0x03,0x5f,0xd6};
static const SCScrollCodeGuard sc_scroll_code_guards[]={{0x7d6864,148,sc_scroll_guard_0},{0x7d6f74,1216,sc_scroll_guard_1},{0x7d796c,1620,sc_scroll_guard_2},{0x89d870,16,sc_scroll_guard_3},{0x89d8d0,128,sc_scroll_guard_4},{0x2197680,40,sc_scroll_guard_5},{0x8acec8,16,sc_scroll_guard_6},{0x89d988,28,sc_scroll_guard_7},{0x21bac2c,28,sc_scroll_guard_8},{0x8a0700,28,sc_scroll_guard_9}};

// Requires SCScrollValue/SCScrollKind. No managed Value is copied or relocated.
enum {SCScrollAncestors=32,SCScrollClassDepth=16,SCScrollCalls=64,SCScrollName=160};
typedef struct {
    bool (*live)(void *);
    bool (*invoke)(void *,const char *,SCScrollValue *,const SCScrollValue *,size_t);
    bool (*member)(void *,const SCScrollValue *,const char *,SCScrollValue *);
    bool (*string)(void *,const SCScrollValue *,char *,size_t);
    void (*release)(void *,SCScrollValue *);
} SCScrollQueryHooks;
typedef struct {
    void *opaque;SCScrollQueryHooks hooks;
    SCScrollValue ancestors[SCScrollAncestors],temporary[3];
    struct {char name[SCScrollName];int category;} cache[SCScrollAncestors];
    unsigned calls,cacheCount,selected;SCScrollKind kind;
} SCScrollQuery;
static unsigned sc_scroll_value_type(const SCScrollValue *v){return v->type&0x8f;}
static bool sc_scroll_value_object(const SCScrollValue *v){unsigned t=sc_scroll_value_type(v);return v->interface&&v->data&&(t==8||t==10);}
static void sc_scroll_query_cleanup(SCScrollQuery *q){
    for(unsigned i=0;i<3;i++)q->hooks.release(q->opaque,&q->temporary[i]);
    for(unsigned i=0;i<SCScrollAncestors;i++)q->hooks.release(q->opaque,&q->ancestors[i]);
}
static bool sc_scroll_query_claim(SCScrollQuery *q){return q->calls<SCScrollCalls&&q->hooks.live(q->opaque)?(++q->calls,true):false;}
static bool sc_scroll_query_invoke(SCScrollQuery *q,const char *name,SCScrollValue *out,const SCScrollValue *arg){
    q->hooks.release(q->opaque,out);
    return sc_scroll_query_claim(q)&&q->hooks.invoke(q->opaque,name,out,arg,1)&&q->hooks.live(q->opaque);
}
static bool sc_scroll_query_member(SCScrollQuery *q,const SCScrollValue *value,const char *name,SCScrollValue *out){
    q->hooks.release(q->opaque,out);
    return sc_scroll_query_claim(q)&&q->hooks.member(q->opaque,value,name,out)&&q->hooks.live(q->opaque);
}
// Positive categories are known class bases. Negative values are exclusions;
// zero is a completely resolved unrelated inheritance chain, not a failed query.
enum {SCScrollForbidden=-1,SCScrollText=-2};
static int sc_scroll_known_class(const char *name){
    if(!strcmp(name,"olympus.gui.sliders::Slider")||!strcmp(name,"scaleform.clik.controls::ScrollBar"))return SCScrollForbidden;
    if(!strcmp(name,"UIContainer::ContextScrollingList"))return SCScrollContextList;
    if(!strcmp(name,"flash.text::TextField"))return SCScrollText;
    if(!strcmp(name,"olympus.gui.lists::ScrollList"))return SCScrollOlympusList;
    if(!strcmp(name,"olympus.views::ScrollerView"))return SCScrollScrollerView;
    if(!strcmp(name,"olympus.controls.TabbedPanel::TabbedPanel"))return SCScrollTabbedPanel;
    if(!strcmp(name,"scaleform.clik.controls::ScrollingList"))return SCScrollCLIKList;
    return 0;
}
static bool sc_scroll_query_class(SCScrollQuery *q,const SCScrollValue *value,int *category){
    char original[SCScrollName]={0},name[SCScrollName]={0},seen[SCScrollClassDepth][SCScrollName]={{0}};unsigned count=0;
    if(!sc_scroll_query_invoke(q,"flash.utils.getQualifiedClassName",&q->temporary[0],value)||
       !q->hooks.string(q->opaque,&q->temporary[0],original,sizeof original))return false;
    q->hooks.release(q->opaque,&q->temporary[0]);
    for(unsigned i=0;i<q->cacheCount;i++)if(!strcmp(original,q->cache[i].name)){*category=q->cache[i].category;return true;}
    memcpy(name,original,sizeof name);int found=0;bool resolved=false;
    for(unsigned depth=0;depth<SCScrollClassDepth;depth++){
        for(unsigned i=0;i<count;i++)if(!strcmp(name,seen[i]))return false;
        memcpy(seen[count++],name,sizeof name);
        found=sc_scroll_known_class(name);
        // This initial adapter proves only the exported concrete class; a
        // subclass could override public row methods. Reject it before parents.
        if(found==SCScrollContextList && strcmp(name,original))found=SCScrollForbidden;
        if(found||!strcmp(name,"Object")){resolved=true;break;}
        const SCScrollValue *argument=value;
        if(depth){
            SCScrollValue stringArgument={.type=6,.data=(uintptr_t)name};
            if(!sc_scroll_query_invoke(q,"flash.utils.getDefinitionByName",&q->temporary[1],&stringArgument)||
               !sc_scroll_value_object(&q->temporary[1]))return false;
            argument=&q->temporary[1];
        }
        if(!sc_scroll_query_invoke(q,"flash.utils.getQualifiedSuperclassName",&q->temporary[2],argument))return false;
        unsigned type=sc_scroll_value_type(&q->temporary[2]);
        if(type==1){resolved=true;found=0;break;}
        if(!q->hooks.string(q->opaque,&q->temporary[2],name,sizeof name))return false;
        q->hooks.release(q->opaque,&q->temporary[1]);q->hooks.release(q->opaque,&q->temporary[2]);
    }
    q->hooks.release(q->opaque,&q->temporary[1]);q->hooks.release(q->opaque,&q->temporary[2]);
    if(!resolved||q->cacheCount==SCScrollAncestors)return false;
    memcpy(q->cache[q->cacheCount].name,original,sizeof original);q->cache[q->cacheCount++].category=found;
    *category=found;return true;
}
static bool sc_scroll_query_classify(SCScrollQuery *q){
    q->kind=SCScrollNone;
    for(unsigned i=0;i<SCScrollAncestors;i++){
        SCScrollValue *value=&q->ancestors[i];
        if(!sc_scroll_value_object(value))return sc_scroll_value_type(value)==1&&q->kind!=SCScrollNone&&q->hooks.live(q->opaque);
        for(unsigned j=0;j<i;j++)if(value->interface==q->ancestors[j].interface&&value->data==q->ancestors[j].data)return false;
        int category=0;if(!sc_scroll_query_class(q,value,&category)||category==SCScrollForbidden)return false;
        if(category==SCScrollText){
            char type[SCScrollName];
            if(!sc_scroll_query_member(q,value,"type",&q->temporary[0])||
               !q->hooks.string(q->opaque,&q->temporary[0],type,sizeof type)||strcmp(type,"dynamic"))return false;
            // Dynamic labels may be selectable; hold-to-drag retains selection.
        }else if(category>0){
            // Prefer the actual Olympus ScrollList owner even when its content
            // contains a ScrollerView. Other families remain typed fallbacks;
            // proportional apply must independently prove their contract.
            if(q->kind==SCScrollNone||category==SCScrollOlympusList||category==SCScrollTabbedPanel||category==SCScrollContextList){q->kind=(SCScrollKind)category;q->selected=i;}
            if(category==SCScrollOlympusList||category==SCScrollTabbedPanel||category==SCScrollContextList)return q->hooks.live(q->opaque);
        }
        if(i+1==SCScrollAncestors)return false;
        if(!sc_scroll_query_member(q,value,"parent",&q->ancestors[i+1]))return false;
    }
    return false;
}

static BOOL sc_scroll_code_valid;
static id sc_scroll_failure(unsigned reason){
    if(!NSThread.isMainThread)return nil;
    static uint32_t seen;static const char *labels[]={"gate","origin","owner","allocation","pin","hit","classification","exception"};
    if(reason<8&&!(seen&(1u<<reason))){seen|=1u<<reason;SHIMLOG("scroll-native create-failure=%s",labels[reason]);}
    return nil;
}
#ifndef SC_SCROLL_GET_MEMBER
#define SC_SCROLL_GET_MEMBER ((bool(*)(uintptr_t,uintptr_t,const char *,SCScrollValue *,bool))(sc_pick_base+0x7d6f74))
#define SC_SCROLL_INVOKE ((bool(*)(uintptr_t,uintptr_t,SCScrollValue *,const char *,const SCScrollValue *,size_t,bool))(sc_pick_base+0x7d796c))
#define SC_SCROLL_MOVIE_INVOKE ((bool(*)(uintptr_t,const char *,SCScrollValue *,const SCScrollValue *,size_t))(sc_pick_base+0x89d870))
#define SC_SCROLL_VALUE_RELEASE ((void(*)(uintptr_t,SCScrollValue *,uintptr_t))(sc_pick_base+0x7d6864))
#define SC_SCROLL_MOVIE_RELEASE ((void(*)(uintptr_t))(sc_pick_base+0x89d8d0))
#endif
static void sc_scroll_value_release(SCScrollValue *value){
    if((value->type&0x40)&&value->interface&&value->data)SC_SCROLL_VALUE_RELEASE(value->interface,value,value->data);
    memset(value,0,sizeof *value);
}
static BOOL sc_scroll_value_member(const SCScrollValue *object,const char *name,SCScrollValue *out){
    if(!NSThread.isMainThread||!sc_scroll_code_valid||!sc_scroll_value_object(object)||!name||!out)return NO;
    return SC_SCROLL_GET_MEMBER(object->interface,object->data,name,out,sc_scroll_value_type(object)==10);
}
static BOOL sc_scroll_value_invoke(const SCScrollValue *object,const char *name,SCScrollValue *out,const SCScrollValue *args,size_t count){
    if(!NSThread.isMainThread||!sc_scroll_code_valid||!sc_scroll_value_object(object)||!name||!out||count>8||(!args&&count))return NO;
    return SC_SCROLL_INVOKE(object->interface,object->data,out,name,args,count,sc_scroll_value_type(object)==10);
}
static BOOL sc_scroll_string(const SCScrollValue *value,char *out,size_t capacity){
    if(sc_scroll_value_type(value)!=6||!out||capacity<2)return NO;
    uintptr_t bytes=value->data;
    if((value->type&0x40)&&!sc_pick_read(bytes,&bytes,sizeof bytes))return NO;
    if(!bytes)return NO;size_t used=0,page=(size_t)getpagesize();
    if(!page||(page&(page-1)))return NO;
    while(used<capacity){
        size_t count=capacity-used;if(count>16)count=16;
        size_t boundary=page-((bytes+used)&(page-1));if(count>boundary)count=boundary;
        unsigned char chunk[16];if(bytes>UINTPTR_MAX-used||!sc_pick_read(bytes+used,chunk,count))return NO;
        for(size_t i=0;i<count;i++){
            if(!chunk[i]){out[used+i]=0;return used+i>0;}
            if(chunk[i]<32||chunk[i]==127)return NO;
            out[used+i]=(char)chunk[i];
        }
        used+=count;
    }
    out[capacity-1]=0;return NO;
}
enum {SCClikPending=16,SCClikBudget=16};
typedef struct {
    SCScrollValue provider;
    double height,units,residualPixels,pending[SCClikPending];
    uint32_t length,count,expectedTop;
    unsigned head,queued,accepted;
    uint64_t revision;
    BOOL captured,initialized,busy,poisoned;
} SCClikRows;
typedef struct {SCScrollQuery query;SCContactUIOwner owner;uintptr_t movie;CFTypeRef retainedWindow;SCPickIdentities inactiveIDs;unsigned leases;BOOL pinned,retired,uiOnly;SCClikRows rows;} SCScrollStorage;
@interface SCNativeScrollContext:NSObject
@property(nonatomic,strong) id ticket;
@property(nonatomic,strong) NSWindow *window;
@property(nonatomic,weak) SCBackingView *backing;
@property(nonatomic,weak) UIWindow *uiwindow;
@property(nonatomic,weak) UIViewController *root;
@property(nonatomic) CGPoint origin;
@property(nonatomic) SCScrollStorage *storage;
@end
static void sc_scroll_storage_destroy(SCScrollStorage *storage){
    if(!storage)return;
    sc_scroll_query_cleanup(&storage->query); // Value references MUST die first.
    sc_scroll_value_release(&storage->rows.provider); // Fixed slot, still under Movie pin.
    if(storage->retainedWindow)CFRelease(storage->retainedWindow);
    if(storage->pinned)SC_SCROLL_MOVIE_RELEASE(storage->movie);
    free(storage);
}
static void sc_scroll_storage_retire(SCScrollStorage *storage){
    if(!storage)return;storage->retired=YES;if(!storage->leases)sc_scroll_storage_destroy(storage);
}
static void sc_scroll_context_end_access(SCScrollNativeAccess *access){
    if(!access||!access->lease)return;
    SCScrollStorage *storage=access->lease;memset(access,0,sizeof *access);
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{
        if(storage->leases)storage->leases--;if(!storage->leases&&storage->retired)sc_scroll_storage_destroy(storage);
    });return;}
    if(storage->leases)storage->leases--;
    if(!storage->leases&&storage->retired)sc_scroll_storage_destroy(storage);
}
@implementation SCNativeScrollContext
- (void)dealloc {
    SCScrollStorage *storage=_storage;_storage=NULL;
    if(NSThread.isMainThread)sc_scroll_storage_retire(storage);
    else if(storage)dispatch_async(dispatch_get_main_queue(),^{sc_scroll_storage_retire(storage);});
}
@end
static BOOL sc_scroll_context_host(id token){
    if(!NSThread.isMainThread||!sc_scroll_code_valid||![token isKindOfClass:SCNativeScrollContext.class])return NO;
    SCNativeScrollContext *context=token;SCScrollStorage *storage=context.storage;
    NSWindow *window=context.window;UIWindow *uiwindow=context.uiwindow;UIViewController *root=context.root;
    if(!storage||!window||!uiwindow||!root||window.uiwindow!=uiwindow||window.contentView.uiview!=context.backing||
       context.backing.window!=uiwindow||uiwindow.rootViewController!=root||!uiwindow.isKeyWindow||uiwindow.hidden||context.backing.hidden||
       UIApplication.sharedApplication.applicationState!=UIApplicationStateActive||
       (uiwindow.windowScene&&uiwindow.windowScene.activationState!=UISceneActivationStateForegroundActive)||
       root.presentedViewController||root.isBeingPresented||root.isBeingDismissed)return NO;
    return !storage->retired;
}
static BOOL sc_scroll_context_origin(id ticket,NSWindow *window,CGPoint origin,SCScrollStorage *storage,int32_t *x,int32_t *y){
    if(ticket)return !storage->uiOnly&&sc_contact_ui_ticket(ticket,window,origin,x,y);
    SCPickIdentities now;
    return storage->uiOnly&&atomic_load_explicit(&sc_pick_active_generation,memory_order_acquire)==0&&
        sc_pick_id_snapshot(&now)==1&&sc_pick_ids_equal(now,storage->inactiveIDs)&&
        SC_PICK_ABSOLUTE(window)&&sc_pick_pixels(window,origin,x,y);
}
static BOOL sc_scroll_context_valid(id token){
    if(!sc_scroll_context_host(token))return NO;
    SCNativeScrollContext *context=token;SCScrollStorage *storage=context.storage;
    int32_t x,y;SCContactUIOwner now;
    return sc_scroll_context_origin(context.ticket,context.window,context.origin,storage,&x,&y)&&
        x==storage->owner.x&&y==storage->owner.y&&sc_contact_ui_owner(x,y,&now)&&
        !memcmp(&now,&storage->owner,sizeof now)&&now.movie==storage->movie;
}
static BOOL sc_scroll_context_live(id token){
    SCNativeScrollContext *context=token;
    if(!sc_scroll_context_host(context))return false;
    SCScrollStorage *storage=context.storage;SCContactUIOwner *owner=&storage->owner;
    uintptr_t handler=0,router=0,manager=0,movie=0;
    // Bounded cheap checks between synchronous getters. Full input ownership,
    // inactive-picker identity and explicit-point origin are checked at edges.
    return sc_pick_read(sc_pick_base+0x2a6aaf8,&handler,8)&&handler==owner->handler+8&&
        sc_pick_read(owner->handler+0x78,&router,8)&&router==owner->routerInterface&&
        sc_pick_read(owner->router+0x10,&manager,8)&&manager==owner->manager&&
        sc_pick_read(manager+0xe0,&movie,8)&&movie==storage->movie;
}
static SCScrollKind sc_scroll_context_kind(id token){
    if(!sc_scroll_context_host(token))return SCScrollNone;
    return ((SCNativeScrollContext *)token).storage->query.kind;
}
static SCClikRows *sc_scroll_context_rows(id token,const SCScrollNativeAccess *access){
    if(!access||!access->lease||!sc_scroll_context_live(token))return NULL;
    SCNativeScrollContext *context=token;SCScrollStorage *storage=context.storage;
    if(storage!=access->lease||storage->retired||storage->movie!=access->movie||storage->query.kind!=SCScrollContextList)return NULL;
    return &storage->rows;
}
static SCClikRows *sc_scroll_context_rows_begin(id token,NSWindow *window,SCScrollNativeAccess *hold){
    if(!hold)return NULL;memset(hold,0,sizeof *hold);
    if(!sc_scroll_context_valid(token))return NULL;
    SCNativeScrollContext *context=token;SCScrollStorage *storage=context.storage;
    if(context.window!=window||!storage||storage->retired||storage->query.kind!=SCScrollContextList||storage->leases>=32)return NULL;
    storage->leases++;
    *hold=(SCScrollNativeAccess){storage->movie,&storage->query.ancestors[storage->query.selected],storage->query.kind,
        storage->owner.x,storage->owner.y,storage,(__bridge NSWindow *)storage->retainedWindow};
    return &storage->rows;
}
static bool sc_scroll_query_live(void *opaque){return sc_scroll_context_live((__bridge id)opaque);}
static bool sc_scroll_query_native_invoke(void *opaque,const char *name,SCScrollValue *out,const SCScrollValue *args,size_t count){
    SCNativeScrollContext *context=(__bridge id)opaque;
    return SC_SCROLL_MOVIE_INVOKE(context.storage->movie,name,out,args,count);
}
static bool sc_scroll_query_native_member(void *opaque,const SCScrollValue *object,const char *name,SCScrollValue *out){
    (void)opaque;return sc_scroll_value_member(object,name,out);
}
static bool sc_scroll_query_native_string(void *opaque,const SCScrollValue *value,char *out,size_t capacity){
    (void)opaque;return sc_scroll_string(value,out,capacity);
}
static void sc_scroll_query_native_release(void *opaque,SCScrollValue *value){(void)opaque;sc_scroll_value_release(value);}
static BOOL sc_scroll_movie_pin(uintptr_t movie){
    uint32_t observed=0;uintptr_t table=0;
    if(!movie||(movie&7)||!sc_pick_read(movie,&table,sizeof table)||table!=sc_pick_base+0x28a7520||
       !sc_pick_read(movie+8,&observed,sizeof observed))return NO;
    _Atomic(uint32_t) *count=(_Atomic(uint32_t) *)(movie+8);
    // MovieImpl itself owns this32-bit counter (not its ASMovieRoot at+0x18).
    // Same counter used by guarded native AddRef and Release.
    // A current main-thread UI owner already holds one reference during ingress.
    for(unsigned attempt=0;attempt<16;attempt++){
        if(!observed||observed>=INT32_MAX)return NO;
        if(atomic_compare_exchange_weak_explicit(count,&observed,observed+1,memory_order_acq_rel,memory_order_relaxed))return YES;
    }
    return NO;
}
static id sc_scroll_context_create(id ticket,NSWindow *window,CGPoint origin){
    if(!NSThread.isMainThread||!sc_scroll_code_valid||!window)return sc_scroll_failure(0);
    int32_t x,y;SCContactUIOwner owner;SCScrollStorage ingress={0};
    ingress.uiOnly=ticket==nil;
    if(ingress.uiOnly&&sc_pick_id_snapshot(&ingress.inactiveIDs)!=1)return sc_scroll_failure(1);
    if(!sc_scroll_context_origin(ticket,window,origin,&ingress,&x,&y))return sc_scroll_failure(1);
    if(!sc_contact_ui_owner(x,y,&owner))return sc_scroll_failure(2);
    SCNativeScrollContext *context=[SCNativeScrollContext new];if(!context)return sc_scroll_failure(3);
    context.ticket=ticket;context.window=window;context.origin=origin;context.backing=(SCBackingView *)window.contentView.uiview;
    context.uiwindow=window.uiwindow;context.root=context.uiwindow.rootViewController;
    SCScrollStorage *storage=calloc(1,sizeof *storage);if(!storage)return sc_scroll_failure(3);
    context.storage=storage;storage->uiOnly=ingress.uiOnly;storage->inactiveIDs=ingress.inactiveIDs;storage->owner=owner;storage->movie=owner.movie;storage->leases=1;
    storage->retainedWindow=CFBridgingRetain(window);
    storage->query.opaque=(__bridge void *)context;
    storage->query.hooks=(SCScrollQueryHooks){sc_scroll_query_live,sc_scroll_query_native_invoke,sc_scroll_query_native_member,sc_scroll_query_native_string,sc_scroll_query_native_release};
    BOOL success=NO;SCScrollNativeAccess creationLease={.lease=storage};
    @try {
        if(!sc_scroll_context_valid(context)||!sc_scroll_movie_pin(owner.movie))return sc_scroll_failure(4);
        storage->pinned=YES;
        if(!sc_scroll_context_valid(context)||!SC_CONTACT_UI_ORIGINAL_HIT(owner.manager,&x,&y)||!sc_scroll_context_valid(context))return sc_scroll_failure(5);
        SCScrollValue booleanArgument={.type=2,.data=1};
        // Existing cached Extensions value stays borrowed; output is owned in
        // its final stable storage location for the entire gesture.
        if(!sc_scroll_query_claim(&storage->query)||
           !SC_SCROLL_INVOKE(owner.extensionInterface,owner.extensionObject,&storage->query.ancestors[0],"getMouseTopMostEntity",&booleanArgument,1,(owner.extensionType&0x8f)==10)||
           !sc_scroll_context_valid(context)||!sc_scroll_query_classify(&storage->query))return sc_scroll_failure(6);
        success=sc_scroll_context_valid(context);
        static unsigned admitted;if(success&&admitted<8){admitted++;SHIMLOG("scroll-native admitted kind=%u uiOnly=%u",(unsigned)storage->query.kind,(unsigned)storage->uiOnly);}
        return success?context:nil;
    } @catch(__unused NSException *exception){return sc_scroll_failure(7);}
    @finally {if(!success)sc_scroll_context_release(context);sc_scroll_context_end_access(&creationLease);}
}
static void sc_scroll_context_release(id token){
    if(![token isKindOfClass:SCNativeScrollContext.class])return;
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{sc_scroll_context_release(token);});return;}
    SCNativeScrollContext *context=token;SCScrollStorage *storage=context.storage;context.storage=NULL;
    sc_scroll_storage_retire(storage);context.ticket=nil;context.window=nil;
}
static BOOL sc_scroll_context_access(id token,SCScrollNativeAccess *access){
    if(!access)return NO;memset(access,0,sizeof *access);
    if(!sc_scroll_context_valid(token))return NO;
    SCNativeScrollContext *context=token;SCScrollStorage *old=context.storage;
    if(!old||old->leases>=32)return NO;
    old->leases++;SCScrollNativeAccess held={.lease=old};
    SCNativeScrollContext *current=nil;BOOL valid=NO;
    @try {
        current=sc_scroll_context_create(context.ticket,context.window,context.origin);
        if(!current||!sc_scroll_context_valid(context))return NO;
        SCScrollStorage *now=current.storage;if(!now)return NO;
        const SCScrollValue *a=&old->query.ancestors[old->query.selected],*b=&now->query.ancestors[now->query.selected];
        BOOL matched=old->movie==now->movie&&old->query.kind==now->query.kind&&a->interface==b->interface&&a->data==b->data;
        sc_scroll_context_release(current);current=nil;
        valid=matched&&sc_scroll_context_valid(context);
        if(valid)*access=(SCScrollNativeAccess){old->movie,a,old->query.kind,old->owner.x,old->owner.y,old,(__bridge NSWindow *)old->retainedWindow};
    } @finally {sc_scroll_context_release(current);if(!valid)sc_scroll_context_end_access(&held);}
    return valid;
}
static BOOL sc_scroll_context_startup_prepare(void){
    sc_scroll_code_valid=NO;if(!sc_pick_base||!sc_contact_ui_code_valid){SHIMLOG("scroll-native ready=0");return NO;}
    for(size_t i=0;i<sizeof sc_scroll_code_guards/sizeof *sc_scroll_code_guards;i++){
        const SCScrollCodeGuard *guard=&sc_scroll_code_guards[i];unsigned char bytes[4096];
        if(guard->size>sizeof bytes||!sc_pick_read(sc_pick_base+guard->offset,bytes,guard->size)||memcmp(bytes,guard->bytes,guard->size)){SHIMLOG("scroll-native ready=0");return NO;}
    }
    sc_scroll_code_valid=YES;SHIMLOG("scroll-native ready=1");return YES;
}

// Frozen MovieImpl::GetViewport copies exactly these52 bytes fromthis+0xa0.
// Safe-read its already pinned storage; never call a setter or acquire a drawable.
typedef struct {
    int32_t bufferWidth,bufferHeight,left,top,width,height;
    int32_t scissorLeft,scissorTop,scissorWidth,scissorHeight;
    uint32_t flags;float scale,aspect;
} SCScrollViewport;
_Static_assert(sizeof(SCScrollViewport)==52 && offsetof(SCScrollViewport,scale)==44,"frozen viewport ABI");
static BOOL sc_scroll_viewport_matches(const SCScrollViewport *v,double dw,double dh,double sw,double sh) {
    if(!v || !isfinite(dw)||!isfinite(dh)||!isfinite(sw)||!isfinite(sh) || dw<=0||dh<=0||sw<=0||sh<=0 ||
       v->bufferWidth<=0||v->bufferHeight<=0||v->left||v->top ||
       v->width!=v->bufferWidth||v->height!=v->bufferHeight ||
       fabs(dw-v->bufferWidth)>0.5||fabs(dh-v->bufferHeight)>0.5 ||
       (v->flags&~0x0eu)||!isfinite(v->scale)||v->scale<=0||v->aspect!=1.0f)return NO;
    if((v->flags&4) && (v->scissorLeft>0||v->scissorTop>0||
       (int64_t)v->scissorLeft+v->scissorWidth<v->width||
       (int64_t)v->scissorTop+v->scissorHeight<v->height))return NO;
    // NO_SCALE Stage dimensions are integer-valued. Permit only its subpixel
    // rounding, never an authored-size or letterboxed movie masquerading as full.
    return fabs(sw-(double)v->width*v->scale)<=1.01 && fabs(sh-(double)v->height*v->scale)<=1.01;
}
static BOOL sc_scroll_viewport_read(const SCScrollNativeAccess *access,SCScrollViewport *out) {
    uintptr_t table=0,getter=0;
    return access && access->lease && access->movie && out && sc_scroll_code_valid &&
        sc_pick_read(access->movie,&table,8) && table==sc_pick_base+0x28a7520 &&
        sc_pick_read(table+0x70,&getter,8) && getter==sc_pick_base+0x8a0700 &&
        sc_pick_read(access->movie+0xa0,out,sizeof *out);
}
static BOOL sc_scroll_full_viewport(NSWindow *window,const SCScrollNativeAccess *access,
                                  double stageWidth,double stageHeight,double *backingWidth,double *backingHeight) {
    if(!NSThread.isMainThread||!window||!access||access->window!=window||!access->lease||!backingWidth||!backingHeight)return NO;
    Class windowClass=NSClassFromString(@"Sims4Window"),viewClass=NSClassFromString(@"Sims4View");
    if(!windowClass||!viewClass||object_getClass(window)!=windowClass)return NO;
    for(NSString *name in @[@"uiwindow",@"contentView"]){
        SEL s=NSSelectorFromString(name);
        if(class_getMethodImplementation(windowClass,s)!=class_getMethodImplementation(NSWindow.class,s))return NO;
    }
    NSView *content=window.contentView;if(object_getClass(content)!=viewClass)return NO;
    for(NSString *name in @[@"uiview",@"gameLayer",@"frame",@"bounds"]){
        SEL s=NSSelectorFromString(name);
        if(class_getMethodImplementation(viewClass,s)!=class_getMethodImplementation(NSView.class,s))return NO;
    }
    UIWindow *uiwindow=window.uiwindow;SCBackingView *backing=(SCBackingView *)content.uiview;
    SCGameViewController *controller=(SCGameViewController *)uiwindow.rootViewController;
    if(!uiwindow||!uiwindow.isKeyWindow||uiwindow.hidden||object_getClass(controller)!=SCGameViewController.class||
       !controller.isViewLoaded||controller.gameContentView!=content||controller.presentedViewController||
       controller.isBeingPresented||controller.isBeingDismissed||![backing isKindOfClass:SCBackingView.class]||
       backing.window!=uiwindow||backing.hidden||backing.superview!=controller.view||controller.view.hidden||
       sc_input_game_window(uiwindow)!=window||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive||
       (uiwindow.windowScene&&uiwindow.windowScene.activationState!=UISceneActivationStateForegroundActive))return NO;
    CALayer *hosted=content.gameLayer;
    if(![hosted isKindOfClass:CAMetalLayer.class]||hosted.hidden||hosted.superlayer!=backing.layer)return NO;
    CAMetalLayer *metal=(CAMetalLayer *)hosted;
    CGRect bounds=backing.bounds,frame=backing.frame;CGSize drawable=metal.drawableSize;
    if(!isfinite(bounds.size.width)||!isfinite(bounds.size.height)||bounds.size.width<=0||bounds.size.height<=0||
       !CGPointEqualToPoint(bounds.origin,CGPointZero)||!CGRectEqualToRect(content.bounds,bounds)||
       !CGSizeEqualToSize(frame.size,bounds.size)||!CGAffineTransformIsIdentity(backing.transform)||
       !CATransform3DIsIdentity(backing.layer.sublayerTransform)||!CATransform3DIsIdentity(metal.transform)||
       !CGRectEqualToRect(metal.frame,bounds)||!CGRectEqualToRect(metal.bounds,bounds)||
       !CGRectEqualToRect(metal.contentsRect,CGRectMake(0,0,1,1))||![metal.contentsGravity isEqual:kCAGravityResize])return NO;
    SCScrollViewport first,second;
    if(!sc_scroll_viewport_read(access,&first)||!sc_scroll_viewport_matches(&first,drawable.width,drawable.height,stageWidth,stageHeight))return NO;
    if(!sc_scroll_viewport_read(access,&second)||memcmp(&first,&second,sizeof first)||
       window.uiwindow!=uiwindow||window.contentView!=content||content.uiview!=backing||content.gameLayer!=metal||
       controller.gameContentView!=content||uiwindow.rootViewController!=controller||
       backing.window!=uiwindow||backing.superview!=controller.view||metal.superlayer!=backing.layer||
       !CGRectEqualToRect(backing.bounds,bounds)||!CGRectEqualToRect(backing.frame,frame)||
       !CGSizeEqualToSize(metal.drawableSize,drawable)||!uiwindow.isKeyWindow||uiwindow.hidden||backing.hidden||metal.hidden)return NO;
    *backingWidth=bounds.size.width;*backingHeight=bounds.size.height;return YES;
}

// Requires SCScrollContext.h and the independently reviewed full-viewport helper.
// Proven Olympus ScrollList and TabbedPanel public pixel-slider contracts only.
// All native returned Values live at fixed stack addresses until released.
static unsigned sc_scroll_bridge_type(const SCScrollValue *value){return value->type&0x8fu;}
static BOOL sc_scroll_bridge_object(const SCScrollValue *value){
    unsigned type=sc_scroll_bridge_type(value);
    return value->interface && value->data && (type==8 || type==10);
}
static BOOL sc_scroll_bridge_number(const SCScrollValue *value,double *out){
    unsigned type=sc_scroll_bridge_type(value);double number;
    if(type==3){int32_t integer;memcpy(&integer,&value->data,sizeof integer);number=integer;}
    else if(type==4){uint32_t integer;memcpy(&integer,&value->data,sizeof integer);number=integer;}
    else if(type==5){memcpy(&number,&value->data,sizeof number);}
    else return NO;
    if(!isfinite(number))return NO;*out=number;return YES;
}
static BOOL sc_scroll_bridge_member(id token,const SCScrollValue *object,const char *name,SCScrollValue *out){
    sc_scroll_value_release(out);
    if(!sc_scroll_context_live(token))return NO;
    BOOL found=sc_scroll_value_member(object,name,out);
    return found && sc_scroll_context_live(token);
}
static BOOL sc_scroll_bridge_scalar(id token,const SCScrollValue *object,const char *name,
                                    SCScrollValue *temporary,double *out){
    return sc_scroll_bridge_member(token,object,name,temporary) && sc_scroll_bridge_number(temporary,out);
}
static BOOL sc_scroll_bridge_same(const SCScrollValue *left,const SCScrollValue *right){
    return sc_scroll_bridge_object(left) && sc_scroll_bridge_object(right) &&
        sc_scroll_bridge_type(left)==sc_scroll_bridge_type(right) &&
        left->interface==right->interface && left->data==right->data;
}
static void sc_scroll_bridge_unavailable(unsigned reason){
    // One diagnostic per reason/process, never one line per input packet.
    static _Atomic(uint32_t) reported;
    if(reason<32){uint32_t bit=UINT32_C(1)<<reason;
        if(!(atomic_fetch_or_explicit(&reported,bit,memory_order_relaxed)&bit))
            SHIMLOG("scroll-pixel unavailable reason=%u (no guessed unit fallback)",reason);
    }
}
// Actual OptionsMenu DropdownExtension public static getter3103 returns only
// the current popup list or null. Do not scroll a background TabbedPanel while
// that popup is open; do not call PopUpManager.Unload or inspect private fields.
static BOOL sc_scroll_bridge_tabbed_clear(id token,const SCScrollNativeAccess *access){
    if(access->kind!=SCScrollTabbedPanel)return YES;
    SCScrollValue definition={0},current={0};
    SCScrollValue name={.type=6,.data=(uintptr_t)"olympus.extensions.DropdownExtension"};BOOL clear=NO;
    @try {
        if(!sc_scroll_context_live(token))return NO;
        if(!SC_SCROLL_MOVIE_INVOKE(access->movie,"flash.utils.getDefinitionByName",&definition,&name,1) ||
           !sc_scroll_context_live(token) || !sc_scroll_bridge_object(&definition))return NO;
        clear=sc_scroll_value_invoke(&definition,"GetCurrentDropdownList",&current,NULL,0) &&
            sc_scroll_context_live(token) && sc_scroll_bridge_type(&current)==1;
    } @finally {
        sc_scroll_value_release(&current);sc_scroll_value_release(&definition);
    }
    return clear && sc_scroll_context_live(token);
}

// Exact retained ContextScrollingList only. This is a row adapter, not a
// pixel-position setter: native scrollToIndex owns clamping and invalidation.
static BOOL sc_scroll_clik_call(id token,const SCScrollValue *object,const char *name,
                               SCScrollValue *out,const SCScrollValue *args,size_t count){
    sc_scroll_value_release(out);
    return sc_scroll_context_live(token) && sc_scroll_value_invoke(object,name,out,args,count) && sc_scroll_context_live(token);
}
static BOOL sc_scroll_clik_unsigned(const SCScrollValue *value,double *out){
    return sc_scroll_bridge_number(value,out) && *out>=0 && *out<=INT32_MAX && trunc(*out)==*out;
}
static BOOL sc_scroll_clik_layout(id token,NSWindow *window,const SCScrollNativeAccess *access,
                                 SCScrollValue *value,double *units){
    enum {Stage,Mode,Align,Transform,Matrix,Matrix3D,Scalar};
    if(!sc_scroll_bridge_member(token,access->target,"stage",&value[Stage]) || !sc_scroll_bridge_object(&value[Stage]) ||
       !sc_scroll_bridge_member(token,&value[Stage],"scaleMode",&value[Mode]) ||
       !sc_scroll_bridge_member(token,&value[Stage],"align",&value[Align]))return NO;
    char mode[16]={0},align[8]={0};
    if(!sc_scroll_string(&value[Mode],mode,sizeof mode)||strcmp(mode,"noScale") ||
       !sc_scroll_string(&value[Align],align,sizeof align)||strcmp(align,"TL"))return NO;
    double width,height;
    if(!sc_scroll_bridge_scalar(token,&value[Stage],"stageWidth",&value[Scalar],&width) ||
       !sc_scroll_bridge_scalar(token,&value[Stage],"stageHeight",&value[Scalar],&height) || width<=0 || height<=0 ||
       !sc_scroll_bridge_member(token,access->target,"transform",&value[Transform]) || !sc_scroll_bridge_object(&value[Transform]) ||
       !sc_scroll_bridge_member(token,&value[Transform],"matrix3D",&value[Matrix3D]) || sc_scroll_bridge_type(&value[Matrix3D])!=1 ||
       !sc_scroll_bridge_member(token,&value[Transform],"concatenatedMatrix",&value[Matrix]) || !sc_scroll_bridge_object(&value[Matrix]))return NO;
    double a,b,c,d,tx,ty;
    if(!sc_scroll_bridge_scalar(token,&value[Matrix],"a",&value[Scalar],&a) ||
       !sc_scroll_bridge_scalar(token,&value[Matrix],"b",&value[Scalar],&b) ||
       !sc_scroll_bridge_scalar(token,&value[Matrix],"c",&value[Scalar],&c) ||
       !sc_scroll_bridge_scalar(token,&value[Matrix],"d",&value[Scalar],&d) ||
       !sc_scroll_bridge_scalar(token,&value[Matrix],"tx",&value[Scalar],&tx) ||
       !sc_scroll_bridge_scalar(token,&value[Matrix],"ty",&value[Scalar],&ty) || a<=0 || d<=0 || b!=0 || c!=0)return NO;
    double backingWidth,backingHeight;
    if(!sc_scroll_context_valid(token) || !sc_scroll_full_viewport(window,access,width,height,&backingWidth,&backingHeight) ||
       !sc_scroll_context_valid(token) || !isfinite(backingWidth)||!isfinite(backingHeight)||backingWidth<=0||backingHeight<=0)return NO;
    *units=height/backingHeight/d;
    return isfinite(*units)&&*units>0;
}
static BOOL sc_scroll_clik_once(id token,NSWindow *window,CGPoint delta,BOOL apply){
    if(!NSThread.isMainThread||!token||!window||!isfinite(delta.x)||!isfinite(delta.y))return NO;
    __attribute__((objc_precise_lifetime)) id heldToken=token;
    SCScrollNativeAccess access={0};SCClikRows *rows=NULL;
    enum {LayoutSlots=7,ProviderCheck=7,Scalar,Result,Count};
    SCScrollValue value[Count]={{0}},argument={0};BOOL success=NO;
    @try {
        do {
            if(!sc_scroll_context_access(heldToken,&access)||access.window!=window||access.kind!=SCScrollContextList ||
               !sc_scroll_bridge_object(access.target))break;
            rows=sc_scroll_context_rows(heldToken,&access);
            if(!rows||!rows->busy||rows->poisoned)break;
            if(!rows->captured){
                // Never copy/relocate a managed provider. The leased native
                // storage slot is its final address until context destruction.
                BOOL found=sc_scroll_bridge_member(heldToken,access.target,"dataProvider",&rows->provider);
                if(!found||!sc_scroll_bridge_object(&rows->provider)||sc_scroll_context_rows(heldToken,&access)!=rows)break;
                rows->captured=YES;
            }
            if(!sc_scroll_bridge_member(heldToken,access.target,"dataProvider",&value[ProviderCheck]) ||
               !sc_scroll_bridge_same(&rows->provider,&value[ProviderCheck]))break;
            double length,count,height,top,units;
            if(!sc_scroll_clik_call(heldToken,access.target,"GetLength",&value[Scalar],NULL,0) ||
               !sc_scroll_clik_unsigned(&value[Scalar],&length) ||
               !sc_scroll_bridge_member(heldToken,access.target,"rowCount",&value[Scalar]) || !sc_scroll_clik_unsigned(&value[Scalar],&count) ||
               !sc_scroll_bridge_scalar(heldToken,access.target,"rowHeight",&value[Scalar],&height) || height<=0 ||
               !sc_scroll_bridge_member(heldToken,access.target,"scrollPosition",&value[Scalar]) || !sc_scroll_clik_unsigned(&value[Scalar],&top) ||
               count<1||length<=count||top>length-count ||
               !sc_scroll_clik_layout(heldToken,window,&access,value,&units))break;
            if(sc_scroll_context_rows(heldToken,&access)!=rows || !sc_scroll_context_valid(heldToken))break;
            if(rows->initialized){
                if(rows->length!=(uint32_t)length||rows->count!=(uint32_t)count||rows->height!=height||
                   rows->units!=units||rows->expectedTop!=(uint32_t)top)break;
            }else{
                rows->length=(uint32_t)length;rows->count=(uint32_t)count;rows->height=height;
                rows->units=units;rows->expectedTop=(uint32_t)top;rows->residualPixels=0;rows->initialized=YES;
            }
            // GetLength/current layout are checked anew, and the provider's
            // typed public slot is the last native getter before committing.
            if(!sc_scroll_bridge_member(heldToken,access.target,"dataProvider",&value[ProviderCheck]) ||
               !sc_scroll_bridge_same(&rows->provider,&value[ProviderCheck]) ||
               sc_scroll_context_rows(heldToken,&access)!=rows || !sc_scroll_context_valid(heldToken))break;
            if(!apply||delta.y==0){success=YES;break;}
            // Keep unconsumed local pixels; divide only to select whole rows.
            // Repeated one-pixel packets must not round 1/rowHeight each time.
            double pending=rows->residualPixels-delta.y*units;
            if(!isfinite(pending))break;
            double fraction=pending/height;
            if(!isfinite(fraction))break;
            double nearest=round(fraction);
            double ulp=fabs(nextafter(nearest,copysign(INFINITY,nearest))-nearest);
            // Normalize only a nonzero integer boundary within four ULPs.
            // This absorbs packet-sum rounding, without a pixel epsilon or a
            // zero-motion dead zone that could consume small inward reversals.
            BOOL normalize=nearest!=0 && isfinite(ulp) && fabs(fraction-nearest)<=4*ulp;
            double whole=normalize?nearest:trunc(fraction);
            double desired=fmin(length-count,fmax(0,top+whole));
            double residual=normalize?0:pending-whole*height;
            if((desired==0&&pending<0)||(desired==length-count&&pending>0))residual=0;
            if(!isfinite(desired)||!isfinite(residual)||fabs(residual)>=height)break;
            if(sc_scroll_context_rows(heldToken,&access)!=rows||!sc_scroll_context_valid(heldToken)||rows->poisoned)break;
            // Only this transaction writes layout/top/remainder. Reentrant
            // input is queued in order until the native call has returned.
            rows->residualPixels=residual;rows->expectedTop=(uint32_t)desired;
            if(desired==top){success=YES;break;}
            uint32_t index=(uint32_t)desired;
            if(desired>top)index+=(uint32_t)count-1;
            if(index>=(uint32_t)length)break;
            argument.type=4;argument.data=index;
            if(!sc_scroll_clik_call(heldToken,access.target,"scrollToIndex",&value[Result],&argument,1) ||
               !sc_scroll_context_valid(heldToken)||sc_scroll_context_rows(heldToken,&access)!=rows)break;
            double observed;
            if(!sc_scroll_bridge_member(heldToken,access.target,"dataProvider",&value[ProviderCheck]) ||
               !sc_scroll_bridge_same(&rows->provider,&value[ProviderCheck]) ||
               !sc_scroll_bridge_member(heldToken,access.target,"scrollPosition",&value[Scalar]) ||
               !sc_scroll_clik_unsigned(&value[Scalar],&observed)||!sc_scroll_context_valid(heldToken)||
               sc_scroll_context_rows(heldToken,&access)!=rows)break;
            success=observed==desired;
        }while(0);
    }@catch(__unused NSException *exception){success=NO;}
    @finally {
        @try {for(unsigned i=0;i<Count;i++)sc_scroll_value_release(&value[i]);sc_scroll_value_release(&argument);}
        @finally {sc_scroll_context_end_access(&access);}
    }
    return success&&sc_scroll_context_valid(heldToken);
}

static BOOL sc_scroll_clik_operation(id token,NSWindow *window,CGPoint delta,BOOL apply){
    if(!NSThread.isMainThread||!token||!window||!isfinite(delta.x)||!isfinite(delta.y))return NO;
    __attribute__((objc_precise_lifetime)) id heldToken=token;
    SCScrollNativeAccess hold={0};SCClikRows *rows=sc_scroll_context_rows_begin(heldToken,window,&hold);
    if(!rows)return NO;
    BOOL owner=NO,success=NO;
    @try {
        if(rows->busy){
            // Preserve packet order: opposite deltas cannot be netted across
            // a clamp boundary. No nested reflection/native mutation occurs.
            if(apply&&delta.y==0)return sc_scroll_context_valid(heldToken);
            if(!apply||!rows->initialized||rows->poisoned||rows->accepted>=SCClikBudget-1||rows->queued>=SCClikPending){
                if(apply)rows->poisoned=YES;
                return NO;
            }
            if(delta.y!=0){
                rows->pending[(rows->head+rows->queued)%SCClikPending]=delta.y;
                rows->queued++;rows->accepted++;rows->revision++;
            }
            return sc_scroll_context_valid(heldToken);
        }
        rows->busy=YES;owner=YES;rows->poisoned=NO;rows->queued=rows->head=rows->accepted=0;rows->revision++;
        CGPoint current=delta;
        for(unsigned step=0;step<SCClikBudget;step++){
            if(!sc_scroll_clik_once(heldToken,window,current,apply)||rows->poisoned||
               sc_scroll_context_rows(heldToken,&hold)!=rows||!sc_scroll_context_valid(heldToken))break;
            if(!rows->queued){success=YES;break;}
            if(!apply)break;
            current=CGPointMake(0,rows->pending[rows->head]);
            rows->head=(rows->head+1)%SCClikPending;rows->queued--;
        }
    }@catch(__unused NSException *exception){success=NO;}
    @finally {
        // The outer lease keeps storage alive even if native callbacks retire
        // the token. These are cleanup-only writes; no retired state publishes.
        if(owner){rows->busy=NO;rows->queued=rows->head=rows->accepted=0;}
        sc_scroll_context_end_access(&hold);
    }
    return success&&sc_scroll_context_valid(heldToken);
}

static BOOL sc_scroll_bridge_operation(id token,NSWindow *window,CGPoint contentDelta,BOOL apply){
    if(!NSThread.isMainThread || !token || !window ||
       !isfinite(contentDelta.x) || !isfinite(contentDelta.y))return NO;
    __attribute__((objc_precise_lifetime)) id heldToken=token;
    enum {Slider,View,Stage,Transform,Matrix,Scalar,ScaleMode,Align,Matrix3D,VerifySlider,VerifyView,Result,Count};
    SCScrollValue value[Count]={{0}},arguments[4]={{0}};
    SCScrollNativeAccess access={0};BOOL success=NO;unsigned failure=0;
    @try {
        do {
            if(!sc_scroll_context_access(heldToken,&access)){failure=1;break;}
            if(access.window!=window || (access.kind!=SCScrollOlympusList && access.kind!=SCScrollTabbedPanel) || !sc_scroll_bridge_object(access.target)){
                failure=2;break;
            }
            const char *sliderKey=access.kind==SCScrollTabbedPanel?"mcSlider":"mSlider";
            const char *viewKey=access.kind==SCScrollTabbedPanel?"mcScrollerView":"mScrollerView";
            if(!sc_scroll_bridge_member(heldToken,access.target,sliderKey,&value[Slider]) ||
               !sc_scroll_bridge_object(&value[Slider]) ||
               !sc_scroll_bridge_member(heldToken,access.target,viewKey,&value[View]) ||
               !sc_scroll_bridge_object(&value[View])){failure=3;break;}
            if(!sc_scroll_bridge_member(heldToken,&value[View],"stage",&value[Stage]) ||
               !sc_scroll_bridge_object(&value[Stage]) ||
               !sc_scroll_bridge_member(heldToken,&value[Stage],"scaleMode",&value[ScaleMode]) ||
               !sc_scroll_bridge_member(heldToken,&value[Stage],"align",&value[Align])){failure=4;break;}
            char scaleMode[16]={0},align[8]={0};
            if(!sc_scroll_string(&value[ScaleMode],scaleMode,sizeof scaleMode) || strcmp(scaleMode,"noScale") ||
               !sc_scroll_string(&value[Align],align,sizeof align) || strcmp(align,"TL")){
                failure=5;break;
            }
            double stageWidth,stageHeight;
            if(!sc_scroll_bridge_scalar(heldToken,&value[Stage],"stageWidth",&value[Scalar],&stageWidth) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Stage],"stageHeight",&value[Scalar],&stageHeight) ||
               stageWidth<=0 || stageHeight<=0){failure=6;break;}
            if(!sc_scroll_bridge_member(heldToken,&value[View],"transform",&value[Transform]) ||
               !sc_scroll_bridge_object(&value[Transform]) ||
               !sc_scroll_bridge_member(heldToken,&value[Transform],"matrix3D",&value[Matrix3D]) ||
               sc_scroll_bridge_type(&value[Matrix3D])!=1 ||
               !sc_scroll_bridge_member(heldToken,&value[Transform],"concatenatedMatrix",&value[Matrix]) ||
               !sc_scroll_bridge_object(&value[Matrix])){failure=7;break;}
            double a,b,c,d,tx,ty;
            if(!sc_scroll_bridge_scalar(heldToken,&value[Matrix],"a",&value[Scalar],&a) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Matrix],"b",&value[Scalar],&b) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Matrix],"c",&value[Scalar],&c) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Matrix],"d",&value[Scalar],&d) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Matrix],"tx",&value[Scalar],&tx) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Matrix],"ty",&value[Scalar],&ty) ||
               a<=0 || d<=0 || b!=0 || c!=0){failure=8;break;}
            double minimum,maximum,current,snap;
            if(!sc_scroll_bridge_scalar(heldToken,&value[Slider],"MinValue",&value[Scalar],&minimum) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Slider],"MaxValue",&value[Scalar],&maximum) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Slider],"Value",&value[Scalar],&current) ||
               !sc_scroll_bridge_scalar(heldToken,&value[Slider],"SnapInterval",&value[Scalar],&snap) ||
               minimum!=0 || maximum<=minimum || current<minimum || current>maximum || snap!=0){failure=9;break;}
            if(!sc_scroll_bridge_member(heldToken,&value[Slider],"IsDragging",&value[Scalar]) ||
               sc_scroll_bridge_type(&value[Scalar])!=2 || value[Scalar].data){failure=10;break;}
            // Resolve/query popup before final public-slot verification: native
            // class initialization/Invoke may replace either slot synchronously.
            if(!sc_scroll_bridge_tabbed_clear(heldToken,&access) || !sc_scroll_context_valid(heldToken)){failure=17;break;}
            // Public slots may have been replaced during a preceding native call.
            if(!sc_scroll_bridge_member(heldToken,access.target,sliderKey,&value[VerifySlider]) ||
               !sc_scroll_bridge_same(&value[Slider],&value[VerifySlider]) ||
               !sc_scroll_bridge_member(heldToken,access.target,viewKey,&value[VerifyView]) ||
               !sc_scroll_bridge_same(&value[View],&value[VerifyView])){failure=11;break;}
            double backingWidth=0,backingHeight=0;
            if(!sc_scroll_context_valid(heldToken) ||
               !sc_scroll_full_viewport(window,&access,stageWidth,stageHeight,&backingWidth,&backingHeight) ||
               !sc_scroll_context_valid(heldToken) || !isfinite(backingWidth) || !isfinite(backingHeight) ||
               backingWidth<=0 || backingHeight<=0){failure=12;break;}
            double localUnitsPerPoint=stageHeight/backingHeight/d;
            double change=-contentDelta.y*localUnitsPerPoint;
            if(!isfinite(localUnitsPerPoint) || localUnitsPerPoint<=0 || !isfinite(change) ||
               !isfinite(current+change)){failure=13;break;}
            if(!apply || contentDelta.y==0){success=YES;break;}
            // SetCurrentValue(relative pixels, animate=false, absolute=false,
            // dispatch=true). ABC6696 and controller5547 preserve native clamps.
            arguments[0].type=5;memcpy(&arguments[0].data,&change,sizeof change);
            arguments[1].type=2;arguments[2].type=2;arguments[3].type=2;arguments[3].data=1;
            if(!sc_scroll_context_valid(heldToken)){failure=14;break;}
            success=sc_scroll_value_invoke(&value[Slider],"SetCurrentValue",&value[Result],arguments,4) &&
                sc_scroll_context_valid(heldToken);
            if(!success)failure=15;
        } while(0);
    } @catch(__unused NSException *exception) {
        // Objective-C adapter/getter failures must not escape UIKit input.
        // This does not catch a C++/ActionScript exception or undo native effects.
        success=NO;failure=16;
    } @finally {
        @try {
            for(unsigned i=0;i<Count;i++)sc_scroll_value_release(&value[i]);
            for(unsigned i=0;i<4;i++)sc_scroll_value_release(&arguments[i]);
        } @finally {sc_scroll_context_end_access(&access);}
    }
    if(!success && failure)sc_scroll_bridge_unavailable(failure);
    return success && sc_scroll_context_valid(heldToken);
}
static BOOL sc_scroll_context_can_scroll(id token,NSWindow *window){
    if(sc_scroll_context_kind(token)==SCScrollContextList)return sc_scroll_clik_operation(token,window,CGPointZero,NO);
    return sc_scroll_bridge_operation(token,window,CGPointZero,NO);
}
static BOOL sc_scroll_context_apply(id token,NSWindow *window,CGPoint contentDelta){
    if(sc_scroll_context_kind(token)==SCScrollContextList)return sc_scroll_clik_operation(token,window,contentDelta,YES);
    return sc_scroll_bridge_operation(token,window,contentDelta,YES);
}


