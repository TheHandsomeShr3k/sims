// Local, offline presentation only. The game still owns its singleton, account
// state and online identity. The immutable shadow retains the original ABI.
#include "SCProfileNameValidation.inc"
static _Atomic(uintptr_t) sm_profile_name;
static NSData *sm_profile_name_owner;
static uintptr_t *sm_profile_shadow;
static _Atomic(uintptr_t) sm_profile_base;
static _Atomic(bool) sm_profile_installed;

static NSString *sm_profile_mode_name(void) {
    // The marker is staged in the bundle by the manager before launch. Follow
    // the same no-symlink, stable-inode read policy as the native catalog.
    int bundle = sc_dlc_open_native_directory(sc_dlc_bundle);
    if (bundle < 0) return nil;
    int fd = sc_dlc_open_child(bundle,"Contents/Resources/SimsMacMode.json",false);
    close(bundle);
    if (fd < 0) return nil;
    struct stat before = {0}, after = {0};
    bool valid = fstat(fd,&before)==0 && S_ISREG(before.st_mode) && before.st_size>0 && before.st_size<=4096;
    NSMutableData *data = valid ? [NSMutableData dataWithLength:(NSUInteger)before.st_size] : nil;
    size_t got = 0;
    while (valid && got < data.length) {
        ssize_t n = pread(fd,(char *)data.mutableBytes+got,data.length-got,(off_t)got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { valid = false; break; }
        got += (size_t)n;
    }
    valid = valid && fstat(fd,&after)==0 && sc_dlc_same_stat(&before,&after);
    close(fd);
    if (!valid) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *marker = parsed;
    if (![marker[@"mode"] isEqual:@"offline-local"]) return nil;
    id configured = marker[@"display_name"];
    return configured ? sm_profile_valid_name(configured) : @"Spieler";
}

static bool sm_profile_read(uintptr_t address,void *out,size_t length) {
    return SC_DLC_NATIVE_READ(address,out,length);
}
static const char *sm_profile_getter(void *service) {
    (void)service;
    return (const char *)atomic_load_explicit(&sm_profile_name,memory_order_acquire);
}

static void sm_profile_prepare_shadow(void) {
    if (!atomic_load_explicit(&sm_profile_name,memory_order_acquire)) return;
    uintptr_t base = SC_DLC_NATIVE_MAIN_BASE();
    if (!sc_dlc_native_uuid_matches(base)) return;
    // Exact patched offline instructions and the unchanged constructor call.
    static const uint8_t boundary[12] = {0xe0,0x03,0x13,0xaa,0xd4,0x74,0x40,0x94,0xe8,0xff,0xff,0x17};
    static const uint8_t localInit[12] = {0x1f,0xa8,0x00,0xb9,0x20,0x00,0x80,0x52,0xc0,0x03,0x5f,0xd6};
    static const uint8_t getter[12] = {0xe8,0x03,0x00,0xaa,0x00,0xc0,0x00,0x91,0x08,0xfd,0xc0,0x39};
    static const uint8_t offline[4] = {0x1f,0x20,0x03,0xd5};
    uint8_t observed[12];
    if (!sm_profile_read(base+0x12d1dec,observed,12) || memcmp(observed,boundary,12) ||
        !sm_profile_read(base+0x12d44a8,observed,12) || memcmp(observed,localInit,12) ||
        !sm_profile_read(base+0x12db530,observed,12) || memcmp(observed,getter,12) ||
        !sm_profile_read(base+0x12db588,observed,12) || memcmp(observed,getter,12) ||
        !sm_profile_read(base+0x12642b0,observed,4) || memcmp(observed,offline,4)) return;
    // The address point is 0x28ee000. Entry 14 at 0x28ee070 is the
    // offline initializer. Two ABI header entries precede 52 function slots.
    static const uintptr_t offsets[54] = {
        0,0x28ee218,0x12db530,0x12db5a4,0x12db5c0,0x12db5dc,0x12db5f0,0x12db4d8,
        0x12db54c,0x12db588,0x12db524,0x12db5f8,0x12db614,0x12dba50,0x12dba60,
        0x12d7464,0x12d44a8,0x12d7910,0x12d3fcc,0x12dbac0,0x12d19cc,0x12d9bb0,
        0x12db350,0x12d7920,0x12d8dd0,0x12db4d0,0x12dba70,0x12dba8c,0x12dbaa8,
        0x12dbab0,0x12d93f8,0x12d1458,0x12d1484,0x12d9f34,0x12d18a8,0x12dbac8,
        0x12d1460,0x12d1468,0x12d1470,0x12dbfb8,0x12d1478,0x12d5300,0x12d0f48,
        0x12d0f4c,0x12d0f60,0x12d7758,0x12d7778,0x12d3fc4,0x12db61c,0x12db6a0,
        0x12d7918,0x12dba48,0x12d9e94,0x12d1b74
    };
    uintptr_t *table = calloc(54,sizeof(uintptr_t));
    if (!table) return;
    bool valid = sm_profile_read(base+0x28edff0,table,54*sizeof(uintptr_t));
    for (size_t i=0; valid && i<54; i++)
        valid = table[i] == (offsets[i] ? base+offsets[i] : 0);
    if (!valid) { free(table); return; }
    table[2] = (uintptr_t)&sm_profile_getter;
    table[9] = (uintptr_t)&sm_profile_getter;
    sm_profile_shadow = table;
    atomic_store_explicit(&sm_profile_base,base,memory_order_release);
}

static void sm_profile_guard_release_if_callsite(void *guard,uintptr_t caller) {
    uintptr_t base = atomic_load_explicit(&sm_profile_base,memory_order_acquire);
    if (!base || (uintptr_t)guard!=base+0x29fa230 || caller!=base+0x12d1df4 ||
        !sm_profile_shadow || !atomic_load_explicit(&sm_profile_name,memory_order_acquire)) return;
    uint32_t sdkState = 1;
    if (!sm_profile_read(base+0x29fa2f8+0xa8,&sdkState,sizeof sdkState) || sdkState!=0) return;
    uintptr_t original = base+0x28ee000;
    if (atomic_compare_exchange_strong_explicit((_Atomic(uintptr_t) *)(base+0x29fa2f8),
            &original,(uintptr_t)(sm_profile_shadow+2),memory_order_release,memory_order_relaxed)) {
        atomic_store_explicit(&sm_profile_installed,true,memory_order_release);
        SHIMLOG("offline local profile name installed");
    }
}

static void sm_profile_startup_prepare(void) {
    NSString *name = sm_profile_mode_name();
    if (!name) return;
    NSData *bytes = [name dataUsingEncoding:NSUTF8StringEncoding];
    if (!bytes || bytes.length>160) return;
    NSMutableData *storage = [bytes mutableCopy];
    uint8_t zero = 0;
    [storage appendBytes:&zero length:1];
    sm_profile_name_owner = storage;
    atomic_store_explicit(&sm_profile_name,(uintptr_t)storage.bytes,memory_order_release);
    sm_profile_prepare_shadow();
}
