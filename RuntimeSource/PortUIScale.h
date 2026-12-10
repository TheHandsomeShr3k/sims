// One-time, best-effort iOS UI option migration. No display or input geometry changes.
#ifndef SC_PORT_UI_SCALE_H
#define SC_PORT_UI_SCALE_H
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define SC_UI_OPTIONS_LIMIT (256u * 1024u)
#define SC_UI_MARKER_V1 ".porttoios-uiscale-v1"
#define SC_UI_MARKER_V2 ".porttoios-uiscale-v2"
#define SC_UI_BACKUP "Options.ini.porttoios-original"

typedef enum { SC_UI_ERROR = -1, SC_UI_UNCHANGED = 0, SC_UI_CHANGED = 1 } SCUIScaleResult;
typedef struct { size_t begin, end, value_begin, value_end; unsigned value; bool found; } SCUIEntry;
typedef struct {
    SCUIEntry dpi, scale, rw, rh;
    unsigned section_count;
    bool crlf;
    size_t insert;
} SCUIParsed;

static inline bool sc_ui_equal(const char *p, size_t n, const char *literal) {
    size_t i = 0;
    while (i < n && literal[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)literal[i])) i++;
    return i == n && literal[i] == 0;
}
static inline void sc_ui_trim(const char *s, size_t *a, size_t *b) {
    while (*a < *b && (s[*a] == ' ' || s[*a] == '\t')) ++*a;
    while (*b > *a && (s[*b-1] == ' ' || s[*b-1] == '\t')) --*b;
}
static inline bool sc_ui_number(const char *s, size_t a, size_t b, unsigned *out) {
    if (a == b) return false;
    unsigned n = 0;
    for (size_t i = a; i < b; i++) {
        if (s[i] < '0' || s[i] > '9' || n > (UINT_MAX - (unsigned)(s[i]-'0')) / 10) return false;
        n = n * 10 + (unsigned)(s[i]-'0');
    }
    *out = n;
    return true;
}
static inline unsigned sc_ui_target(unsigned width, unsigned height) {
    unsigned short_side = width < height ? width : height;
    if (short_side < 320 || short_side > 16384) return 0;
    return (76800u + short_side - 1) / short_side;
}
static inline bool sc_ui_write_all(int fd, const char *p, size_t n) {
    while (n) {
        ssize_t sent = write(fd, p, n);
        if (sent < 0 && errno == EINTR) continue;
        if (sent <= 0) return false;
        p += sent; n -= (size_t)sent;
    }
    return true;
}
static inline bool sc_ui_identity(int dir, const char *name, const struct stat *old) {
    struct stat now;
    return fstatat(dir, name, &now, AT_SYMLINK_NOFOLLOW) == 0 && S_ISREG(now.st_mode) &&
        now.st_dev == old->st_dev && now.st_ino == old->st_ino && now.st_size == old->st_size &&
        now.st_mtimespec.tv_sec == old->st_mtimespec.tv_sec && now.st_mtimespec.tv_nsec == old->st_mtimespec.tv_nsec &&
        now.st_ctimespec.tv_sec == old->st_ctimespec.tv_sec && now.st_ctimespec.tv_nsec == old->st_ctimespec.tv_nsec;
}
static inline int sc_ui_temp(int dir, char *name, size_t cap) {
    for (unsigned attempt = 0; attempt < 16; attempt++) {
        int n = snprintf(name, cap, ".porttoios-ui-%ld-%u", (long)getpid(), attempt);
        if (n <= 0 || (size_t)n >= cap) return -1;
        int fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0) return fd;
        if (errno != EEXIST) return -1;
    }
    return -1;
}
static inline bool sc_ui_mark(int dir, const char *name) {
    int fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return errno == EEXIST;
    bool ok = sc_ui_write_all(fd, "1\n", 2) && fsync(fd) == 0;
    int e = errno; close(fd);
    if (!ok) { (void)unlinkat(dir, name, 0); errno = e; return false; }
    return fsync(dir) == 0;
}
// 0 absent, 1 exact marker, -1 malformed or unsafe.
static inline int sc_ui_marker(int dir, const char *name) {
    struct stat identity, opened;
    if (fstatat(dir, name, &identity, AT_SYMLINK_NOFOLLOW) != 0) return errno == ENOENT ? 0 : -1;
    if (!S_ISREG(identity.st_mode) || identity.st_nlink != 1 || identity.st_size != 2) return -1;
    int fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    char content[2];
    bool valid = fstat(fd, &opened) == 0 && opened.st_dev == identity.st_dev &&
        opened.st_ino == identity.st_ino && opened.st_size == 2 &&
        pread(fd, content, 2, 0) == 2 && memcmp(content, "1\n", 2) == 0;
    close(fd);
    return valid ? 1 : -1;
}
static inline bool sc_ui_append(char *out, size_t *len, size_t cap, const char *data, size_t n) {
    if (*len > cap || n > cap - *len) return false;
    memcpy(out + *len, data, n); *len += n; return true;
}

