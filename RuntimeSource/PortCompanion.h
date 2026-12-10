// Bounded settings and staged save imports, before the native game starts.
#ifndef SC_PORT_COMPANION_H
#define SC_PORT_COMPANION_H
#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>
#include <math.h>
#include "PortUIScale.h"

static NSDictionary *sc_boba_preferences;
static double sc_boba_number(NSString *key, double fallback) {
    NSNumber *number=sc_boba_preferences[key]; return number ? number.doubleValue : fallback;
}
static BOOL sc_boba_safe_path(NSString *path) {
    if(![path isKindOfClass:NSString.class] || !path.length || [path hasPrefix:@"/"] || [path containsString:@"\\"] || [path rangeOfString:[NSString stringWithFormat:@"%C",(unichar)0]].location!=NSNotFound)return NO;
    for(NSString *part in [path componentsSeparatedByString:@"/"])
        if(!part.length || [part isEqual:@"."] || [part isEqual:@".."])return NO;
    return YES;
}
static BOOL sc_boba_directory(NSString *path, BOOL create) {
    NSString *current=@"/";
    for(NSString *part in path.pathComponents){
        if([part isEqual:@"/"])continue;
        current=[current stringByAppendingPathComponent:part];struct stat st;
        if(lstat(current.fileSystemRepresentation,&st)==0){if(!S_ISDIR(st.st_mode))return NO;}
        else if(errno!=ENOENT || !create || mkdir(current.fileSystemRepresentation,0700)!=0)return NO;
    }
    return YES;
}
static NSString *sc_boba_hash(NSString *path) {
    int fd=open(path.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW|O_NONBLOCK); if(fd<0)return nil;
    struct stat st; if(fstat(fd,&st) || !S_ISREG(st.st_mode) || st.st_nlink!=1){close(fd);return nil;}
    CC_SHA256_CTX hash;CC_SHA256_Init(&hash);unsigned char buffer[65536],digest[CC_SHA256_DIGEST_LENGTH];
    for(;;){ssize_t n=read(fd,buffer,sizeof buffer);if(n<0 && errno==EINTR)continue;if(n<0){close(fd);return nil;}if(!n)break;CC_SHA256_Update(&hash,buffer,(CC_LONG)n);}
    struct stat after;BOOL same=fstat(fd,&after)==0 && after.st_size==st.st_size && after.st_mtimespec.tv_sec==st.st_mtimespec.tv_sec && after.st_mtimespec.tv_nsec==st.st_mtimespec.tv_nsec;
    close(fd);if(!same)return nil;CC_SHA256_Final(digest,&hash);
    NSMutableString *result=[NSMutableString string];for(int i=0;i<CC_SHA256_DIGEST_LENGTH;i++)[result appendFormat:@"%02x",digest[i]];return result;
}
static NSArray *sc_boba_inventory(NSString *root) {
    struct stat rootStat;
    if(lstat(root.fileSystemRepresentation,&rootStat)!=0)return errno==ENOENT ? @[] : nil;
    if(!sc_boba_directory(root,NO))return nil;
    __block BOOL failed=NO;NSMutableArray *records=[NSMutableArray array];
    NSDirectoryEnumerator *iterator=[NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:root] includingPropertiesForKeys:nil options:0 errorHandler:^BOOL(NSURL *url,NSError *error){failed=YES;return NO;}];
    if(!iterator)return nil;
    for(NSURL *url in iterator){
        struct stat st;if(lstat(url.fileSystemRepresentation,&st)!=0)return nil;
        if(S_ISDIR(st.st_mode))continue;
        if(!S_ISREG(st.st_mode) || st.st_nlink!=1 || records.count>=10000)return nil;
        NSString *name=[url.path substringFromIndex:root.length+1],*hash=sc_boba_hash(url.path);
        if(!hash || !sc_boba_safe_path(name))return nil;
        [records addObject:@{@"path":name,@"bytes":@(st.st_size),@"modified":@(st.st_mtimespec.tv_sec+st.st_mtimespec.tv_nsec/1e9),@"sha256":hash}];
    }
    return failed ? nil : records;
}
static NSDictionary *sc_boba_content(NSArray *records) {
    if(![records isKindOfClass:NSArray.class] || records.count>10000)return nil;
    NSMutableDictionary *result=[NSMutableDictionary dictionary];
    for(id raw in records){
        if(![raw isKindOfClass:NSDictionary.class])return nil;
        NSString *path=raw[@"path"],*hash=raw[@"sha256"];NSNumber *bytes=raw[@"bytes"];
        if(!sc_boba_safe_path(path) || ![hash isKindOfClass:NSString.class] || hash.length!=64 || ![bytes isKindOfClass:NSNumber.class] || bytes.longLongValue<0 || result[path])return nil;
        if([hash rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location!=NSNotFound)return nil;
        result[path]=@[bytes,hash];
    }
    return result;
}
static NSDictionary *sc_boba_json(NSString *path, NSUInteger limit) {
    struct stat st;if(lstat(path.fileSystemRepresentation,&st)!=0 || !S_ISREG(st.st_mode) || st.st_nlink!=1 || st.st_size<0 || (uint64_t)st.st_size>limit)return nil;
    NSData *data=[NSData dataWithContentsOfFile:path];id value=data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value:nil;
}
static BOOL sc_boba_write(NSDictionary *value, NSString *path) {
    NSData *data=[NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
    return data && [data writeToFile:path options:NSDataWritingAtomic error:nil];
}
static NSDictionary *sc_boba_valid_preferences(NSDictionary *value) {
    if(![value[@"revision"] isKindOfClass:NSString.class] || ![value[@"displayRevision"] isKindOfClass:NSString.class])return nil;
    if(![value[@"schema"] isEqual:@1] || ![[NSUUID alloc]initWithUUIDString:value[@"revision"]] || ![[NSUUID alloc]initWithUUIDString:value[@"displayRevision"]])return nil;
    for(NSString *key in @[@"phoneSize",@"padSize",@"sensitivity",@"zoom",@"rotation",@"holdSeconds",@"rightClick"]){
        if(![value[key] isKindOfClass:NSNumber.class])return nil;
        double n=[value[key] doubleValue];if(!isfinite(n))return nil;
        if([key isEqual:@"phoneSize"] || [key isEqual:@"padSize"]){if(n!=0 && (n<0.75 || n>1.2))return nil;}
        else if([key isEqual:@"holdSeconds"]){if(n<0.3 || n>1.5)return nil;}
        else if([key isEqual:@"rightClick"]){if(n!=0 && n!=1)return nil;}
        else if(n<0.25 || n>3)return nil;
    }
    return value;
}
static NSString *sc_boba_settings(NSString *home, NSString *bundle, unsigned width, unsigned height, BOOL pad) {
    NSString *docs=[home stringByAppendingPathComponent:@"Documents"],*local=[docs stringByAppendingPathComponent:@"BobaSettings.json"];
    NSString *path=[NSFileManager.defaultManager fileExistsAtPath:local] ? local : [bundle stringByAppendingPathComponent:@"BobaSettings.json"];
    if(![NSFileManager.defaultManager fileExistsAtPath:path])return @"none";
    NSDictionary *config=sc_boba_valid_preferences(sc_boba_json(path,16384));if(!config)return @"settings-invalid";
    sc_boba_preferences=config;
    // Untouched defaults use the existing automatic migration, which preserves
    // manual in-game values. Only an explicit selection/reset requests a force.
    if([config[@"displayRevision"] isEqual:@"00000000-0000-0000-0000-000000000000"] &&
       [config[@"phoneSize"] doubleValue]==0 && [config[@"padSize"] doubleValue]==0)return @"settings-display-default";
    NSString *marker=[docs stringByAppendingPathComponent:@"BobaSettingsApplied.json"];
    if([sc_boba_json(marker,16384)[@"displayRevision"] isEqual:config[@"displayRevision"]])return @"settings-current";
    unsigned automatic=sc_ui_target(width,height);if(!automatic)return @"settings-size-invalid";
    double factor=[config[pad ? @"padSize":@"phoneSize"] doubleValue];if(factor==0)factor=1;
    unsigned target=(unsigned)ceil(automatic/factor);
    NSString *options=[docs stringByAppendingPathComponent:@"Electronic Arts/The Sims 4/Options.ini"];
    NSString *backup=[docs stringByAppendingPathComponent:[@"BobaSettingsBackup-" stringByAppendingString:config[@"displayRevision"]]];
    struct stat st;
    if(lstat(options.fileSystemRepresentation,&st)==0){
        if(!S_ISREG(st.st_mode) || st.st_nlink!=1 || !sc_boba_directory(options.stringByDeletingLastPathComponent,NO))return @"settings-options-invalid";
        if(![NSFileManager.defaultManager fileExistsAtPath:backup] && ![NSFileManager.defaultManager copyItemAtPath:options toPath:backup error:nil])return @"settings-backup-failed";
    }
    SCUIScaleResult changed=sc_port_ui_scale_prepare_config(home.fileSystemRepresentation,width,height,target,true);
    if(changed==SC_UI_ERROR)return @"settings-options-invalid";
    return sc_boba_write(@{@"displayRevision":config[@"displayRevision"]},marker) ? @"settings-applied":@"settings-receipt-failed";
}
static NSString *sc_boba_import(NSString *home, NSString **transferID) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSString *docs=[home stringByAppendingPathComponent:@"Documents"],*inbox=[docs stringByAppendingPathComponent:@"BobaTransfers"];
    NSString *ready=[inbox stringByAppendingPathComponent:@"ready.json"];
    if(![fm fileExistsAtPath:ready])return @"none";
    if(!sc_boba_directory(inbox,NO))return @"import-path-invalid";
    NSDictionary *manifest=sc_boba_json(ready,8*1024*1024);
    NSString *identifier=manifest[@"id"];
    if(![manifest[@"schema"] isEqual:@1] || ![identifier isKindOfClass:NSString.class] || ![[NSUUID alloc]initWithUUIDString:identifier])return @"import-manifest-invalid";
    *transferID=identifier;
    NSDictionary *expected=sc_boba_content(manifest[@"expected"]),*incoming=sc_boba_content(manifest[@"incoming"]);
    if(!expected || !incoming || !incoming.count)return @"import-manifest-invalid";
    for(NSString *path in incoming){
        NSRegularExpression *pattern=[NSRegularExpression regularExpressionWithPattern:@"^Slot_[0-9a-fA-F]{8}\\.save(?:\\.ver[0-9]+)?$" options:0 error:nil];
        if([pattern numberOfMatchesInString:path options:0 range:NSMakeRange(0,path.length)]!=1)return @"import-slot-invalid";
    }
    NSString *source=[[inbox stringByAppendingPathComponent:identifier] stringByAppendingPathComponent:@"saves"];
    if(![incoming isEqual:sc_boba_content(sc_boba_inventory(source))])return @"import-incomplete";
    NSString *target=[docs stringByAppendingPathComponent:@"Electronic Arts/The Sims 4/saves"];
    NSString *backups=[docs stringByAppendingPathComponent:@"BobaBackups"],*stage=[backups stringByAppendingPathComponent:identifier];
    NSMutableDictionary *merged=[expected mutableCopy];[merged addEntriesFromDictionary:incoming];
    NSDictionary *current=sc_boba_content(sc_boba_inventory(target));
    // Recover a commit interrupted before its receipt was written.
    if([merged isEqual:current] && [expected isEqual:sc_boba_content(sc_boba_inventory(stage))]){
        [fm removeItemAtPath:ready error:nil];return @"applied";
    }
    if(![expected isEqual:current])return @"import-conflict-refresh-preview";
    if(!sc_boba_directory(backups,YES) || !sc_boba_directory(target.stringByDeletingLastPathComponent,YES))return @"import-backup-failed";
    if([fm fileExistsAtPath:stage])return @"import-stage-exists";
    if([fm fileExistsAtPath:target]){if(![fm copyItemAtPath:target toPath:stage error:nil])return @"import-backup-failed";}
    else if(!sc_boba_directory(stage,YES))return @"import-backup-failed";
    for(NSString *name in incoming){
        NSString *destination=[stage stringByAppendingPathComponent:name];
        if([fm fileExistsAtPath:destination] && ![fm removeItemAtPath:destination error:nil])return @"import-prepare-failed";
        if(![fm copyItemAtPath:[source stringByAppendingPathComponent:name] toPath:destination error:nil])return @"import-prepare-failed";
    }
    if(![merged isEqual:sc_boba_content(sc_boba_inventory(stage))] || ![expected isEqual:sc_boba_content(sc_boba_inventory(target))])return @"import-validation-failed";
    if([fm fileExistsAtPath:target]){
        if(renameatx_np(AT_FDCWD,stage.fileSystemRepresentation,AT_FDCWD,target.fileSystemRepresentation,RENAME_SWAP)!=0)return @"import-commit-failed";
    }else{
        if(rename(stage.fileSystemRepresentation,target.fileSystemRepresentation)!=0)return @"import-commit-failed";
        (void)sc_boba_directory(stage,YES); // Empty original is a valid backup.
    }
    [fm removeItemAtPath:ready error:nil];
    [fm removeItemAtPath:[inbox stringByAppendingPathComponent:identifier] error:nil];
    return @"applied";
}
static void sc_boba_prepare(NSString *home, NSString *bundle, unsigned width, unsigned height, BOOL pad, NSString *runtime) {
    NSString *docs=[home stringByAppendingPathComponent:@"Documents"];
    if(!sc_boba_directory(docs,NO))return;
    NSString *settings=sc_boba_settings(home,bundle,width,height,pad),*identifier=nil;
    NSString *outcome=sc_boba_import(home,&identifier),*receipt=[docs stringByAppendingPathComponent:@"BobaDevice.json"];
    NSDictionary *old=sc_boba_json(receipt,16384);
    NSMutableDictionary *value=[@{@"runtime":runtime,@"date":@(NSDate.date.timeIntervalSince1970),@"freeBytes":[NSFileManager.defaultManager attributesOfFileSystemForPath:home error:nil][NSFileSystemFreeSize] ?: @0,@"settings":settings} mutableCopy];
    if([outcome isEqual:@"none"] && old[@"transferID"]){value[@"transferID"]=old[@"transferID"];value[@"outcome"]=old[@"outcome"] ?: @"none";value[@"transferDate"]=old[@"transferDate"] ?: old[@"date"];}
    else {value[@"outcome"]=outcome;if(identifier){value[@"transferID"]=identifier;value[@"transferDate"]=@(NSDate.date.timeIntervalSince1970);}}
    (void)sc_boba_write(value,receipt);
}
#endif
