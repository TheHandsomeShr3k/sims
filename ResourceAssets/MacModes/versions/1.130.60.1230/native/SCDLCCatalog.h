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
