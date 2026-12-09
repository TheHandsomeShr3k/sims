// Mac collection integration. Compose after SCNativeDLCPublish.inc.
// Requires -fexceptions for cleanup on unwind. Shop offers are optional;
// native current-locale Product rows and the default entitlement DB are not.
// Root owns the four UI/import BL aliases and required import-binding preflight.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>
#include <string.h>
#include "SCUIEntitlementGuards.inc"
#ifndef SC_UI_DLC_BASE
#define SC_UI_DLC_BASE() (sc_dlc_native_state.base)
#define SC_UI_DLC_IDENTITY_OK(base) sc_dlc_native_uuid_matches(base)
#define SC_UI_DLC_READ(address,out,length) SC_DLC_NATIVE_READ(address,out,length)
#define SC_UI_DLC_SELECTED_COUNT() (sc_dlc_native_state.count)
#define SC_UI_DLC_SELECTED_ENUM(index) (sc_dlc_native_state.ids[index])
#endif

// 1.130's existing importer checks kind==1 before reading its borrowed vector.
typedef struct { unsigned char padding[0xc0]; uint8_t kind; unsigned char reserved[7]; const uint64_t *begin, *end; } SCUIDLCBorrowedView;
_Static_assert(offsetof(SCUIDLCBorrowedView,kind)==0xc0,"native input discriminator ABI");
_Static_assert(offsetof(SCUIDLCBorrowedView,begin)==0xc8,"native input begin ABI");
_Static_assert(offsetof(SCUIDLCBorrowedView,end)==0xd0,"native input end ABI");
_Static_assert(sizeof(SCUIDLCBorrowedView)==0xd8,"native borrowed view size");
typedef void (*SCUIDLCImport)(const SCUIDLCBorrowedView *);
typedef void (*SCUIDLCQuery)(uintptr_t,uintptr_t,uintptr_t);
typedef void (*SCUIDLCCollectionQuery)(uintptr_t);
typedef uintptr_t (*SCUIDLCGetter)(void);
typedef bool (*SCUIDLCLoadView)(void *);
#ifndef SC_UI_DLC_IMPORT
#define SC_UI_DLC_IMPORT(base) ((SCUIDLCImport)((base)+0x161b97cu))
#define SC_UI_DLC_CELEBRATION(base) ((SCUIDLCQuery)((base)+0x138b36cu))
#define SC_UI_DLC_PACKS(base) ((SCUIDLCQuery)((base)+0x138cc3cu))
#define SC_UI_DLC_LOAD_VIEW(base) ((SCUIDLCLoadView)((base)+0x163e860u))
#define SC_UI_DLC_CD_GETTER(base) ((SCUIDLCGetter)((base)+0x1476b70u))
#endif
#ifndef SC_UI_DLC_COLLECTION
#define SC_UI_DLC_COLLECTION(base) ((SCUIDLCCollectionQuery)((base)+0x2228708u))
#endif

typedef struct {
    uintptr_t base;
    uint64_t products[113];
    uint32_t enums[113];
    const char *offers[113];
    size_t count;
    bool selection_consistent;
    _Atomic(unsigned) attempts, imports, verified, skipped, reentrant, suppressed, loads;
    _Atomic(unsigned) last_rows, last_db_owned, last_ui_owned, last_reason, last_readiness, last_display_rows;
    _Atomic(unsigned) diagnostic_key, diagnostic_lines;
} SCUIDLCState;
static SCUIDLCState sc_ui_dlc_state;
static _Atomic(bool) sc_ui_dlc_prepared;
static atomic_flag sc_ui_dlc_busy = ATOMIC_FLAG_INIT;
static _Thread_local unsigned sc_ui_dlc_import_depth;
static _Thread_local unsigned sc_ui_dlc_scope_alias_hits;
// Diagnostics codes:0 ready;1 empty;2 busy/reentrant;3 object/loaded;4 rows;
//5 DB structure;6 helper alias absent;7 identity changed;8 not all owned;9 ABI;10 stronger native trial record.