static inline bool sc_ui_parse(const char *source, size_t size, SCUIParsed *parsed) {
    memset(parsed, 0, sizeof *parsed);
    parsed->insert = size;
    if (memchr(source, 0, size) ||
        (size >= 3 && (unsigned char)source[0] == 0xef &&
         (unsigned char)source[1] == 0xbb && (unsigned char)source[2] == 0xbf)) return false;
    bool in_options = false, eol_known = false;
    for (size_t pos = 0; pos < size;) {
        size_t start = pos;
        while (pos < size && source[pos] != '\n') pos++;
        size_t end = pos, line_end = pos < size ? ++pos : pos;
        if (end > start && source[end-1] == '\r') end--;
        if (memchr(source + start, '\r', end - start)) return false;
        if (line_end > end) {
            bool this_crlf = line_end - end == 2;
            if (eol_known && this_crlf != parsed->crlf) return false;
            parsed->crlf = this_crlf; eol_known = true;
        }
        size_t a = start, b = end; sc_ui_trim(source, &a, &b);
        if (a == b || source[a] == '#' || source[a] == ';') continue;
        if (source[a] == '[') {
            if (b <= a + 1 || source[b-1] != ']') return false;
            size_t sa = a+1, sb = b-1; sc_ui_trim(source, &sa, &sb);
            if (in_options) parsed->insert = start;
            in_options = sc_ui_equal(source+sa, sb-sa, "options");
            if (in_options && ++parsed->section_count > 1) return false;
            continue;
        }
        if (!in_options) continue;
        size_t eq = a;
        while (eq < b && source[eq] != '=') eq++;
        if (eq == b) return false;
        size_t ka = a, kb = eq; sc_ui_trim(source, &ka, &kb);
        SCUIEntry *entry = NULL;
        if (sc_ui_equal(source+ka,kb-ka,"useosdpi")) entry = &parsed->dpi;
        else if (sc_ui_equal(source+ka,kb-ka,"uiscale")) entry = &parsed->scale;
        else if (sc_ui_equal(source+ka,kb-ka,"resolutionwidth")) entry = &parsed->rw;
        else if (sc_ui_equal(source+ka,kb-ka,"resolutionheight")) entry = &parsed->rh;
        if (!entry) continue;
        if (entry->found) return false;
        size_t va = eq+1, vb = b; sc_ui_trim(source, &va, &vb);
        size_t number_end = va;
        while (number_end < vb && source[number_end] >= '0' && source[number_end] <= '9') number_end++;
        size_t tail = number_end;
        while (tail < vb && (source[tail] == ' ' || source[tail] == '\t')) tail++;
        if (tail < vb && source[tail] != '#' && source[tail] != ';') return false;
        if (!sc_ui_number(source, va, number_end, &entry->value)) return false;
        entry->begin = start; entry->end = line_end;
        entry->value_begin = va; entry->value_end = number_end; entry->found = true;
    }
    return true;
}

