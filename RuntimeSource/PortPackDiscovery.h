#ifndef PORT_TO_IOS_PACK_DISCOVERY_H
#define PORT_TO_IOS_PACK_DISCOVERY_H

#import <Foundation/Foundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* Include after sc_dlc_validate_tree. This discovers a bounded structural
 * snapshot of local content. It does not provide an authoritative inventory or
 * hash bulk DBPF bodies; callers must retain pinned validation where available. */
static uint32_t sc_port_pack_u32(const unsigned char *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint64_t sc_port_pack_u64(const unsigned char *p) {
    return (uint64_t)sc_port_pack_u32(p) | (uint64_t)sc_port_pack_u32(p + 4) << 32;
}

static BOOL sc_port_pack_assets_identifier(const char *version, const char *packID) {
    if (!version || !sc_dlc_pack_id(packID)) return NO;
    size_t length = strnlen(version, 128);
    if (!length || length >= 128) return NO;
    static const char prefix[] = "1.assets.";
    size_t count = strlen(packID);
    if (length < sizeof(prefix) - 1 + 1 + 1 + count + 1 + 1 || memcmp(version, prefix, sizeof(prefix) - 1)) return NO;
    const char *revision = strrchr(version, '.');
    if (!revision || !revision[1] || revision - version < (ptrdiff_t)(sizeof(prefix) - 1 + 1 + 1 + count)) return NO;
    const char *identifier = revision - count, *branch = version + sizeof(prefix) - 1;
    if (identifier[-1] != '-') return NO;
    size_t branchLength = (size_t)(identifier - 1 - branch);
    if (!branchLength || branchLength > 64) return NO;
    for (size_t i = 0; i < branchLength; ++i) {
        unsigned char c = (unsigned char)branch[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
              (c >= '0' && c <= '9') || c == '_' || c == '-')) return NO;
    }
    for (size_t i = 0; i < count; ++i) {
        char expected = packID[i];
        if (expected >= 'A' && expected <= 'Z') expected = (char)(expected - 'A' + 'a');
        if (identifier[i] != expected) return NO;
    }
    for (const char *digit = revision + 1; *digit; ++digit)
        if (*digit < '0' || *digit > '9') return NO;
    return YES;
}

static BOOL sc_port_pack_dbpf(NSData *header, uint64_t fileSize) {
    static const unsigned char expected[12] = {'D','B','P','F',2,0,0,0,1,0,0,0};
    if (header.length != 96 || fileSize < 96 || memcmp(header.bytes, expected, sizeof(expected))) return NO;
    const unsigned char *bytes = header.bytes;
    uint32_t count = sc_port_pack_u32(bytes + 36), indexSize = sc_port_pack_u32(bytes + 44);
    uint64_t offset = sc_port_pack_u64(bytes + 64);
    if (sc_port_pack_u32(bytes + 60) != 3) return NO;
    if (!count) return indexSize == 0 && offset == 0;
    return offset >= 96 && offset <= fileSize && indexSize >= 4 &&
        (uint64_t)indexSize <= fileSize - offset && (uint64_t)count <= ((uint64_t)indexSize - 4) / 20;
}

