// Root Unix-socket helper for DSH Go full access.
//
// Runs as a LaunchDaemon outside the App sandbox and serves the host_* tools
// over a socket inside the DSH Go data container. The App connects to that
// socket only in danger-full-access mode.
//
// This replaces the earlier Python helper: on a RootHide bootstrap there is no
// python3 on the daemon's PATH, so the script version could never start. This
// binary links only libSystem and needs nothing from the bootstrap.

#define _DARWIN_C_SOURCE 1

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define VERSION "1.1.9"
#define BUNDLE_ID "io.github.ccch1mneyyy.dshgo"
#define SOCKET_NAME "dshgo-helper.sock"
// Loopback TCP rendezvous. iOS/App Sandbox denies connect() on Unix sockets
// outside the container (EPERM) even for this App, while localhost TCP is
// always allowed. Root-only privileges stay with the daemon; the token file
// inside the App container is what proves the caller is DSH Go.
#define TCP_PORT 47921
#define TOKEN_NAME "dshgo-helper.token"
#define LOG_PATH "/tmp/dshgo-helper.log"
#define MAX_READ ((size_t)8 * 1024 * 1024)
#define MAX_WRITE ((size_t)16 * 1024 * 1024)
#define MAX_REQUEST ((size_t)1024 * 1024)
#define MAX_CAPTURE ((size_t)1024 * 1024)
#define RESCAN_SECONDS 3

static char *g_jbroot = NULL;

// The App can leave more than one data container behind across reinstalls, and
// the widget has its own container. Bind every exact match so whichever
// container the running App sees has a socket.
#define MAX_CONTAINERS 32
static char *g_containers[MAX_CONTAINERS];
static char *g_sockets[MAX_CONTAINERS];
static int g_fds[MAX_CONTAINERS];
static int g_bound = 0;

// Short, vroot-visible rendezvous sockets. RootHide apps see "/" as the
// bootstrap, so "/var/run/dshgo-helper.sock" lands in
// <jbroot>/private/var/run. The real container socket is hidden from that
// view, and its vroot path is longer than AF_UNIX's sun_path.
#define MAX_RENDEZVOUS 4
static int g_rendezvous_fds[MAX_RENDEZVOUS];
static char *g_rendezvous_paths[MAX_RENDEZVOUS];
static int g_rendezvous_count = 0;
static int g_tcp_fd = -1;
static char g_token[33];

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} sbuf;