static bool sc_ui_dlc_read(uintptr_t address,void *out,size_t length) {
    return address>=0x1000u && address<=UINTPTR_MAX-length &&
        SC_UI_DLC_READ(address,out,length);
}
static bool sc_ui_dlc_ptr(uintptr_t address,uintptr_t *out) {
    return sc_ui_dlc_read(address,out,sizeof *out);
}
static bool sc_ui_dlc_guard_bytes(uintptr_t base,const SCUIDLCGuard *guard) {
    unsigned char observed[128];
    for(size_t at=0;at<guard->length;at+=sizeof observed){
        size_t n=guard->length-at;if(n>sizeof observed)n=sizeof observed;
        if(!sc_ui_dlc_read(base+guard->offset+at,observed,n)||memcmp(observed,guard->bytes+at,n))return false;
    }
    return true;
}
static bool sc_ui_dlc_startup_prepare(void) {
    if(atomic_load_explicit(&sc_ui_dlc_prepared,memory_order_acquire))return true;
    uintptr_t base=SC_UI_DLC_BASE();
    if(!base||!SC_UI_DLC_IDENTITY_OK(base))return false;
    for(size_t i=0;i<sizeof sc_ui_dlc_guards/sizeof sc_ui_dlc_guards[0];i++)
        if(!sc_ui_dlc_guard_bytes(base,&sc_ui_dlc_guards[i]))return false;
    sc_ui_dlc_state.base=base;sc_ui_dlc_state.selection_consistent=true;
    size_t count=SC_UI_DLC_SELECTED_COUNT();
    if(count>113)sc_ui_dlc_state.selection_consistent=false;
    else for(size_t i=0;i<count;i++){
        uint32_t pack=SC_UI_DLC_SELECTED_ENUM(i);uint64_t product=0;const char *offer=NULL;
        for(size_t j=0;j<113;j++)if(sc_ui_dlc_product_map[j].pack_enum==pack){product=sc_ui_dlc_product_map[j].product_id;offer=sc_ui_dlc_product_map[j].offer_id;}
        if(!product){sc_ui_dlc_state.selection_consistent=false;break;}
        for(size_t j=0;j<i;j++)if(sc_ui_dlc_state.enums[j]==pack)sc_ui_dlc_state.selection_consistent=false;
        if(!sc_ui_dlc_state.selection_consistent)break;
        sc_ui_dlc_state.enums[i]=pack;sc_ui_dlc_state.products[i]=product;sc_ui_dlc_state.offers[i]=offer;
    }
    sc_ui_dlc_state.count=sc_ui_dlc_state.selection_consistent?count:0;
    atomic_store_explicit(&sc_ui_dlc_prepared,true,memory_order_release);return true;
}

// Native red/black nodes share left/right at0/8,key+20,value+28. Walks are
// bounded and do not dereference target pointers outside the safe-read adapter.
static bool sc_ui_dlc_tree_find(uintptr_t root,uint64_t key,uintptr_t *value,bool *present) {
    uintptr_t seen[64];size_t count=0;*value=0;if(present)*present=false;
    while(root){
        if(count==64||root&7)return false;
        for(size_t i=0;i<count;i++)if(seen[i]==root)return false;
        seen[count++]=root;unsigned char node[48];
        if(!sc_ui_dlc_read(root,node,sizeof node))return false;
        uint64_t found;memcpy(&found,node+0x20,8);
        if(found==key){if(present)*present=true;memcpy(value,node+0x28,8);return true;}
        memcpy(&root,node+(found<key?0:8),8);
    }
    return true;
}
static bool sc_ui_dlc_default_db(uintptr_t base,uintptr_t *db) {
    uintptr_t global=base+0x2a006e0u,root=0;*db=0;
    if(!sc_ui_dlc_ptr(global+0x10,&root))return false;
    if(!root)return true;
    bool present=false;if(!sc_ui_dlc_tree_find(root,0,db,&present))return false;
    if(present)return true;

    return true;
}

