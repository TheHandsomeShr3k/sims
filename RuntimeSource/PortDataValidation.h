#ifndef PORT_TO_IOS_DATA_VALIDATION_H
#define PORT_TO_IOS_DATA_VALIDATION_H

#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* Small trusted bundle inventory; bulk DBPF data is size/header checked, while
 * configuration, archives and reviewed mode variants are hashed in bounded chunks. */
enum { SCPortDataManifestLimit = 1024 * 1024, SCPortDataFileLimit = 512,
       SCPortDataDepthLimit = 64 };

typedef struct {
    int descriptors[SCPortDataDepthLimit];
    struct stat identity[SCPortDataDepthLimit];
    char *names[SCPortDataDepthLimit];
    char path[PATH_MAX];
    unsigned count;
} SCPortDataPath;

static BOOL sc_port_data_fail(NSString **reason, NSString *message) {
    if (reason) *reason = message;
    return NO;
}

static bool sc_port_data_same_object(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_mode == b->st_mode;
}

static bool sc_port_data_same_file(const struct stat *a, const struct stat *b) {
    return sc_port_data_same_object(a, b) && a->st_size == b->st_size &&
        a->st_mtimespec.tv_sec == b->st_mtimespec.tv_sec &&
        a->st_mtimespec.tv_nsec == b->st_mtimespec.tv_nsec &&
        a->st_ctimespec.tv_sec == b->st_ctimespec.tv_sec &&
        a->st_ctimespec.tv_nsec == b->st_ctimespec.tv_nsec;
}

static bool sc_port_data_relative(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length) return false;
    const char *path = value.UTF8String;
    if (!path) return false;
    size_t length = strlen(path);
    if (!length || length >= PATH_MAX || length != [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] ||
        path[0] == '/' || path[length - 1] == '/') return false;
    unsigned components = 0;
    for (const char *component = path; *component;) {
        const char *end = strchr(component, '/');
        size_t count = end ? (size_t)(end - component) : strlen(component);
        if (!count || count > NAME_MAX || ++components >= SCPortDataDepthLimit ||
            (count == 1 && component[0] == '.') ||
            (count == 2 && component[0] == '.' && component[1] == '.')) return false;
        for (size_t i = 0; i < count; ++i)
            if ((unsigned char)component[i] < 32 || (unsigned char)component[i] == 127 || component[i] == '\\') return false;
        if (!end) break;
        component = end + 1;
    }
    return true;
}

static void sc_port_data_path_close(SCPortDataPath *path) {
    while (path->count) close(path->descriptors[--path->count]);
}

static bool sc_port_data_path_stable(const SCPortDataPath *path) {
    if (!path->count) return false;
    for (unsigned i = 0; i < path->count; ++i) {
        struct stat descriptor, entry;
        if (fstat(path->descriptors[i], &descriptor) ||
            !sc_port_data_same_object(&path->identity[i], &descriptor)) return false;
        if (i && (fstatat(path->descriptors[i - 1], path->names[i], &entry, AT_SYMLINK_NOFOLLOW) ||
                  !sc_port_data_same_object(&path->identity[i], &entry))) return false;
        if (i + 1 == path->count && !sc_port_data_same_file(&path->identity[i], &descriptor)) return false;
    }
    return true;
}

/* Keep every ancestor pinned until the read finishes and recheck its named
 * entry. A replaced directory cannot redirect a read through a symlink. */
static bool sc_port_data_path_open(int root, NSString *relative, SCPortDataPath *result) {
    memset(result, 0, sizeof(*result));
    if (!sc_port_data_relative(relative)) return false;
    int descriptor = fcntl(root, F_DUPFD_CLOEXEC, 0);
    struct stat st;
    if (descriptor < 0) return false;
    if (fstat(descriptor, &st) || !S_ISDIR(st.st_mode)) { close(descriptor); return false; }
    result->descriptors[0] = descriptor; result->identity[0] = st; result->count = 1;
    strlcpy(result->path, relative.UTF8String, sizeof(result->path));
    char *component = result->path;
    while (component && *component) {
        char *next = strchr(component, '/');
        if (next) *next++ = 0;
        unsigned index = result->count;
        int flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (next ? O_DIRECTORY : O_NONBLOCK);
        descriptor = openat(result->descriptors[index - 1], component, flags);
        if (descriptor < 0) goto invalid;
        result->descriptors[index] = descriptor;
        result->names[index] = component;
        ++result->count;
        if (fstat(descriptor, &result->identity[index]) ||
            (next ? !S_ISDIR(result->identity[index].st_mode) : !S_ISREG(result->identity[index].st_mode))) goto invalid;
        component = next;
    }
    if (!sc_port_data_path_stable(result)) goto invalid;
    return true;
invalid:
    sc_port_data_path_close(result);
    return false;
}