static void sb_init(sbuf *b) {
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void sb_free(sbuf *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void sb_grow(sbuf *b, size_t extra) {
    size_t need = b->len + extra + 1;
    if (need <= b->cap) return;
    size_t cap = b->cap ? b->cap : 256;
    while (cap < need) cap *= 2;
    char *grown = realloc(b->data, cap);
    if (!grown) {
        // Out of memory: a daemon should die loudly rather than return a
        // truncated answer that looks valid.
        abort();
    }
    b->data = grown;
    b->cap = cap;
}

static void sb_put(sbuf *b, const void *bytes, size_t n) {
    if (n == 0) {
        sb_grow(b, 0);
        b->data[b->len] = '\0';
        return;
    }
    sb_grow(b, n);
    memcpy(b->data + b->len, bytes, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void sb_puts(sbuf *b, const char *text) {
    sb_put(b, text, strlen(text));
}

static void sb_putc(sbuf *b, char c) {
    sb_put(b, &c, 1);
}

static void sb_printf(sbuf *b, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char *tmp = NULL;
    int n = vasprintf(&tmp, fmt, ap);
    va_end(ap);
    if (n >= 0 && tmp) {
        sb_put(b, tmp, (size_t)n);
        free(tmp);
    }
}

static char *xasprintf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char *out = NULL;
    if (vasprintf(&out, fmt, ap) < 0) out = NULL;
    va_end(ap);
    return out;
}

static void log_line(const char *fmt, ...) {
    char stamp[32];
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &tm);
    int fd = open(LOG_PATH, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return;
    char line[2048];
    int prefix = snprintf(line, sizeof(line), "%s pid=%d ", stamp, getpid());
    if (prefix < 0) prefix = 0;
    va_list ap;
    va_start(ap, fmt);
    int body = vsnprintf(line + prefix, sizeof(line) - (size_t)prefix, fmt, ap);
    va_end(ap);
    if (body < 0) body = 0;
    size_t total = (size_t)prefix + (size_t)body;
    if (total > sizeof(line) - 2) total = sizeof(line) - 2;
    line[total++] = '\n';
    ssize_t ignored = write(fd, line, total);
    (void)ignored;
    close(fd);
}

/* ------------------------------------------------------------------ JSON */

typedef enum { J_NULL, J_BOOL, J_NUM, J_STR, J_ARR, J_OBJ } jtype;

typedef struct jval jval;
struct jval {
    jtype type;
    int boolean;
    double number;
    char *string;
    size_t string_len;
    jval **items;
    size_t item_count;
    char **keys;
    jval **values;
    size_t member_count;
};

static void json_free(jval *v);

static jval *json_new(jtype type) {
    jval *v = calloc(1, sizeof(*v));
    if (!v) abort();
    v->type = type;
    return v;
}

static void json_free(jval *v) {
    if (!v) return;
    free(v->string);
    for (size_t i = 0; i < v->item_count; i++) json_free(v->items[i]);
    free(v->items);
    for (size_t i = 0; i < v->member_count; i++) {
        free(v->keys[i]);
        json_free(v->values[i]);
    }
    free(v->keys);
    free(v->values);
    free(v);
}

typedef struct {
    const char *cur;
    const char *end;
    int error;
    int depth;
} jparser;

static void jp_ws(jparser *p) {
    while (p->cur < p->end) {
        char c = *p->cur;
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') p->cur++;
        else break;
    }
}

static int jp_hex4(const char *s, unsigned *out) {
    unsigned value = 0;
    for (int i = 0; i < 4; i++) {
        char c = s[i];
        value <<= 4;
        if (c >= '0' && c <= '9') value |= (unsigned)(c - '0');
        else if (c >= 'a' && c <= 'f') value |= (unsigned)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') value |= (unsigned)(c - 'A' + 10);
        else return 0;
    }
    *out = value;
    return 1;
}

static void sb_put_utf8(sbuf *b, unsigned cp) {
    if (cp <= 0x7F) {
        sb_putc(b, (char)cp);
    } else if (cp <= 0x7FF) {
        char out[2] = {(char)(0xC0 | (cp >> 6)), (char)(0x80 | (cp & 0x3F))};
        sb_put(b, out, 2);
    } else if (cp <= 0xFFFF) {
        char out[3] = {(char)(0xE0 | (cp >> 12)), (char)(0x80 | ((cp >> 6) & 0x3F)), (char)(0x80 | (cp & 0x3F))};
        sb_put(b, out, 3);
    } else {
        char out[4] = {(char)(0xF0 | (cp >> 18)), (char)(0x80 | ((cp >> 12) & 0x3F)),
                       (char)(0x80 | ((cp >> 6) & 0x3F)), (char)(0x80 | (cp & 0x3F))};
        sb_put(b, out, 4);
    }
}

static jval *jp_value(jparser *p);

static jval *jp_string(jparser *p) {
    if (p->cur >= p->end || *p->cur != '"') {
        p->error = 1;
        return NULL;
    }
    p->cur++;
    sbuf b;
    sb_init(&b);
    while (p->cur < p->end) {
        unsigned char c = (unsigned char)*p->cur++;
        if (c == '"') {
            jval *v = json_new(J_STR);
            sb_put(&b, "", 0);
            v->string = b.data;
            v->string_len = b.len;
            return v;
        }
        if (c == '\\') {
            if (p->cur >= p->end) break;
            char esc = *p->cur++;
            switch (esc) {
                case '"': sb_putc(&b, '"'); break;
                case '\\': sb_putc(&b, '\\'); break;
                case '/': sb_putc(&b, '/'); break;
                case 'b': sb_putc(&b, '\b'); break;
                case 'f': sb_putc(&b, '\f'); break;
                case 'n': sb_putc(&b, '\n'); break;
                case 'r': sb_putc(&b, '\r'); break;
                case 't': sb_putc(&b, '\t'); break;
                case 'u': {
                    unsigned cp = 0;
                    if (p->end - p->cur < 4 || !jp_hex4(p->cur, &cp)) {
                        p->error = 1;
                        sb_free(&b);
                        return NULL;
                    }
                    p->cur += 4;
                    if (cp >= 0xD800 && cp <= 0xDBFF) {
                        if (p->end - p->cur >= 6 && p->cur[0] == '\\' && p->cur[1] == 'u') {
                            unsigned low = 0;
                            if (jp_hex4(p->cur + 2, &low) && low >= 0xDC00 && low <= 0xDFFF) {
                                cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
                                p->cur += 6;
                            } else {
                                cp = 0xFFFD;
                            }
                        } else {
                            cp = 0xFFFD;
                        }
                    } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
                        cp = 0xFFFD;
                    }
                    sb_put_utf8(&b, cp);
                    break;
                }
                default:
                    p->error = 1;
                    sb_free(&b);
                    return NULL;
            }
            continue;
        }
        sb_putc(&b, (char)c);
    }
    p->error = 1;
    sb_free(&b);
    return NULL;
}

static int jp_append_item(jval *arr, jval *item) {
    jval **grown = realloc(arr->items, (arr->item_count + 1) * sizeof(jval *));
    if (!grown) abort();
    arr->items = grown;
    arr->items[arr->item_count++] = item;
    return 1;
}

static int jp_append_member(jval *obj, char *key, jval *value) {
    char **keys = realloc(obj->keys, (obj->member_count + 1) * sizeof(char *));
    if (!keys) abort();
    obj->keys = keys;
    jval **values = realloc(obj->values, (obj->member_count + 1) * sizeof(jval *));
    if (!values) abort();
    obj->values = values;
    obj->keys[obj->member_count] = key;
    obj->values[obj->member_count] = value;
    obj->member_count++;
    return 1;
}

static jval *jp_value(jparser *p) {
    jp_ws(p);
    if (p->cur >= p->end) {
        p->error = 1;
        return NULL;
    }
    if (++p->depth > 64) {
        p->error = 1;
        return NULL;
    }
    jval *result = NULL;
    char c = *p->cur;
    if (c == 'n') {
        if (p->end - p->cur >= 4 && memcmp(p->cur, "null", 4) == 0) {
            p->cur += 4;
            result = json_new(J_NULL);
        }
    } else if (c == 't') {
        if (p->end - p->cur >= 4 && memcmp(p->cur, "true", 4) == 0) {
            p->cur += 4;
            result = json_new(J_BOOL);
            result->boolean = 1;
        }
    } else if (c == 'f') {
        if (p->end - p->cur >= 5 && memcmp(p->cur, "false", 5) == 0) {
            p->cur += 5;
            result = json_new(J_BOOL);
            result->boolean = 0;
        }
    } else if (c == '"') {
        result = jp_string(p);
    } else if (c == '[') {
        p->cur++;
        jval *arr = json_new(J_ARR);
        jp_ws(p);
        if (p->cur < p->end && *p->cur == ']') {
            p->cur++;
            result = arr;
        } else {
            for (;;) {
                jval *item = jp_value(p);
                if (!item) {
                    json_free(arr);
                    p->error = 1;
                    return NULL;
                }
                jp_append_item(arr, item);
                jp_ws(p);
                if (p->cur < p->end && *p->cur == ',') {
                    p->cur++;
                    continue;
                }
                if (p->cur < p->end && *p->cur == ']') {
                    p->cur++;
                    result = arr;
                    break;
                }
                json_free(arr);
                p->error = 1;
                return NULL;
            }
        }
    } else if (c == '{') {
        p->cur++;
        jval *obj = json_new(J_OBJ);
        jp_ws(p);
        if (p->cur < p->end && *p->cur == '}') {
            p->cur++;
            result = obj;
        } else {
            for (;;) {
                jp_ws(p);
                jval *key = jp_string(p);
                if (!key) {
                    json_free(obj);
                    p->error = 1;
                    return NULL;
                }
                jp_ws(p);
                if (p->cur >= p->end || *p->cur != ':') {
                    json_free(key);
                    json_free(obj);
                    p->error = 1;
                    return NULL;
                }
                p->cur++;
                jval *value = jp_value(p);
                if (!value) {
                    json_free(key);
                    json_free(obj);
                    p->error = 1;
                    return NULL;
                }
                jp_append_member(obj, key->string, value);
                key->string = NULL;
                json_free(key);
                jp_ws(p);
                if (p->cur < p->end && *p->cur == ',') {
                    p->cur++;
                    continue;
                }
                if (p->cur < p->end && *p->cur == '}') {
                    p->cur++;
                    result = obj;
                    break;
                }
                json_free(obj);
                p->error = 1;
                return NULL;
            }
        }
    } else {
        char *end = NULL;
        errno = 0;
        double number = strtod(p->cur, &end);
        if (end && end != p->cur && end <= p->end && errno == 0) {
            p->cur = end;
            result = json_new(J_NUM);
            result->number = number;
        }
    }
    p->depth--;
    if (!result) p->error = 1;
    return result;
}

static jval *json_parse(const char *text, size_t len) {
    if (!text) return NULL;
    jparser p = {text, text + len, 0, 0};
    jp_ws(&p);
    jval *v = jp_value(&p);
    if (!v) return NULL;
    jp_ws(&p);
    if (p.cur != p.end) {
        json_free(v);
        return NULL;
    }
    return v;
}

static jval *json_get(const jval *obj, const char *key) {
    if (!obj || obj->type != J_OBJ) return NULL;
    for (size_t i = 0; i < obj->member_count; i++) {
        if (strcmp(obj->keys[i], key) == 0) return obj->values[i];
    }
    return NULL;
}

static void json_escape(sbuf *out, const char *text, size_t len) {
    sb_putc(out, '"');
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)text[i];
        switch (c) {
            case '"': sb_puts(out, "\\\""); break;
            case '\\': sb_puts(out, "\\\\"); break;
            case '\b': sb_puts(out, "\\b"); break;
            case '\f': sb_puts(out, "\\f"); break;
            case '\n': sb_puts(out, "\\n"); break;
            case '\r': sb_puts(out, "\\r"); break;
            case '\t': sb_puts(out, "\\t"); break;
            default:
                if (c < 0x20) sb_printf(out, "\\u%04x", c);
                else sb_putc(out, (char)c);
                break;
        }
    }
    sb_putc(out, '"');
}

