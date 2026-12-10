#!/usr/bin/env python3
"""Compile the actual base-data validator and run small native fixtures only."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
OUTPUT = ROOT / "build"

HARNESS = r'''
#import <Foundation/Foundation.h>
#include <stdlib.h>
#include "PortDataValidation.h"
static unsigned checks;
static NSMutableArray<NSString *> *cases;
static NSString *fixture, *bundle, *data;
static NSMutableDictionary *manifest;
static NSMutableArray *entries;
#define EXPECT(c,label) do { ++checks; if (!(c)) { fprintf(stderr,"FAIL %s:%d %s\n",__FILE__,__LINE__,label); abort(); } } while (0)
static void directory(NSString *path) {
    EXPECT([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL], "fixture directory");
}
static void removePath(NSString *path) {
    EXPECT([NSFileManager.defaultManager removeItemAtPath:path error:NULL], "remove fixture path");
}
static void writeFile(NSString *path, NSData *bytes) {
    directory(path.stringByDeletingLastPathComponent);
    EXPECT([bytes writeToFile:path options:0 error:NULL], "write fixture bytes");
}
static NSString *hex(const unsigned char *bytes, size_t count) {
    NSMutableString *text=[NSMutableString new];
    for(size_t i=0;i<count;++i) [text appendFormat:@"%02x",bytes[i]];
    return text;
}
static NSString *hash(NSData *bytes) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes,(CC_LONG)bytes.length,digest);
    return hex(digest,sizeof(digest));
}
static void add(NSString *relative,NSData *bytes,BOOL dbpf) {
    writeFile([data stringByAppendingPathComponent:relative],bytes);
    [entries addObject:[@{@"path":relative,@"bytes":@(bytes.length),
        dbpf?@"header12":@"sha256":dbpf?hex(bytes.bytes,12):hash(bytes)} mutableCopy]];
}
static NSString *manifestPath(void) { return [bundle stringByAppendingPathComponent:@"GameData/PortToIosDataManifest.json"]; }
static void saveManifest(void) {
    NSData *encoded=[NSJSONSerialization dataWithJSONObject:manifest options:0 error:NULL];
    EXPECT(encoded!=nil,"encode fixture manifest");writeFile(manifestPath(),encoded);
}
static void fresh(NSString *root,NSString *name) {
    fixture=[root stringByAppendingPathComponent:name];
    bundle=[fixture stringByAppendingPathComponent:@"Fixture.app"];
    data=[fixture stringByAppendingPathComponent:@"Data"];
    directory(data);
    entries=[NSMutableArray new];
    manifest=[@{@"schema":@1,@"baseGameVersion":@"1.130.60.1230",@"files":entries} mutableCopy];
    const unsigned char package[]={ 'D','B','P','F',2,0,0,0,0,0,0,0,0xaa,0xbb,0xcc,0xdd };
    add(@"Client/base.package",[NSData dataWithBytes:package length:sizeof(package)],YES);
    add(@"Shared/Worlds/base.world",[NSData dataWithBytes:package length:sizeof(package)],YES);
    add(@"Simulation/Resource.cfg",[@"Priority 1000\n" dataUsingEncoding:NSUTF8StringEncoding],NO);
    NSMutableData *archive=[NSMutableData dataWithLength:150001];
    for(NSUInteger i=0;i<archive.length;++i)((unsigned char *)archive.mutableBytes)[i]=(unsigned char)(i*19);
    add(@"Simulation/Gameplay.zip",archive,NO);
    add(@"empty.txt",NSData.data,NO);saveManifest();
}
static BOOL validate(void) {
    int b=open(bundle.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);
    int d=open(data.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);
    EXPECT(b>=0&&d>=0,"open fixture roots");
    NSString *reason=@"stale";
    BOOL result=sc_port_data_validate(b,d,&reason);
    EXPECT(result?reason==nil:reason.length>0,"failure reason / successful clearing");
    close(b);close(d);return result;
}
static void linkReplacing(NSString *path,NSString *target) {
    removePath(path);EXPECT(symlink(target.fileSystemRepresentation,path.fileSystemRepresentation)==0,"fixture symlink");
}
int main(int argc,char **argv) { @autoreleasepool {
    EXPECT(argc==2,"fixture root argument");NSString *root=[NSString stringWithUTF8String:argv[1]];
    cases=[NSMutableArray new];
    fresh(root,@"valid");EXPECT(validate(),"valid DBPF/config/archive/empty inventory");[cases addObject:@"valid_mixed_inventory_streaming_and_empty_file"];
    EXPECT(validate(),"repeatable validation");[cases addObject:@"repeatable_validation"];
    fresh(root,@"missing");removePath([data stringByAppendingPathComponent:@"Client/base.package"]);
    EXPECT(!validate(),"missing package rejected");[cases addObject:@"missing_package"];
    fresh(root,@"size");entries[0][@"bytes"]=@17;saveManifest();EXPECT(!validate(),"size mismatch rejected");[cases addObject:@"package_size_mismatch"];
    fresh(root,@"header");NSMutableData *changed=[[NSData dataWithContentsOfFile:[data stringByAppendingPathComponent:@"Client/base.package"]] mutableCopy];
    ((unsigned char *)changed.mutableBytes)[6]=7;writeFile([data stringByAppendingPathComponent:@"Client/base.package"],changed);
    EXPECT(!validate(),"header mismatch rejected");[cases addObject:@"package_header_mismatch"];
    fresh(root,@"stream-tail");NSString *archive=[data stringByAppendingPathComponent:@"Simulation/Gameplay.zip"];
    changed=[[NSData dataWithContentsOfFile:archive] mutableCopy];((unsigned char *)changed.mutableBytes)[149999]^=0xff;writeFile(archive,changed);
    EXPECT(!validate(),"streamed tail hash mismatch rejected");[cases addObject:@"archive_hash_includes_final_stream_chunk"];
    fresh(root,@"metadata");writeFile([data stringByAppendingPathComponent:@"Simulation/Resource.cfg"],[@"Priority 9999\n" dataUsingEncoding:NSUTF8StringEncoding]);
    EXPECT(!validate(),"same-sized metadata corruption rejected");[cases addObject:@"metadata_sha256_mismatch"];
    fresh(root,@"duplicates");[entries addObject:[entries[0] mutableCopy]];saveManifest();EXPECT(!validate(),"duplicate rejected");[cases addObject:@"duplicate_relative_path"];
    fresh(root,@"case-duplicates");NSMutableDictionary *duplicate=[entries[0] mutableCopy];duplicate[@"path"]=@"client/BASE.package";[entries addObject:duplicate];saveManifest();
    EXPECT(!validate(),"case-aliased duplicate rejected");[cases addObject:@"case_aliased_duplicate_path"];
    for(NSString *bad in @[@"../outside",@"/absolute",@"Client//base.package",@"./Client/base.package",@"Client/../base.package",@"Client/",@"Client\\base.package",@"Client/\nbase.package"]){
        fresh(root,[@"bad-path-" stringByAppendingFormat:@"%u",checks]);entries[0][@"path"]=bad;saveManifest();EXPECT(!validate(),"unsafe path rejected");
    }[cases addObject:@"traversal_absolute_empty_control_and_backslash_paths"];
    fresh(root,@"nul");unichar nulpath[]={'C','l','i','e','n','t',0,'x'};entries[0][@"path"]=[NSString stringWithCharacters:nulpath length:8];saveManifest();
    EXPECT(!validate(),"embedded nul rejected");[cases addObject:@"embedded_nul_path"];
    fresh(root,@"wrong-version");manifest[@"baseGameVersion"]=@"1.0";saveManifest();EXPECT(!validate(),"wrong game version rejected");[cases addObject:@"unsupported_base_version"];
    fresh(root,@"boolean");entries[0][@"bytes"]=@YES;saveManifest();EXPECT(!validate(),"boolean byte count rejected");[cases addObject:@"boolean_byte_count"];
    fresh(root,@"negative");entries[0][@"bytes"]=@(-1);saveManifest();EXPECT(!validate(),"negative byte count rejected");[cases addObject:@"negative_byte_count"];
    fresh(root,@"float");entries[0][@"bytes"]=@16.5;saveManifest();EXPECT(!validate(),"fractional byte count rejected");[cases addObject:@"fractional_byte_count"];
    fresh(root,@"overflow");entries[0][@"bytes"]=@(UINT64_MAX);saveManifest();EXPECT(!validate(),"overflow byte count rejected");[cases addObject:@"overflow_byte_count"];
    fresh(root,@"mode-variants");
    NSString *variantPath=[data stringByAppendingPathComponent:@"Client/base.package"];
    NSData *originalVariant=[NSData dataWithContentsOfFile:variantPath];
    NSMutableData *offlineVariant=[originalVariant mutableCopy];[offlineVariant appendBytes:"mode" length:4];
    NSDictionary *variantA=@{@"bytes":@(originalVariant.length),@"sha256":hash(originalVariant)};
    NSDictionary *variantB=@{@"bytes":@(offlineVariant.length),@"sha256":hash(offlineVariant)};
    entries[0][@"variants"]=@[variantA,variantB];saveManifest();writeFile(variantPath,offlineVariant);
    EXPECT(validate(),"runtime-only manifest accepts verified offline UI variant");
    ((unsigned char *)offlineVariant.mutableBytes)[offlineVariant.length-1]^=1;writeFile(variantPath,offlineVariant);
    EXPECT(!validate(),"same-sized unknown mode variant rejected");
    writeFile(variantPath,originalVariant);EXPECT(validate(),"original UI remains accepted with variants");
    entries[0][@"variants"]=@[variantA,variantA];saveManifest();EXPECT(!validate(),"duplicate mode variants rejected");
    entries[0][@"variants"]=@[variantB];saveManifest();EXPECT(!validate(),"incomplete mode variants rejected");
    entries[0][@"variants"]=@[variantA,@{@"bytes":@20,@"sha256":@"bad"}];saveManifest();
    EXPECT(!validate(),"invalid alternate digest rejected even when original file matches");
    [cases addObject:@"verified_original_and_offline_mode_variants"];
    fresh(root,@"extra-key");entries[0][@"unexpected"]=@1;saveManifest();EXPECT(!validate(),"extra entry key rejected");[cases addObject:@"strict_entry_shape"];
    fresh(root,@"extra-top");manifest[@"unexpected"]=@1;saveManifest();EXPECT(!validate(),"extra manifest key rejected");[cases addObject:@"strict_manifest_shape"];
    fresh(root,@"duplicate-key");NSString *encoded=[[NSString alloc] initWithData:[NSData dataWithContentsOfFile:manifestPath()] encoding:NSUTF8StringEncoding];
    encoded=[encoded stringByReplacingOccurrencesOfString:@"\"schema\":1" withString:@"\"schema\":1,\"schema\":1"];
    writeFile(manifestPath(),[encoded dataUsingEncoding:NSUTF8StringEncoding]);EXPECT(!validate(),"duplicate JSON object key rejected");[cases addObject:@"duplicate_json_member"];
    fresh(root,@"escaped-duplicate-key");encoded=[[NSString alloc] initWithData:[NSData dataWithContentsOfFile:manifestPath()] encoding:NSUTF8StringEncoding];
    encoded=[encoded stringByReplacingOccurrencesOfString:@"\"schema\":1" withString:@"\"schema\":1,\"\\u0073chema\":1"];
    writeFile(manifestPath(),[encoded dataUsingEncoding:NSUTF8StringEncoding]);EXPECT(!validate(),"escaped duplicate JSON key rejected");[cases addObject:@"escaped_duplicate_json_member"];
    fresh(root,@"nested-duplicate-key");encoded=[[NSString alloc] initWithData:[NSData dataWithContentsOfFile:manifestPath()] encoding:NSUTF8StringEncoding];
    encoded=[encoded stringByReplacingOccurrencesOfString:@"\"bytes\":16" withString:@"\"bytes\":16,\"bytes\":16"];
    writeFile(manifestPath(),[encoded dataUsingEncoding:NSUTF8StringEncoding]);EXPECT(!validate(),"nested duplicate JSON key rejected");[cases addObject:@"nested_duplicate_json_member"];
    fresh(root,@"bad-hash");entries[2][@"sha256"]=[@"z" stringByPaddingToLength:64 withString:@"z" startingAtIndex:0];saveManifest();EXPECT(!validate(),"invalid hex rejected");[cases addObject:@"invalid_digest_hex"];
    fresh(root,@"weak-metadata");[entries[2] removeObjectForKey:@"sha256"];entries[2][@"header12"]=@"444250460200000000000000";saveManifest();
    EXPECT(!validate(),"metadata cannot use short header");[cases addObject:@"metadata_requires_full_sha256"];
    fresh(root,@"non-dbpf");entries[0][@"header12"]=@"004250460200000000000000";saveManifest();EXPECT(!validate(),"DBPF magic required");[cases addObject:@"dbpf_magic_required"];
    fresh(root,@"empty-list");[entries removeAllObjects];saveManifest();EXPECT(!validate(),"empty inventory rejected");[cases addObject:@"empty_inventory"];
    fresh(root,@"large-list");while(entries.count<=512)[entries addObject:entries[0]];saveManifest();EXPECT(!validate(),"large inventory rejected");[cases addObject:@"inventory_count_limit"];
    fresh(root,@"large-manifest");writeFile(manifestPath(),[NSMutableData dataWithLength:1024*1024+1]);EXPECT(!validate(),"large manifest rejected");[cases addObject:@"manifest_byte_limit"];
    fresh(root,@"manifest-link");NSString *copy=[fixture stringByAppendingPathComponent:@"copied-manifest"];
    writeFile(copy,[NSData dataWithContentsOfFile:manifestPath()]);linkReplacing(manifestPath(),copy);
    EXPECT(!validate(),"manifest symlink rejected");[cases addObject:@"manifest_symlink"];
    fresh(root,@"gamedata-link");NSString *gameData=[bundle stringByAppendingPathComponent:@"GameData"];
    NSString *moved=[fixture stringByAppendingPathComponent:@"MovedGameData"];
    EXPECT([NSFileManager.defaultManager moveItemAtPath:gameData toPath:moved error:NULL],"move fixture directory");
    EXPECT(symlink(moved.fileSystemRepresentation,gameData.fileSystemRepresentation)==0,"link GameData");EXPECT(!validate(),"GameData symlink rejected");[cases addObject:@"manifest_ancestor_symlink"];
    fresh(root,@"data-dir-link");NSString *client=[data stringByAppendingPathComponent:@"Client"];
    moved=[fixture stringByAppendingPathComponent:@"MovedClient"];
    EXPECT([NSFileManager.defaultManager moveItemAtPath:client toPath:moved error:NULL],"move fixture data directory");
    EXPECT(symlink(moved.fileSystemRepresentation,client.fileSystemRepresentation)==0,"link data directory");EXPECT(!validate(),"data ancestor symlink rejected");[cases addObject:@"data_ancestor_symlink"];
    fresh(root,@"file-link");NSString *package=[data stringByAppendingPathComponent:@"Client/base.package"];
    copy=[fixture stringByAppendingPathComponent:@"copied-package"];writeFile(copy,[NSData dataWithContentsOfFile:package]);linkReplacing(package,copy);
    EXPECT(!validate(),"final data symlink rejected");[cases addObject:@"data_file_symlink"];
    fresh(root,@"fifo");package=[data stringByAppendingPathComponent:@"Client/base.package"];removePath(package);
    EXPECT(mkfifo(package.fileSystemRepresentation,0600)==0,"fixture fifo");EXPECT(!validate(),"fifo rejected without blocking");[cases addObject:@"nonregular_file_nonblocking_rejection"];
    fresh(root,@"directory-file");package=[data stringByAppendingPathComponent:@"Client/base.package"];removePath(package);directory(package);
    EXPECT(!validate(),"directory as file rejected");[cases addObject:@"directory_in_place_of_regular_file"];
    fresh(root,@"stability");int descriptor=open(data.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);
    EXPECT(descriptor>=0,"open data root for identity test");SCPortDataPath pinned;
    EXPECT(sc_port_data_path_open(descriptor,@"Client/base.package",&pinned),"pin real file chain");
    client=[data stringByAppendingPathComponent:@"Client"];moved=[fixture stringByAppendingPathComponent:@"MovedClient"];
    EXPECT([NSFileManager.defaultManager moveItemAtPath:client toPath:moved error:NULL],"replace named ancestor after pinning");directory(client);
    EXPECT(!sc_port_data_path_stable(&pinned),"ancestor replacement detected");sc_port_data_path_close(&pinned);close(descriptor);[cases addObject:@"pinned_ancestor_replacement_detection"];
    fresh(root,@"changed-pinned-file");descriptor=open(data.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);
    EXPECT(sc_port_data_path_open(descriptor,@"Client/base.package",&pinned),"pin file before mutation");
    package=[data stringByAppendingPathComponent:@"Client/base.package"];writeFile(package,[@"modified bytes" dataUsingEncoding:NSUTF8StringEncoding]);
    EXPECT(!sc_port_data_path_stable(&pinned),"pinned file mutation detected");sc_port_data_path_close(&pinned);close(descriptor);[cases addObject:@"pinned_file_metadata_change_detection"];
    NSString *reason=nil;EXPECT(!sc_port_data_validate(-1,-1,&reason)&&reason.length>0,"invalid roots rejected");[cases addObject:@"invalid_root_descriptors"];
    NSDictionary *report=@{@"passed":@YES,@"assertions":@(checks),@"cases":cases};
    NSData *reportBytes=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:NULL];
    fwrite(reportBytes.bytes,1,reportBytes.length,stdout);puts("");return 0;
} }
'''


def main():
    OUTPUT.mkdir(exist_ok=True)
    source = OUTPUT / "data-validation-host.m"
    binary = OUTPUT / "data-validation-tests"
    source.write_text(HARNESS)
    command = ["xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-fexceptions", "-Werror", "-Wall", "-Wextra",
               "-Wno-deprecated-declarations", "-fsanitize=address,undefined", "-framework", "Foundation",
               "-I", str(ROOT), str(source), "-o", str(binary)]
    build = subprocess.run(command, capture_output=True, text=True)
    (OUTPUT / "data-validation-build.log").write_text(build.stdout + build.stderr)
    if build.returncode:
        print(build.stdout + build.stderr)
        return build.returncode
    with tempfile.TemporaryDirectory(prefix="port-data-validation-") as temporary:
        result = subprocess.run([str(binary), temporary], capture_output=True, text=True, timeout=60)
    (OUTPUT / "data-validation-output.log").write_text(result.stdout + result.stderr)
    if result.returncode:
        print(result.stdout + result.stderr)
        return result.returncode
    report = json.loads(result.stdout)
    report.update(header_sha256=hashlib.sha256((ROOT / "PortDataValidation.h").read_bytes()).hexdigest(),
                  sanitizers=["address", "undefined"], fixture_only=True, game_or_device_launched=False)
    (OUTPUT / "data-validation-report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