static BOOL sc_port_pack_snapshot(int packFD, int directory, NSString *prefix,
                                  NSMutableArray<NSDictionary *> *files, NSMutableSet<NSString *> *paths,
                                  size_t *seen, SCDLCVersion *version, BOOL *hasVersion,
                                  SCDLCMeasurement *measurement) {
    int copy = dup(directory);
    if (copy < 0) return NO;
    DIR *stream = fdopendir(copy);
    if (!stream) { close(copy); return NO; }
    rewinddir(stream);
    BOOL valid = YES;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(stream);
        if (!entry) { if (errno) valid = NO; break; }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        if (++*seen > SC_DLC_FILE_LIMIT * 2) { valid = NO; break; }
        NSString *name = [NSString stringWithUTF8String:entry->d_name];
        struct stat before, after, named;
        if (!name || fstatat(directory, entry->d_name, &before, AT_SYMLINK_NOFOLLOW)) { valid = NO; break; }
        if (S_ISREG(before.st_mode) && ([name isEqual:@".DS_Store"] || [name hasPrefix:@"._"])) continue;
        NSString *relative = prefix.length ? [prefix stringByAppendingPathComponent:name] : name;
        if (!sc_dlc_string(relative) || !sc_dlc_relative(relative.UTF8String)) { valid = NO; break; }
        if (S_ISDIR(before.st_mode)) {
            int child = sc_dlc_open_child(directory, entry->d_name, true);
            BOOL childOK = child >= 0 && fstat(child, &after) == 0 && sc_dlc_same_stat(&before, &after) &&
                sc_port_pack_snapshot(packFD, child, relative, files, paths, seen, version, hasVersion, measurement) &&
                fstat(child, &after) == 0 && sc_dlc_same_stat(&before, &after) &&
                fstatat(directory, entry->d_name, &named, AT_SYMLINK_NOFOLLOW) == 0 && sc_dlc_same_stat(&after, &named);
            if (child >= 0) close(child);
            if (!childOK) { valid = NO; break; }
            continue;
        }
        if (!S_ISREG(before.st_mode) || before.st_size <= 0 || files.count >= SC_DLC_FILE_LIMIT ||
            [paths containsObject:relative.lowercaseString]) { valid = NO; break; }
        BOOL package = [relative hasSuffix:@".package"] || [relative hasSuffix:@".world"];
        BOOL metadata = [relative hasSuffix:@".cfg"] || [relative hasSuffix:@".ini"];
        if ((!package && !metadata) || (package && before.st_size < 96) ||
            (metadata && before.st_size > SC_DLC_META_LIMIT)) { valid = NO; break; }
        size_t amount = package ? 96 : (size_t)before.st_size;
        NSData *bytes = sc_dlc_read_at(packFD, relative.UTF8String, (uint64_t)before.st_size, amount, measurement);
        if (!bytes || fstatat(directory, entry->d_name, &after, AT_SYMLINK_NOFOLLOW) ||
            !sc_dlc_same_stat(&before, &after) || (package && !sc_port_pack_dbpf(bytes, (uint64_t)before.st_size))) {
            valid = NO; break;
        }
        if ([relative isEqual:@"Version.ini"]) {
            if (*hasVersion || !sc_dlc_parse_version(bytes.bytes, bytes.length, version)) { valid = NO; break; }
            *hasVersion = YES;
        }
        NSString *check = package ? @"444250460200000001000000" : sc_dlc_digest(bytes);
        if (!check) { valid = NO; break; }
        [paths addObject:relative.lowercaseString];
        [files addObject:@{@"path":relative, @"bytes":@((uint64_t)before.st_size),
                          package ? @"header12" : @"sha256":check}];
    }
    closedir(stream);
    return valid;
}

static NSDictionary *sc_port_discover_tree(int categoryRoot, NSString *packID, BOOL delta,
                                          SCDLCVersion *version, SCDLCMeasurement *measurement) {
    if (version) memset(version, 0, sizeof(*version));
    if (!version || !sc_dlc_string(packID) || !sc_dlc_pack_id(packID.UTF8String)) return nil;
    int packFD = sc_dlc_open_child(categoryRoot, packID.UTF8String, true);
    if (packFD < 0) return nil;
    NSDictionary *result = nil;
    @try {
        struct stat before, after, named;
        if (fstat(packFD, &before)) return nil;
        NSMutableArray<NSDictionary *> *files = [NSMutableArray new];
        NSMutableSet<NSString *> *paths = [NSMutableSet new];
        SCDLCVersion observed = {0}; BOOL hasVersion = NO; size_t seen = 0;
        if (!sc_port_pack_snapshot(packFD, packFD, @"", files, paths, &seen, &observed, &hasVersion, measurement) ||
            !hasVersion || fstat(packFD, &after) || !sc_dlc_same_stat(&before, &after) ||
            fstatat(categoryRoot, packID.UTF8String, &named, AT_SYMLINK_NOFOLLOW) || !sc_dlc_same_stat(&after, &named)) return nil;
        NSMutableDictionary *metadata = [@{@"packversion":[NSString stringWithUTF8String:observed.pack_version],
            @"assetsversion":[NSString stringWithUTF8String:observed.assets_version]} mutableCopy];
        if (delta) metadata[@"baseassetsversion"] = [NSString stringWithUTF8String:observed.base_assets_version];
        [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"path"] compare:b[@"path"] options:NSLiteralSearch];
        }];
        NSDictionary *tree = @{@"version":metadata, @"files":[files copy]};
        SCDLCVersion verified = {0};
        if (!sc_dlc_tree_shape(tree, delta) ||
            !sc_dlc_validate_tree(categoryRoot, packID, tree, &verified, measurement) ||
            fstat(packFD, &after) || !sc_dlc_same_stat(&before, &after) ||
            fstatat(categoryRoot, packID.UTF8String, &named, AT_SYMLINK_NOFOLLOW) || !sc_dlc_same_stat(&after, &named)) return nil;
        *version = verified;
        result = tree;
    } @finally { close(packFD); }
    return result;
}

#endif