typedef struct {uintptr_t catalog,mtx,db;uint32_t locale_hash;bool loaded;} SCUIDLCObjects;
// Readiness subcodes:0 ready,1 catalog missing,2 MTX missing,3 defaultDB
// missing,4 memory read failed,5 finalMTXvptr mismatch,6 viewedstate unloaded,
//7 displayvector invalid,8 locale unreadable/invalid,9 DBtree invalid,
//10 originalviewloader returnedfalse,11 identities changed acrossloader.
static bool sc_ui_dlc_readiness_failure(unsigned detail) {
    atomic_store(&sc_ui_dlc_state.last_readiness,detail);return false;
}
static bool sc_ui_dlc_objects(SCUIDLCObjects *objects) {
    memset(objects,0,sizeof *objects);uintptr_t base=sc_ui_dlc_state.base;
    atomic_store(&sc_ui_dlc_state.last_readiness,0);
    if(!sc_ui_dlc_ptr(base+0x2a003e0u,&objects->catalog))return sc_ui_dlc_readiness_failure(4);
    if(!objects->catalog)return sc_ui_dlc_readiness_failure(1);
    if(!sc_ui_dlc_ptr(base+0x2a002e0u,&objects->mtx))return sc_ui_dlc_readiness_failure(4);
    if(!objects->mtx)return sc_ui_dlc_readiness_failure(2);
    if(!sc_ui_dlc_default_db(base,&objects->db))return sc_ui_dlc_readiness_failure(9);
    if(!objects->db)return sc_ui_dlc_readiness_failure(3);
    // Only the verified DB header through its root pointer at +0x18 is needed.
    unsigned char catalog[0x240],mtx[0xc0],db[0x20];
    if(!sc_ui_dlc_read(objects->catalog,catalog,sizeof catalog)||
       !sc_ui_dlc_read(objects->mtx,mtx,sizeof mtx)||
       !sc_ui_dlc_read(objects->db,db,sizeof db))return sc_ui_dlc_readiness_failure(4);
    uintptr_t vptr;memcpy(&vptr,mtx,8);
    if(vptr!=base+0x290e428u)return sc_ui_dlc_readiness_failure(5);
    objects->loaded=(mtx[0x78]&1u)!=0;
    uintptr_t first,last,capacity;memcpy(&first,catalog+0x1f8,8);memcpy(&last,catalog+0x200,8);memcpy(&capacity,catalog+0x208,8);
    // The native constructor's (0,0,0) is a valid offline state. Likewise an
    // allocated empty vector is valid. Reject malformed vectors, not absent
    // commerce data: 160b68c explicitly handles !194afb8 without rejecting packs.
    if((!first&&(last||capacity))||last<first||capacity<last||
       (first&7)||(last-first)%0x1d0||(capacity-first)%0x1d0||
       (capacity-first)/0x1d0>50000)return sc_ui_dlc_readiness_failure(7);
    unsigned char locale[3];uintptr_t locale_address=objects->catalog+0x1d0;
    if((signed char)catalog[0x1df]<0)memcpy(&locale_address,catalog+0x1d0,8);
    else if(catalog[0x1df]>15)return sc_ui_dlc_readiness_failure(8);
    if(!sc_ui_dlc_read(locale_address,locale,sizeof locale))return sc_ui_dlc_readiness_failure(8);
    uint32_t hash=0x811c9dc5u;
    for(size_t i=0;i<3;i++)hash=(hash*0x01000193u)^locale[i];
    objects->locale_hash=hash;
    if(!objects->loaded)atomic_store(&sc_ui_dlc_state.last_readiness,6);
    return true;
}
static bool sc_ui_dlc_same(const SCUIDLCObjects *a,const SCUIDLCObjects *b) {
    return a->catalog==b->catalog&&a->mtx==b->mtx&&a->db==b->db&&a->locale_hash==b->locale_hash;
}
static bool sc_ui_dlc_string(uintptr_t address,char output[128]) {
    unsigned char value[16];if(!sc_ui_dlc_read(address,value,sizeof value))return false;
    size_t length;uintptr_t text=address;
    if((signed char)value[15]<0){uint32_t n;memcpy(&n,value+8,4);length=n;memcpy(&text,value,8);}
    else {if(value[15]>15)return false;length=15-value[15];}
    if(length>=128||!sc_ui_dlc_read(text,output,length+1)||output[length])return false;
    return strlen(output)==length;
}
static bool sc_ui_dlc_measure(const SCUIDLCObjects *objects,unsigned *rows,unsigned *db_owned,unsigned *ui_owned,bool *blocked) {
    *rows=*db_owned=*ui_owned=0;*blocked=false;uintptr_t catalog_root,db_root;
    if(!sc_ui_dlc_ptr(objects->catalog+0xd8,&catalog_root)||!sc_ui_dlc_ptr(objects->db+0x18,&db_root))return false;
    uintptr_t local_begin,local_end;
    if(!sc_ui_dlc_ptr(objects->catalog+0x1f8,&local_begin)||!sc_ui_dlc_ptr(objects->catalog+0x200,&local_end))return false;
    if(local_end<local_begin||(local_end-local_begin)%0x1d0||(local_end-local_begin)/0x1d0>50000)return false;
    unsigned char local_owned[113]={0};bool local_found[113]={false};unsigned display_rows=0;
    for(uintptr_t row=local_begin;row<local_end;row+=0x1d0){
        char offer[128];if(!sc_ui_dlc_string(row,offer))return false;
        for(size_t i=0;i<sc_ui_dlc_state.count;i++)if(!strcmp(offer,sc_ui_dlc_state.offers[i])){
            if(local_found[i]||!sc_ui_dlc_read(row+0x156,&local_owned[i],1))return false;
            local_found[i]=true;display_rows++;
        }
    }
    atomic_store(&sc_ui_dlc_state.last_display_rows,display_rows);
    for(size_t i=0;i<sc_ui_dlc_state.count;i++){
        uint64_t id=sc_ui_dlc_state.products[i],key=id|((uint64_t)objects->locale_hash<<32);uintptr_t product=0,record=0;
        if(!sc_ui_dlc_tree_find(catalog_root,key,&product,NULL))return false;
        if(!product)continue;
        unsigned char p[0x130];if(!sc_ui_dlc_read(product,p,sizeof p))return false;
        uint64_t pid;uint32_t pack;memcpy(&pid,p+0x10,8);memcpy(&pack,p+0x12c,4);
        char offer[128];if(!sc_ui_dlc_string(product+0x18,offer))return false;
        if(pid!=id||pack!=sc_ui_dlc_state.enums[i]||strcmp(offer,sc_ui_dlc_state.offers[i]))continue;
        (*rows)++;
        if(!sc_ui_dlc_tree_find(db_root,id,&record,NULL))return false;
        if(!record)continue;
        unsigned char r[0x58];if(!sc_ui_dlc_read(record,r,sizeof r))return false;
        uint64_t rid;uint32_t trial;memcpy(&rid,r+0x18,8);memcpy(&trial,r+0x44,4);
        // Original19614b0 accepts non-trialNONE0/CONVERTED1; preserve any
        // stronger native record instead of rewriting it or trial mode.
        if(rid!=id)continue;
        if(trial>1){uint32_t version,presence;memcpy(&version,r+0x28,4);memcpy(&presence,r+0x54,4);
            if((presence&2u)&&version!=UINT32_C(0xfffffffe))*blocked=true;
            continue;
        }
        (*db_owned)++;
        // Given the verified existing current-locale row and this exact DB
        // record, original1949524's direct product branch returns true.
        // The legacy MTX queries filter on primary Product+100. Native194f7d4 sets it
        // before the optional display lookup and safely skips an absent offer.
        // Serializer160aeac falls back to the DB when194b61c has no offer row.
        // These counters do not prove that the newer AMP collection feed has
        // produced any rows; that feed uses RequestDataForEngagementLayout.
        // Existing commerce rows must still agree; never hide a stale row.
        if(p[0x100]&&(!local_found[i]||local_owned[i]))(*ui_owned)++;
    }
    return true;
}
static void sc_ui_dlc_record_counts(unsigned rows,unsigned db,unsigned owned,unsigned reason) {
    atomic_store(&sc_ui_dlc_state.last_rows,rows);atomic_store(&sc_ui_dlc_state.last_db_owned,db);
    atomic_store(&sc_ui_dlc_state.last_ui_owned,owned);atomic_store(&sc_ui_dlc_state.last_reason,reason);
}
typedef struct {unsigned saved_depth;bool locked;} SCUIDLCScope;
static void sc_ui_dlc_scope_cleanup(SCUIDLCScope *scope) {
    sc_ui_dlc_import_depth=scope->saved_depth;
    if(scope->locked)atomic_flag_clear_explicit(&sc_ui_dlc_busy,memory_order_release);
}
static void sc_ui_dlc_attempt(void) {
    atomic_fetch_add(&sc_ui_dlc_state.attempts,1);
    if(!sc_ui_dlc_state.count){atomic_fetch_add(&sc_ui_dlc_state.skipped,1);atomic_store(&sc_ui_dlc_state.last_reason,1);return;}
    if(sc_ui_dlc_import_depth||atomic_flag_test_and_set_explicit(&sc_ui_dlc_busy,memory_order_acquire)){
        atomic_fetch_add(&sc_ui_dlc_state.reentrant,1);atomic_store(&sc_ui_dlc_state.last_reason,2);return;
    }
    SCUIDLCScope scope __attribute__((cleanup(sc_ui_dlc_scope_cleanup)))={sc_ui_dlc_import_depth,true};
    SCUIDLCObjects before,after;unsigned rows=0,db=0,owned=0;bool blocked=false;
    if(!sc_ui_dlc_objects(&before)){atomic_fetch_add(&sc_ui_dlc_state.skipped,1);sc_ui_dlc_record_counts(0,0,0,3);return;}
    if(!before.loaded){
        // Original native getters1947b10/1947918 call this persistence loader
        // in their own UI callback before reading notification state. It may
        // initialize/save a missing view file by original native semantics.
        atomic_fetch_add(&sc_ui_dlc_state.loads,1);
        bool loaded=SC_UI_DLC_LOAD_VIEW(sc_ui_dlc_state.base)((void*)before.mtx);
        if(!loaded){atomic_store(&sc_ui_dlc_state.last_readiness,10);sc_ui_dlc_record_counts(0,0,0,3);return;}
        if(!sc_ui_dlc_objects(&after)||!sc_ui_dlc_same(&before,&after)){
            atomic_store(&sc_ui_dlc_state.last_readiness,11);sc_ui_dlc_record_counts(0,0,0,7);return;
        }
        if(!after.loaded){atomic_store(&sc_ui_dlc_state.last_readiness,6);sc_ui_dlc_record_counts(0,0,0,3);return;}
        before=after;
    }
    if(!sc_ui_dlc_measure(&before,&rows,&db,&owned,&blocked)){sc_ui_dlc_record_counts(rows,db,owned,5);return;}
    sc_ui_dlc_record_counts(rows,db,owned,blocked?10:0);
    if(blocked)return;
    if(rows!=sc_ui_dlc_state.count){atomic_store(&sc_ui_dlc_state.last_reason,4);return;}
    if(db==sc_ui_dlc_state.count&&owned==sc_ui_dlc_state.count)return;
    SCUIDLCBorrowedView view={0};view.kind=1;view.begin=sc_ui_dlc_state.products;view.end=view.begin+sc_ui_dlc_state.count;
    unsigned prior_hits=sc_ui_dlc_scope_alias_hits;
    sc_ui_dlc_import_depth=scope.saved_depth+1;
    atomic_fetch_add(&sc_ui_dlc_state.imports,1);
    SC_UI_DLC_IMPORT(sc_ui_dlc_state.base)(&view);
    // Do not broaden suppression beyond the synchronous original-import cascade.
    sc_ui_dlc_import_depth=scope.saved_depth;
    if(sc_ui_dlc_scope_alias_hits==prior_hits){atomic_store(&sc_ui_dlc_state.last_reason,6);return;}
    if(!sc_ui_dlc_objects(&after)||!sc_ui_dlc_same(&before,&after)||!after.loaded){atomic_store(&sc_ui_dlc_state.last_reason,7);return;}
    if(!sc_ui_dlc_measure(&after,&rows,&db,&owned,&blocked)){sc_ui_dlc_record_counts(rows,db,owned,5);return;}
    bool success=!blocked&&rows==sc_ui_dlc_state.count&&db==sc_ui_dlc_state.count&&owned==sc_ui_dlc_state.count;
    sc_ui_dlc_record_counts(rows,db,owned,success?0:(blocked?10:8));
    if(success)atomic_fetch_add(&sc_ui_dlc_state.verified,1);
}

