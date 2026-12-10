#!/usr/bin/env python3
"""Exercise dynamic pack snapshots using the actual existing DLC helpers."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
OUTPUT = ROOT / "build"

HARNESS = r'''
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <math.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <dirent.h>
#include <sys/stat.h>
static int fixtureFstatat(int parent,const char *name,struct stat *result,int flags) {
    int status=fstatat(parent,name,result,flags);
    if(!status&&getenv("PORT_TEST_ZERO_NAMED_TIMES")){result->st_mtimespec=(struct timespec){0,0};result->st_ctimespec=(struct timespec){0,0};}
    return status;
}
#define fstatat fixtureFstatat
static void fixtureLog(const char *format,...) { (void)format; }
#define SHIMLOG(...) fixtureLog(__VA_ARGS__)
/* ACTUAL_HELPERS */
#include "PortPackDiscovery.h"
static unsigned checks;
static NSMutableArray<NSString *> *cases;
static NSString *fixture,*fullRoot,*deltaRoot;
#define EXPECT(c,label) do { ++checks; if(!(c)){fprintf(stderr,"FAIL %s:%d %s\n",__FILE__,__LINE__,label);abort();} } while(0)
static void directory(NSString *path) {
    EXPECT([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL],"fixture directory");
}
static void writeFile(NSString *path,NSData *bytes) {
    directory(path.stringByDeletingLastPathComponent);
    EXPECT([bytes writeToFile:path options:0 error:NULL],"write fixture file");
}
static void removePath(NSString *path) {
    EXPECT([NSFileManager.defaultManager removeItemAtPath:path error:NULL],"remove fixture path");
}
static void set32(NSMutableData *data,NSUInteger offset,uint32_t value) {
    unsigned char *p=data.mutableBytes;for(unsigned i=0;i<4;i++)p[offset+i]=(unsigned char)(value>>(8*i));
}
static void set64(NSMutableData *data,NSUInteger offset,uint64_t value) {
    set32(data,offset,(uint32_t)value);set32(data,offset+4,(uint32_t)(value>>32));
}
static NSMutableData *dbpf(BOOL empty) {
    NSMutableData *data=[NSMutableData dataWithLength:empty?96:120];
    memcpy(data.mutableBytes,"DBPF",4);set32(data,4,2);set32(data,8,1);set32(data,60,3);
    if(!empty){set32(data,36,1);set32(data,44,24);set64(data,64,96);}return data;
}
static NSString *pack(BOOL delta) { return [(delta?deltaRoot:fullRoot) stringByAppendingPathComponent:@"SP85"]; }
static NSString *package(void) { return [pack(NO) stringByAppendingPathComponent:@"ClientFullBuild0.package"]; }
static void fresh(NSString *root,NSString *name) {
    fixture=[root stringByAppendingPathComponent:name];
    fullRoot=[fixture stringByAppendingPathComponent:@"The Sims 4 Packs"];
    deltaRoot=[fixture stringByAppendingPathComponent:@"Delta"];
    for(NSNumber *flag in @[@NO,@YES]){
        BOOL delta=flag.boolValue;NSString *folder=pack(delta);
        NSString *version=delta?@"[Version]\npackversion=1.129.39.1230\nassetsversion=1.assets.ml-sp85.20\nbaseassetsversion=1.assets.ml-sp85.8\n":
            @"[Version]\npackversion=5.0.170.1020\nassetsversion=1.assets.ml-sp85.8\n";
        writeFile([folder stringByAppendingPathComponent:@"Version.ini"],[version dataUsingEncoding:NSUTF8StringEncoding]);
        writeFile([folder stringByAppendingPathComponent:@"ResourceClient.cfg"],[@"Priority -20\nPackedFile ClientFullBuild*.package\n" dataUsingEncoding:NSUTF8StringEncoding]);
        writeFile([folder stringByAppendingPathComponent:@"ResourceSimulation.cfg"],[@"Priority -20\nPackedFile SimulationFullBuild*.package\n" dataUsingEncoding:NSUTF8StringEncoding]);
        writeFile([folder stringByAppendingPathComponent:delta?@"ClientDeltaBuild0.package":@"ClientFullBuild0.package"],dbpf(NO));
        writeFile([folder stringByAppendingPathComponent:delta?@"SimulationDeltaBuild0.package":@"SimulationFullBuild0.package"],dbpf(YES));
        writeFile([folder stringByAppendingPathComponent:@"Worlds/Areas/place.world"],dbpf(NO));
    }
}
static NSDictionary *discover(BOOL delta,SCDLCVersion *version,SCDLCMeasurement *measurement) {
    int category=open((delta?deltaRoot:fullRoot).fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);
    EXPECT(category>=0,"open category root");
    NSDictionary *tree=sc_port_discover_tree(category,@"SP85",delta,version,measurement);
    close(category);return tree;
}
static BOOL valid(void) { SCDLCVersion version;return discover(NO,&version,NULL)!=nil; }
static void badHeader(NSString *root,NSString *name,void (^change)(NSMutableData *)) {
    fresh(root,name);NSMutableData *bytes=dbpf(NO);change(bytes);writeFile(package(),bytes);
    EXPECT(!valid(),"invalid DBPF structure rejected");[cases addObject:name];
}
int main(int argc,char **argv) { @autoreleasepool {
    EXPECT(argc==2,"fixture root argument");NSString *root=[NSString stringWithUTF8String:argv[1]];
    cases=[NSMutableArray new];
    EXPECT(sc_port_pack_assets_identifier("1.assets.ml-sp85.20","SP85"),"matching ml pack identifier");
    EXPECT(sc_port_pack_assets_identifier("1.assets.beta-sp85.8","SP85"),"matching beta pack identifier");
    EXPECT(sc_port_pack_assets_identifier("1.assets.ml-sp100.0","SP100"),"three-digit syntactic ID supported by helper");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp01.20","SP85"),"wrong pack identifier rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp850.20","SP85"),"longer partial pack identifier rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp8.20","SP85"),"shorter partial pack identifier rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-SP85.20","SP85"),"uppercase metadata identifier rejected");
    EXPECT(sc_port_pack_assets_identifier("1.assets.ML-sp85.20","SP85"),"uppercase branch characters supported");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp85.20","sp85"),"noncanonical native identifier rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp85.","SP85"),"empty revision rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp85.20x","SP85"),"trailing text rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp85.20.1","SP85"),"trailing revision component rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.ml-sp85.20 ","SP85"),"trailing whitespace rejected");
    EXPECT(!sc_port_pack_assets_identifier("2.assets.ml-sp85.20","SP85"),"unknown format revision rejected");
    EXPECT(sc_port_pack_assets_identifier("1.assets.newbranch-sp85.20","SP85"),"future safe branch supported");
    EXPECT(sc_port_pack_assets_identifier("1.assets.release-test_2-sp85.20","SP85"),"safe branch punctuation supported");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.-sp85.20","SP85"),"empty branch rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.release/test-sp85.20","SP85"),"branch slash rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.release.test-sp85.20","SP85"),"branch dot rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.release test-sp85.20","SP85"),"branch space rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.release\\test-sp85.20","SP85"),"branch backslash rejected");
    EXPECT(!sc_port_pack_assets_identifier("1.assets.release@test-sp85.20","SP85"),"branch punctuation rejected");
    char branchVersion[128];memcpy(branchVersion,"1.assets.",9);memset(branchVersion+9,'x',64);strcpy(branchVersion+73,"-sp85.1");
    EXPECT(sc_port_pack_assets_identifier(branchVersion,"SP85"),"64-byte branch accepted");
    memset(branchVersion+9,'x',65);strcpy(branchVersion+74,"-sp85.1");
    EXPECT(!sc_port_pack_assets_identifier(branchVersion,"SP85"),"65-byte branch rejected");
    EXPECT(!sc_port_pack_assets_identifier(NULL,"SP85")&&!sc_port_pack_assets_identifier("1.assets.ml-sp85.20",NULL),"null inputs rejected");
    char oversized[129];memset(oversized,'1',128);oversized[128]=0;
    EXPECT(!sc_port_pack_assets_identifier(oversized,"SP85"),"asset version length bounded");
    [cases addObject:@"asset_version_bound_to_exact_native_pack_id"];
    fresh(root,@"valid-pair");SCDLCVersion f,d;SCDLCMeasurement measured={0};
    NSDictionary *full=discover(NO,&f,&measured),*delta=discover(YES,&d,&measured);
    EXPECT(full&&delta,"complete pair tree discovered");EXPECT(!strcmp(f.pack_version,"5.0.170.1020"),"historical full packversion allowed");
    EXPECT(!strcmp(d.pack_version,"1.129.39.1230")&&!strcmp(f.assets_version,d.base_assets_version),"version fields available for caller pair check");
    EXPECT([full[@"files"] count]==6&&sc_dlc_tree_shape(full,NO)&&sc_dlc_tree_shape(delta,YES),"original tree shape satisfied");
    EXPECT(measured.files_checked==24&&measured.bytes_read<16384,"bounded 96-byte package and metadata reads");
    int category=open(fullRoot.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);SCDLCVersion verify;
    EXPECT(sc_dlc_validate_tree(category,@"SP85",full,&verify,NULL),"original strong validator accepts observed snapshot");
    writeFile([pack(NO) stringByAppendingPathComponent:@"ResourceClient.cfg"],[@"changed metadata\n" dataUsingEncoding:NSUTF8StringEncoding]);
    EXPECT(!sc_dlc_validate_tree(category,@"SP85",full,&verify,NULL),"snapshot detects subsequent metadata changes");close(category);
    [cases addObject:@"complete_pair_roundtrip_historical_version_bounded_reads"];
    badHeader(root,@"wrong-magic",^(NSMutableData *b){((unsigned char *)b.mutableBytes)[0]='X';});
    badHeader(root,@"wrong-major",^(NSMutableData *b){set32(b,4,3);});
    badHeader(root,@"wrong-minor",^(NSMutableData *b){set32(b,8,0);});
    badHeader(root,@"wrong-index-minor",^(NSMutableData *b){set32(b,60,2);});
    badHeader(root,@"truncated-header",^(NSMutableData *b){b.length=95;});
    badHeader(root,@"truncated-index",^(NSMutableData *b){b.length=119;});
    badHeader(root,@"index-offset-overflow",^(NSMutableData *b){set64(b,64,UINT64_MAX);});
    badHeader(root,@"index-in-header",^(NSMutableData *b){set64(b,64,80);});
    badHeader(root,@"index-too-small",^(NSMutableData *b){set32(b,44,3);});
    badHeader(root,@"index-count-too-large",^(NSMutableData *b){set32(b,36,2);});
    badHeader(root,@"empty-index-nonzero-size",^(NSMutableData *b){set32(b,36,0);set64(b,64,0);});
    badHeader(root,@"empty-index-nonzero-offset",^(NSMutableData *b){set32(b,36,0);set32(b,44,0);});
    fresh(root,@"empty-dbpf");writeFile(package(),dbpf(YES));EXPECT(valid(),"valid 96-byte empty package");[cases addObject:@"empty_dbpf_allowed"];
    fresh(root,@"missing-required");removePath([pack(NO) stringByAppendingPathComponent:@"SimulationFullBuild0.package"]);
    EXPECT(!valid(),"missing required file rejected");[cases addObject:@"required_root_file_missing"];
    fresh(root,@"missing-version");removePath([pack(NO) stringByAppendingPathComponent:@"Version.ini"]);EXPECT(!valid(),"missing version rejected");[cases addObject:@"version_file_missing"];
    fresh(root,@"missing-assets");writeFile([pack(NO) stringByAppendingPathComponent:@"Version.ini"],[@"[Version]\npackversion=1.2\n" dataUsingEncoding:NSUTF8StringEncoding]);
    EXPECT(!valid(),"missing assetsversion rejected");[cases addObject:@"version_required_fields"];
    fresh(root,@"duplicate-version");writeFile([pack(NO) stringByAppendingPathComponent:@"Version.ini"],[@"[Version]\npackversion=1\npackversion=2\nassetsversion=3\n" dataUsingEncoding:NSUTF8StringEncoding]);
    EXPECT(!valid(),"duplicate recognized version field rejected");[cases addObject:@"duplicate_version_field"];
    fresh(root,@"missing-delta-base");writeFile([pack(YES) stringByAppendingPathComponent:@"Version.ini"],[@"[Version]\npackversion=1.129.39.1230\nassetsversion=1.assets.ml-sp85.20\n" dataUsingEncoding:NSUTF8StringEncoding]);
    EXPECT(!discover(YES,&d,NULL),"delta requires baseassetsversion");[cases addObject:@"delta_requires_base_assets"];
    fresh(root,@"oversized-metadata");writeFile([pack(NO) stringByAppendingPathComponent:@"ResourceClient.cfg"],[NSMutableData dataWithLength:16385]);
    EXPECT(!valid(),"metadata limit enforced");[cases addObject:@"metadata_size_limit"];
    fresh(root,@"empty-metadata");writeFile([pack(NO) stringByAppendingPathComponent:@"ResourceClient.cfg"],NSData.data);
    EXPECT(!valid(),"empty metadata rejected");[cases addObject:@"empty_metadata_rejected"];
    fresh(root,@"unknown-extension");writeFile([pack(NO) stringByAppendingPathComponent:@"unknown.txt"],[@"unknown" dataUsingEncoding:NSUTF8StringEncoding]);
    EXPECT(!valid(),"unknown file type rejected");[cases addObject:@"unknown_extension_rejected"];
    fresh(root,@"file-symlink");NSString *copy=[fixture stringByAppendingPathComponent:@"copy.package"];writeFile(copy,dbpf(NO));removePath(package());
    EXPECT(symlink(copy.fileSystemRepresentation,package().fileSystemRepresentation)==0,"create fixture symlink");EXPECT(!valid(),"file symlink rejected");[cases addObject:@"file_symlink_rejected"];
    fresh(root,@"directory-symlink");NSString *worlds=[pack(NO) stringByAppendingPathComponent:@"Worlds"],*moved=[fixture stringByAppendingPathComponent:@"MovedWorlds"];
    EXPECT([NSFileManager.defaultManager moveItemAtPath:worlds toPath:moved error:NULL],"move fixture directory");
    EXPECT(symlink(moved.fileSystemRepresentation,worlds.fileSystemRepresentation)==0,"link fixture directory");EXPECT(!valid(),"directory symlink rejected");[cases addObject:@"directory_symlink_rejected"];
    fresh(root,@"pack-symlink");NSString *oldPack=pack(NO);moved=[fixture stringByAppendingPathComponent:@"MovedPack"];
    EXPECT([NSFileManager.defaultManager moveItemAtPath:oldPack toPath:moved error:NULL],"move pack fixture");
    EXPECT(symlink(moved.fileSystemRepresentation,oldPack.fileSystemRepresentation)==0,"link pack fixture");EXPECT(!valid(),"pack symlink rejected");[cases addObject:@"pack_symlink_rejected"];
    fresh(root,@"fifo");removePath(package());EXPECT(mkfifo(package().fileSystemRepresentation,0600)==0,"fixture FIFO");
    EXPECT(!valid(),"FIFO rejected without blocking");[cases addObject:@"fifo_rejected_nonblocking"];
    fresh(root,@"ignored-files");writeFile([pack(NO) stringByAppendingPathComponent:@".DS_Store"],NSData.data);
    writeFile([pack(NO) stringByAppendingPathComponent:@"._metadata"],NSData.data);EXPECT(valid(),"regular Finder metadata ignored");[cases addObject:@"regular_finder_metadata_ignored"];
    fresh(root,@"ignored-symlink");EXPECT(symlink(package().fileSystemRepresentation,[pack(NO) stringByAppendingPathComponent:@"._fake"].fileSystemRepresentation)==0,"metadata-name symlink");
    EXPECT(!valid(),"ignored names must still be regular files");[cases addObject:@"finder_metadata_symlink_rejected"];
    fresh(root,@"depth-eight");writeFile([pack(NO) stringByAppendingPathComponent:@"a/b/c/d/e/f/g/deep.package"],dbpf(YES));
    EXPECT(valid(),"depth eight supported");[cases addObject:@"maximum_depth_accepted"];
    fresh(root,@"depth-nine");writeFile([pack(NO) stringByAppendingPathComponent:@"a/b/c/d/e/f/g/h/deep.package"],dbpf(YES));
    EXPECT(!valid(),"depth nine rejected");[cases addObject:@"excessive_depth_rejected"];
    fresh(root,@"bad-name");writeFile([pack(NO) stringByAppendingPathComponent:@"bad:name.package"],dbpf(YES));EXPECT(!valid(),"unsafe path component rejected");[cases addObject:@"unsafe_relative_path_rejected"];
    fresh(root,@"file-limit");for(unsigned i=0;i<251;++i)writeFile([pack(NO) stringByAppendingPathComponent:[NSString stringWithFormat:@"extra%03u.package",i]],dbpf(YES));
    EXPECT(!valid(),"257 files exceeds bound");[cases addObject:@"file_count_limit"];
    memset(&f,0x55,sizeof f);EXPECT(!sc_port_discover_tree(-1,@"SP85",NO,&f,NULL)&&f.pack_version[0]==0,"invalid root clears version result");
    EXPECT(!sc_port_discover_tree(-1,@"../SP85",NO,&f,NULL),"invalid identifier rejected");
    EXPECT(!sc_port_discover_tree(-1,@"SP85",NO,NULL,NULL),"missing output rejected");[cases addObject:@"invalid_inputs_and_output_clearing"];
    NSData *report=[NSJSONSerialization dataWithJSONObject:@{@"passed":@YES,@"assertions":@(checks),@"cases":cases} options:NSJSONWritingPrettyPrinted error:NULL];
    fwrite(report.bytes,1,report.length,stdout);puts("");return 0;
} }
'''


def main():
    OUTPUT.mkdir(exist_ok=True)
    source = (ROOT / "SimsCompat.m").read_text()
    helpers = source[source.index("#ifndef SC_DLC_CATALOG_H"):source.index("static const char sc_dlc_native_pack_ids[149][6];")]
    helpers = helpers.replace('#include "PortPackDiscovery.h"', '')
    host = OUTPUT / "pack-discovery-host.m"
    host.write_text(HARNESS.replace("/* ACTUAL_HELPERS */", helpers))
    binary = OUTPUT / "pack-discovery-tests"
    command = ["xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-fexceptions", "-Werror", "-Wall", "-Wextra",
               "-Wno-unused-function", "-Wno-unused-variable", "-Wno-deprecated-declarations",
               "-fsanitize=address,undefined", "-framework", "Foundation", "-I", str(ROOT), str(host), "-o", str(binary)]
    build = subprocess.run(command, capture_output=True, text=True)
    (OUTPUT / "pack-discovery-build.log").write_text(build.stdout + build.stderr)
    if build.returncode:
        print(build.stdout + build.stderr)
        return build.returncode
    runs = {}
    for variant in ("native", "masked"):
        environment = os.environ.copy()
        environment.pop("PORT_TEST_ZERO_NAMED_TIMES", None)
        if variant == "masked": environment["PORT_TEST_ZERO_NAMED_TIMES"] = "1"
        with tempfile.TemporaryDirectory(prefix=f"port-pack-discovery-{variant}-") as temporary:
            run = subprocess.run([str(binary), temporary], capture_output=True, text=True, timeout=60, env=environment)
        (OUTPUT / f"pack-discovery-output-{variant}.log").write_text(run.stdout + run.stderr)
        if run.returncode:
            print(f"{variant}: {run.stdout}{run.stderr}")
            return run.returncode
        runs[variant] = json.loads(run.stdout)
    report = runs["native"]
    report.update(header_sha256=hashlib.sha256((ROOT / "PortPackDiscovery.h").read_bytes()).hexdigest(),
                  helper_source_sha256=hashlib.sha256(helpers.encode()).hexdigest(),
                  sanitizers=["address", "undefined"], fixture_only=True, game_or_device_launched=False,
                  named_stat_variants={key:{"passed":value["passed"],"assertions":value["assertions"]} for key,value in runs.items()},
                  package_body_hashed=False)
    (OUTPUT / "pack-discovery-report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
