#ifndef PORT_TO_IOS_CONTENT_ROOT_H
#define PORT_TO_IOS_CONTENT_ROOT_H

#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Only this selector chooses bundled versus legacy game content. User data is
// deliberately outside its scope. The returned descriptor belongs to the caller.
typedef struct {
    int descriptor;
    bool bundled;
    char path[PATH_MAX];
} SCPortContentRoot;

static bool sc_port_content_mode(id flag, bool *bundled) {
    if (!bundled) return false;
    *bundled = false;
    if (!flag) return true;
    if (![flag isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)flag) != CFBooleanGetTypeID()) return false;
    *bundled = [flag boolValue];
    return true;
}

static bool sc_port_absolute_root(const char *path) {
    if (!path || path[0] != '/') return false;
    size_t length = strnlen(path, PATH_MAX);
    if (length < 2 || length >= PATH_MAX || path[length - 1] == '/') return false;
    const char *part = path + 1;
    for (const char *p = part;; ++p) {
        unsigned char c = (unsigned char)*p;
        if (!c || c == '/') {
            size_t count = (size_t)(p - part);
            if (!count || count > NAME_MAX || (count == 1 && part[0] == '.') ||
                (count == 2 && part[0] == '.' && part[1] == '.')) return false;
            if (!c) return true;
            part = p + 1;
        } else if (c < 32 || c == 127) return false;
    }
}

static bool sc_port_same_directory(int descriptor, int parent, const char *name) {
    struct stat opened, named;
    return descriptor >= 0 && fstat(descriptor, &opened) == 0 &&
        fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
        S_ISDIR(opened.st_mode) && S_ISDIR(named.st_mode) &&
        opened.st_dev == named.st_dev && opened.st_ino == named.st_ino;
}

static bool sc_port_optional_directory(int parent, const char *name) {
    struct stat named;
    if (fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) != 0) return errno == ENOENT;
    if (!S_ISDIR(named.st_mode)) return false;
    int descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    bool valid = sc_port_same_directory(descriptor, parent, name);
    if (descriptor >= 0) close(descriptor);
    return valid;
}

// bundlePath and documentsPath come from the process's main bundle and home,
// never a user-configurable path. Components beneath the trusted bundle are
// opened individually without following symbolic links.
static bool sc_port_content_open(NSString *bundlePath, NSString *documentsPath,
                                 id flag, SCPortContentRoot *result) {
    if (!result) return false;
    memset(result, 0, sizeof(*result));
    result->descriptor = -1;
    bool bundled = false;
    if (!sc_port_content_mode(flag, &bundled)) return false;
    const char *rootPath = (bundled ? bundlePath : documentsPath).fileSystemRepresentation;
    if (!sc_port_absolute_root(rootPath)) return false;
    if (bundled && ![bundlePath.pathExtension isEqualToString:@"app"]) return false;

    int root = -1, gameData = -1, content = -1, data = -1;
    bool valid = false;
    root = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (!sc_port_same_directory(root, AT_FDCWD, rootPath)) goto done;
    if (!bundled) {
        if (strlcpy(result->path, rootPath, sizeof(result->path)) >= sizeof(result->path)) goto done;
        result->descriptor = root; root = -1;
        valid = true;
        goto done;
    }
    gameData = openat(root, "GameData", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (!sc_port_same_directory(gameData, root, "GameData")) goto done;
    content = openat(gameData, "Content", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (!sc_port_same_directory(content, gameData, "Content")) goto done;
    data = openat(content, "Data", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (!sc_port_same_directory(data, content, "Data") ||
        !sc_port_optional_directory(content, "Delta") ||
        !sc_port_optional_directory(content, "The Sims 4 Packs")) goto done;
    if (!sc_port_same_directory(root, AT_FDCWD, rootPath) ||
        !sc_port_same_directory(gameData, root, "GameData") ||
        !sc_port_same_directory(content, gameData, "Content")) goto done;
    {
        int length = snprintf(result->path, sizeof(result->path), "%s/GameData/Content", rootPath);
        if (length <= 0 || (size_t)length >= sizeof(result->path)) goto done;
    }
    result->descriptor = content; content = -1;
    result->bundled = true;
    valid = true;
done:
    if (data >= 0) close(data);
    if (content >= 0) close(content);
    if (gameData >= 0) close(gameData);
    if (root >= 0) close(root);
    if (!valid) result->path[0] = 0;
    return valid;
}

static bool sc_port_process_content_root(SCPortContentRoot *result) {
    NSBundle *bundle = NSBundle.mainBundle;
    return sc_port_content_open(bundle.bundlePath,
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"],
        [bundle objectForInfoDictionaryKey:@"PortToIosBundledContent"], result);
}

#endif
