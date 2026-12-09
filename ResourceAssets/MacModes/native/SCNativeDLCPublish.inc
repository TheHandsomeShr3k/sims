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
#define SC_DLC_NATIVE_PUBLISHER(base) ((SCDLCNativePublisher)((base) + 0x23d50e8u))
#define SC_DLC_NATIVE_ENTITLE(base) ((SCDLCNativeEntitle)((base) + 0x23d369cu))
#define SC_DLC_NATIVE_COMPLETE(base) ((SCDLCNativeCatalogComplete)((base) + 0x23d46c4u))
#endif

// Inline SCNativeDLCGuards.inc here when composing a standalone full shim.
#include "SCNativeDLCGuards.inc"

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
    // Largest guard is the complete 312-byte native entitlement setter.
    uint8_t observed[512];
    return length <= sizeof observed && SC_DLC_NATIVE_READ(address, observed, length) && !memcmp(observed, expected, length);
}

static bool sc_dlc_native_uuid_matches(uintptr_t base) {
    const uint8_t expected[16] = {0x2c,0xb6,0x77,0x59,0x12,0x19,0x37,0x5c,0xad,0x68,0x72,0xee,0x88,0x26,0x1c,0x7a};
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
        !sc_dlc_native_words_match(base + 0x16809f8u, sc_dlc_guard_publish_call_span, sizeof sc_dlc_guard_publish_call_span) ||
        !sc_dlc_native_words_match(base + 0x23d39c4u, sc_dlc_guard_ctor_thunk, sizeof sc_dlc_guard_ctor_thunk) ||
        !sc_dlc_native_words_match(base + 0x23d50e8u, sc_dlc_guard_publisher, sizeof sc_dlc_guard_publisher) ||
        !sc_dlc_native_words_match(base + 0x23d369cu, sc_dlc_guard_entitle, sizeof sc_dlc_guard_entitle) ||
        !sc_dlc_native_words_match(base + 0x23d46c4u, sc_dlc_guard_catalog_complete, sizeof sc_dlc_guard_catalog_complete)) return false;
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
    if (!base || caller != base + 0x1680a08u) return false;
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
