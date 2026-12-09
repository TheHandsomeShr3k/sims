// Local discovery for native-supported IDs without a complete pinned dataset.
// The native publisher, product map, authentication and health-reference schema
// are unchanged. An observed inventory is structural evidence, not provenance.
#ifndef PORT_TO_IOS_PACK_CATALOG_H
#define PORT_TO_IOS_PACK_CATALOG_H

static uint32_t sc_port_native_pack_enum(const char *identifier) {
    if(!sc_dlc_pack_id(identifier))return 0;
    for(size_t i=0;i<149;i++)if(!strcmp(identifier,sc_dlc_native_pack_ids[i]))return (uint32_t)i+1;
    return 0;
}
static BOOL sc_port_pack_candidates(int root,int error,NSMutableSet<NSString *> *candidates) {
    if(root<0)return error==ENOENT;
    int copy=dup(root);if(copy<0)return NO;DIR *stream=fdopendir(copy);if(!stream){close(copy);return NO;}
    rewinddir(stream);BOOL ok=YES;size_t seen=0;
    for(;;){errno=0;struct dirent *entry=readdir(stream);if(!entry){if(errno)ok=NO;break;}
        if(!strcmp(entry->d_name,".")||!strcmp(entry->d_name,".."))continue;
        if(++seen>1024){ok=NO;break;}
        if(!sc_dlc_pack_id(entry->d_name))continue;
        NSString *identifier=[NSString stringWithUTF8String:entry->d_name];if(!identifier){ok=NO;break;}
        [candidates addObject:identifier];if(candidates.count>SC_DLC_PACK_LIMIT){ok=NO;break;}
    }
    closedir(stream);return ok;
}
static BOOL sc_port_pack_discovery(int roots[4],int errors[4],BOOL hasExternal,
                                    NSArray<NSDictionary *> *pinned,const char *baseVersion,
                                    SCDLCMeasurement *result) {
    NSMutableSet<NSString *> *candidates=[NSMutableSet new],*complete=[NSMutableSet new],*placeholders=[NSMutableSet new];
    for(NSDictionary *pack in pinned){
        if(pack[@"full"]!=NSNull.null)[complete addObject:pack[@"id"]];
        else [placeholders addObject:pack[@"id"]];
    }
    for(size_t i=0;i<4;i++)if(!sc_port_pack_candidates(roots[i],errors[i],candidates))return NO;
    for(NSString *identifier in [[candidates allObjects] sortedArrayUsingSelector:@selector(compare:)]){
        if([complete containsObject:identifier])continue; // Never downgrade pinned validation.
        const char *name=identifier.UTF8String;uint32_t number=sc_port_native_pack_enum(name);
        if(!number){
            if(result->unsupported>=SC_DLC_PACK_LIMIT)return NO;
            strlcpy(result->unsupported_ids[result->unsupported++],name,6);continue;
        }
        int fp=sc_ch_presence(roots[0],errors[0],name),dp=sc_ch_presence(roots[1],errors[1],name);
        int externalFull=hasExternal?sc_ch_presence(roots[2],errors[2],name):0;
        BOOL placeholder=[placeholders containsObject:identifier];
        // These four pre-existing base-update placeholders were intentionally
        // absent as DLCs. A complete newly copied pair can now supply the full.
        if(placeholder&&fp==0&&externalFull==0)continue;
        size_t selected=hasExternal&&fp==0&&(dp==0||placeholder)?2:0;
        if(selected){fp=externalFull;dp=sc_ch_presence(roots[3],errors[3],name);}
        SCDLCVersion f={0},d={0};
        BOOL matching=sc_port_discover_tree(roots[selected],identifier,NO,&f,result)!=nil&&
            sc_port_discover_tree(roots[selected+1],identifier,YES,&d,result)!=nil&&
            !strcmp(f.assets_version,d.base_assets_version)&&
            sc_port_pack_assets_identifier(f.assets_version,name)&&sc_port_pack_assets_identifier(d.assets_version,name)&&
            sc_port_pack_assets_identifier(d.base_assets_version,name);
        BOOL valid=matching&&!strcmp(d.pack_version,baseVersion);
        if(matching&&!valid){
            if(result->incompatible>=SC_DLC_PACK_LIMIT)return NO;
            size_t index=result->incompatible++;
            strlcpy(result->incompatible_ids[index],name,6);
            strlcpy(result->incompatible_versions[index],d.pack_version,128);
        }
        if(!valid){
            result->invalid++;
            if(sc_ch_invalid_import(fp,dp)){
                if(result->health_invalid>=SC_DLC_PACK_LIMIT)return NO;
                strlcpy(result->health_invalid_ids[result->health_invalid++],name,6);
            }
            continue;
        }
        if(result->count>=SC_DLC_PACK_LIMIT)return NO;
        SCDLCCatalogEntry *entry=&result->entries[result->count++];
        strlcpy(entry->pack_id,name,sizeof entry->pack_id);entry->pack_enum=number;
        entry->full_valid=true;entry->delta_valid=true;entry->external_content=selected==2;
        strlcpy(entry->full_assets_version,f.assets_version,sizeof entry->full_assets_version);
        strlcpy(entry->delta_assets_version,d.assets_version,sizeof entry->delta_assets_version);
        result->discovered++;
    }
    return YES;
}
#endif