static void sb_put_utf8_sanitized(sbuf *out, const unsigned char *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        unsigned char c = s[i];
        if (c < 0x80) {
            sb_putc(out, (char)c);
            i++;
            continue;
        }
        int need = 0;
        unsigned cp = 0;
        if ((c & 0xE0) == 0xC0) {
            need = 1;
            cp = c & 0x1F;
        } else if ((c & 0xF0) == 0xE0) {
            need = 2;
            cp = c & 0x0F;
        } else if ((c & 0xF8) == 0xF0) {
            need = 3;
            cp = c & 0x07;
        } else {
            sb_puts(out, "\xEF\xBF\xBD");
            i++;
            continue;
        }
        if (i + (size_t)need >= n) {
            sb_puts(out, "\xEF\xBF\xBD");
            i++;
            continue;
        }
        int ok = 1;
        for (int j = 1; j <= need; j++) {
            unsigned char cc = s[i + (size_t)j];
            if ((cc & 0xC0) != 0x80) {
                ok = 0;
                break;
            }
            cp = (cp << 6) | (cc & 0x3F);
        }
        if (!ok || (need == 2 && cp < 0x800) || (need == 3 && cp < 0x10000) || cp > 0x10FFFF ||
            (cp >= 0xD800 && cp <= 0xDFFF)) {
            sb_puts(out, "\xEF\xBF\xBD");
            i++;
            continue;
        }
        sb_put(out, s + i, (size_t)need + 1);
        i += (size_t)need + 1;
    }
}

/* --------------------------------------------------------------- helpers */

static int fail(char **error, const char *fmt, ...) {
    if (error) {
        va_list ap;
        va_start(ap, fmt);
        char *message = NULL;
        if (vasprintf(&message, fmt, ap) < 0) message = NULL;
        va_end(ap);
        *error = message ? message : strdup("helper error");
    }
    return -1;
}

static const char *const FIXED_EXEC_DIRS[] = {
    "/bin/",
    "/usr/bin/",
    "/usr/sbin/",
    "/sbin/",
    "/usr/local/bin/",
    "/var/jb/usr/bin/",
    "/var/jb/usr/sbin/",
    "/var/jb/bin/",
};

static char *find_jbroot(void) {
    const char *base = "/var/containers/Bundle/Application";
    DIR *dir = opendir(base);
    if (!dir) return NULL;
    char *found = NULL;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strncmp(entry->d_name, ".jbroot-", 8) != 0) continue;
        char *candidate = xasprintf("%s/%s", base, entry->d_name);
        if (candidate && access(candidate, F_OK) == 0) {
            found = candidate;
            break;
        }
        free(candidate);
    }
    closedir(dir);
    return found;
}