static bool sc_port_data_integer(id object, int64_t *result) {
    if (![object isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)object) == CFBooleanGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)object)) return false;
    if ([object compare:@0] == NSOrderedAscending || [object compare:@(INT64_MAX)] == NSOrderedDescending) return false;
    *result = [object longLongValue];
    return true;
}

static bool sc_port_data_hex(id value, unsigned char *output, size_t count) {
    if (![value isKindOfClass:NSString.class] || [value length] != count * 2) return false;
    const char *hex = [value UTF8String];
    if (!hex || strlen(hex) != count * 2) return false;
    for (size_t i = 0; i < count * 2; ++i) {
        unsigned char c = (unsigned char)hex[i];
        unsigned v = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 :
                     c >= 'A' && c <= 'F' ? c - 'A' + 10 : 16;
        if (v == 16) return false;
        if (i % 2) output[i / 2] |= (unsigned char)v;
        else output[i / 2] = (unsigned char)(v << 4);
    }
    return true;
}

static bool sc_port_data_pread_all(int descriptor, void *bytes, size_t length, off_t offset) {
    size_t done = 0;
    while (done < length) {
        ssize_t count = pread(descriptor, (unsigned char *)bytes + done, length - done, offset + (off_t)done);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return false;
        done += (size_t)count;
    }
    return true;
}

static bool sc_port_data_hash(int descriptor, int64_t length, unsigned char output[CC_SHA256_DIGEST_LENGTH]) {
    CC_SHA256_CTX hash;
    if (CC_SHA256_Init(&hash) != 1) return false;
    unsigned char buffer[65536];
    for (int64_t offset = 0; offset < length;) {
        size_t count = (size_t)MIN((int64_t)sizeof(buffer), length - offset);
        if (!sc_port_data_pread_all(descriptor, buffer, count, (off_t)offset) ||
            CC_SHA256_Update(&hash, buffer, (CC_LONG)count) != 1) return false;
        offset += (int64_t)count;
    }
    return CC_SHA256_Final(output, &hash) == 1;
}

/* Foundation accepts repeated JSON member names. Reject these before trusting
 * the decoded dictionary, including differently escaped spellings of a key. */
static void sc_port_data_json_space(const unsigned char **cursor, const unsigned char *end) {
    while (*cursor < end && (**cursor == ' ' || **cursor == '\t' || **cursor == '\r' || **cursor == '\n')) ++*cursor;
}

static bool sc_port_data_json_string(const unsigned char **cursor, const unsigned char *end) {
    if (*cursor == end || *(*cursor)++ != '"') return false;
    while (*cursor < end) {
        unsigned char c = *(*cursor)++;
        if (c == '"') return true;
        if (c == '\\') { if (*cursor == end) return false; ++*cursor; }
    }
    return false;
}

