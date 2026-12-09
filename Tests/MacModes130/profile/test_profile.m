#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#define SHIMLOG(...) do {} while(0)
// Exercise the real path setup and marker parser, not a copied predicate.
#include "../../../ResourceAssets/MacModes/versions/1.130.60.1230/native/SCDLCCatalogMac.inc"
static char test_bundle[PATH_MAX];
static unsigned char *fixture;
static size_t fixture_size = 0x29fb000;
static bool uuid_ok = true;
static uintptr_t fixture_base(void) { return (uintptr_t)fixture; }
static bool fixture_read(uintptr_t address, void *out, size_t length) {
    uintptr_t base = fixture_base();
    if (!base || address < base || address-base > fixture_size || length > fixture_size-(address-base)) return false;
    memcpy(out,(const void *)address,length);
    return true;
}
#define SC_DLC_NATIVE_MAIN_BASE() fixture_base()
#define SC_DLC_NATIVE_READ(address,out,length) fixture_read(address,out,length)
static bool sc_dlc_native_uuid_matches(uintptr_t base) { return uuid_ok && base==fixture_base(); }
#include "../../../ResourceAssets/MacModes/versions/1.130.60.1230/native/SCOfflineProfile.inc"
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr,"FAIL %s:%d: %s\n",__FILE__,__LINE__,#condition); exit(1); } } while(0)
static void marker(NSDictionary *extras) {
    NSString *bundle=[NSString stringWithUTF8String:test_bundle];
    NSString *path = [bundle stringByAppendingPathComponent:@"Contents/Resources/SimsMacMode.json"];
    CHECK([[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *root=[bundle.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"The Sims 4 Packs"];
    NSMutableDictionary *object=[@{@"schema":@1,@"mode":@"offline-local",@"version":@"1.130.60.1230",@"runtime_verified":@NO,
        @"original_main_sha256":@"0dd2e32e5b1b2944332956bc2a1fb0009d403d368cfc855f832dd5fbcd1d5014",@"packs_root":root} mutableCopy];
    [object addEntriesFromDictionary:extras];
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
    CHECK([data writeToFile:path atomically:YES]);
}
static void seed_image(NSString *path) {
    NSData *image = [NSData dataWithContentsOfFile:path];
    CHECK(image.length > 0x28ee200);
    fixture = calloc(1,fixture_size); CHECK(fixture);
    const uint8_t *source = image.bytes;
    static const uint8_t boundary[] = {0xe0,0x03,0x13,0xaa,0xd4,0x74,0x40,0x94,0xe8,0xff,0xff,0x17};
    static const uint8_t patchedInit[] = {0x1f,0xa8,0x00,0xb9,0x20,0x00,0x80,0x52,0xc0,0x03,0x5f,0xd6};
    static const uint8_t nop[] = {0x1f,0x20,0x03,0xd5};
    CHECK(!memcmp(source+0x12d1dec,boundary,sizeof boundary));
    memcpy(fixture+0x12d1dec,boundary,sizeof boundary);
    memcpy(fixture+0x12d44a8,patchedInit,sizeof patchedInit);
    memcpy(fixture+0x12db530,source+0x12db530,12);
    memcpy(fixture+0x12db588,source+0x12db588,12);
    memcpy(fixture+0x12642b0,nop,sizeof nop);
    const uintptr_t *original=(const uintptr_t *)(source+0x28edff0);
    uintptr_t *runtime=(uintptr_t *)(fixture+0x28edff0);
    for (size_t i=0;i<54;i++) runtime[i]=original[i] ? fixture_base()+original[i]-0x100000000u : 0;
    *(uintptr_t *)(fixture+0x29fa2f8)=fixture_base()+0x28ee000;
}
static void names(void) {
    CHECK([sm_profile_valid_name(@"Spieler") isEqual:@"Spieler"]);
    CHECK([sm_profile_valid_name(@"😀") isEqual:@"😀"]);
    CHECK(sm_profile_valid_name(@"a\u0301")==nil);
    CHECK(sm_profile_valid_name(@" á ")==nil);
    CHECK(sm_profile_valid_name(@"A\nB")==nil);
    CHECK(sm_profile_valid_name(@"A\u200bB")==nil);
    CHECK(sm_profile_valid_name(@"")==nil);
    CHECK(sm_profile_valid_name([@"a" stringByPaddingToLength:41 withString:@"a" startingAtIndex:0])==nil);
    NSString *forty=[@"😀" stringByPaddingToLength:80 withString:@"😀" startingAtIndex:0];
    CHECK(sm_profile_valid_name(forty)!=nil);
    CHECK(sm_profile_valid_name([forty stringByAppendingString:@"😀"])==nil);
    unichar lone=0xd800;NSString *surrogate=[NSString stringWithCharacters:&lone length:1];
    CHECK(sm_profile_valid_name(surrogate)==nil);
}
int main(int argc,const char *argv[]) {
    @autoreleasepool {
        CHECK(argc==3);
        char path[]="/private/tmp/sims-profile-test-XXXXXX";CHECK(mkdtemp(path));
        NSString *bundle=[[NSString stringWithUTF8String:path] stringByAppendingPathComponent:@"The Sims 4.app"];
        strlcpy(test_bundle,bundle.fileSystemRepresentation,sizeof test_bundle);
        NSString *caseName=[NSString stringWithUTF8String:argv[1]];
        if ([caseName isEqual:@"names"]) names();
        else {
            seed_image([NSString stringWithUTF8String:argv[2]]);
            if ([caseName isEqual:@"online"]) marker(@{@"mode":@"online-local"});
            else if ([caseName isEqual:@"online-with-name"]) marker(@{@"mode":@"online-local",@"display_name":@"Local"});
            else if ([caseName isEqual:@"legacy"]) marker(@{});
            else if ([caseName isEqual:@"invalid-name"]) marker(@{@"mode":@"offline-local",@"display_name":@"x\u200by"});
            else if ([caseName isEqual:@"unknown-field"]) marker(@{@"extra":@1});
            else if ([caseName isEqual:@"bad-root"]) marker(@{@"packs_root":@"/wrong/root"});
            else marker(@{@"mode":@"offline-local",@"display_name":@"Lokal"});
            bool validMarker=![caseName isEqual:@"invalid-name"] && ![caseName isEqual:@"unknown-field"] &&
                ![caseName isEqual:@"online-with-name"] && ![caseName isEqual:@"bad-root"];
            CHECK(sc_dlc_setup_paths_for_bundle(bundle)==validMarker);
            CHECK(atomic_load(&sc_dlc_paths_ready)==validMarker);
            if ([caseName isEqual:@"wrong-uuid"]) uuid_ok=false;
            if ([caseName isEqual:@"wrong-patch"]) fixture[0x12d44a8]^=1;
            if ([caseName isEqual:@"wrong-vtable"]) *(uintptr_t *)(fixture+0x28ee030)=0;
            sm_profile_startup_prepare();
            bool prepared=sm_profile_shadow!=NULL;
            if ([caseName isEqual:@"online"] || [caseName isEqual:@"invalid-name"] || [caseName isEqual:@"online-with-name"] || [caseName isEqual:@"unknown-field"] || [caseName isEqual:@"bad-root"] || [caseName isEqual:@"wrong-uuid"] || [caseName isEqual:@"wrong-patch"] || [caseName isEqual:@"wrong-vtable"]) {
                CHECK(!prepared);CHECK(!sm_profile_installed);
            } else {
                CHECK(prepared);
                const char *wanted=[caseName isEqual:@"legacy"]?"Spieler":"Lokal";
                CHECK(!strcmp(sm_profile_getter(NULL),wanted));
                CHECK(sm_profile_shadow[0]==0 && sm_profile_shadow[1]==fixture_base()+0x28ee218);
                CHECK(sm_profile_shadow[2]==(uintptr_t)&sm_profile_getter && sm_profile_shadow[9]==(uintptr_t)&sm_profile_getter);
                if ([caseName isEqual:@"wrong-callsite"]) sm_profile_guard_release_if_callsite(fixture+0x29fa230,fixture_base()+0x12d1df8);
                else if ([caseName isEqual:@"wrong-sdk"]) { *(uint32_t *)(fixture+0x29fa2f8+0xa8)=1;sm_profile_guard_release_if_callsite(fixture+0x29fa230,fixture_base()+0x12d1df4); }
                else sm_profile_guard_release_if_callsite(fixture+0x29fa230,fixture_base()+0x12d1df4);
                bool shouldInstall=![caseName hasPrefix:@"wrong-"];
                CHECK(atomic_load(&sm_profile_installed)==shouldInstall);
                CHECK(*(uintptr_t *)(fixture+0x29fa2f8)==(shouldInstall?(uintptr_t)(sm_profile_shadow+2):fixture_base()+0x28ee000));
            }
        }
        [[NSFileManager defaultManager] removeItemAtPath:[NSString stringWithUTF8String:path] error:NULL];
        free(fixture);
        puts("PASS");
    }
    return 0;
}