static int path_allowed(const char *path) {
    if (!path || path[0] != '/') return 0;
    for (size_t i = 0; i < sizeof(FIXED_EXEC_DIRS) / sizeof(FIXED_EXEC_DIRS[0]); i++) {
        if (strncmp(path, FIXED_EXEC_DIRS[i], strlen(FIXED_EXEC_DIRS[i])) == 0) return 1;
    }
    if (g_jbroot) {
        const char *local[] = {"/usr/local/bin/", "/usr/bin/", "/usr/sbin/", "/bin/"};
        for (size_t i = 0; i < sizeof(local) / sizeof(local[0]); i++) {
            char *prefix = xasprintf("%s%s", g_jbroot, local[i]);
            if (prefix) {
                int match = strncmp(path, prefix, strlen(prefix)) == 0;
                free(prefix);
                if (match) return 1;
            }
        }
    }
    return 0;
}

static int contains_bundle_id(const char *buffer, size_t length) {
    // The widget extension's identifier is "<bundle>.CompanionWidget", so a
    // plain substring test picks the wrong container. Require the match to end
    // at a boundary: the next byte must not be an identifier character.
    const char *needle = BUNDLE_ID;
    size_t needle_len = strlen(needle);
    if (length < needle_len) return 0;
    for (size_t i = 0; i + needle_len <= length; i++) {
        if (memcmp(buffer + i, needle, needle_len) != 0) continue;
        unsigned char next = (i + needle_len < length) ? (unsigned char)buffer[i + needle_len] : 0;
        int word = (next >= 'a' && next <= 'z') || (next >= 'A' && next <= 'Z') ||
                   (next >= '0' && next <= '9') || next == '_' || next == '.' || next == '-';
        if (!word) return 1;
    }
    return 0;
}

static int scan_containers(char **out, int max) {
    const char *base = "/var/mobile/Containers/Data/Application";
    DIR *dir = opendir(base);
    if (!dir) return 0;
    int count = 0;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] == '.') continue;
        char *container = xasprintf("%s/%s", base, entry->d_name);
        if (!container) continue;
        char *meta = xasprintf("%s/.com.apple.mobile_container_manager.metadata.plist", container);
        if (!meta) {
            free(container);
            continue;
        }
        int fd = open(meta, O_RDONLY);
        if (fd >= 0) {
            char buffer[262144];
            ssize_t n = read(fd, buffer, sizeof(buffer));
            close(fd);
            if (n > 0 && memmem(buffer, (size_t)n, "MCMMetadataIdentifier", strlen("MCMMetadataIdentifier")) &&
                contains_bundle_id(buffer, (size_t)n)) {
                if (count < max) out[count++] = container;
                else free(container);
                free(meta);
                continue;
            }
        }
        free(meta);
        free(container);
    }
    closedir(dir);
    return count;
}

static int bind_unix_path(const char *path) {
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(path) >= sizeof(addr.sun_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, path, sizeof(addr.sun_path));
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    chmod(path, 0600);
    chown(path, 501, 501);
    if (listen(fd, 16) < 0) {
        int saved = errno;
        close(fd);
        unlink(path);
        errno = saved;
        return -1;
    }
    return fd;
}

static int bind_in(const char *container, char **out_path) {
    char *path = xasprintf("%s/%s", container, SOCKET_NAME);
    if (!path) return -1;
    int fd = bind_unix_path(path);
    if (fd < 0) {
        int saved = errno;
        free(path);
        errno = saved;
        return -1;
    }
    *out_path = path;
    return fd;
}

static void add_rendezvous(const char *path) {
    if (!path || g_rendezvous_count >= MAX_RENDEZVOUS) return;
    for (int i = 0; i < g_rendezvous_count; i++) {
        if (strcmp(g_rendezvous_paths[i], path) == 0) return;
    }
    int fd = bind_unix_path(path);
    if (fd < 0) {
        log_line("rendezvous bind failed %s: %s", path, strerror(errno));
        return;
    }
    g_rendezvous_paths[g_rendezvous_count] = strdup(path);
    g_rendezvous_fds[g_rendezvous_count] = fd;
    g_rendezvous_count++;
    log_line("rendezvous %s", path);
}

static void make_token(void) {
    unsigned char raw[16];
    arc4random_buf(raw, sizeof(raw));
    for (size_t i = 0; i < sizeof(raw); i++) snprintf(g_token + i * 2, 3, "%02x", raw[i]);
    g_token[32] = '\0';
}

/* The App reads this from its own container, which its sandbox allows. Another
   app cannot read DSH Go's container, so the token stays private. */
static void write_token(const char *container) {
    if (!container || !container[0] || !g_token[0]) return;
    char *dir = xasprintf("%s/Library/Application Support", container);
    if (!dir) return;
    mkdir(dir, 0755);
    char *path = xasprintf("%s/%s", dir, TOKEN_NAME);
    if (path) {
        int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            char line[40];
            int n = snprintf(line, sizeof(line), "%s\n", g_token);
            if (n > 0) (void)write(fd, line, (size_t)n);
            close(fd);
            chown(path, 501, 501);
            chmod(path, 0644);
        } else {
            log_line("token write failed %s: %s", path, strerror(errno));
        }
        free(path);
    }
    free(dir);
}

static void setup_tcp(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        log_line("tcp socket failed: %s", strerror(errno));
        return;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(TCP_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(fd, 16) < 0) {
        log_line("tcp bind failed: %s", strerror(errno));
        close(fd);
        return;
    }
    g_tcp_fd = fd;
    log_line("tcp 127.0.0.1:%d", TCP_PORT);
}

static void setup_rendezvous(void) {
    if (g_jbroot) {
        char *dir = xasprintf("%s/private/var/run", g_jbroot);
        if (dir) { mkdir(dir, 0755); free(dir); }
        char *path = xasprintf("%s/private/var/run/%s", g_jbroot, SOCKET_NAME);
        if (path) { add_rendezvous(path); free(path); }
        path = xasprintf("%s/private/var/tmp/%s", g_jbroot, SOCKET_NAME);
        if (path) { add_rendezvous(path); free(path); }
    }
    // Non-vroot view and the real fallback.
    add_rendezvous("/var/run/dshgo-helper.sock");
    add_rendezvous("/tmp/dshgo-helper.sock");
}

