#ifndef SC_DLC_PATH_CORE_H
#define SC_DLC_PATH_CORE_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdio.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <limits.h>

#define SC_DLC_META_LIMIT 16384
#define SC_DLC_FILE_LIMIT 256
#define SC_DLC_PACK_LIMIT 160

static bool sc_dlc_pack_id(const char *s) {
    if(!s)return false;size_t n=strnlen(s,6);
    if(n!=4 && n!=5)return false;
    if(!((s[0]=='E'||s[0]=='G'||s[0]=='S'||s[0]=='F')&&s[1]=='P'))return false;
    for(size_t i=2;i<n;i++)if(s[i]<'0'||s[i]>'9')return false;
    return true;
}
static bool sc_dlc_relative_limit(const char *s,size_t maxDepth) {
    if(!s || !*s || strnlen(s,PATH_MAX)>=PATH_MAX)return false;
    size_t component=0,depth=1;const char *start=s;
    for(const unsigned char *p=(const unsigned char *)s;;p++){
        unsigned char c=*p;
        if(c=='/' || !c){
            if(!component || (component==1 && start[0]=='.') || (component==2 && start[0]=='.'&&start[1]=='.'))return false;
            if(!c)return true;
            if(++depth>maxDepth)return false;
            start=(const char *)p+1;component=0;
        }else {
            if(c<32 || c>126 || c=='\\' || c==':' || c=='%')return false;
            if(++component>NAME_MAX)return false;
        }
    }
}
static bool sc_dlc_relative(const char *s) {return sc_dlc_relative_limit(s,8);}
// Derive the same sibling folder as native CFBundleCopyBundleURL -> last slash.
// Inputs are configured from that exact CFBundle URL, not from executable virtualization.
static bool sc_dlc_native_prefix(const char *bundle,char *out,size_t capacity) {
    if(!bundle || bundle[0]!='/' || !out || !capacity)return false;
    size_t n=strnlen(bundle,PATH_MAX);if(!n || n>=PATH_MAX)return false;
    while(n>1 && bundle[n-1]=='/')n--;
    if(n<4 || memcmp(bundle+n-4,".app",4))return false;
    size_t parent=n;while(parent && bundle[parent-1]!='/')parent--;
    const char suffix[]="The Sims 4 Packs";
    if(!parent || parent==n-4 || parent+sizeof(suffix)>capacity)return false;
    char result[PATH_MAX];if(parent+sizeof(suffix)>sizeof(result))return false;
    memcpy(result,bundle,parent);memcpy(result+parent,suffix,sizeof(suffix));
    memcpy(out,result,parent+sizeof(suffix));return true;
}
static bool sc_dlc_map_pack_path(const char *path,const char *source,const char *target,char *out,size_t capacity) {
    if(!path || !source || source[0]!='/' || !target || target[0]!='/' || !out)return false;
    size_t p=strnlen(path,PATH_MAX),n=strnlen(source,PATH_MAX),t=strnlen(target,PATH_MAX);
    if(p>=PATH_MAX || n>=PATH_MAX || t>=PATH_MAX || p<n || memcmp(path,source,n) || (path[n] && path[n]!='/'))return false;
    if(!sc_dlc_relative_limit(source+1,64)||!sc_dlc_relative_limit(target+1,64))return false;
    const char *rest=path+n;bool rootSlash=*rest=='/';if(rootSlash)rest++;
    size_t r=strlen(rest),checkLength=r;if(checkLength && rest[checkLength-1]=='/')checkLength--;
    if(*rest){
        char check[PATH_MAX];memcpy(check,rest,checkLength);check[checkLength]=0;
        if(!sc_dlc_relative(check))return false;
        size_t idn=strcspn(check,"/");if(idn>=6)return false;
        char id[6];memcpy(id,check,idn);id[idn]=0;if(!sc_dlc_pack_id(id))return false;
    }
    size_t needed=t+(r?1+r:(rootSlash?1:0))+1;
    if(needed>capacity || needed>PATH_MAX)return false;
    char result[PATH_MAX];memcpy(result,target,t);
    if(r){result[t++]='/';memcpy(result+t,rest,r);t+=r;}else if(rootSlash)result[t++]='/';result[t]=0;
    memcpy(out,result,t+1);return true;
}
// Anchor at a trusted directory fd and reject symlinks at every copied component.
// O_NONBLOCK prevents an unexpected FIFO from blocking before fstat rejects it.
static int sc_dlc_open_child(int root,const char *relative,bool directory) {
    if(root<0 || !sc_dlc_relative(relative)){errno=EINVAL;return -1;}
    char path[PATH_MAX];memcpy(path,relative,strlen(relative)+1);
    int parent=dup(root);if(parent<0)return -1;
    char *part=path;
    for(;;){char *slash=strchr(part,'/');if(slash)*slash=0;
        bool dir=slash || directory;
        int next=openat(parent,part,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|(dir?O_DIRECTORY:O_NONBLOCK));
        int error=errno;close(parent);errno=error;if(next<0)return -1;
        struct stat st;
        if(fstat(next,&st)){error=errno;close(next);errno=error;return -1;}
        if(dir?!S_ISDIR(st.st_mode):!S_ISREG(st.st_mode)){close(next);errno=EINVAL;return -1;}
        if(!slash)return next;parent=next;part=slash+1;
    }
}
typedef struct {char pack_version[128],assets_version[128],base_assets_version[128],game_version[128];} SCDLCVersion;
static bool sc_dlc_ascii_equal(const char *a,size_t length,const char *b) {
    if(length!=strlen(b))return false;
    for(size_t i=0;i<length;i++)if(tolower((unsigned char)a[i])!=(unsigned char)b[i])return false;
    return true;
}
// Parse only bounded textual metadata before the optional opaque #< signature trailer.
// Duplicate recognized fields fail closed. Other sections and unknown fields remain untouched.
static bool sc_dlc_parse_version(const unsigned char *bytes,size_t length,SCDLCVersion *out) {
    if(!bytes || !out || !length || length>SC_DLC_META_LIMIT)return false;
    memset(out,0,sizeof(*out));bool section=false;unsigned fields=0;size_t pos=0,lines=0;
    if(length>=3 && !memcmp(bytes,"\xef\xbb\xbf",3))pos=3;
    while(pos<length){
        if(++lines>512)return false;size_t start=pos;
        while(pos<length && bytes[pos]!='\n' && bytes[pos]!='\r')pos++;
        size_t end=pos;while(pos<length && (bytes[pos]=='\n'||bytes[pos]=='\r'))pos++;
        while(start<end && (bytes[start]==' '||bytes[start]=='\t'))start++;
        while(end>start && (bytes[end-1]==' '||bytes[end-1]=='\t'))end--;
        if(end-start>=2 && bytes[start]=='#' && bytes[start+1]=='<')break;
        for(size_t i=start;i<end;i++)if((bytes[i]<32 && bytes[i]!='\t') || bytes[i]>126)return false;
        if(start==end || bytes[start]=='#'||bytes[start]==';')continue;
        if(bytes[start]=='['){section=sc_dlc_ascii_equal((const char *)bytes+start,end-start,"[version]");continue;}
        if(!section)continue;
        size_t eq=start;while(eq<end && bytes[eq]!='=')eq++;if(eq==end)continue;
        size_t keyEnd=eq;while(keyEnd>start && (bytes[keyEnd-1]==' '||bytes[keyEnd-1]=='\t'))keyEnd--;
        size_t value=eq+1;while(value<end && (bytes[value]==' '||bytes[value]=='\t'))value++;
        char *dest=NULL;unsigned bit=0;
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"packversion")){dest=out->pack_version;bit=1;}
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"assetsversion")){dest=out->assets_version;bit=2;}
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"baseassetsversion")){dest=out->base_assets_version;bit=4;}
        if(sc_dlc_ascii_equal((const char *)bytes+start,keyEnd-start,"gameversion")){dest=out->game_version;bit=8;}
        if(dest){size_t n=end-value;if(!n || n>=128 || (fields&bit))return false;memcpy(dest,bytes+value,n);dest[n]=0;fields|=bit;}
    }
    return fields!=0;
}
static bool sc_dlc_same_stat(const struct stat *a,const struct stat *b) {
    return a->st_dev==b->st_dev && a->st_ino==b->st_ino && a->st_size==b->st_size && a->st_mode==b->st_mode &&
        a->st_mtimespec.tv_sec==b->st_mtimespec.tv_sec && a->st_mtimespec.tv_nsec==b->st_mtimespec.tv_nsec &&
        a->st_ctimespec.tv_sec==b->st_ctimespec.tv_sec && a->st_ctimespec.tv_nsec==b->st_ctimespec.tv_nsec;
}
#endif
