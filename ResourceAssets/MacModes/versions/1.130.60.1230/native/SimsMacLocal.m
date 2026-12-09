// macOS only. No UIKit shim, executable-memory writes, network or account I/O.
#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <stdatomic.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#define SHIMLOG(...) do { fprintf(stderr,"[SimsMacLocal] "); fprintf(stderr,__VA_ARGS__); fputc('\n',stderr); } while(0)
#include "SCDLCCatalogMac.inc"
#include "SCNativeDLCPublish.inc"
#include "SCUIEntitlementAdapter.inc"
#include "SCOfflineProfile.inc"

typedef void (*SMGuardRelease)(void *);
typedef int (*SMGuardAcquire)(void *);
static SMGuardRelease sm_guard_release;
static SMGuardAcquire sm_guard_acquire;
static void sc_dlc_native_fatal(const char *reason) {
    SHIMLOG("Start abgebrochen: %s",reason);
    _exit(78);
}

// Bound to exactly the existing Main import. Other images keep their original
// C++ guard implementation. The patched publication is identified by return PC.
// Use a separate C identifier so the compiler's built-in one-argument guard
// declaration remains untouched. Exact UI aliases pass three integer registers;
// ordinary C++ callers use only x0 and ignore the return value.
uintptr_t sm_guard_bridge(uintptr_t,uintptr_t,uintptr_t) __asm("___cxa_guard_release");
__attribute__((visibility("default"),noinline))
uintptr_t sm_guard_bridge(uintptr_t a0,uintptr_t a1,uintptr_t a2) {
    uintptr_t caller=(uintptr_t)__builtin_return_address(0),result=0;
    if(sc_ui_dlc_if_callsite(a0,a1,a2,caller,&result))return result;
    void *guard=(void *)a0;
    if(sc_dlc_publish_if_callsite(guard,caller))return 0;
    sm_profile_guard_release_if_callsite(guard,caller);
    if(!sm_guard_release)sc_dlc_native_fatal("C++ guard forwarding is not initialized");
    sm_guard_release(guard);
    return 0;
}

__attribute__((constructor)) static void sm_prepare(void) {
    @autoreleasepool {
        void *abi=dlopen("/usr/lib/libc++abi.dylib",RTLD_NOW|RTLD_LOCAL);
        if(!abi)sc_dlc_native_fatal("Native C++ ABI is unavailable");
        sm_guard_release=(SMGuardRelease)dlsym(abi,"__cxa_guard_release");
        sm_guard_acquire=(SMGuardAcquire)dlsym(abi,"__cxa_guard_acquire");
        if(!sm_guard_acquire||!sm_guard_release||(uintptr_t)sm_guard_release==(uintptr_t)sm_guard_bridge)
            sc_dlc_native_fatal("Native C++ ABI forwarding is ambiguous");
        sc_dlc_setup_paths();
        if(!sc_dlc_native_startup_prepare())sc_dlc_native_fatal("Unknown native game code/version");
        if(!sc_ui_dlc_startup_prepare())sc_dlc_native_fatal("Unknown native collection code/version");
        sm_profile_startup_prepare();
        // Resolve this precise lazy import using a real, isolated C++ guard.
        // No game routine or object is invoked: only Main's existing import stub.
        uint64_t isolated_guard=0;
        if(sm_guard_acquire(&isolated_guard)!=1)sc_dlc_native_fatal("Native C++ ABI guard check failed");
        ((SMGuardRelease)(sc_dlc_native_state.base+0x22ef140u))(&isolated_guard);
        uintptr_t binding=0;
        if(!SC_DLC_NATIVE_READ(sc_dlc_native_state.base+0x299d230u,&binding,sizeof(binding))||
           binding!=(uintptr_t)sm_guard_bridge)
            sc_dlc_native_fatal("Main publication import is not bound to its local adapter");
        SHIMLOG("macOS local catalog ready: %lu validated packs; original mounting and online callbacks retained",
                (unsigned long)sc_dlc_native_state.count);
    }
}
