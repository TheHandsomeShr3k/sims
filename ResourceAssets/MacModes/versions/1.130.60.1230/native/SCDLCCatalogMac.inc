// Adapted only for native macOS bundle/sibling layout.
#import <CommonCrypto/CommonDigest.h>
#include <stdatomic.h>
#include <dirent.h>
#include "SCDLCCatalog.h"
#include "SCDLCPathCore.h"
#include "SCDLCManifest.h"
#include "SCProfileNameValidation.inc"

typedef struct {SCDLCCatalogEntry entries[SC_DLC_PACK_LIMIT];size_t count,invalid,delta_only;uint64_t bytes_read,files_checked;bool roots_absent;} SCDLCMeasurement;
static char sc_dlc_source_root[PATH_MAX],sc_dlc_full_root[PATH_MAX],sc_dlc_documents[PATH_MAX],sc_dlc_bundle[PATH_MAX];
static _Atomic(bool) sc_dlc_paths_ready;
static _Atomic(unsigned) sc_dlc_catalog_state; // 0 unmeasured,1 measuring,2 immutable ready,3 failed closed.
static SCDLCMeasurement sc_dlc_measured;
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
// Bundle and user-selected native paths may contain UTF-8. Pack-relative names
// still use the narrower manifest grammar in SCDLCPathCore.h.
static int sc_dlc_open_native_directory(const char *absolute) {
    if(!absolute||absolute[0]!='/'||strnlen(absolute,PATH_MAX)>=PATH_MAX){errno=EINVAL;return -1;}
    int parent=open("/",O_RDONLY|O_DIRECTORY|O_CLOEXEC);if(parent<0)return -1;
    if(!absolute[1])return parent;
    char path[PATH_MAX];strlcpy(path,absolute+1,sizeof(path));char *part=path;
    for(;;){
        char *slash=strchr(part,'/');if(slash)*slash=0;size_t n=strlen(part);
        BOOL valid=n&&n<=NAME_MAX&&strcmp(part,".")&&strcmp(part,"..");
        for(size_t i=0;valid&&i<n;i++){unsigned char c=(unsigned char)part[i];if(c<32||c==127||c=='\\')valid=NO;}
        if(!valid){close(parent);errno=EINVAL;return -1;}
        int next=openat(parent,part,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC),error=errno;close(parent);errno=error;
        if(next<0)return -1;if(!slash)return next;parent=next;part=slash+1;
    }
}
static BOOL sc_dlc_mode_configuration(int bundle,int documents) {
    const char *relative="Contents/Resources/SimsMacMode.json";
    int fd=sc_dlc_open_child(bundle,relative,false);if(fd<0)return errno==ENOENT;
    struct stat before,after,named;BOOL valid=fstat(fd,&before)==0&&before.st_size>0&&before.st_size<=SC_DLC_META_LIMIT;
    NSMutableData *data=valid?[NSMutableData dataWithLength:(size_t)before.st_size]:nil;size_t got=0;
    while(valid&&got<data.length){ssize_t n=pread(fd,(char *)data.mutableBytes+got,data.length-got,(off_t)got);if(n<0&&errno==EINTR)continue;if(n<=0){valid=NO;break;}got+=(size_t)n;}
    valid=valid&&fstat(fd,&after)==0&&sc_dlc_same_stat(&before,&after);close(fd);
    int namedFD=sc_dlc_open_child(bundle,relative,false);
    valid=valid&&namedFD>=0&&fstat(namedFD,&named)==0&&sc_dlc_same_stat(&after,&named);if(namedFD>=0)close(namedFD);
    if(!valid)return NO;
    id object=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if(![object isKindOfClass:NSDictionary.class])return NO;NSDictionary *marker=object;uint64_t schema=0;
    NSSet *keys=[NSSet setWithArray:@[@"schema",@"mode",@"version",@"runtime_verified",@"original_main_sha256",@"packs_root",@"display_name"]];
    for(id key in marker)if(![keys containsObject:key])return NO;
    if(!sc_dlc_uint(marker[@"schema"],&schema)||schema!=1||!sc_dlc_string(marker[@"mode"])||![@[@"offline-local",@"online-local"] containsObject:marker[@"mode"]]||!sc_dlc_string(marker[@"version"])||![marker[@"version"] length]||!sc_dlc_sha_string(marker[@"original_main_sha256"])||![marker[@"runtime_verified"] isKindOfClass:NSNumber.class]||CFGetTypeID((__bridge CFTypeRef)marker[@"runtime_verified"])!=CFBooleanGetTypeID())return NO;
    id displayName=marker[@"display_name"];
    if(displayName && (![marker[@"mode"] isEqualToString:@"offline-local"] || !sm_profile_valid_name(displayName)))return NO;
    id configured=marker[@"packs_root"];if(!configured)return YES;
    if(!sc_dlc_string(configured))return NO;
    char parent[PATH_MAX];if(documents<0||fcntl(documents,F_GETPATH,parent))return NO;
    NSString *expected=[[NSFileManager.defaultManager stringWithFileSystemRepresentation:parent length:strlen(parent)] stringByAppendingPathComponent:@"The Sims 4 Packs"];
    // The native game still mounts its standard sibling directory. Until a
    // verified native routing mechanism exists, a different root fails closed.
    if(![configured isEqualToString:expected])return NO;
    int root=sc_dlc_open_native_directory([configured fileSystemRepresentation]);int error=errno;if(root>=0)close(root);
    return root>=0||error==ENOENT;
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
        if(!name||fstatat(directory,entry->d_name,&st,AT_SYMLINK_NOFOLLOW)){valid=NO;break;}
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
    struct stat before,after,pathAfter;BOOL valid=fstat(packFD,&before)==0;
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
    seen=0;found=0;valid=valid&&hasVersion&&sc_dlc_inventory(packFD,paths,directories,@"",&seen,&found)&&found==paths.count+directories.count&&fstat(packFD,&after)==0&&sc_dlc_same_stat(&before,&after)&&fstatat(root,pack.UTF8String,&pathAfter,AT_SYMLINK_NOFOLLOW)==0&&sc_dlc_same_stat(&after,&pathAfter);
    close(packFD);return valid;
}
static bool sc_dlc_measure(NSData *manifest,const char *expectedHash,int documents,int bundle,SCDLCMeasurement *result) {
    memset(result,0,sizeof(*result));
    if(!sc_dlc_mode_configuration(bundle,documents))return false;
    if(!manifest || !manifest.length || manifest.length>4*1024*1024 || !expectedHash || strcmp(sc_dlc_digest(manifest).UTF8String,expectedHash))return false;
    id object=[NSJSONSerialization JSONObjectWithData:manifest options:0 error:NULL];
    if(![object isKindOfClass:NSDictionary.class]||[object count]!=5)return false;
    NSDictionary *m=object;uint64_t schema=0;
    if(!sc_dlc_uint(m[@"schema_version"],&schema)||schema!=1||![m[@"content_only"] isKindOfClass:NSNumber.class]||CFGetTypeID((__bridge CFTypeRef)m[@"content_only"])!=CFBooleanGetTypeID()||![m[@"content_only"] boolValue]||!sc_dlc_string(m[@"base_game_version"])||!sc_dlc_sha_string(m[@"base_default_ini_sha256"]))return false;
    NSArray *packs=m[@"packs"];if(![packs isKindOfClass:NSArray.class]||packs.count>SC_DLC_PACK_LIMIT)return false;
    NSMutableSet *ids=[NSMutableSet new],*enums=[NSMutableSet new];
    for(id object in packs){
        if(![object isKindOfClass:NSDictionary.class]||[object count]!=4)return false;NSDictionary *pack=object;uint64_t value=0;id name=pack[@"id"];
        if(!sc_dlc_string(name)||!sc_dlc_pack_id([name UTF8String])||[ids containsObject:name]||!sc_dlc_uint(pack[@"enum"],&value)||!value||value>UINT32_MAX||[enums containsObject:pack[@"enum"]])return false;
        [ids addObject:name];[enums addObject:pack[@"enum"]];
        for(NSString *tree in @[@"full",@"delta"])if(pack[tree]!=NSNull.null && !sc_dlc_tree_shape(pack[tree],[tree isEqual:@"delta"]))return false;
        if(pack[@"full"]==NSNull.null && pack[@"delta"]==NSNull.null)return false;
    }
    // Validate the signed base metadata before comparing DLC delta revisions.
    int baseFD=sc_dlc_open_child(bundle,"Contents/Resources/Default.ini",false);struct stat baseStat;
    BOOL baseOK=baseFD>=0 && fstat(baseFD,&baseStat)==0 && baseStat.st_size>0 && baseStat.st_size<=SC_DLC_META_LIMIT;if(baseFD>=0)close(baseFD);if(!baseOK)return false;
    NSData *base=sc_dlc_read_at(bundle,"Contents/Resources/Default.ini",(uint64_t)baseStat.st_size,(size_t)baseStat.st_size,result);SCDLCVersion baseVersion;
    if(!base || ![sc_dlc_digest(base) isEqual:m[@"base_default_ini_sha256"]] || !sc_dlc_parse_version(base.bytes,base.length,&baseVersion) || strcmp(baseVersion.game_version,[m[@"base_game_version"] UTF8String]))return false;
    int full=sc_dlc_open_child(documents,"The Sims 4 Packs",true),fullError=errno;
    int delta=sc_dlc_open_child(bundle,"Contents/Delta",true),deltaError=errno;
    struct stat fullBefore,deltaBefore;BOOL rootsStable=(full<0||fstat(full,&fullBefore)==0)&&(delta<0||fstat(delta,&deltaBefore)==0);
    if(full<0 && fullError==ENOENT && delta<0 && deltaError==ENOENT){result->roots_absent=true;return true;}
    for(NSDictionary *pack in packs){
        if(pack[@"full"]==NSNull.null){result->delta_only++;continue;}
        SCDLCVersion f={0},d={0};BOOL valid=sc_dlc_validate_tree(full,pack[@"id"],pack[@"full"],&f,result);
        BOOL hasDelta=pack[@"delta"]!=NSNull.null;
        if(valid && hasDelta)valid=sc_dlc_validate_tree(delta,pack[@"id"],pack[@"delta"],&d,result) && !strcmp(f.assets_version,d.base_assets_version) && !strcmp(d.pack_version,baseVersion.game_version);
        if(!valid){result->invalid++;continue;}
        SCDLCCatalogEntry *entry=&result->entries[result->count++];strlcpy(entry->pack_id,[pack[@"id"] UTF8String],sizeof(entry->pack_id));entry->pack_enum=[pack[@"enum"] unsignedIntValue];
        entry->full_valid=true;entry->delta_valid=hasDelta;strlcpy(entry->full_assets_version,f.assets_version,sizeof(entry->full_assets_version));strlcpy(entry->delta_assets_version,d.assets_version,sizeof(entry->delta_assets_version));
    }
    struct stat current;
    rootsStable=rootsStable&&(full<0||(fstatat(documents,"The Sims 4 Packs",&current,AT_SYMLINK_NOFOLLOW)==0&&sc_dlc_same_stat(&fullBefore,&current)))&&(delta<0||(fstatat(bundle,"Contents/Delta",&current,AT_SYMLINK_NOFOLLOW)==0&&sc_dlc_same_stat(&deltaBefore,&current)));
    if(full>=0)close(full);if(delta>=0)close(delta);return rootsStable;
}
static bool sc_dlc_setup_paths_for_bundle(NSString *bundle) {
    atomic_store_explicit(&sc_dlc_paths_ready,false,memory_order_release);
    NSString *documents=bundle.stringByDeletingLastPathComponent;
    const char *b=bundle.fileSystemRepresentation,*d=documents.fileSystemRepresentation;
    if(!b||!d||!sc_dlc_native_prefix(b,sc_dlc_source_root,sizeof(sc_dlc_source_root))||strlen(b)>=sizeof(sc_dlc_bundle)||strlen(d)>=sizeof(sc_dlc_documents))return false;
    int app=sc_dlc_open_native_directory(b),docs=sc_dlc_open_native_directory(d);
    BOOL valid=app>=0&&docs>=0&&sc_dlc_mode_configuration(app,docs);if(app>=0)close(app);if(docs>=0)close(docs);if(!valid)return false;
    strlcpy(sc_dlc_bundle,b,sizeof(sc_dlc_bundle));strlcpy(sc_dlc_documents,d,sizeof(sc_dlc_documents));
    int n=snprintf(sc_dlc_full_root,sizeof(sc_dlc_full_root),"%s/The Sims 4 Packs",d);if(n<=0||(size_t)n>=sizeof(sc_dlc_full_root))return false;
    atomic_store_explicit(&sc_dlc_paths_ready,true,memory_order_release);
    return true;
}
static void sc_dlc_setup_paths(void) {
    CFURLRef url=CFBundleCopyBundleURL(CFBundleGetMainBundle());if(!url)return;
    CFStringRef path=CFURLCopyFileSystemPath(url,kCFURLPOSIXPathStyle);CFRelease(url);if(!path)return;
    sc_dlc_setup_paths_for_bundle(CFBridgingRelease(path));
}
static bool sc_dlc_catalog_prepare(void) {
    unsigned state=atomic_load_explicit(&sc_dlc_catalog_state,memory_order_acquire);if(state==2)return true;if(state)return false;
    if(!atomic_load_explicit(&sc_dlc_paths_ready,memory_order_acquire))return false;
    unsigned expected=0;if(!atomic_compare_exchange_strong(&sc_dlc_catalog_state,&expected,1))return expected==2;
    BOOL valid=NO;
    @autoreleasepool {
        int bundle=sc_dlc_open_native_directory(sc_dlc_bundle),docs=sc_dlc_open_native_directory(sc_dlc_documents);
        int manifestFD=sc_dlc_open_child(bundle,"Contents/Resources/SimsPackManifest.json",false);struct stat st;
        if(bundle>=0&&docs>=0&&manifestFD>=0&&fstat(manifestFD,&st)==0&&st.st_size>0&&st.st_size<=4*1024*1024){
            size_t n=(size_t)st.st_size;NSMutableData *data=[NSMutableData dataWithLength:n];size_t got=0;
            while(got<n){ssize_t k=pread(manifestFD,(char *)data.mutableBytes+got,n-got,(off_t)got);if(k<0&&errno==EINTR)continue;if(k<=0)break;got+=(size_t)k;}
            if(got==n)valid=sc_dlc_measure(data,SC_DLC_EXPECTED_MANIFEST_SHA256,docs,bundle,&sc_dlc_measured);
        }
        if(manifestFD>=0)close(manifestFD);if(bundle>=0)close(bundle);if(docs>=0)close(docs);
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
