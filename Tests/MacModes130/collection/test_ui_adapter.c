#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#define BASE UINT64_C(0x1000000000)
#define IMAGE_SIZE 0x3000000u
static unsigned char *image;
static size_t selected_count=113;
static uint32_t selected_enums[113];
static bool identity=true;
static const char *mode;
static unsigned query_calls,import_calls,read_calls,load_calls,collection_calls;
static uintptr_t collection_arg;
static _Atomic(unsigned) getter_calls;
static uintptr_t query_args[3];
static bool memory_read(uintptr_t,void*,size_t);
static void import_mock(const void*);
static void query_mock(uintptr_t,uintptr_t,uintptr_t);
static void collection_mock(uintptr_t);
static uintptr_t getter_mock(void);
static bool load_mock(void*);
#ifdef TEST_FOREIGN_UNWIND
extern void sc_test_throw_foreign(void);
#endif
#define SC_UI_DLC_BASE() BASE
#define SC_UI_DLC_IDENTITY_OK(base) (identity && (base)==BASE)
#define SC_UI_DLC_READ(a,o,n) memory_read(a,o,n)
#define SC_UI_DLC_SELECTED_COUNT() selected_count
#define SC_UI_DLC_SELECTED_ENUM(i) selected_enums[i]
#define SC_UI_DLC_IMPORT(base) ((SCUIDLCImport)import_mock)
#define SC_UI_DLC_CELEBRATION(base) ((SCUIDLCQuery)query_mock)
#define SC_UI_DLC_PACKS(base) ((SCUIDLCQuery)query_mock)
#define SC_UI_DLC_LOAD_VIEW(base) ((SCUIDLCLoadView)load_mock)
#define SC_UI_DLC_CD_GETTER(base) ((SCUIDLCGetter)getter_mock)
#define SC_UI_DLC_COLLECTION(base) ((SCUIDLCCollectionQuery)collection_mock)
#include "../../../ResourceAssets/MacModes/versions/1.130.60.1230/native/SCUIEntitlementAdapter.inc"