/* ------------------------------------------------------------------- ops */

struct list_entry {
    char *name;
    const char *kind;
    long long size;
};

static int list_entry_compare(const void *a, const void *b) {
    const struct list_entry *left = a;
    const struct list_entry *right = b;
    int left_dir = strcmp(left->kind, "directory") == 0;
    int right_dir = strcmp(right->kind, "directory") == 0;
    if (left_dir != right_dir) return right_dir - left_dir;
    return strcmp(left->name, right->name);
}

static const char *kind_of(mode_t mode) {
    if (S_ISDIR(mode)) return "directory";
    if (S_ISLNK(mode)) return "symlink";
    if (S_ISREG(mode)) return "file";
    return "other";
}

static int op_list(const char *path, sbuf *out, char **error) {
    DIR *dir = opendir(path);
    if (!dir) return fail(error, "%s", strerror(errno));
    struct list_entry *entries = NULL;
    size_t count = 0;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
        char *full = xasprintf("%s/%s", path, entry->d_name);
        if (!full) continue;
        struct stat st;
        if (lstat(full, &st) == 0) {
            struct list_entry *grown = realloc(entries, (count + 1) * sizeof(*entries));
            if (!grown) abort();
            entries = grown;
            entries[count].name = strdup(entry->d_name);
            entries[count].kind = kind_of(st.st_mode);
            entries[count].size = (long long)st.st_size;
            count++;
        }
        free(full);
    }
    closedir(dir);
    qsort(entries, count, sizeof(*entries), list_entry_compare);
    sb_putc(out, '[');
    for (size_t i = 0; i < count; i++) {
        if (i) sb_putc(out, ',');
        sb_puts(out, "{\"name\":");
        json_escape(out, entries[i].name, strlen(entries[i].name));
        sb_puts(out, ",\"kind\":");
        json_escape(out, entries[i].kind, strlen(entries[i].kind));
        sb_printf(out, ",\"size\":%lld}", entries[i].size);
        free(entries[i].name);
    }
    free(entries);
    sb_putc(out, ']');
    return 0;
}

static int op_stat(const char *path, sbuf *out, char **error) {
    struct stat st;
    if (stat(path, &st) != 0) return fail(error, "%s", strerror(errno));
    const char *kind = kind_of(st.st_mode);
    long long mtime_ms = (long long)st.st_mtimespec.tv_sec * 1000LL + st.st_mtimespec.tv_nsec / 1000000LL;
    sb_puts(out, "{\"kind\":");
    json_escape(out, kind, strlen(kind));
    sb_printf(out, ",\"size\":%lld,\"mode\":%d,\"mtimeMs\":%lld,\"uid\":%u,\"gid\":%u}",
              (long long)st.st_size, (int)(st.st_mode & 07777), mtime_ms,
              (unsigned)st.st_uid, (unsigned)st.st_gid);
    return 0;
}

static int read_limited(const char *path, size_t limit, sbuf *raw, int *truncated) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    char buffer[65536];
    for (;;) {
        if (raw->len > limit) break;
        ssize_t n = read(fd, buffer, sizeof(buffer));
        if (n < 0) {
            int saved = errno;
            close(fd);
            errno = saved;
            return -1;
        }
        if (n == 0) break;
        size_t take = (size_t)n;
        if (raw->len + take > limit + 1) take = limit + 1 - raw->len;
        sb_put(raw, buffer, take);
        if (take < (size_t)n) break;
    }
    close(fd);
    *truncated = raw->len > limit;
    if (*truncated) {
        raw->len = limit;
        if (raw->data) raw->data[raw->len] = '\0';
    }
    return 0;
}

static int op_read(const char *path, long long max_bytes, sbuf *out, char **error) {
    size_t limit = max_bytes > 0 ? (size_t)max_bytes : MAX_READ;
    if (limit > MAX_READ) limit = MAX_READ;
    sbuf raw;
    sb_init(&raw);
    int truncated = 0;
    if (read_limited(path, limit, &raw, &truncated) != 0) {
        int saved = errno;
        sb_free(&raw);
        return fail(error, "%s", strerror(saved));
    }
    sb_puts(out, "{\"data\":");
    json_escape(out, raw.data ? raw.data : "", raw.len);
    sb_printf(out, ",\"bytes\":%zu,\"truncated\":%s}", raw.len, truncated ? "true" : "false");
    sb_free(&raw);
    return 0;
}

static int op_write(const char *path, const char *data, size_t len, sbuf *out, char **error) {
    if (len > MAX_WRITE) return fail(error, "write exceeds limit");
    char *temp = xasprintf("%s.dsh-helper.tmp", path);
    if (!temp) return fail(error, "out of memory");
    int fd = open(temp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        int saved = errno;
        free(temp);
        return fail(error, "%s", strerror(saved));
    }
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, data + written, len - written);
        if (n < 0) {
            int saved = errno;
            close(fd);
            unlink(temp);
            free(temp);
            return fail(error, "%s", strerror(saved));
        }
        written += (size_t)n;
    }
    if (close(fd) != 0) {
        int saved = errno;
        unlink(temp);
        free(temp);
        return fail(error, "%s", strerror(saved));
    }
    if (rename(temp, path) != 0) {
        int saved = errno;
        unlink(temp);
        free(temp);
        return fail(error, "%s", strerror(saved));
    }
    free(temp);
    sb_printf(out, "{\"bytes\":%zu}", len);
    return 0;
}