static bool sc_port_data_json_unique_value(const unsigned char **cursor, const unsigned char *end, unsigned depth) {
    sc_port_data_json_space(cursor, end);
    if (*cursor == end || depth >= SCPortDataDepthLimit) return false;
    unsigned char type = **cursor;
    if (type == '"') return sc_port_data_json_string(cursor, end);
    if (type != '{' && type != '[') {
        const unsigned char *start = *cursor;
        while (*cursor < end && **cursor != ',' && **cursor != '}' && **cursor != ']' &&
               **cursor != ' ' && **cursor != '\t' && **cursor != '\r' && **cursor != '\n') ++*cursor;
        return *cursor > start;
    }
    ++*cursor;
    unsigned char close = type == '{' ? '}' : ']';
    NSMutableSet<NSString *> *keys = type == '{' ? [NSMutableSet new] : nil;
    sc_port_data_json_space(cursor, end);
    if (*cursor < end && **cursor == close) { ++*cursor; return true; }
    while (*cursor < end) {
        if (keys) {
            const unsigned char *start = *cursor;
            if (!sc_port_data_json_string(cursor, end)) return false;
            NSData *encoded = [NSData dataWithBytes:start length:(NSUInteger)(*cursor - start)];
            id key = [NSJSONSerialization JSONObjectWithData:encoded options:NSJSONReadingFragmentsAllowed error:NULL];
            if (![key isKindOfClass:NSString.class] || [keys containsObject:key]) return false;
            [keys addObject:key];
            sc_port_data_json_space(cursor, end);
            if (*cursor == end || *(*cursor)++ != ':') return false;
        }
        if (!sc_port_data_json_unique_value(cursor, end, depth + 1)) return false;
        sc_port_data_json_space(cursor, end);
        if (*cursor == end) return false;
        if (*(*cursor)++ == close) return true;
        if ((*cursor)[-1] != ',') return false;
        sc_port_data_json_space(cursor, end);
    }
    return false;
}

static bool sc_port_data_json_unique(NSData *bytes) {
    if (!bytes.length) return false;
    const unsigned char *cursor = bytes.bytes, *end = cursor + bytes.length;
    if (!sc_port_data_json_unique_value(&cursor, end, 0)) return false;
    sc_port_data_json_space(&cursor, end);
    return cursor == end;
}

/* UI.package can be the original or a reviewed offline-mode resource. Keep
 * both full hashes in runtime-only exports, where no source was selected yet. */
static bool sc_port_data_variants_valid(id value, int64_t primaryLength) {
    if (![value isKindOfClass:NSArray.class] || [value count] < 2 || [value count] > 4) return false;
    NSMutableSet<NSData *> *seen = [NSMutableSet new];
    bool primaryPresent = false;
    for (id item in value) {
        int64_t length;unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        if (![item isKindOfClass:NSDictionary.class] || [item count] != 2 ||
            !sc_port_data_integer(item[@"bytes"], &length) || length < 12 ||
            !sc_port_data_hex(item[@"sha256"], digest, sizeof digest)) return false;
        NSData *key = [NSData dataWithBytes:digest length:sizeof digest];
        if ([seen containsObject:key]) return false;
        [seen addObject:key];primaryPresent |= length == primaryLength;
    }
    return primaryPresent;
}