// Call FIRST in the root uintptr_t-return guard bridge, with its own LR.
// Unrecognized callsites never call game functions or the original guard.
static void sc_ui_dlc_diagnostic(void) {
#ifdef SHIMLOG
    unsigned rows=atomic_load(&sc_ui_dlc_state.last_rows),db=atomic_load(&sc_ui_dlc_state.last_db_owned);
    unsigned owned=atomic_load(&sc_ui_dlc_state.last_ui_owned),reason=atomic_load(&sc_ui_dlc_state.last_reason);
    unsigned readiness=atomic_load(&sc_ui_dlc_state.last_readiness);
    unsigned key=(reason<<28)|(readiness<<24)|(rows<<16)|(db<<8)|owned;
    if(atomic_exchange(&sc_ui_dlc_state.diagnostic_key,key)!=key&&
       atomic_fetch_add(&sc_ui_dlc_state.diagnostic_lines,1)<32)
        SHIMLOG("dlc-ui selected=%lu products=%u db=%u collection-owned=%u reason=%u readiness=%u attempts=%u imports=%u verified=%u suppressed=%u reentrant=%u loads=%u optional-offers=%u",
          (unsigned long)sc_ui_dlc_state.count,rows,db,owned,reason,readiness,
          atomic_load(&sc_ui_dlc_state.attempts),atomic_load(&sc_ui_dlc_state.imports),
          atomic_load(&sc_ui_dlc_state.verified),atomic_load(&sc_ui_dlc_state.suppressed),atomic_load(&sc_ui_dlc_state.reentrant),atomic_load(&sc_ui_dlc_state.loads),atomic_load(&sc_ui_dlc_state.last_display_rows));
#endif
}
static bool sc_ui_dlc_if_callsite(uintptr_t a0,uintptr_t a1,uintptr_t a2,uintptr_t caller,uintptr_t *result) {
    uintptr_t base=sc_ui_dlc_state.base;
    if(!base||!atomic_load_explicit(&sc_ui_dlc_prepared,memory_order_acquire))return false;
    if(caller==base+0x161bac4u){
        if(sc_ui_dlc_import_depth){sc_ui_dlc_scope_alias_hits++;atomic_fetch_add(&sc_ui_dlc_state.suppressed,1);*result=0;}
        else *result=SC_UI_DLC_CD_GETTER(base)();
        return true;
    }
    // This exact caller is only the synchronous type2 Collection request.
    // Preserve the original request object and response/exception lifecycle;
    // other request types keep their original asynchronous dispatch unchanged.
    if(caller==base+0x2222b00u){
        sc_ui_dlc_attempt();sc_ui_dlc_diagnostic();
        SC_UI_DLC_COLLECTION(base)(a0);*result=0;return true;
    }
    SCUIDLCQuery query;
    if(caller==base+0x1385efcu)query=SC_UI_DLC_CELEBRATION(base);
    else if(caller==base+0x13862ccu)query=SC_UI_DLC_PACKS(base);
    else return false;
    sc_ui_dlc_attempt();sc_ui_dlc_diagnostic();query(a0,a1,a2);*result=0;return true;
}