static char *resolve_executable(const char *path) {
    if (access(path, X_OK) == 0) return strdup(path);
    if (!g_jbroot) return NULL;
    if (strncmp(path, "/var/jb/", 8) == 0) {
        char *candidate = xasprintf("%s%s", g_jbroot, path + 7);
        if (candidate && access(candidate, X_OK) == 0) return candidate;
        free(candidate);
        return NULL;
    }
    static const char *const prefixes[] = {"/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/local/bin/"};
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(prefixes[0]); i++) {
        if (strncmp(path, prefixes[i], strlen(prefixes[i])) != 0) continue;
        char *candidate = xasprintf("%s%s", g_jbroot, path);
        if (candidate && access(candidate, X_OK) == 0) return candidate;
        free(candidate);
        // RootHide's /bin and /sbin are usually merged into /usr/bin.
        const char *base = strrchr(path, '/');
        if (base) {
            candidate = xasprintf("%s/usr/bin%s", g_jbroot, base);
            if (candidate && access(candidate, X_OK) == 0) return candidate;
            free(candidate);
        }
    }
    return NULL;
}

static int op_exec(const char *path, const jval *argv, long long timeout_ms, const char *cwd,
                   sbuf *out, char **error) {
    if (!path_allowed(path)) {
        return fail(error, "%s is not in an executable directory", path);
    }
    if (!argv || argv->type != J_ARR || argv->item_count == 0) {
        return fail(error, "argv must be a non-empty array");
    }
    size_t argc = argv->item_count;
    char **args = calloc(argc + 2, sizeof(char *));
    if (!args) return fail(error, "out of memory");
    args[0] = (char *)path;
    for (size_t i = 0; i < argc; i++) {
        if (argv->items[i]->type != J_STR) {
            free(args);
            return fail(error, "argv entries must be strings");
        }
        args[i + 1] = argv->items[i]->string;
    }
    args[argc + 1] = NULL;

    // The App allow-lists /bin and /usr/bin, but on iOS those are nearly
    // empty; the real tools live in the bootstrap. Fall back to the jbroot
    // copy so `host_exec("/bin/sh", ...)` works without the caller knowing the
    // randomized prefix.
    char *resolved = resolve_executable(path);
    if (!resolved) {
        free(args);
        return fail(error, "%s: %s", path, strerror(ENOENT));
    }

    long long timeout = timeout_ms > 0 ? timeout_ms : 30000;
    if (timeout < 100) timeout = 100;
    if (timeout > 300000) timeout = 300000;

    char out_path[] = "/tmp/dsh-helper-out-XXXXXX";
    char err_path[] = "/tmp/dsh-helper-err-XXXXXX";
    int out_fd = mkstemp(out_path);
    int err_fd = mkstemp(err_path);
    if (out_fd < 0 || err_fd < 0) {
        if (out_fd >= 0) close(out_fd);
        if (err_fd >= 0) close(err_fd);
        free(resolved);
        free(args);
        return fail(error, "%s", strerror(errno));
    }
    close(out_fd);
    close(err_fd);

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, out_path, O_WRONLY | O_TRUNC, 0600);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, err_path, O_WRONLY | O_TRUNC, 0600);
    // posix_spawn_file_actions_addchdir_np is unavailable on iOS; the App
    // protocol does not send a cwd either.
    (void)cwd;

    char *path_env;
    if (g_jbroot) {
        path_env = xasprintf(
            "PATH=%s/usr/local/bin:%s/usr/bin:%s/bin:%s/usr/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            g_jbroot, g_jbroot, g_jbroot, g_jbroot);
    } else {
        path_env = strdup("PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin");
    }
    char *envp[] = {
        path_env ? path_env : "PATH=/usr/bin:/bin",
        "HOME=/var/root",
        "LANG=C",
        "LC_ALL=C",
        "TMPDIR=/tmp",
        NULL,
    };

    pid_t pid = 0;
    // iOS has no posix_spawn_file_actions_addchdir_np, so change the daemon's
    // cwd around the synchronous spawn. The daemon is single-threaded and the
    // child inherits it at fork time.
    char saved_cwd[4096];
    int have_cwd = 0;
    if (cwd && cwd[0]) {
        if (getcwd(saved_cwd, sizeof(saved_cwd))) {
            if (chdir(cwd) == 0) {
                have_cwd = 1;
            } else {
                int saved = errno;
                posix_spawn_file_actions_destroy(&actions);
                free(resolved);
                free(path_env);
                free(args);
                unlink(out_path);
                unlink(err_path);
                return fail(error, "%s", strerror(saved));
            }
        }
    }
    int spawn_error = posix_spawn(&pid, resolved, &actions, NULL, args, envp);
    if (have_cwd) chdir(saved_cwd);
    posix_spawn_file_actions_destroy(&actions);
    free(resolved);
    free(path_env);
    free(args);
    if (spawn_error != 0) {
        unlink(out_path);
        unlink(err_path);
        return fail(error, "%s", strerror(spawn_error));
    }

    int status = 0;
    int timed_out = 0;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    for (;;) {
        pid_t done = waitpid(pid, &status, WNOHANG);
        if (done == pid) break;
        if (done < 0) {
            status = 0;
            break;
        }
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        long long elapsed = (long long)(now.tv_sec - start.tv_sec) * 1000LL +
                            (now.tv_nsec - start.tv_nsec) / 1000000LL;
        if (elapsed >= timeout) {
            timed_out = 1;
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            break;
        }
        usleep(20000);
    }

    sbuf stdout_buf;
    sbuf stderr_buf;
    sb_init(&stdout_buf);
    sb_init(&stderr_buf);
    int ignored_truncated = 0;
    read_limited(out_path, MAX_CAPTURE, &stdout_buf, &ignored_truncated);
    read_limited(err_path, MAX_CAPTURE, &stderr_buf, &ignored_truncated);
    unlink(out_path);
    unlink(err_path);

    int code;
    int signal_number = 0;
    if (WIFEXITED(status)) {
        code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        signal_number = WTERMSIG(status);
        code = -signal_number;
    } else {
        code = -1;
    }

    sbuf sanitized;
    sb_init(&sanitized);
    sb_printf(out, "{\"code\":%d,\"signal\":%d,\"timedOut\":%s,\"stdout\":",
              code, signal_number, timed_out ? "true" : "false");
    sb_put_utf8_sanitized(&sanitized, (const unsigned char *)(stdout_buf.data ? stdout_buf.data : ""), stdout_buf.len);
    json_escape(out, sanitized.data ? sanitized.data : "", sanitized.len);
    sb_puts(out, ",\"stderr\":");
    if (sanitized.data) sanitized.data[0] = '\0';
    sanitized.len = 0;
    sb_put_utf8_sanitized(&sanitized, (const unsigned char *)(stderr_buf.data ? stderr_buf.data : ""), stderr_buf.len);
    json_escape(out, sanitized.data ? sanitized.data : "", sanitized.len);
    sb_puts(out, ",\"truncated\":false}");
    sb_free(&sanitized);
    sb_free(&stdout_buf);
    sb_free(&stderr_buf);
    return 0;
}