// V1 used Options resolution pixels. A repair is allowed only when the saved
// original proves both options were defaults and the old pixel calculation.
static inline bool sc_ui_v1_origin(int game, const SCUIParsed *current, unsigned *old_target) {
    int fd = openat(game, SC_UI_BACKUP, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat identity, after;
    char *bytes = NULL;
    bool valid = false;
    if (fstat(fd, &identity) != 0 || !S_ISREG(identity.st_mode) || identity.st_nlink != 1 ||
        identity.st_size < 0 || identity.st_size > SC_UI_OPTIONS_LIMIT ||
        !sc_ui_identity(game, SC_UI_BACKUP, &identity)) goto done;
    size_t size = (size_t)identity.st_size, got = 0;
    bytes = calloc(size + 1, 1);
    if (!bytes) goto done;
    while (got < size) {
        ssize_t n = pread(fd, bytes + got, size - got, (off_t)got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) goto done;
        got += (size_t)n;
    }
    SCUIParsed original;
    if (fstat(fd, &after) != 0 || after.st_size != identity.st_size ||
        !sc_ui_identity(game, SC_UI_BACKUP, &identity) || !sc_ui_parse(bytes, size, &original) ||
        !original.dpi.found || original.dpi.value != 1 ||
        !original.scale.found || original.scale.value != 100 ||
        !original.rw.found || !original.rh.found ||
        !current->rw.found || !current->rh.found ||
        original.rw.value < 320 || original.rw.value > 16384 ||
        original.rh.value < 320 || original.rh.value > 16384 ||
        original.rw.value != current->rw.value || original.rh.value != current->rh.value) goto done;
    *old_target = sc_ui_target(original.rw.value, original.rh.value);
    valid = *old_target != 0;
done:
    free(bytes);
    close(fd);
    return valid;
}

// Home is the app container, never the translated German alias. Returns ERROR on
// any uncertain file; callers deliberately continue normal startup on ERROR.
static inline SCUIScaleResult sc_port_ui_scale_prepare_config(const char *home, unsigned logical_width, unsigned logical_height, unsigned requested_target, bool force) {
    int root = -1, docs = -1, ea = -1, game = -1, oldfd = -1, tmpfd = -1;
    char tmpname[64] = {0};
    char *source = NULL, *output = NULL;
    SCUIScaleResult result = SC_UI_ERROR;
    struct stat original = {0}, checked = {0};
    bool existed = false;
    if (!home || home[0] != '/' || strnlen(home, PATH_MAX) >= PATH_MAX) return SC_UI_ERROR;
    root = open(home, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (root < 0) goto done;
    docs = openat(root, "Documents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (docs < 0) goto done;
    ea = openat(docs, "Electronic Arts", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (ea < 0) goto done;
    game = openat(ea, "The Sims 4", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (game < 0) goto done;
    int v2 = sc_ui_marker(game, SC_UI_MARKER_V2);
    if (v2 < 0) goto done;
    if (v2 == 1 && !force) { result = SC_UI_UNCHANGED; goto done; }
    int v1 = sc_ui_marker(game, SC_UI_MARKER_V1);
    if (v1 < 0) goto done;
    oldfd = openat(game, "Options.ini", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (oldfd >= 0) {
        existed = true;
        if (fstat(oldfd, &original) || !S_ISREG(original.st_mode) || original.st_nlink != 1 ||
            original.st_size < 0 || original.st_size > SC_UI_OPTIONS_LIMIT ||
            !sc_ui_identity(game, "Options.ini", &original)) goto done;
    } else if (errno != ENOENT) goto done;
    size_t size = existed ? (size_t)original.st_size : 0;
    source = calloc(size + 1, 1);
    output = malloc(SC_UI_OPTIONS_LIMIT + 256);
    if (!source || !output) goto done;
    if (existed) {
        size_t got = 0;
        while (got < size) {
            ssize_t n = pread(oldfd, source + got, size - got, (off_t)got);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) goto done;
            got += (size_t)n;
        }
        if (fstat(oldfd, &checked) ||
            checked.st_size != original.st_size || !sc_ui_identity(game, "Options.ini", &original)) goto done;
    }
    SCUIParsed parsed;
    if (!sc_ui_parse(source, size, &parsed)) goto done;
    SCUIEntry dpi = parsed.dpi, scale = parsed.scale;
    size_t insert = parsed.insert;
    unsigned section_count = parsed.section_count;
    bool crlf = parsed.crlf;
    bool repair = false;
    if (v1 == 1 && !force) {
        unsigned old_target = 0;
        repair = existed && dpi.found && dpi.value == 0 && scale.found &&
            sc_ui_v1_origin(game, &parsed, &old_target) && scale.value == old_target;
        if (!repair) { result = SC_UI_UNCHANGED; (void)sc_ui_mark(game, SC_UI_MARKER_V2); goto done; }
    } else if (!force && ((dpi.found && dpi.value != 1) || (scale.found && scale.value != 100))) {
        result = SC_UI_UNCHANGED; (void)sc_ui_mark(game, SC_UI_MARKER_V2); goto done;
    }
    // The game lays out AppKit windows in logical points. ResolutionWidth/Height
    // describe render pixels and must never override this UI reference height.
    unsigned target = requested_target ? requested_target : sc_ui_target(logical_width, logical_height);
    if (!target) goto done;
    const char *eol = crlf ? "\r\n" : "\n";
    size_t eol_len = crlf ? 2 : 1, outlen = 0;
    char value[16];
    if (!existed) {
        int n = snprintf(value, sizeof value, "%u", target);
        if (n <= 0 || !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,"[options]\nuseosdpi = 0\nuiscale = ",33) ||
            !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,value,(size_t)n) ||
            !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,"\n",1)) goto done;
    } else {
        size_t cursor = 0;
        SCUIEntry *entries[2] = {repair ? &scale : &dpi, repair ? NULL : &scale};
        size_t entry_count = repair ? 1 : 2;
        for (size_t i = 0; i < entry_count; i++) for (size_t j = i+1; j < entry_count; j++)
            if (entries[j]->found && (!entries[i]->found || entries[j]->value_begin < entries[i]->value_begin)) {
                SCUIEntry *swap = entries[i]; entries[i] = entries[j]; entries[j] = swap;
            }
        for (size_t i = 0; i < entry_count; i++) if (entries[i]->found) {
            SCUIEntry *entry = entries[i];
            if (!sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,source+cursor,entry->value_begin-cursor)) goto done;
            int n = snprintf(value,sizeof value,"%u",entry == &dpi ? 0u : target);
            if (n <= 0 || !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,value,(size_t)n)) goto done;
            cursor = entry->value_end;
        }
        // Missing keys are inserted only inside the existing [options] section.
        if (!sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,source+cursor,insert-cursor)) goto done;
        if (section_count && (!dpi.found || !scale.found)) {
            if (insert && source[insert-1] != '\n' && !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,eol,eol_len)) goto done;
        } else if (!section_count) {
            if (insert && source[insert-1] != '\n' && !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,eol,eol_len)) goto done;
            if (!sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,"[options]",9) ||
                !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,eol,eol_len)) goto done;
        }
        if (!dpi.found && (!sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,"useosdpi = 0",12) ||
            !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,eol,eol_len))) goto done;
        if (!scale.found) {
            int n = snprintf(value,sizeof value,"%u",target);
            if (n <= 0 || !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,"uiscale = ",10) ||
                !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,value,(size_t)n) ||
                !sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,eol,eol_len)) goto done;
        }
        if (!sc_ui_append(output,&outlen,SC_UI_OPTIONS_LIMIT+255,source+insert,size-insert)) goto done;
    }
    if (outlen > SC_UI_OPTIONS_LIMIT) goto done;
    if (existed) {
        // Publish the original only once, from a fully synced temporary file.
        if (fstatat(game, SC_UI_BACKUP, &checked, AT_SYMLINK_NOFOLLOW) == 0) {
            if (!S_ISREG(checked.st_mode) || checked.st_nlink != 1 || checked.st_size > SC_UI_OPTIONS_LIMIT) goto done;
        } else if (errno == ENOENT) {
            tmpfd = sc_ui_temp(game,tmpname,sizeof tmpname);
            if (tmpfd < 0 || !sc_ui_write_all(tmpfd,source,size) || fsync(tmpfd) != 0) goto done;
            close(tmpfd); tmpfd = -1;
            if (!sc_ui_identity(game,"Options.ini",&original)) goto done;
            if (linkat(game,tmpname,game,SC_UI_BACKUP,0) != 0) goto done;
            if (unlinkat(game,tmpname,0) != 0 || fsync(game) != 0) goto done;
            tmpname[0] = 0;
        } else goto done;
    }
    tmpfd = sc_ui_temp(game,tmpname,sizeof tmpname);
    if (tmpfd < 0 || !sc_ui_write_all(tmpfd,output,outlen) || fsync(tmpfd) != 0) goto done;
    close(tmpfd); tmpfd = -1;
    if (existed ? !sc_ui_identity(game,"Options.ini",&original) :
        fstatat(game,"Options.ini",&checked,AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT) goto done;
    if (renameat(game,tmpname,game,"Options.ini") != 0 || fsync(game) != 0) goto done;
    tmpname[0] = 0;
    (void)sc_ui_mark(game, SC_UI_MARKER_V2);
    result = SC_UI_CHANGED;
done:
    if (tmpfd >= 0) close(tmpfd);
    if (tmpname[0] && game >= 0) (void)unlinkat(game,tmpname,0);
    free(output); free(source);
    if (oldfd >= 0) close(oldfd);
    if (game >= 0) close(game);
    if (ea >= 0) close(ea);
    if (docs >= 0) close(docs);
    if (root >= 0) close(root);
    return result;
}
static inline SCUIScaleResult sc_port_ui_scale_prepare(const char *home, unsigned width, unsigned height) {
    return sc_port_ui_scale_prepare_config(home, width, height, 0, false);
}
#endif