typedef struct {unsigned char bytes[48];} Node;
typedef struct {
 unsigned char catalog[0x240],mtx[0x178],db[0x128];
 Node default_node,default_root,default_high,catalog_nodes[113],db_nodes[113];
 unsigned char products[113][0x130],records[113][0x58],local_products[113][0x1d0];
 char offers[113][128];
} Fixture;
static Fixture f;
static void putp(void *where,uintptr_t value){memcpy(where,&value,8);}
static void put64(void *where,uint64_t value){memcpy(where,&value,8);}
static void put32(void *where,uint32_t value){memcpy(where,&value,4);}
static bool memory_read(uintptr_t a,void*out,size_t n){
 read_calls++;
 if(a>=BASE&&a-BASE<=IMAGE_SIZE&&n<=IMAGE_SIZE-(a-BASE)){memcpy(out,image+(a-BASE),n);return true;}
 uintptr_t begin=(uintptr_t)&f;
 if(a>=begin&&a-begin<=sizeof f&&n<=sizeof f-(a-begin)){memcpy(out,(const void*)a,n);return true;}
 return false;
}
static void gptr(size_t offset,uintptr_t p){putp(image+offset,p);}
static uint64_t ckey(size_t i){uint32_t h=0x811c9dc5u;const unsigned char s[3]={'e','n',0};for(unsigned j=0;j<3;j++)h=(h*0x01000193u)^s[j];return sc_ui_dlc_product_map[i].product_id|((uint64_t)h<<32);}
static int compare_index(const void*a,const void*b){size_t i=*(const size_t*)a,j=*(const size_t*)b;uint64_t x=sc_ui_dlc_product_map[i].product_id,y=sc_ui_dlc_product_map[j].product_id;return(x>y)-(x<y);}
static uintptr_t build(Node *nodes,const size_t*order,size_t lo,size_t hi,bool catalog){
 if(lo==hi)return 0;size_t mid=lo+(hi-lo)/2,i=order[mid];Node*n=&nodes[i];
 putp(n->bytes,build(nodes,order,mid+1,hi,catalog));putp(n->bytes+8,build(nodes,order,lo,mid,catalog));
 put64(n->bytes+0x20,catalog?ckey(i):sc_ui_dlc_product_map[i].product_id);
 putp(n->bytes+0x28,(uintptr_t)(catalog?f.products[i]:f.records[i]));return(uintptr_t)n;
}
static uintptr_t tree(bool catalog){size_t order[113];for(size_t i=0;i<113;i++)order[i]=i;qsort(order,113,sizeof order[0],compare_index);return build(catalog?f.catalog_nodes:f.db_nodes,order,0,113,catalog);}
static void native_owned(void){
 uintptr_t first,last;memcpy(&first,f.catalog+0x1f8,8);memcpy(&last,f.catalog+0x200,8);
 for(size_t i=0;i<selected_count;i++){f.products[i][0x100]=1;
 if((uintptr_t)f.local_products[i]>=first&&(uintptr_t)f.local_products[i]<last)f.local_products[i][0x156]=1;
 put64(f.records[i]+0x18,sc_ui_dlc_product_map[i].product_id);put32(f.records[i]+0x44,0);}
 putp(f.db+0x18,tree(false));
}
static void setup(void){
 image=calloc(1,IMAGE_SIZE);assert(image);memset(&f,0,sizeof f);
 for(size_t i=0;i<sizeof sc_ui_dlc_guards/sizeof sc_ui_dlc_guards[0];i++){const SCUIDLCGuard*g=&sc_ui_dlc_guards[i];memcpy(image+g->offset,g->bytes,g->length);}
 for(size_t i=0;i<113;i++){selected_enums[i]=sc_ui_dlc_product_map[i].pack_enum;put64(f.products[i]+0x10,sc_ui_dlc_product_map[i].product_id);put32(f.products[i]+0x12c,sc_ui_dlc_product_map[i].pack_enum);
 strcpy(f.offers[i],sc_ui_dlc_product_map[i].offer_id);
 putp(f.products[i]+0x18,(uintptr_t)f.offers[i]);put32(f.products[i]+0x20,(uint32_t)strlen(f.offers[i]));f.products[i][0x27]=0x80;
 putp(f.local_products[i],(uintptr_t)f.offers[i]);put32(f.local_products[i]+8,(uint32_t)strlen(f.offers[i]));f.local_products[i][15]=0x80;}
 putp(f.catalog+0xd8,tree(true));memcpy(f.catalog+0x1d0,"en",3);
 putp(f.catalog+0x1f8,(uintptr_t)f.local_products);putp(f.catalog+0x200,(uintptr_t)(f.local_products+113));putp(f.catalog+0x208,(uintptr_t)(f.local_products+113));
 // Reproduce the observed native factory/ctor stores before publication.
 putp(f.mtx,BASE+0x28c27a0);putp(f.mtx,BASE+0x290e428);
 putp(f.mtx+0x10,BASE+0x290e498);f.mtx[0x1a]=1;
 f.mtx[0x78]=1; // the current viewed-state flag is bit 0 here

 put64(f.default_node.bytes+0x20,0);putp(f.default_node.bytes+0x28,(uintptr_t)f.db);
 put64(f.default_root.bytes+0x20,1);putp(f.default_root.bytes+8,(uintptr_t)&f.default_node);
 put64(f.default_high.bytes+0x20,2);putp(f.default_root.bytes,(uintptr_t)&f.default_high);
 gptr(0x2a006f0,(uintptr_t)&f.default_root);gptr(0x2a003e0,(uintptr_t)f.catalog);gptr(0x2a002e0,(uintptr_t)f.mtx);
}
static void query_mock(uintptr_t a,uintptr_t b,uintptr_t c){query_calls++;query_args[0]=a;query_args[1]=b;query_args[2]=c;}
static void collection_mock(uintptr_t request){
 collection_calls++;collection_arg=request;
 if(!strcmp(mode,"collection-query-unwind")){
#ifdef TEST_FOREIGN_UNWIND
 sc_test_throw_foreign();
#else
 abort();
#endif
 }
}
static uintptr_t getter_mock(void){atomic_fetch_add(&getter_calls,1);return UINT64_C(0x1234567812345678);}
static void *other_thread(void*unused){(void)unused;uintptr_t result=0;assert(sc_ui_dlc_if_callsite(1,2,3,BASE+0x161bac4,&result));assert(result==UINT64_C(0x1234567812345678));return NULL;}
#ifdef TEST_FOREIGN_UNWIND
extern void sc_test_throw_foreign(void);
#endif
static bool load_mock(void *self){
 load_calls++;assert(self==f.mtx);assert(!sc_ui_dlc_import_depth);
 if(!strcmp(mode,"load-unwind")){
#ifdef TEST_FOREIGN_UNWIND
 sc_test_throw_foreign();
#else
 abort();
#endif
 }
 if(!strcmp(mode,"load-false"))return false;
 if(!strcmp(mode,"load-reentrant")){uintptr_t out=99;assert(sc_ui_dlc_if_callsite(44,55,66,BASE+0x13862cc,&out));assert(!import_calls&&load_calls==1&&query_calls==1);}
 if(strcmp(mode,"load-still-unloaded"))f.mtx[0x78]=1;
 if(!strcmp(mode,"load-replaced-catalog"))gptr(0x2a003e0,0);
 if(!strcmp(mode,"load-replaced-mtx"))gptr(0x2a002e0,0);
 if(!strcmp(mode,"load-replaced-db"))putp(f.default_node.bytes+0x28,0);
 return true;
}
static void import_mock(const void *arg){
 const SCUIDLCBorrowedView*v=arg;import_calls++;
 assert(offsetof(SCUIDLCBorrowedView,kind)==0xc0);
 assert(offsetof(SCUIDLCBorrowedView,begin)==0xc8);
 assert(offsetof(SCUIDLCBorrowedView,end)==0xd0);
 assert(sizeof *v==0xd8);
 assert(((const unsigned char*)arg)[0xc0]==1&&v->kind==1);
 for(size_t i=0;i<sizeof v->reserved;i++)assert(v->reserved[i]==0);
 assert(v->end-v->begin==(ptrdiff_t)selected_count);assert(sc_ui_dlc_import_depth==1);
 for(size_t i=0;i<sizeof v->padding;i++)assert(v->padding[i]==0);
 for(size_t i=0;i<selected_count;i++)assert(v->begin[i]==sc_ui_dlc_state.products[i]);
 if(!strcmp(mode,"unwind")||!strcmp(mode,"collection-import-unwind")){
#ifdef TEST_FOREIGN_UNWIND
 sc_test_throw_foreign();
#else
 abort();
#endif
 }
 if(!strcmp(mode,"reentrant")){uintptr_t out=99;assert(sc_ui_dlc_if_callsite(44,55,66,BASE+0x13862cc,&out));assert(import_calls==1&&query_calls==1&&out==0);}
 if(!strcmp(mode,"collection-reentrant")){uintptr_t out=99;assert(sc_ui_dlc_if_callsite(0x4567,55,66,BASE+0x2222b00,&out));assert(import_calls==1&&collection_calls==1&&collection_arg==0x4567&&!out);}
 if(!strcmp(mode,"tls-other-thread")){pthread_t t;assert(!pthread_create(&t,NULL,other_thread,NULL));assert(!pthread_join(t,NULL));}
 if(strcmp(mode,"missing-alias")){uintptr_t out=77;assert(sc_ui_dlc_if_callsite(44,55,66,BASE+0x161bac4,&out));assert(out==0);}
 if(strcmp(mode,"not-owned"))native_owned();
 if(!strcmp(mode,"replace-catalog"))gptr(0x2a003e0,0);
 if(!strcmp(mode,"local-not-owned"))f.local_products[0][0x156]=0;
}
int sc_test_after_unwind(void){
 assert(!sc_ui_dlc_import_depth);assert(!atomic_flag_test_and_set(&sc_ui_dlc_busy));atomic_flag_clear(&sc_ui_dlc_busy);
 uintptr_t out=0;assert(sc_ui_dlc_if_callsite(1,2,3,BASE+0x161bac4,&out));assert(out==UINT64_C(0x1234567812345678));
 mode="valid";assert(sc_ui_dlc_if_callsite(11,22,33,BASE+0x1385efc,&out));assert(atomic_load(&sc_ui_dlc_state.verified)==1);assert(query_calls==1);return 0;
}
int sc_test_run(const char *test_mode){
 mode=test_mode;setup();
 if(!strcmp(mode,"bad-code"))image[0x161b97c]^=1;
 if(!strcmp(mode,"bad-mtx-constructor-tail"))image[0x163a238]^=1;
 if(!strcmp(mode,"bad-view-loader-tail"))image[0x163f060]^=1;
 if(!strcmp(mode,"bad-collection-callback"))image[0x2222afc]^=1;
 if(!strcmp(mode,"bad-collection-dispatch"))image[0x2228728]^=1;
 if(!strcmp(mode,"bad-uuid"))identity=false;
 if(!strcmp(mode,"empty"))selected_count=0;
 if(!strcmp(mode,"selected-subset"))selected_count=1;
 if(!strcmp(mode,"duplicate"))selected_enums[1]=selected_enums[0];
 if(!strcmp(mode,"unknown-enum"))selected_enums[0]=149;
 bool prepared=sc_ui_dlc_startup_prepare();
 if(!strcmp(mode,"bad-code")||!strcmp(mode,"bad-uuid")||!strcmp(mode,"bad-mtx-constructor-tail")||!strcmp(mode,"bad-view-loader-tail")||!strcmp(mode,"bad-collection-callback")||!strcmp(mode,"bad-collection-dispatch")){assert(!prepared);puts("PASS rejected ABI");return 0;}
 assert(prepared);
 if(!strncmp(mode,"collection-",11)){
   if(!strcmp(mode,"collection-empty-offers")){putp(f.catalog+0x1f8,0);putp(f.catalog+0x200,0);putp(f.catalog+0x208,0);}
   bool absent=!strcmp(mode,"collection-missing-catalog"),stronger=!strcmp(mode,"collection-stronger-record");
   if(absent)gptr(0x2a003e0,0);
   if(stronger){native_owned();put32(f.records[0]+0x44,17);put32(f.records[0]+0x28,123);put32(f.records[0]+0x54,2);}
   uintptr_t out=0x7654;
   assert(!sc_ui_dlc_if_callsite(0x1234,22,33,BASE+0x2222b04,&out));assert(out==0x7654&&!import_calls&&!collection_calls);
   assert(sc_ui_dlc_if_callsite(0x1234,22,33,BASE+0x2222b00,&out));assert(!out&&collection_arg==0x1234&&!query_calls);
   assert(collection_calls==(!strcmp(mode,"collection-reentrant")?2u:1u));
   assert(import_calls==(absent||stronger?0u:1u));
   assert(!sc_ui_dlc_import_depth);assert(!atomic_flag_test_and_set(&sc_ui_dlc_busy));atomic_flag_clear(&sc_ui_dlc_busy);
   if(!absent&&!stronger)assert(atomic_load(&sc_ui_dlc_state.verified)==1);
   if(stronger){assert(atomic_load(&sc_ui_dlc_state.last_reason)==10);assert(f.records[0][0x44]==17);}
   if(!strcmp(mode,"collection-server-refresh")){
     assert(sc_ui_dlc_if_callsite(0x2345,0,0,BASE+0x2222b00,&out));assert(import_calls==1&&collection_calls==2&&collection_arg==0x2345);
     f.products[0][0x100]=0;f.local_products[0][0x156]=0;
     assert(sc_ui_dlc_if_callsite(0x3456,0,0,BASE+0x2222b00,&out));assert(import_calls==2&&collection_calls==3&&collection_arg==0x3456);
     assert(f.products[0][0x100]&&f.local_products[0][0x156]);
   }
   printf("PASS %s imports=%u collection_calls=%u original_request=%lx\n",mode,import_calls,collection_calls,(unsigned long)collection_arg);return 0;
 }
 if(!strcmp(mode,"no-catalog"))gptr(0x2a003e0,0);
 if(!strcmp(mode,"no-mtx"))gptr(0x2a002e0,0);
 if(!strcmp(mode,"no-db"))gptr(0x2a006f0,0);
 if(!strcmp(mode,"default-key-missing"))putp(f.default_root.bytes+8,0);
 if(!strcmp(mode,"unloaded")||!strncmp(mode,"load-",5))f.mtx[0x78]=0;
 if(!strcmp(mode,"old-ready-byte-only")){f.mtx[0x1a]=1;f.mtx[0x78]=0;}
 if(!strcmp(mode,"ready-bit-with-other-bits"))f.mtx[0x78]=0x81;
 if(!strcmp(mode,"wrong-vptr"))putp(f.mtx,BASE+0x290e3c0);
 if(!strcmp(mode,"former-base-vptr"))putp(f.mtx,BASE+0x28c27a0);
 if(!strcmp(mode,"invalid-vector"))putp(f.catalog+0x200,(uintptr_t)f.local_products+1);
 if(!strcmp(mode,"empty-offers")||!strcmp(mode,"empty-offers-unloaded")||!strcmp(mode,"empty-offers-already-owned")){
   putp(f.catalog+0x1f8,0);putp(f.catalog+0x200,0);putp(f.catalog+0x208,0);
 }
 if(!strcmp(mode,"empty-offers-unloaded"))f.mtx[0x78]=0;
 if(!strcmp(mode,"empty-offers-already-owned"))native_owned();
 if(!strcmp(mode,"allocated-empty-offers"))putp(f.catalog+0x200,(uintptr_t)f.local_products);
 if(!strcmp(mode,"partial-offers"))putp(f.catalog+0x200,(uintptr_t)(f.local_products+7));
 if(!strcmp(mode,"null-begin-nonnull-end"))putp(f.catalog+0x1f8,0);
 if(!strcmp(mode,"invalid-capacity"))putp(f.catalog+0x208,(uintptr_t)(f.local_products+113)+1);
 if(!strcmp(mode,"unreadable-locale")){putp(f.catalog+0x1d0,0);f.catalog[0x1df]=0x80;}
 if(!strcmp(mode,"missing-product"))putp(f.catalog+0xd8,0);
 if(!strcmp(mode,"wrong-pack"))put32(f.products[0]+0x12c,149);
 if(!strcmp(mode,"cycle"))putp(f.catalog_nodes[0].bytes,(uintptr_t)&f.catalog_nodes[0]);
 if(!strcmp(mode,"already-owned"))native_owned();
 if(!strcmp(mode,"missing-display"))f.offers[0][0]='X';
 if(!strcmp(mode,"bad-string"))put32(f.products[0]+0x20,129);
 if(!strcmp(mode,"duplicate-display"))memcpy(f.local_products[1],f.local_products[0],16);
 if(!strcmp(mode,"stronger-expired")){native_owned();put32(f.records[0]+0x44,17);put32(f.records[0]+0x28,123);put32(f.records[0]+0x54,2);}
 read_calls=0;uintptr_t out=0x7654;
 assert(!sc_ui_dlc_if_callsite(1,2,3,BASE+0x13862d0,&out));assert(out==0x7654&&!query_calls&&!import_calls);
 assert(sc_ui_dlc_if_callsite(11,22,33,BASE+0x1385efc,&out));assert(!out);assert(query_args[0]==11&&query_args[1]==22&&query_args[2]==33);
 bool optional_case=!strcmp(mode,"empty-offers")||!strcmp(mode,"empty-offers-unloaded")||!strcmp(mode,"allocated-empty-offers")||!strcmp(mode,"partial-offers")||!strcmp(mode,"selected-subset");
 bool imports_expected=optional_case||!strcmp(mode,"valid")||!strcmp(mode,"ready-bit-with-other-bits")||!strcmp(mode,"old-ready-byte-only")||!strcmp(mode,"reentrant")||!strcmp(mode,"tls-other-thread")||!strcmp(mode,"missing-alias")||!strcmp(mode,"replace-catalog")||!strcmp(mode,"not-owned")||!strcmp(mode,"local-not-owned")||!strcmp(mode,"unloaded")||!strcmp(mode,"load-reentrant");
 if(import_calls!=(unsigned)imports_expected)fprintf(stderr,"mode=%s import=%u expected=%u reason=%u rows=%u db=%u owned=%u\n",mode,import_calls,(unsigned)imports_expected,atomic_load(&sc_ui_dlc_state.last_reason),atomic_load(&sc_ui_dlc_state.last_rows),atomic_load(&sc_ui_dlc_state.last_db_owned),atomic_load(&sc_ui_dlc_state.last_ui_owned));
 assert(import_calls==(unsigned)imports_expected);
 assert(!sc_ui_dlc_import_depth);assert(!atomic_flag_test_and_set(&sc_ui_dlc_busy));atomic_flag_clear(&sc_ui_dlc_busy);
 if(!strcmp(mode,"valid")||!strcmp(mode,"reentrant")||!strcmp(mode,"tls-other-thread")){assert(atomic_load(&sc_ui_dlc_state.verified)==1);assert(atomic_load(&sc_ui_dlc_state.last_ui_owned)==113);}
 if(optional_case){
   assert(atomic_load(&sc_ui_dlc_state.verified)==1);
   assert(atomic_load(&sc_ui_dlc_state.last_ui_owned)==selected_count);
   assert(sc_ui_dlc_if_callsite(77,88,99,BASE+0x13862cc,&out));assert(import_calls==1);
   if(!strcmp(mode,"selected-subset"))for(size_t i=1;i<113;i++)assert(!f.products[i][0x100]);
 }
 if(!strcmp(mode,"empty-offers")||!strcmp(mode,"empty-offers-unloaded")||!strcmp(mode,"allocated-empty-offers"))assert(!atomic_load(&sc_ui_dlc_state.last_display_rows));
 if(!strcmp(mode,"partial-offers"))assert(atomic_load(&sc_ui_dlc_state.last_display_rows)==7);
 if(!strcmp(mode,"empty-offers-already-owned"))assert(!import_calls&&atomic_load(&sc_ui_dlc_state.last_ui_owned)==113);
 if(!strcmp(mode,"missing-alias"))assert(atomic_load(&sc_ui_dlc_state.verified)==0&&atomic_load(&sc_ui_dlc_state.last_reason)==6);
 if(!strcmp(mode,"replace-catalog"))assert(atomic_load(&sc_ui_dlc_state.verified)==0&&atomic_load(&sc_ui_dlc_state.last_reason)==7);
 if(!strcmp(mode,"not-owned")||!strcmp(mode,"local-not-owned"))assert(atomic_load(&sc_ui_dlc_state.verified)==0&&atomic_load(&sc_ui_dlc_state.last_reason)==8);
 if(!strcmp(mode,"unloaded")){assert(load_calls==1);f.mtx[0x78]=1;mode="valid";assert(sc_ui_dlc_if_callsite(88,99,111,BASE+0x13862cc,&out));assert(import_calls==1&&atomic_load(&sc_ui_dlc_state.verified)==1);assert(query_args[0]==88&&query_args[1]==99&&query_args[2]==111);}
 if(!strcmp(mode,"stronger-expired")){assert(atomic_load(&sc_ui_dlc_state.last_reason)==10);assert(sc_ui_dlc_if_callsite(77,88,99,BASE+0x13862cc,&out));assert(!import_calls&&atomic_load(&sc_ui_dlc_state.last_reason)==10);}
 if(!strcmp(mode,"former-base-vptr")||!strcmp(mode,"wrong-vptr"))assert(atomic_load(&sc_ui_dlc_state.last_readiness)==5);
 if(!strcmp(mode,"no-catalog"))assert(atomic_load(&sc_ui_dlc_state.last_readiness)==1);
 if(!strcmp(mode,"no-mtx"))assert(atomic_load(&sc_ui_dlc_state.last_readiness)==2);
 if(!strcmp(mode,"no-db")||!strcmp(mode,"default-key-missing"))assert(atomic_load(&sc_ui_dlc_state.last_readiness)==3);
 if(!strcmp(mode,"invalid-vector")||!strcmp(mode,"null-begin-nonnull-end")||!strcmp(mode,"invalid-capacity"))assert(atomic_load(&sc_ui_dlc_state.last_readiness)==7);
 if(!strcmp(mode,"unreadable-locale"))assert(atomic_load(&sc_ui_dlc_state.last_readiness)==8);
 if(!strcmp(test_mode,"valid"))assert(load_calls==0);
 if(!strcmp(mode,"load-false"))assert(load_calls==1&&atomic_load(&sc_ui_dlc_state.last_readiness)==10);
 if(!strcmp(mode,"load-still-unloaded"))assert(load_calls==1&&atomic_load(&sc_ui_dlc_state.last_readiness)==6);
 if(!strncmp(mode,"load-replaced-",14))assert(load_calls==1&&atomic_load(&sc_ui_dlc_state.last_readiness)==11);
 if(!strcmp(mode,"load-reentrant"))assert(load_calls==1&&atomic_load(&sc_ui_dlc_state.verified)==1);
 if(!strcmp(mode,"old-ready-byte-only"))assert(load_calls==1&&atomic_load(&sc_ui_dlc_state.verified)==1);
 if(!strcmp(mode,"ready-bit-with-other-bits"))assert(load_calls==0&&atomic_load(&sc_ui_dlc_state.verified)==1);
 unsigned prior=import_calls;if(!strcmp(mode,"valid")){assert(sc_ui_dlc_if_callsite(77,88,99,BASE+0x13862cc,&out));assert(import_calls==prior);}
 unsigned getter_prior=atomic_load(&getter_calls);assert(sc_ui_dlc_if_callsite(1,2,3,BASE+0x161bac4,&out));assert(out==UINT64_C(0x1234567812345678)&&atomic_load(&getter_calls)==getter_prior+1);
 printf("PASS %s imports=%u verified=%u suppressed=%u reads=%u loads=%u local_rows=113\n",test_mode,import_calls,atomic_load(&sc_ui_dlc_state.verified),atomic_load(&sc_ui_dlc_state.suppressed),read_calls,load_calls);return 0;
}
#ifndef TEST_FOREIGN_UNWIND
int main(int argc,char**argv){assert(argc==2);return sc_test_run(argv[1]);}
#endif