static int dispatch(jval *request, sbuf *out, char **error) {
    if (!request || request->type != J_OBJ) return fail(error, "request must be a JSON object");
    jval *op_value = json_get(request, "op");
    if (!op_value || op_value->type != J_STR) return fail(error, "missing op");
    const char *op = op_value->string;

    if (strcmp(op, "ping") == 0 || strcmp(op, "sys.info") == 0) {
        sb_printf(out, "{\"uid\":%u,\"euid\":%u,\"pid\":%d,\"version\":\"%s\"}",
                  (unsigned)getuid(), (unsigned)geteuid(), (int)getpid(), VERSION);
        return 0;
    }

    if (strcmp(op, "fs.list") == 0 || strcmp(op, "crash.list") == 0) {
        jval *path_value = json_get(request, "path");
        const char *path = (path_value && path_value->type == J_STR) ? path_value->string
                                                                     : "/var/mobile/Library/Logs/CrashReporter";
        return op_list(path, out, error);
    }

    if (strcmp(op, "fs.stat") == 0) {
        jval *path_value = json_get(request, "path");
        if (!path_value || path_value->type != J_STR) return fail(error, "path must be a string");
        return op_stat(path_value->string, out, error);
    }

    if (strcmp(op, "fs.read") == 0 || strcmp(op, "crash.read") == 0) {
        jval *path_value = json_get(request, "path");
        if (!path_value || path_value->type != J_STR) return fail(error, "path must be a string");
        long long max_bytes = 0;
        jval *max_value = json_get(request, "maxBytes");
        if (max_value && max_value->type == J_NUM) max_bytes = (long long)max_value->number;
        if (strcmp(op, "crash.read") == 0 && max_bytes <= 0) max_bytes = 2 * 1024 * 1024;
        return op_read(path_value->string, max_bytes, out, error);
    }

    if (strcmp(op, "fs.write") == 0) {
        jval *path_value = json_get(request, "path");
        if (!path_value || path_value->type != J_STR) return fail(error, "path must be a string");
        jval *data_value = json_get(request, "data");
        const char *data = "";
        size_t len = 0;
        if (data_value && data_value->type == J_STR) {
            data = data_value->string;
            len = data_value->string_len;
        }
        return op_write(path_value->string, data, len, out, error);
    }

    if (strcmp(op, "fs.exec") == 0) {
        jval *path_value = json_get(request, "path");
        if (!path_value || path_value->type != J_STR) return fail(error, "path must be a string");
        long long timeout_ms = 0;
        jval *timeout_value = json_get(request, "timeoutMs");
        if (timeout_value && timeout_value->type == J_NUM) timeout_ms = (long long)timeout_value->number;
        const char *cwd = NULL;
        jval *cwd_value = json_get(request, "cwd");
        if (cwd_value && cwd_value->type == J_STR) cwd = cwd_value->string;
        return op_exec(path_value->string, json_get(request, "argv"), timeout_ms, cwd, out, error);
    }

    return fail(error, "unknown op: '%s'", op);
}

/* ---------------------------------------------------------------- server */

static void write_all(int fd, const char *data, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, data + written, len - written);
        if (n <= 0) return;
        written += (size_t)n;
    }
}

static void serve_client(int client, int require_token) {
    sbuf request;
    sb_init(&request);
    char buffer[8192];
    for (;;) {
        if (request.len > MAX_REQUEST) break;
        if (request.data && memchr(request.data, '\n', request.len)) break;
        ssize_t n = recv(client, buffer, sizeof(buffer), 0);
        if (n <= 0) break;
        sb_put(&request, buffer, (size_t)n);
    }
    size_t line_len = request.len;
    if (request.data) {
        char *newline = memchr(request.data, '\n', request.len);
        if (newline) line_len = (size_t)(newline - request.data);
    }
    sbuf response;
    sb_init(&response);
    jval *parsed = json_parse(request.data ? request.data : "", line_len);
    if (!parsed) {
        sb_puts(&response, "{\"ok\":false,\"error\":\"invalid JSON request\"}");
    } else {
        int authorized = 1;
        if (require_token) {
            jval *token = json_get(parsed, "token");
            authorized = token && token->type == J_STR && g_token[0] &&
                         strcmp(token->string, g_token) == 0;
        }
        if (!authorized) {
            sb_puts(&response, "{\"ok\":false,\"error\":\"unauthorized\"}");
        } else {
            sbuf value;
            sb_init(&value);
            char *error = NULL;
            if (dispatch(parsed, &value, &error) == 0) {
                sb_puts(&response, "{\"ok\":true,\"value\":");
                sb_put(&response, value.data ? value.data : "null", value.len);
                sb_putc(&response, '}');
            } else {
                const char *message = error ? error : "helper error";
                sb_puts(&response, "{\"ok\":false,\"error\":");
                json_escape(&response, message, strlen(message));
                sb_putc(&response, '}');
            }
            free(error);
            sb_free(&value);
        }
        json_free(parsed);
    }
    sb_putc(&response, '\n');
    write_all(client, response.data, response.len);
    sb_free(&response);
    sb_free(&request);
    close(client);
}

