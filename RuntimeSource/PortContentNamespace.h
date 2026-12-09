// Private, generated native-game namespace. Imported content is always measured
// through its original NOFOLLOW descriptors; these links are only for game I/O.
#ifndef PORT_CONTENT_NAMESPACE_H
#define PORT_CONTENT_NAMESPACE_H
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *sc_port_namespace_hash(NSData *data) {
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    if(data.length>UINT32_MAX)return nil;
    CC_SHA256(data.bytes,(CC_LONG)data.length,hash);
    char text[65];for(size_t i=0;i<sizeof hash;i++)snprintf(text+i*2,3,"%02x",hash[i]);
    return [NSString stringWithUTF8String:text];
}
static BOOL sc_port_namespace_record(int directory,const char *name,NSData *expected,BOOL create) {
    int fd=openat(directory,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC);
    if(fd<0&&errno==ENOENT&&create){
        fd=openat(directory,name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
        if(fd<0)return NO;
        size_t sent=0;BOOL ok=YES;
        while(sent<expected.length){ssize_t n=write(fd,(const char *)expected.bytes+sent,expected.length-sent);
            if(n<0&&errno==EINTR)continue;if(n<=0){ok=NO;break;}sent+=(size_t)n;}
        ok=fsync(fd)==0&&ok;close(fd);if(!ok)return NO;
        fd=openat(directory,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC);
    }
    if(fd<0)return NO;
    struct stat a,b,named;BOOL ok=fstat(fd,&a)==0&&S_ISREG(a.st_mode)&&a.st_nlink==1&&a.st_size==(off_t)expected.length;
    NSMutableData *read=[NSMutableData dataWithLength:expected.length];size_t got=0;
    while(ok&&got<read.length){ssize_t n=pread(fd,(char *)read.mutableBytes+got,read.length-got,(off_t)got);
        if(n<0&&errno==EINTR)continue;if(n<=0){ok=NO;break;}got+=(size_t)n;}
    ok=ok&&[read isEqual:expected]&&fstat(fd,&b)==0&&a.st_dev==b.st_dev&&a.st_ino==b.st_ino&&a.st_size==b.st_size&&
        a.st_mtimespec.tv_sec==b.st_mtimespec.tv_sec&&a.st_mtimespec.tv_nsec==b.st_mtimespec.tv_nsec&&
        a.st_ctimespec.tv_sec==b.st_ctimespec.tv_sec&&a.st_ctimespec.tv_nsec==b.st_ctimespec.tv_nsec&&
        fstatat(directory,name,&named,AT_SYMLINK_NOFOLLOW)==0&&S_ISREG(named.st_mode)&&named.st_nlink==1&&
        named.st_dev==b.st_dev&&named.st_ino==b.st_ino;
    close(fd);return ok;
}
static int sc_port_namespace_directory(int parent,const char *name,BOOL *created) {
    *created=NO;
    if(mkdirat(parent,name,0700)==0)*created=YES;else if(errno!=EEXIST)return -1;
    int fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if(fd>=0&&!sc_port_same_directory(fd,parent,name)){close(fd);return -1;}
    return fd;
}
static int sc_port_namespace_staging(int parent,char name[96]) {
    for(unsigned attempt=0;attempt<8;attempt++){
        snprintf(name,96,".PortToIos-stage-%ld-%08x",(long)getpid(),arc4random());
        if(mkdirat(parent,name,0700)==0){
            int fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
            if(fd>=0&&!sc_port_same_directory(fd,parent,name)){close(fd);return -1;}
            return fd;
        }
        if(errno!=EEXIST)return -1;
    }
    return -1;
}
static int sc_port_namespace_owner(int documents) {
    NSData *record=[@"PortToIos generated content namespace v1\n" dataUsingEncoding:NSUTF8StringEncoding];
    int owner=openat(documents,".PortToIosContent",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if(owner<0&&errno==ENOENT){
        char temporary[96];int stage=sc_port_namespace_staging(documents,temporary);if(stage<0)return -1;
        BOOL prepared=sc_port_namespace_record(stage,"owner",record,YES)&&fsync(stage)==0;
        if(prepared&&sc_port_same_directory(stage,documents,temporary)){
            if(renameatx_np(documents,temporary,documents,".PortToIosContent",RENAME_EXCL)&&errno!=EEXIST)prepared=NO;
        }else prepared=NO;
        close(stage);if(!prepared||fsync(documents))return -1;
        owner=openat(documents,".PortToIosContent",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    }
    if(owner>=0&&(!sc_port_namespace_record(owner,"owner",record,NO)||
       !sc_port_same_directory(owner,documents,".PortToIosContent"))){close(owner);return -1;}
    return owner;
}
static BOOL sc_port_namespace_names(int fd,NSSet<NSString *> *expected) {
    int copy=dup(fd);if(copy<0)return NO;DIR *dir=fdopendir(copy);if(!dir){close(copy);return NO;}
    rewinddir(dir);NSMutableSet *found=[NSMutableSet new];BOOL ok=YES;
    for(;;){errno=0;struct dirent *entry=readdir(dir);if(!entry){if(errno)ok=NO;break;}
        if(!strcmp(entry->d_name,".")||!strcmp(entry->d_name,".."))continue;
        NSString *name=[NSString stringWithUTF8String:entry->d_name];if(!name){ok=NO;break;}[found addObject:name];}
    closedir(dir);return ok&&[found isEqual:expected];
}
// Every source has already passed immutable-manifest validation. Reopen each
// complete root without following links and include identity in the generation.
// No existing file/directory/link is removed or overwritten, even on failure.
static BOOL sc_port_namespace_build(int documents,NSString *documentsPath,
                                    NSArray<NSDictionary *> *sources,NSString **result) {
    if(!result||sources.count>160||!sc_port_absolute_root(documentsPath.fileSystemRepresentation))return NO;
    NSMutableArray *pins=[NSMutableArray new],*records=[NSMutableArray new];
    NSMutableSet *ids=[NSMutableSet new];BOOL ok=NO,created=NO;int owner=-1,generation=-1,full=-1,delta=-1;
    @try {
        for(NSDictionary *item in sources){
            NSString *identifier=item[@"id"],*root=item[@"root"];
            if(![identifier isKindOfClass:NSString.class]||!sc_dlc_pack_id(identifier.UTF8String)||[ids containsObject:identifier]||
               ![root isKindOfClass:NSString.class]||!sc_port_absolute_root(root.fileSystemRepresentation))return NO;
            [ids addObject:identifier];
            int rootFD=open(root.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
            if(rootFD<0)return NO;
            @try {
                for(NSString *kind in ([item[@"delta"] boolValue]?@[@"The Sims 4 Packs",@"Delta"]:@[@"The Sims 4 Packs"])){
                    NSString *relative=[kind stringByAppendingPathComponent:identifier];
                    int target=sc_dlc_open_child(rootFD,relative.UTF8String,true);struct stat st;
                    if(target<0)return NO;
                    if(fstat(target,&st)){close(target);return NO;}
                    NSString *path=[root stringByAppendingPathComponent:relative];
                    [pins addObject:@{@"fd":@(target),@"path":path}];
                    [records addObject:@{@"kind":kind,@"id":identifier,@"path":path,@"device":@((uint64_t)st.st_dev),@"inode":@((uint64_t)st.st_ino)}];
                }
            } @finally {close(rootFD);}
        }
        NSData *record=[NSJSONSerialization dataWithJSONObject:@{@"schema":@1,@"links":records} options:NSJSONWritingSortedKeys error:NULL];
        NSString *identity=sc_port_namespace_hash(record);if(!identity)return NO;
        owner=sc_port_namespace_owner(documents);if(owner<0)return NO;
        generation=openat(owner,identity.UTF8String,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        BOOL newGeneration=NO;char temporary[96]={0};
        if(generation<0&&errno==ENOENT){generation=sc_port_namespace_staging(owner,temporary);newGeneration=YES;}
        if(generation<0)return NO;
        full=newGeneration?sc_port_namespace_directory(generation,"The Sims 4 Packs",&created):
            openat(generation,"The Sims 4 Packs",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(full<0)return NO;
        delta=newGeneration?sc_port_namespace_directory(generation,"Delta",&created):
            openat(generation,"Delta",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(delta<0)return NO;
        NSMutableSet *fullNames=[NSMutableSet new],*deltaNames=[NSMutableSet new];
        for(NSDictionary *link in records){
            BOOL isDelta=[link[@"kind"] isEqual:@"Delta"];int fd=isDelta?delta:full;
            NSString *name=link[@"id"],*path=link[@"path"];
            [(isDelta?deltaNames:fullNames) addObject:name];
            if(newGeneration&&symlinkat(path.fileSystemRepresentation,fd,name.UTF8String))return NO;
            struct stat st;char target[PATH_MAX];
            ssize_t n=readlinkat(fd,name.UTF8String,target,sizeof target);
            if(fstatat(fd,name.UTF8String,&st,AT_SYMLINK_NOFOLLOW)||!S_ISLNK(st.st_mode)||n<0||
               (size_t)n!=strlen(path.fileSystemRepresentation)||memcmp(target,path.fileSystemRepresentation,(size_t)n))return NO;
        }
        if(!sc_port_namespace_names(full,fullNames)||!sc_port_namespace_names(delta,deltaNames)||
           !sc_port_namespace_record(generation,"manifest.json",record,newGeneration)||
           !sc_port_namespace_names(generation,[NSSet setWithArray:@[@"The Sims 4 Packs",@"Delta",@"manifest.json"]]))return NO;
        for(NSDictionary *pin in pins)if(!sc_port_same_directory([pin[@"fd"] intValue],AT_FDCWD,[pin[@"path"] fileSystemRepresentation]))return NO;
        if(!sc_port_same_directory(owner,documents,".PortToIosContent")||
           !sc_port_same_directory(generation,owner,newGeneration?temporary:identity.UTF8String)||
           !sc_port_same_directory(full,generation,"The Sims 4 Packs")||!sc_port_same_directory(delta,generation,"Delta"))return NO;
        if(fsync(full)||fsync(delta)||fsync(generation))return NO;
        if(newGeneration&&renameatx_np(owner,temporary,owner,identity.UTF8String,RENAME_EXCL))return NO;
        if(!sc_port_same_directory(generation,owner,identity.UTF8String)||fsync(owner)||fsync(documents))return NO;
        *result=[[documentsPath stringByAppendingPathComponent:@".PortToIosContent"] stringByAppendingPathComponent:identity];ok=YES;
    } @finally {
        for(NSDictionary *pin in pins)close([pin[@"fd"] intValue]);
        if(delta>=0)close(delta);if(full>=0)close(full);if(generation>=0)close(generation);if(owner>=0)close(owner);
    }
    return ok;
}
#endif