static BOOL sc_port_data_validate(int bundleRootFD, int dataRootFD, NSString **reason) {
    if (reason) *reason = nil;
    struct stat dataRoot;
    if (fstat(dataRootFD, &dataRoot) || !S_ISDIR(dataRoot.st_mode))
        return sc_port_data_fail(reason, @"Das Verzeichnis der Basisdaten ist ungültig.");
    SCPortDataPath manifestPath;
    if (!sc_port_data_path_open(bundleRootFD, @"GameData/PortToIosDataManifest.json", &manifestPath))
        return sc_port_data_fail(reason, @"Das Manifest der Basisdaten fehlt oder ist beschädigt.");
    NSData *manifest = nil;
    @try {
        off_t length = manifestPath.identity[manifestPath.count - 1].st_size;
        if (length > 0 && length <= SCPortDataManifestLimit) {
            NSMutableData *bytes = [NSMutableData dataWithLength:(NSUInteger)length];
            if (sc_port_data_pread_all(manifestPath.descriptors[manifestPath.count - 1], bytes.mutableBytes, bytes.length, 0) &&
                sc_port_data_path_stable(&manifestPath)) manifest = bytes;
        }
    } @finally { sc_port_data_path_close(&manifestPath); }
    id parsed = manifest ? [NSJSONSerialization JSONObjectWithData:manifest options:0 error:NULL] : nil;
    if (![parsed isKindOfClass:NSDictionary.class] || [parsed count] != 3 || !sc_port_data_json_unique(manifest))
        return sc_port_data_fail(reason, @"Das Manifest der Basisdaten ist ungültig.");
    NSDictionary *object = parsed;
    int64_t schema;
    if (!sc_port_data_integer(object[@"schema"], &schema) || schema != 1 ||
        ![object[@"baseGameVersion"] isEqual:@"1.130.60.1230"])
        return sc_port_data_fail(reason, @"Das Manifest passt nicht zur unterstützten Spielversion 1.130.60.1230.");
    NSArray *files = object[@"files"];
    if (![files isKindOfClass:NSArray.class] || !files.count || files.count > SCPortDataFileLimit)
        return sc_port_data_fail(reason, @"Das Manifest enthält keine gültige Liste der Basisdaten.");
    NSMutableSet<NSString *> *seen = [NSMutableSet new];
    for (id item in files) {
        if (![item isKindOfClass:NSDictionary.class])
            return sc_port_data_fail(reason, @"Ein Eintrag im Datenmanifest ist ungültig.");
        NSDictionary *entry = item;
        NSArray *variants = entry[@"variants"];
        if (entry.count != (variants ? 4u : 3u))
            return sc_port_data_fail(reason, @"Ein Eintrag im Datenmanifest ist ungültig.");
        NSString *relative = entry[@"path"];
        int64_t length;
        bool dbpf = [relative isKindOfClass:NSString.class] &&
            [@[@"package", @"world"] containsObject:relative.pathExtension.lowercaseString];
        unsigned char expected[CC_SHA256_DIGEST_LENGTH] = {0};
        if (!sc_port_data_relative(relative) || !sc_port_data_integer(entry[@"bytes"], &length) ||
            [seen containsObject:relative.lowercaseString] ||
            !sc_port_data_hex(entry[dbpf ? @"header12" : @"sha256"], expected, dbpf ? 12 : CC_SHA256_DIGEST_LENGTH) ||
            (dbpf && (length < 12 || memcmp(expected, "DBPF", 4))) ||
            (variants && (!dbpf || !sc_port_data_variants_valid(variants, length))))
            return sc_port_data_fail(reason, @"Ein Pfad oder Prüfwert im Datenmanifest ist ungültig.");
        [seen addObject:relative.lowercaseString];
        SCPortDataPath file;
        if (!sc_port_data_path_open(dataRootFD, relative, &file))
            return sc_port_data_fail(reason, [NSString stringWithFormat:@"Eine Basisdatei fehlt oder ist nicht lesbar: %@", relative]);
        bool valid = false;
        @try {
            unsigned index = file.count - 1;
            if (variants) {
                int64_t actualLength = file.identity[index].st_size;
                bool candidate = false;
                for (NSDictionary *variant in variants)
                    candidate |= [variant[@"bytes"] longLongValue] == actualLength;
                unsigned char header[12], digest[CC_SHA256_DIGEST_LENGTH];
                if (candidate && sc_port_data_pread_all(file.descriptors[index], header, sizeof header, 0) &&
                    !memcmp(header, expected, sizeof header) &&
                    sc_port_data_hash(file.descriptors[index], actualLength, digest)) {
                    for (NSDictionary *variant in variants) {
                        unsigned char variantDigest[CC_SHA256_DIGEST_LENGTH];
                        if ([variant[@"bytes"] longLongValue] == actualLength &&
                            sc_port_data_hex(variant[@"sha256"], variantDigest, sizeof variantDigest) &&
                            !memcmp(digest, variantDigest, sizeof digest)) valid = true;
                    }
                    valid &= sc_port_data_path_stable(&file);
                }
            } else if (file.identity[index].st_size == length) {
                unsigned char actual[CC_SHA256_DIGEST_LENGTH] = {0};
                bool read = dbpf ? sc_port_data_pread_all(file.descriptors[index], actual, 12, 0) :
                                   sc_port_data_hash(file.descriptors[index], length, actual);
                valid = read && !memcmp(actual, expected, dbpf ? 12 : CC_SHA256_DIGEST_LENGTH) && sc_port_data_path_stable(&file);
            }
        } @finally { sc_port_data_path_close(&file); }
        if (!valid)
            return sc_port_data_fail(reason, [NSString stringWithFormat:@"Eine Basisdatei ist unvollständig, verändert oder beschädigt: %@", relative]);
    }
    struct stat finalRoot;
    if (fstat(dataRootFD, &finalRoot) || !sc_port_data_same_object(&dataRoot, &finalRoot))
        return sc_port_data_fail(reason, @"Die Basisdaten wurden während der Prüfung verschoben.");
    return YES;
}

#endif