/*
 * The container changes when the App is reinstalled, so the loop re-scans and
 * rebinds instead of relying on a one-time path. That is what makes the
 * "installed" badge appear without a manual launchctl kickstart.
 */
static void teardown_all(void) {
    for (int i = 0; i < g_bound; i++) {
        if (g_fds[i] >= 0) {
            close(g_fds[i]);
            g_fds[i] = -1;
        }
        if (g_sockets[i]) {
            unlink(g_sockets[i]);
            free(g_sockets[i]);
            g_sockets[i] = NULL;
        }
        free(g_containers[i]);
        g_containers[i] = NULL;
    }
    g_bound = 0;
}

static int same_bound(char **paths, int count) {
    if (count != g_bound) return 0;
    for (int i = 0; i < count; i++) {
        int found = 0;
        for (int j = 0; j < g_bound; j++) {
            if (strcmp(paths[i], g_containers[j]) == 0) {
                found = 1;
                break;
            }
        }
        if (!found) return 0;
    }
    return 1;
}

static void bind_all(char **paths, int count) {
    teardown_all();
    for (int i = 0; i < count; i++) {
        g_containers[i] = paths[i];
        paths[i] = NULL;
        g_fds[i] = -1;
        g_sockets[i] = NULL;
        int fd = bind_in(g_containers[i], &g_sockets[i]);
        if (fd < 0) {
            log_line("bind failed in %s: %s", g_containers[i], strerror(errno));
        } else {
            g_fds[i] = fd;
            write_token(g_containers[i]);
            log_line("listening %s", g_sockets[i] ? g_sockets[i] : "?");
        }
    }
    g_bound = count;
}

static void on_terminate(int signal_number) {
    (void)signal_number;
    for (int i = 0; i < g_bound; i++) {
        if (g_sockets[i]) unlink(g_sockets[i]);
    }
    for (int i = 0; i < g_rendezvous_count; i++) {
        if (g_rendezvous_paths[i]) unlink(g_rendezvous_paths[i]);
    }
    _exit(0);
}

int main(void) {
    for (int i = 0; i < MAX_CONTAINERS; i++) g_fds[i] = -1;
    signal(SIGPIPE, SIG_IGN);
    // A background job started by a shell can inherit SIGTERM blocked; unblock
    // it so launchctl bootout actually removes the socket.
    sigset_t unblock;
    sigemptyset(&unblock);
    sigaddset(&unblock, SIGTERM);
    sigaddset(&unblock, SIGINT);
    sigprocmask(SIG_UNBLOCK, &unblock, NULL);
    signal(SIGTERM, on_terminate);
    signal(SIGINT, on_terminate);
    g_jbroot = find_jbroot();
    make_token();
    log_line("start version=%s uid=%u jbroot=%s", VERSION, (unsigned)getuid(),
             g_jbroot ? g_jbroot : "(none)");
    setup_rendezvous();
    setup_tcp();

    for (;;) {
        char *paths[MAX_CONTAINERS];
        int count = scan_containers(paths, MAX_CONTAINERS);
        if (count == 0) {
            if (g_bound > 0) {
                teardown_all();
                log_line("container disappeared; rescanning");
            }
            if (g_rendezvous_count == 0) {
                sleep(RESCAN_SECONDS);
                continue;
            }
        }
        if (!same_bound(paths, count)) {
            bind_all(paths, count);
        } else {
            // The App container may have lost its token while the socket stayed bound.
            for (int i = 0; i < g_bound; i++) {
                if (g_fds[i] < 0) continue;
                char *token_path = xasprintf("%s/Library/Application Support/%s", g_containers[i], TOKEN_NAME);
                if (token_path && access(token_path, F_OK) != 0) write_token(g_containers[i]);
                free(token_path);
            }
        }
        for (int i = 0; i < count; i++) free(paths[i]);
        if (g_bound == 0 && g_rendezvous_count == 0) {
            sleep(RESCAN_SECONDS);
            continue;
        }

        fd_set readable;
        FD_ZERO(&readable);
        int max_fd = -1;
        for (int i = 0; i < g_bound; i++) {
            if (g_fds[i] < 0) continue;
            FD_SET(g_fds[i], &readable);
            if (g_fds[i] > max_fd) max_fd = g_fds[i];
        }
        for (int i = 0; i < g_rendezvous_count; i++) {
            if (g_rendezvous_fds[i] < 0) continue;
            FD_SET(g_rendezvous_fds[i], &readable);
            if (g_rendezvous_fds[i] > max_fd) max_fd = g_rendezvous_fds[i];
        }
        if (g_tcp_fd >= 0) {
            FD_SET(g_tcp_fd, &readable);
            if (g_tcp_fd > max_fd) max_fd = g_tcp_fd;
        }
        if (max_fd < 0) {
            sleep(RESCAN_SECONDS);
            continue;
        }
        struct timeval timeout = {RESCAN_SECONDS, 0};
        int ready = select(max_fd + 1, &readable, NULL, NULL, &timeout);
        if (ready > 0) {
            for (int i = 0; i < g_bound; i++) {
                if (g_fds[i] >= 0 && FD_ISSET(g_fds[i], &readable)) {
                    int client = accept(g_fds[i], NULL, NULL);
                    if (client >= 0) serve_client(client, 0);
                }
            }
            for (int i = 0; i < g_rendezvous_count; i++) {
                if (g_rendezvous_fds[i] >= 0 && FD_ISSET(g_rendezvous_fds[i], &readable)) {
                    int client = accept(g_rendezvous_fds[i], NULL, NULL);
                    if (client >= 0) serve_client(client, 0);
                }
            }
            if (g_tcp_fd >= 0 && FD_ISSET(g_tcp_fd, &readable)) {
                int client = accept(g_tcp_fd, NULL, NULL);
                if (client >= 0) serve_client(client, 1);
            }
        }
    }
    return 0;
}
