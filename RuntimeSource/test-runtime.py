#!/usr/bin/env python3
"""Exercise the actual selector/namespace seeder using small native fixtures only."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
SOURCE = (ROOT / "SimsCompat.m").read_text()
BASE = (ROOT / "Frozen-1.31" / "SimsCompat.m").read_text()
OUTPUT = ROOT / "build"


def mask_functions(text):
    # Covered independently by test-local-profile-seed.py, including the actual
    # filesystem publication and preservation of existing profiles.
    if 'static BOOL sc_profile_seed_bundled(id value)' in text:
        a = text.index('// Seed only a new local profile.')
        b = text.index('// Only the main-thread owner stages/publishes', a)
        text = text[:a] + text[b:]
    text = text.replace('    sc_profile_seed_bundled(NSBundle.mainBundle.infoDictionary[@"SimsLocalDisplayName"]);\n', '')
    text = text.replace('Offline v1.34:', 'Offline v1.33:')
    pairs = [
        ("static bool sc_ui_dlc_startup_prepare(void) {", "// Native red/black nodes"),
        ("static BOOL sc_content_health_prepare(void) {", "static NSString *sc_content_health_names(BOOL invalid) {"),
        ("static void sc_content_health_present(UIViewController *presenter) {", "static int sc_NSGetExecutablePath("),
        ("@implementation _SimsHostAppDelegate", "\n@end"),
        ("static bool sc_dlc_measure(", "static void sc_dlc_setup_paths(void) {"),
        ("static void sc_dlc_setup_paths(void) {", "static bool sc_dlc_catalog_prepare(void) {"),
        ("static bool sc_dlc_catalog_prepare(void) {", "static size_t sc_dlc_catalog_count(void)"),
        ("static BOOL sc_seed_contents(char *out,size_t outsz) {", "\n__attribute__((constructor)) static void sc_install_rebinds(void)"),
        ("@implementation SCKeyboardProfileControls", "\n@end"),
        ("static void sc_keyboard_profile_attach(SCBackingView *backing) {", "static BOOL sc_keyboard_proxy_active(SCBackingView *backing) {")]
    for start, end in pairs:
        a, b = text.index(start), text.index(end, text.index(start))
        text = text[:a] + start + " /* scoped content wiring / UI */\n" + text[b:]
    if 'static BOOL sc_port_base_prepare(void)' in text:
        a = text.index('static BOOL sc_port_base_prepare(void)')
        b = text.index('// Required namespace wiring;', a)
        text = text[:a] + text[b:]
    for header in ['PortContentRoot.h','PortContentNamespace.h','PortDataValidation.h','PortContentGuide.h','PortPackDiscovery.h','PortPackCatalog.h']:
        text = text.replace('#include "' + header + '"\n', '')
    text = text.replace('\n\ntypedef struct {SCDLCCatalogEntry', '\ntypedef struct {SCDLCCatalogEntry')
    text = text.replace('\n\n// Required namespace wiring;', '\n// Required namespace wiring;')
    text = text.replace('// Required namespace wiring; base asset inventory is checked separately.', '// Required wiring only: no full asset inventory or payload completeness claim.')
    text = text.replace('\n    bool external_content; // Complete pair from Documents; never mix halves across roots.', '')
    text = text.replace('size_t count,invalid,delta_only,discovered,unsupported,incompatible;char unsupported_ids[SC_DLC_PACK_LIMIT][6],incompatible_ids[SC_DLC_PACK_LIMIT][6],incompatible_versions[SC_DLC_PACK_LIMIT][128];', 'size_t count,invalid,delta_only;')
    text = text.replace('static bool sc_dlc_bundled_content,sc_dlc_dynamic_packs;', 'static bool sc_dlc_bundled_content;')
    text = text.replace(',sc_dlc_external_root[PATH_MAX]', '').replace('\nstatic bool sc_dlc_bundled_content;', '')
    if 'static BOOL sc_port_guide_embedded(void)' in text:
        a = text.index('static BOOL sc_port_guide_embedded(void)')
        b = text.index('\n}', a) + 2
        text = text[:a] + text[b:]
    text = text.replace('\nstatic BOOL g_port_base_ready;\nstatic NSString *g_port_base_reason;', '')
    text = text.replace('\n    g_port_base_ready=sc_port_base_prepare();', '').replace('static BOOL g_seed_contents_ready;\n\n', 'static BOOL g_seed_contents_ready;\n')
    return text.replace('sc_dlc_content_root', 'sc_dlc_documents').replace('Offline v1.31:', 'Offline v1.30:').replace('Offline v1.32:', 'Offline v1.30:').replace('Offline v1.33:', 'Offline v1.30:').replace('\n\n\n', '\n\n').replace('}\n\nstatic const char sc_dlc_native_pack_ids', '}\nstatic const char sc_dlc_native_pack_ids')


HARNESS = r'''
#import <Foundation/Foundation.h>
#include <math.h>
#include <stdlib.h>
#import <CommonCrypto/CommonDigest.h>
#include <stdatomic.h>
#include <dirent.h>
#include "PortContentRoot.h"
static NSString *fixtureHome, *fixtureBundle;
static id fixtureFlag,fixtureDynamicFlag;
static char g_bundle_dir[PATH_MAX],g_docs_contents[PATH_MAX];
static NSString *g_port_base_reason;
static const char *fixtureManifestHash;
static unsigned checks=0;
static NSMutableArray<NSString *> *cases;
#define EXPECT(c, label) do { checks++; if (!(c)) { fprintf(stderr,"FAIL %s:%d %s\n",__FILE__,__LINE__,label); abort(); } } while(0)
static const char *fixtureExecutable(unsigned index) { (void)index; return [fixtureBundle stringByAppendingPathComponent:@"TheSims4"].fileSystemRepresentation; }
static bool fixtureContentRoot(SCPortContentRoot *root) { return sc_port_content_open(fixtureBundle,[fixtureHome stringByAppendingPathComponent:@"Documents"],fixtureFlag,root); }
#define NSHomeDirectory() fixtureHome
#define _dyld_get_image_name fixtureExecutable
#define sc_port_process_content_root fixtureContentRoot
static void fixtureLog(const char *format,...) { (void)format; }
#define SHIMLOG(...) fixtureLog(__VA_ARGS__)
@interface FixtureBundle : NSObject
+ (instancetype)mainBundle;
- (NSString *)bundlePath;
- (NSDictionary *)infoDictionary;
@end
@implementation FixtureBundle
+ (instancetype)mainBundle { static FixtureBundle *value; if(!value)value=[FixtureBundle new]; return value; }
- (NSString *)bundlePath { return fixtureBundle; }
- (NSDictionary *)infoDictionary {return fixtureDynamicFlag?@{@"PortToIosDynamicPacks":fixtureDynamicFlag}:@{};}
@end
#define NSBundle FixtureBundle
#define SC_DLC_EXPECTED_MANIFEST_SHA256 fixtureManifestHash
/* ACTUAL_NATIVE_PACK_IDS */
/* ACTUAL_CATALOG_FUNCTIONS */
/* ACTUAL_UI_SELECTION */
/* ACTUAL_SEED_FUNCTIONS */
static void directory(NSString *path) {
    EXPECT([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL], "create fixture directory");
}
static void file(NSString *path,NSString *text) {
    directory(path.stringByDeletingLastPathComponent);
    EXPECT([text writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:NULL],"write fixture file");
}
static NSString *bundleContent(void) { return [fixtureBundle stringByAppendingPathComponent:@"GameData/Content"]; }
static NSString *docs(void) { return [fixtureHome stringByAppendingPathComponent:@"Documents"]; }
static void manifest(NSArray *packs) {
    NSString *base=@"[Version]\ngameversion=1.129.39.1230\n";
    file([fixtureBundle stringByAppendingPathComponent:@"GameData/Resources/Default.ini"],base);
    NSDictionary *manifest=@{@"schema_version":@1,@"content_only":@YES,@"base_game_version":@"1.129.39.1230",
        @"base_default_ini_sha256":sc_dlc_digest([base dataUsingEncoding:NSUTF8StringEncoding]),@"packs":packs};
    NSData *encoded=[NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingSortedKeys error:NULL];
    EXPECT([encoded writeToFile:[fixtureBundle stringByAppendingPathComponent:@"GameData/SimsPackManifest.json"] atomically:NO],"write tiny pack manifest");
    static NSString *retainedHash;retainedHash=sc_dlc_digest(encoded);fixtureManifestHash=retainedHash.UTF8String;
}
static NSDictionary *packTree(NSString *root,NSString *identifier,BOOL delta) {
    NSString *path=[[root stringByAppendingPathComponent:delta?@"Delta":@"The Sims 4 Packs"] stringByAppendingPathComponent:identifier];
    NSDictionary *version=delta?@{@"packversion":@"1.129.39.1230",@"assetsversion":@"2",@"baseassetsversion":@"1"}:@{@"packversion":@"1.129.39.1230",@"assetsversion":@"1"};
    NSString *versionText=delta?@"[Version]\npackversion=1.129.39.1230\nassetsversion=2\nbaseassetsversion=1\n":@"[Version]\npackversion=1.129.39.1230\nassetsversion=1\n";
    NSMutableArray *files=[NSMutableArray new];
    for(NSString *name in @[@"Version.ini",@"ResourceClient.cfg",@"ResourceSimulation.cfg"]){
        NSString *text=[name isEqual:@"Version.ini"]?versionText:@"tiny fixture\n";file([path stringByAppendingPathComponent:name],text);
        NSData *bytes=[text dataUsingEncoding:NSUTF8StringEncoding];[files addObject:@{@"path":name,@"bytes":@(bytes.length),@"sha256":sc_dlc_digest(bytes)}];
    }
    for(NSString *name in (delta?@[@"ClientDeltaBuild0.package",@"SimulationDeltaBuild0.package"]:@[@"ClientFullBuild0.package",@"SimulationFullBuild0.package"])){
        file([path stringByAppendingPathComponent:name],@"DBPF00000000");
        [files addObject:@{@"path":name,@"bytes":@12,@"header12":@"444250463030303030303030"}];
    }
    return @{@"version":version,@"files":files};
}
static NSDictionary *pair(NSString *root,NSString *identifier,unsigned index) {
    return @{@"id":identifier,@"enum":@(index),@"full":packTree(root,identifier,NO),@"delta":packTree(root,identifier,YES)};
}
static void dynamicPair(NSString *root,NSString *identifier) {
    pair(root,identifier,1);
    NSString *fullVersion=[NSString stringWithFormat:@"[Version]\npackversion=5.0.170.1020\nassetsversion=1.assets.future_branch-2-%@.1\n",identifier.lowercaseString];
    NSString *deltaVersion=[NSString stringWithFormat:@"[Version]\npackversion=1.129.39.1230\nassetsversion=1.assets.future_branch-2-%@.2\nbaseassetsversion=1.assets.future_branch-2-%@.1\n",identifier.lowercaseString,identifier.lowercaseString];
    file([[root stringByAppendingPathComponent:@"The Sims 4 Packs"] stringByAppendingPathComponent:[identifier stringByAppendingPathComponent:@"Version.ini"]],fullVersion);
    file([[root stringByAppendingPathComponent:@"Delta"] stringByAppendingPathComponent:[identifier stringByAppendingPathComponent:@"Version.ini"]],deltaVersion);
    for(NSString *kind in @[@"The Sims 4 Packs",@"Delta"]){
        NSString *directoryPath=[[root stringByAppendingPathComponent:kind] stringByAppendingPathComponent:identifier];
        for(NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:directoryPath error:NULL])if([name hasSuffix:@".package"]){
            unsigned char header[96]={0};memcpy(header,"DBPF",4);header[4]=2;header[8]=1;header[60]=3;
            EXPECT([[NSData dataWithBytes:header length:sizeof header] writeToFile:[directoryPath stringByAppendingPathComponent:name] atomically:NO],"write dynamic DBPF2.1 fixture");
        }
    }
}
static void fresh(NSString *root,NSString *name) {
    fixtureHome=[root stringByAppendingPathComponent:name];
    fixtureBundle=[fixtureHome stringByAppendingPathComponent:@"Fixture.app"];
    fixtureFlag=@YES;fixtureDynamicFlag=nil;
    for(NSString *component in @[@"GameData/Content/Data",@"GameData/res",@"GameData/Resources",@"GameData/Python",@"GameData/Support",@"Frameworks"])
        directory([fixtureBundle stringByAppendingPathComponent:component]);
    directory(docs());
    file([fixtureBundle stringByAppendingPathComponent:@"TheSims4"],@"small executable fixture");
    file([bundleContent() stringByAppendingPathComponent:@"Data/selected.txt"],@"bundled content");
    file([docs() stringByAppendingPathComponent:@"Electronic Arts/The Sims 4/saves/keep.save"],@"unchanged save");
    strlcpy(g_bundle_dir,fixtureBundle.fileSystemRepresentation,sizeof(g_bundle_dir));
    g_docs_contents[0]=0;sc_dlc_full_root[0]=0;sc_dlc_content_root[0]=0;
    atomic_store(&sc_dlc_paths_ready,false);atomic_store(&sc_dlc_catalog_state,0);memset(&sc_dlc_measured,0,sizeof sc_dlc_measured);
    manifest(@[]);
}
static bool seed(void) { char out[PATH_MAX]; return sc_seed_contents(out,sizeof(out)); }
static NSString *target(NSString *path) { return [NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:path error:NULL]; }
static void preserveSave(void) {
    NSString *path=[docs() stringByAppendingPathComponent:@"Electronic Arts/The Sims 4/saves/keep.save"];
    EXPECT([[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] isEqualToString:@"unchanged save"],"save contents preserved");
}
static void replaceWithLink(NSString *path,NSString *dest) {
    if([NSFileManager.defaultManager fileExistsAtPath:path]) EXPECT([NSFileManager.defaultManager removeItemAtPath:path error:NULL],"remove owned fixture path");
    EXPECT([NSFileManager.defaultManager createSymbolicLinkAtPath:path withDestinationPath:dest error:NULL],"link fixture path");
}
int main(int argc,char **argv) { @autoreleasepool {
    EXPECT(argc==2,"fixture root argument");NSString *root=[NSString stringWithUTF8String:argv[1]];
    cases=[NSMutableArray new];
    fresh(root,@"embedded");
    file([docs() stringByAppendingPathComponent:@"Data/old.txt"],@"legacy content retained");
    directory([bundleContent() stringByAppendingPathComponent:@"Delta"]);
    directory([bundleContent() stringByAppendingPathComponent:@"The Sims 4 Packs"]);
    SCPortContentRoot selected;
    EXPECT(fixtureContentRoot(&selected)&&selected.bundled,"explicit true selects bundled root");
    EXPECT(!strcmp(selected.path,bundleContent().fileSystemRepresentation),"exact selected bundle path");
    int datafd=openat(selected.descriptor,"Data",O_RDONLY|O_DIRECTORY|O_NOFOLLOW);
    EXPECT(datafd>=0,"descriptor addresses bundled Data");close(datafd);close(selected.descriptor);
    EXPECT(seed(),"embedded seed succeeds");
    EXPECT([target([docs() stringByAppendingPathComponent:@"Contents/Data"]) isEqualToString:[bundleContent() stringByAppendingPathComponent:@"Data"]],"Data links directly to bundle");
    EXPECT([target([docs() stringByAppendingPathComponent:@"Contents/Delta"]) hasPrefix:[docs() stringByAppendingPathComponent:@".PortToIosContent/"]],"Delta uses generated union");
    EXPECT([[NSString stringWithContentsOfFile:[docs() stringByAppendingPathComponent:@"Data/old.txt"] encoding:NSUTF8StringEncoding error:NULL] isEqualToString:@"legacy content retained"],"legacy assets preserved");
    EXPECT(seed(),"embedded seed is repeatable");preserveSave();[cases addObject:@"embedded_direct_links_preserve_legacy_and_saves"];

    fresh(root,@"no-optional");EXPECT(seed(),"absent optional pack roots supported");preserveSave();[cases addObject:@"optional_delta_and_packs_absent"];
    fresh(root,@"legacy-nil");fixtureFlag=nil;
    EXPECT(fixtureContentRoot(&selected)&&!selected.bundled,"absent flag selects legacy");close(selected.descriptor);
    EXPECT(seed(),"legacy seed succeeds");
    EXPECT([target([docs() stringByAppendingPathComponent:@"Contents/Data"]) isEqualToString:@"../Data"],"legacy Data path unchanged");
    EXPECT([target([docs() stringByAppendingPathComponent:@"Contents/Delta"]) isEqualToString:@"../Delta"],"legacy Delta path unchanged");
    preserveSave();[cases addObject:@"legacy_missing_flag"];
    fresh(root,@"legacy-false");fixtureFlag=@NO;EXPECT(seed(),"explicit false selects legacy");
    EXPECT([target([docs() stringByAppendingPathComponent:@"Contents/Data"]) isEqualToString:@"../Data"],"false never selects bundle");[cases addObject:@"legacy_explicit_false"];
    fresh(root,@"legacy-alias");fixtureFlag=nil;
    NSString *aliasData=[fixtureHome stringByAppendingPathComponent:@"OldData"],*aliasDelta=[fixtureHome stringByAppendingPathComponent:@"OldDelta"];
    directory(aliasData);directory(aliasDelta);
    replaceWithLink([docs() stringByAppendingPathComponent:@"Data"],aliasData);
    replaceWithLink([docs() stringByAppendingPathComponent:@"Delta"],aliasDelta);
    EXPECT(seed(),"legacy directory aliases retain seed semantics");[cases addObject:@"legacy_directory_aliases"];
    for(id flag in @[@"true",@1,NSNull.null,@[]]) {
        fresh(root,[NSString stringWithFormat:@"invalid-%lu",(unsigned long)cases.count]);fixtureFlag=flag;
        EXPECT(!fixtureContentRoot(&selected),"nonboolean flag rejected");EXPECT(selected.descriptor==-1,"failure owns no descriptor");
        EXPECT(!seed(),"invalid flag blocks bootstrap");[cases addObject:@"nonboolean_flag_rejected"];
    }
    for(NSString *component in @[@"GameData",@"GameData/Content",@"GameData/Content/Data",@"GameData/Content/Delta",@"GameData/Content/The Sims 4 Packs"]) {
        fresh(root,[NSString stringWithFormat:@"symlink-%lu",(unsigned long)cases.count]);
        NSString *outside=[fixtureHome stringByAppendingPathComponent:@"Outside"];directory(outside);
        replaceWithLink([fixtureBundle stringByAppendingPathComponent:component],outside);
        EXPECT(!fixtureContentRoot(&selected),"bundled component symlink rejected");
        EXPECT(!seed(),"unsafe content root blocks bootstrap");preserveSave();[cases addObject:[@"reject_symlink_" stringByAppendingString:component]];
    }
    fresh(root,@"missing");
    EXPECT([NSFileManager.defaultManager removeItemAtPath:bundleContent() error:NULL],"remove owned Content fixture");
    directory([docs() stringByAppendingPathComponent:@"Data"]);
    EXPECT(!fixtureContentRoot(&selected),"missing bundle Content refuses legacy fallback");EXPECT(!seed(),"missing Content blocks bootstrap");[cases addObject:@"missing_content_no_legacy_fallback"];
    fresh(root,@"missing-data");
    EXPECT([NSFileManager.defaultManager removeItemAtPath:[bundleContent() stringByAppendingPathComponent:@"Data"] error:NULL],"remove Data fixture");
    EXPECT(!seed(),"missing base Data blocks bootstrap");
    EXPECT(![NSFileManager.defaultManager fileExistsAtPath:[bundleContent() stringByAppendingPathComponent:@"Data"]],"bootstrap does not recreate bundled data");[cases addObject:@"missing_data_not_created"];
    fresh(root,@"conflict");file([docs() stringByAppendingPathComponent:@"Contents/Data/keep.txt"],@"preserve conflicting real data");
    EXPECT(!seed(),"real generated-namespace conflict blocks bootstrap");
    EXPECT([[NSString stringWithContentsOfFile:[docs() stringByAppendingPathComponent:@"Contents/Data/keep.txt"] encoding:NSUTF8StringEncoding error:NULL] isEqualToString:@"preserve conflicting real data"],"conflicting real data is preserved");[cases addObject:@"real_contents_conflict_preserved"];
    fresh(root,@"legacy-no-bundle");fixtureFlag=@NO;
    EXPECT([NSFileManager.defaultManager removeItemAtPath:bundleContent() error:NULL],"remove unrelated bundled content");
    EXPECT(seed(),"legacy does not require embedded payload");[cases addObject:@"legacy_ignores_absent_embedded_content"];
    fresh(root,@"mixed");
    NSDictionary *p1=pair(bundleContent(),@"EP01",1),*p2=pair(docs(),@"EP02",2);
    pair(docs(),@"EP01",1); // Duplicate: bundle must remain preferred.
    manifest(@[p1,p2]);EXPECT(seed(),"mixed namespace seeded");
    EXPECT(sc_dlc_measured.count==2&&!sc_dlc_measured.entries[0].external_content&&sc_dlc_measured.entries[1].external_content,"per-pack source selected without mixing");
    NSString *deltaUnion=target([docs() stringByAppendingPathComponent:@"Contents/Delta"]);
    NSString *fullUnion=[NSString stringWithUTF8String:sc_dlc_full_root];
    EXPECT([target([deltaUnion stringByAppendingPathComponent:@"EP01"]) isEqual:[bundleContent() stringByAppendingPathComponent:@"Delta/EP01"]],"bundle Delta priority");
    EXPECT([target([deltaUnion stringByAppendingPathComponent:@"EP02"]) isEqual:[docs() stringByAppendingPathComponent:@"Delta/EP02"]],"external Delta included");
    EXPECT([target([fullUnion stringByAppendingPathComponent:@"EP02"]) isEqual:[docs() stringByAppendingPathComponent:@"The Sims 4 Packs/EP02"]],"external full included");
    EXPECT([[NSFileManager.defaultManager contentsOfDirectoryAtPath:deltaUnion error:NULL] count]==2,"native Delta enumeration sees union");
    char mapped[PATH_MAX];NSString *native=[NSString stringWithUTF8String:sc_dlc_source_root];
    EXPECT(sc_dlc_redirect_pack([native stringByAppendingPathComponent:@"EP02/ClientFullBuild0.package"].fileSystemRepresentation,mapped,sizeof mapped),"full path mapper maps external pack");
    EXPECT([NSFileManager.defaultManager fileExistsAtPath:[NSString stringWithUTF8String:mapped]],"mapped path reaches real external package");
    EXPECT(seed(),"same generation reused");preserveSave();[cases addObject:@"mixed_pairs_native_enumeration_and_bundle_priority"];
    file([deltaUnion stringByAppendingPathComponent:@"unexpected.txt"],@"user conflict");
    EXPECT(!seed(),"unknown namespace conflict blocks reuse");
    EXPECT([NSFileManager.defaultManager fileExistsAtPath:[deltaUnion stringByAppendingPathComponent:@"unexpected.txt"]],"namespace conflict preserved");[cases addObject:@"generation_conflict_preserved"];

    fresh(root,@"partial-bundle");p1=pair(docs(),@"EP01",1);packTree(bundleContent(),@"EP01",NO);manifest(@[p1]);
    EXPECT(seed(),"invalid pack remains available to health gate");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"partial bundled pair refuses external fallback");[cases addObject:@"partial_bundle_never_mixes_external_delta"];
    fresh(root,@"external-orphan");p1=pair(docs(),@"EP01",1);
    EXPECT([NSFileManager.defaultManager removeItemAtPath:[docs() stringByAppendingPathComponent:@"The Sims 4 Packs/EP01"] error:NULL],"remove owned full fixture");manifest(@[p1]);EXPECT(seed(),"orphan measured");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"external orphan rejected");[cases addObject:@"external_orphan_rejected"];
    fresh(root,@"external-symlink");p1=pair(docs(),@"EP01",1);
    NSString *original=[docs() stringByAppendingPathComponent:@"Delta/EP01"],*moved=[fixtureHome stringByAppendingPathComponent:@"MovedDelta"];
    EXPECT([NSFileManager.defaultManager moveItemAtPath:original toPath:moved error:NULL],"move owned fixture");replaceWithLink(original,moved);manifest(@[p1]);EXPECT(seed(),"symlink measured");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"external symlink pair rejected");[cases addObject:@"external_pair_nofollow"];
    fresh(root,@"owner-conflict");file([docs() stringByAppendingPathComponent:@".PortToIosContent/keep.txt"],@"keep user file");EXPECT(!seed(),"unowned private directory refused");
    EXPECT([NSFileManager.defaultManager fileExistsAtPath:[docs() stringByAppendingPathComponent:@".PortToIosContent/keep.txt"]],"unowned private directory preserved");[cases addObject:@"unowned_namespace_preserved"];
    fresh(root,@"interrupted-owner");file([docs() stringByAppendingPathComponent:@".PortToIos-stage-interrupted/partial.txt"],@"preserve partial stage");
    EXPECT(seed(),"interrupted unpublished owner ignored and retried");
    EXPECT([NSFileManager.defaultManager fileExistsAtPath:[docs() stringByAppendingPathComponent:@".PortToIos-stage-interrupted/partial.txt"]],"unpublished owner preserved");[cases addObject:@"interrupted_owner_atomic_retry"];
    fresh(root,@"interrupted-generation");
    file([docs() stringByAppendingPathComponent:@".PortToIosContent/owner"],@"PortToIos generated content namespace v1\n");
    file([docs() stringByAppendingPathComponent:@".PortToIosContent/.PortToIos-stage-interrupted/partial.txt"],@"preserve partial stage");
    EXPECT(seed(),"interrupted unpublished generation ignored and retried");
    EXPECT([NSFileManager.defaultManager fileExistsAtPath:[docs() stringByAppendingPathComponent:@".PortToIosContent/.PortToIos-stage-interrupted/partial.txt"]],"unpublished generation preserved");[cases addObject:@"interrupted_generation_atomic_retry"];
    fresh(root,@"corrupt-bundle");p1=pair(bundleContent(),@"EP01",1);pair(docs(),@"EP01",1);manifest(@[p1]);
    file([bundleContent() stringByAppendingPathComponent:@"Delta/EP01/ClientDeltaBuild0.package"],@"BADF00000000");
    EXPECT(seed(),"corrupt bundle measured");EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"valid external duplicate never hides corrupt bundled pair");[cases addObject:@"corrupt_bundle_no_external_fallback"];
    fresh(root,@"delta-only-bundle");p1=pair(docs(),@"EP01",1);packTree(bundleContent(),@"EP01",YES);manifest(@[p1]);
    EXPECT(seed(),"partial bundle Delta measured");EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"bundled Delta half blocks external full pair");[cases addObject:@"bundled_delta_half_blocks_fallback"];
    fresh(root,@"external-bad-size");p1=pair(docs(),@"EP01",1);manifest(@[p1]);
    file([docs() stringByAppendingPathComponent:@"The Sims 4 Packs/EP01/ClientFullBuild0.package"],@"DBPF00000000long");
    EXPECT(seed(),"invalid external size measured");EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"invalid external size not activated");[cases addObject:@"external_size_mismatch_rejected"];
    fresh(root,@"base-gate");
    NSData *baseBytes=[@"bundled content" dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *baseManifest=@{@"schema":@1,@"baseGameVersion":@"1.129.39.1230",@"files":@[@{@"path":@"selected.txt",@"bytes":@(baseBytes.length),@"sha256":sc_dlc_digest(baseBytes)}]};
    NSData *baseJSON=[NSJSONSerialization dataWithJSONObject:baseManifest options:0 error:NULL];
    EXPECT([baseJSON writeToFile:[fixtureBundle stringByAppendingPathComponent:@"GameData/PortToIosDataManifest.json"] atomically:NO],"write tiny Data inventory");
    EXPECT(seed()&&sc_port_base_prepare(),"bundled inventory gates ready");
    file([bundleContent() stringByAppendingPathComponent:@"Data/selected.txt"],@"invalid content");EXPECT(!sc_port_base_prepare(),"corrupt base refuses bootstrap");
    fixtureFlag=@NO;file([docs() stringByAppendingPathComponent:@"Data/selected.txt"],@"bundled content");
    EXPECT(sc_port_base_prepare(),"manual Data inventory ready");
    NSString *legacyData=[docs() stringByAppendingPathComponent:@"Data"],*legacyMoved=[fixtureHome stringByAppendingPathComponent:@"LegacyData"];
    EXPECT([NSFileManager.defaultManager moveItemAtPath:legacyData toPath:legacyMoved error:NULL],"move legacy Data fixture");replaceWithLink(legacyData,legacyMoved);
    EXPECT(sc_port_base_prepare(),"legacy Data root alias retained with descendant validation");[cases addObject:@"base_gate_manual_embedded_and_legacy_alias"];
    fresh(root,@"dynamic-off");dynamicPair(docs(),@"EP22");EXPECT(seed(),"legacy capability path valid");
    EXPECT(sc_dlc_measured.count==0,"absent capability does not enable discovery");[cases addObject:@"dynamic_requires_explicit_capability"];
    fresh(root,@"dynamic-known");fixtureDynamicFlag=@YES;dynamicPair(docs(),@"EP22");EXPECT(seed(),"dynamic external pair seeded");
    EXPECT(sc_dlc_measured.count==1&&sc_dlc_measured.discovered==1&&sc_dlc_measured.entries[0].pack_enum==142&&sc_dlc_measured.entries[0].external_content,"existing native enum used for dynamic pair");
    deltaUnion=target([docs() stringByAppendingPathComponent:@"Contents/Delta"]);
    EXPECT([target([deltaUnion stringByAppendingPathComponent:@"EP22"]) isEqual:[docs() stringByAppendingPathComponent:@"Delta/EP22"]],"dynamic Delta included in namespace");[cases addObject:@"dynamic_native_pair_discovered"];
    fresh(root,@"dynamic-unknown");fixtureDynamicFlag=@YES;dynamicPair(docs(),@"EP99");EXPECT(seed(),"unsupported folder measured");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.unsupported==1&&!strcmp(sc_dlc_measured.unsupported_ids[0],"EP99"),"unsupported native ID explicitly recorded without invented enum");[cases addObject:@"unknown_id_needs_profile"];
    fresh(root,@"dynamic-version");fixtureDynamicFlag=@YES;dynamicPair(docs(),@"EP22");
    file([docs() stringByAppendingPathComponent:@"Delta/EP22/Version.ini"],@"[Version]\npackversion=1.130.0.0\nassetsversion=1.assets.future_branch-2-ep22.2\nbaseassetsversion=1.assets.future_branch-2-ep22.1\n");EXPECT(seed(),"newer version measured");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1&&sc_dlc_measured.incompatible==1&&!strcmp(sc_dlc_measured.incompatible_versions[0],"1.130.0.0"),"incompatible future base version rejected with precise reason");[cases addObject:@"dynamic_base_version_boundary"];
    fresh(root,@"dynamic-assets");fixtureDynamicFlag=@YES;dynamicPair(docs(),@"EP22");
    file([docs() stringByAppendingPathComponent:@"Delta/EP22/Version.ini"],@"[Version]\npackversion=1.129.39.1230\nassetsversion=1.assets.future_branch-2-ep22.2\nbaseassetsversion=1.assets.future_branch-2-ep22.999\n");EXPECT(seed(),"mismatched version measured");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"cross-version full and Delta rejected");[cases addObject:@"dynamic_assets_version_pairing"];
    fresh(root,@"dynamic-pinned-failure");fixtureDynamicFlag=@YES;p1=pair(docs(),@"EP01",3);manifest(@[p1]);dynamicPair(docs(),@"EP01");EXPECT(seed(),"corrupt pinned inventory measured");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1&&sc_dlc_measured.discovered==0,"pinned failure never downgrades to structural discovery");[cases addObject:@"pinned_failure_no_dynamic_fallback"];
    fresh(root,@"dynamic-placeholder");fixtureDynamicFlag=@YES;NSDictionary *placeholder=@{@"id":@"SP80",@"enum":@121,@"full":NSNull.null,@"delta":packTree(docs(),@"SP80",YES)};manifest(@[placeholder]);EXPECT(seed(),"known Delta placeholder supported");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==0,"known Delta-only placeholder remains benign");[cases addObject:@"known_placeholder_benign_without_full"];
    fresh(root,@"dynamic-placeholder-full");fixtureDynamicFlag=@YES;placeholder=@{@"id":@"SP80",@"enum":@121,@"full":NSNull.null,@"delta":packTree(bundleContent(),@"SP80",YES)};manifest(@[placeholder]);dynamicPair(docs(),@"SP80");EXPECT(seed(),"placeholder complete pair imported");
    EXPECT(sc_dlc_measured.count==1&&sc_dlc_measured.entries[0].external_content&&sc_dlc_measured.entries[0].pack_enum==121,"entire external pair selected despite bundled placeholder Delta");[cases addObject:@"placeholder_new_pair_uses_dynamic_full_and_delta"];
    fresh(root,@"dynamic-half");fixtureDynamicFlag=@YES;dynamicPair(docs(),@"EP22");packTree(bundleContent(),@"EP22",NO);EXPECT(seed(),"partial dynamic bundle measured");
    EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"bundled full half blocks external dynamic fallback");[cases addObject:@"dynamic_bundle_partial_blocks_fallback"];
    fresh(root,@"dynamic-legacy");fixtureFlag=@NO;fixtureDynamicFlag=@YES;dynamicPair(docs(),@"EP22");EXPECT(seed(),"manual seeded");sc_dlc_setup_paths();EXPECT(sc_dlc_catalog_prepare(),"manual dynamic catalog prepared");
    EXPECT(sc_dlc_measured.count==1&&sc_dlc_measured.discovered==1,"manual mode also discovers new pack");[cases addObject:@"dynamic_manual_mode"];
    for(id flag in @[@"true",@1,NSNull.null]){
        fresh(root,[NSString stringWithFormat:@"dynamic-badflag-%lu",(unsigned long)cases.count]);fixtureDynamicFlag=flag;
        EXPECT(!seed(),"invalid capability flag refuses bootstrap");[cases addObject:@"dynamic_nonboolean_capability_rejected"];
    }
    fresh(root,@"dynamic-renamed-pair");fixtureDynamicFlag=@YES;dynamicPair(docs(),@"EP22");
    for(NSString *kind in @[@"The Sims 4 Packs",@"Delta"]){NSString *parent=[docs() stringByAppendingPathComponent:kind];
        EXPECT([NSFileManager.defaultManager moveItemAtPath:[parent stringByAppendingPathComponent:@"EP22"] toPath:[parent stringByAppendingPathComponent:@"EP23"] error:NULL],"rename owned fixture pair");}
    EXPECT(seed(),"renamed pair measured");EXPECT(sc_dlc_measured.count==0&&sc_dlc_measured.health_invalid==1,"asset version binds exact pack ID");[cases addObject:@"renamed_pair_wrong_native_id_rejected"];
    fixtureSelectedCount=114;for(size_t i=0;i<113;i++)fixtureSelectedEnums[i]=sc_ui_dlc_product_map[i].pack_enum;fixtureSelectedEnums[113]=142;
    atomic_store(&sc_ui_dlc_prepared,false);memset(&sc_ui_dlc_state,0,sizeof sc_ui_dlc_state);
    EXPECT(sc_ui_dlc_startup_prepare()&&sc_ui_dlc_state.selection_consistent&&sc_ui_dlc_state.count==113,"new native ID preserves all113known UI mappings");
    fixtureSelectedEnums[113]=fixtureSelectedEnums[0];atomic_store(&sc_ui_dlc_prepared,false);EXPECT(sc_ui_dlc_startup_prepare()&&!sc_ui_dlc_state.selection_consistent,"duplicate native selection still rejected");
    [cases addObject:@"ui_known_subset_preserved_without_inventing_product_ids"];
    NSDictionary *report=@{@"passed":@YES,@"assertions":@(checks),@"cases":cases};
    NSData *encoded=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:NULL];
    fwrite(encoded.bytes,1,encoded.length,stdout);puts("");
    return 0;
} }
'''


def main():
    OUTPUT.mkdir(exist_ok=True)
    if mask_functions(BASE) != mask_functions(SOURCE):
        import difflib
        (OUTPUT / 'unexpected-source.diff').write_text(''.join(difflib.unified_diff(mask_functions(BASE).splitlines(True),mask_functions(SOURCE).splitlines(True))))
        raise AssertionError('Unexpected changes outside the scoped datasource/guide implementation')
    host_start = SOURCE.index('- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:')
    host_end = SOURCE.index('// What macOS NSApplicationMain does:',host_start)
    assert '!g_port_base_ready' in SOURCE[host_start:host_end]
    assert '[self addContentGuideButton:vc]' in SOURCE[host_start:host_end]
    assert 'PortContentGuidePresent(presenter' in SOURCE
    assert 'contentHelp.accessibilityLabel=@"Dateien und Inhalte: Anleitung"' in SOURCE
    start = SOURCE.index("static int sc_seed_open_directory(")
    end = SOURCE.index("\n__attribute__((constructor)) static void sc_install_rebinds(void)", start)
    catalog = SOURCE[SOURCE.index('#ifndef SC_DLC_CATALOG_H'):SOURCE.index('static const char sc_dlc_native_pack_ids[149][6];')]
    catalog += SOURCE[SOURCE.index('static int sc_ch_presence('):SOURCE.index('static int sc_ch_open_directory(')]
    catalog += '#include "PortPackCatalog.h"\n'
    catalog += SOURCE[SOURCE.index('static bool sc_dlc_measure('):SOURCE.index('// Include after the content-catalog API/implementation.')]
    table_start=SOURCE.index('static const char sc_dlc_native_pack_ids[149][6] = {')
    table=SOURCE[table_start:SOURCE.index('};',table_start)+2]
    ui_map_start=SOURCE.index('typedef struct { uint32_t pack_enum; uint64_t product_id; char offer_id[128]; } SCUIDLCProduct;')
    ui_map_end=SOURCE.index('\n#ifndef SC_UI_DLC_BASE',ui_map_start)
    ui_map=SOURCE[ui_map_start:ui_map_end]
    # This range contains the113 product map only, before ABI runtime adapters.
    ui_map=ui_map[ui_map.index('typedef struct { uint32_t pack_enum;'):]
    ui_prelude = r"""
static size_t fixtureSelectedCount;
static uint32_t fixtureSelectedEnums[149];
#define SC_UI_DLC_BASE() ((uintptr_t)1)
#define SC_UI_DLC_IDENTITY_OK(base) ((base)!=0)
#define SC_UI_DLC_SELECTED_COUNT() fixtureSelectedCount
#define SC_UI_DLC_SELECTED_ENUM(i) fixtureSelectedEnums[i]
static unsigned char sc_ui_dlc_guards[1];
static BOOL sc_ui_dlc_guard_bytes(uintptr_t base,const unsigned char *guard) {(void)base;(void)guard;return YES;}
static struct {uintptr_t base;uint64_t products[113];uint32_t enums[113];const char *offers[113];size_t count;bool selection_consistent;} sc_ui_dlc_state;
static _Atomic(bool) sc_ui_dlc_prepared;
"""
    ui_start=SOURCE.index('static bool sc_ui_dlc_startup_prepare(void) {')
    ui_selection=ui_map+ui_prelude+SOURCE[ui_start:SOURCE.index('// Native red/black nodes',ui_start)]
    harness = HARNESS.replace("/* ACTUAL_NATIVE_PACK_IDS */",table).replace("/* ACTUAL_UI_SELECTION */",ui_selection).replace("/* ACTUAL_CATALOG_FUNCTIONS */", catalog).replace("/* ACTUAL_SEED_FUNCTIONS */", SOURCE[start:end])
    host = OUTPUT / "content-root-host.m"
    binary = OUTPUT / "content-root-tests"
    host.write_text(harness)
    command = ["xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-fexceptions", "-Werror", "-Wall", "-Wextra",
               "-Wno-unused-function", "-fsanitize=address,undefined", "-framework", "Foundation", "-I", str(ROOT),
               str(host), "-o", str(binary)]
    build = subprocess.run(command, capture_output=True, text=True)
    (OUTPUT / "native-test-build.log").write_text(build.stdout + build.stderr)
    if build.returncode:
        print(build.stderr)
        return build.returncode
    with tempfile.TemporaryDirectory(prefix="port-content-root-") as temporary:
        test = subprocess.run([str(binary), temporary], capture_output=True, text=True)
    (OUTPUT / "native-test-output.log").write_text(test.stdout + test.stderr)
    if test.returncode:
        print(test.stdout + test.stderr)
        return test.returncode
    report = json.loads(test.stdout)
    report.update(source_sha256=hashlib.sha256(SOURCE.encode()).hexdigest(),
                  header_sha256={name:hashlib.sha256((ROOT / name).read_bytes()).hexdigest() for name in ["PortContentRoot.h","PortContentNamespace.h","PortDataValidation.h","PortContentGuide.h","PortPackDiscovery.h","PortPackCatalog.h"]},
                  base_gate_before_game=True, persistent_guide_hook=True,
                  untouched_logic_comparison=True, sanitizers=["address", "undefined"],
                  fixture_only=True, game_or_device_launched=False)
    (OUTPUT / "native-test-report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
