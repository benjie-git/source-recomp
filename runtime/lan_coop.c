#include "lan_coop.h"
#include "posix.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <netdb.h>
#include <net/if.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#ifndef PATH_MAX
#define PATH_MAX 1024
#endif

static void set_err(char *err, size_t errsize, const char *fmt, ...) {
    if (!err || !errsize) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, errsize, fmt, ap);
    va_end(ap);
}

void rt_lan_default_limits(rt_lan_limits *limits) {
    limits->max_file = RT_LAN_DEFAULT_MAX_FILE;
    limits->max_total = RT_LAN_DEFAULT_MAX_TOTAL;
    limits->max_files = RT_LAN_MAX_FILES;
}

int rt_lan_overlay_root(const char *mod_root, char *out, size_t out_size) {
    if (!mod_root || !out || !out_size) return -1;
    int n = snprintf(out, out_size, "%s/%s", mod_root, RT_LAN_OVERLAY_DIR);
    return (n < 0 || n >= (int)out_size) ? -1 : 0;
}

static rt_lan_limits effective_limits(const rt_lan_limits *limits) {
    rt_lan_limits l;
    if (limits) l = *limits;
    else rt_lan_default_limits(&l);
    if (!l.max_files || l.max_files > RT_LAN_MAX_FILES) l.max_files = RT_LAN_MAX_FILES;
    return l;
}

static uint64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000ull);
}

static void set_nosigpipe(int fd) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#else
    (void)fd;
#endif
}

#define RT_LAN_HEADER_TIMEOUT_MS 10000ull
#define RT_LAN_REQUEST_TIMEOUT_MS (5ull * 60ull * 1000ull)
#define RT_LAN_SESSION_TIMEOUT_MS (30ull * 60ull * 1000ull)

// ---- SHA-256 --------------------------------------------------------------
typedef struct {
    uint32_t h[8];
    uint64_t bits;
    unsigned char buf[64];
    size_t buflen;
} sha256_ctx;

static uint32_t rotr(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

static void sha256_block(sha256_ctx *c, const unsigned char *p) {
    static const uint32_t k[64] = {
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    };
    uint32_t w[64];
    for (int i = 0; i < 16; ++i)
        w[i] = ((uint32_t)p[i * 4] << 24) | ((uint32_t)p[i * 4 + 1] << 16) |
               ((uint32_t)p[i * 4 + 2] << 8) | (uint32_t)p[i * 4 + 3];
    for (int i = 16; i < 64; ++i) {
        uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = c->h[0], b = c->h[1], cc = c->h[2], d = c->h[3];
    uint32_t e = c->h[4], f = c->h[5], g = c->h[6], h = c->h[7];
    for (int i = 0; i < 64; ++i) {
        uint32_t s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        uint32_t ch = (e & f) ^ (~e & g);
        uint32_t t1 = h + s1 + ch + k[i] + w[i];
        uint32_t s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        uint32_t maj = (a & b) ^ (a & cc) ^ (b & cc);
        uint32_t t2 = s0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = cc; cc = b; b = a; a = t1 + t2;
    }
    c->h[0] += a; c->h[1] += b; c->h[2] += cc; c->h[3] += d;
    c->h[4] += e; c->h[5] += f; c->h[6] += g; c->h[7] += h;
}

static void sha256_init(sha256_ctx *c) {
    c->h[0] = 0x6a09e667; c->h[1] = 0xbb67ae85; c->h[2] = 0x3c6ef372; c->h[3] = 0xa54ff53a;
    c->h[4] = 0x510e527f; c->h[5] = 0x9b05688c; c->h[6] = 0x1f83d9ab; c->h[7] = 0x5be0cd19;
    c->bits = 0; c->buflen = 0;
}

static void sha256_update(sha256_ctx *c, const void *data, size_t len) {
    const unsigned char *p = data;
    c->bits += (uint64_t)len * 8;
    while (len) {
        size_t take = 64 - c->buflen;
        if (take > len) take = len;
        memcpy(c->buf + c->buflen, p, take);
        c->buflen += take; p += take; len -= take;
        if (c->buflen == 64) { sha256_block(c, c->buf); c->buflen = 0; }
    }
}

static void sha256_final(sha256_ctx *c, char out_hex[65]) {
    uint64_t bits = c->bits;
    unsigned char pad = 0x80;
    sha256_update(c, &pad, 1);
    unsigned char zero = 0;
    while (c->buflen != 56) sha256_update(c, &zero, 1);
    unsigned char len[8];
    for (int i = 0; i < 8; ++i) len[i] = (unsigned char)(bits >> (56 - i * 8));
    sha256_update(c, len, 8);
    static const char hex[] = "0123456789abcdef";
    for (int i = 0; i < 8; ++i)
        for (int j = 0; j < 4; ++j) {
            unsigned char byte = (unsigned char)(c->h[i] >> (24 - j * 8));
            out_hex[(i * 4 + j) * 2] = hex[byte >> 4];
            out_hex[(i * 4 + j) * 2 + 1] = hex[byte & 15];
        }
    out_hex[64] = 0;
}

void rt_lan_sha256_bytes(const void *data, size_t len, char out_hex[65]) {
    sha256_ctx c;
    sha256_init(&c);
    sha256_update(&c, data, len);
    sha256_final(&c, out_hex);
}

int rt_lan_sha256_file(const char *path, char out_hex[65], uint64_t *size_out, char *err, size_t errsize) {
    FILE *f = fopen(path, "rb");
    if (!f) { set_err(err, errsize, "cannot open %s: %s", path, strerror(errno)); return -1; }
    sha256_ctx c;
    sha256_init(&c);
    unsigned char buf[65536];
    uint64_t total = 0;
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
        sha256_update(&c, buf, n);
        total += n;
    }
    if (ferror(f)) { set_err(err, errsize, "read failed for %s: %s", path, strerror(errno)); fclose(f); return -1; }
    fclose(f);
    sha256_final(&c, out_hex);
    if (size_out) *size_out = total;
    return 0;
}

// ---- Manifest -------------------------------------------------------------
void rt_lan_manifest_init(rt_lan_manifest *m) {
    memset(m, 0, sizeof(*m));
    m->v = RT_LAN_VERSION;
    m->udp_port = RT_LAN_UDP_PORT_DEFAULT;
    snprintf(m->state, sizeof(m->state), "idle");
}

void rt_lan_manifest_free(rt_lan_manifest *m) {
    if (!m) return;
    free(m->files);
    memset(m, 0, sizeof(*m));
}

int rt_lan_copy_manifest(rt_lan_manifest *dst, const rt_lan_manifest *src) {
    *dst = *src;
    dst->files = NULL;
    dst->file_count = 0;
    if (src->file_count) {
        dst->files = calloc(src->file_count, sizeof(*dst->files));
        if (!dst->files) return -1;
        memcpy(dst->files, src->files, src->file_count * sizeof(*dst->files));
        dst->file_count = src->file_count;
    }
    return 0;
}

static int cmp_file_ptr(const void *a, const void *b) {
    const rt_lan_file *fa = *(const rt_lan_file *const *)a;
    const rt_lan_file *fb = *(const rt_lan_file *const *)b;
    return strcmp(fa->path, fb->path);
}

int rt_lan_manifest_id(const rt_lan_manifest *m, char out[17]) {
    if (!m || !out) return -1;
    const rt_lan_file **sorted = NULL;
    if (m->file_count) {
        sorted = malloc(m->file_count * sizeof(*sorted));
        if (!sorted) return -1;
        for (size_t i = 0; i < m->file_count; ++i) sorted[i] = &m->files[i];
        qsort(sorted, m->file_count, sizeof(*sorted), cmp_file_ptr);
    }
    sha256_ctx c;
    sha256_init(&c);
    for (size_t i = 0; i < m->file_count; ++i) {
        const unsigned char nul = 0, nl = '\n';
        sha256_update(&c, sorted[i]->path, strlen(sorted[i]->path));
        sha256_update(&c, &nul, 1);
        sha256_update(&c, sorted[i]->sha256, strlen(sorted[i]->sha256));
        sha256_update(&c, &nl, 1);
    }
    free(sorted);
    char hex[65];
    sha256_final(&c, hex);
    memcpy(out, hex, 16);
    out[16] = 0;
    return 0;
}

int rt_lan_received_pack_root(const char *mod_root, const rt_lan_manifest *m, char *out, size_t out_size) {
    if (!mod_root || !*mod_root || !m || !out || !out_size) return -1;
    char id[17];
    if (rt_lan_manifest_id(m, id) < 0) return -1;
    int n = snprintf(out, out_size, "%s/%s/%s", mod_root, RT_LAN_OVERLAY_DIR, id);
    return (n < 0 || n >= (int)out_size) ? -1 : 0;
}

int rt_lan_session_stage_root(const char *mod_root, const rt_lan_manifest *m, char *out, size_t out_size) {
    if (!mod_root || !*mod_root || !m || !out || !out_size) return -1;
    char id[17];
    if (rt_lan_manifest_id(m, id) < 0) return -1;
    int n = snprintf(out, out_size, "%s/%s/%s", mod_root, RT_LAN_SESSIONS_DIR, id);
    return (n < 0 || n >= (int)out_size) ? -1 : 0;
}

int rt_lan_manifest_add_file(rt_lan_manifest *m, const char *relpath, const char *source_path,
                             const rt_lan_limits *limits, char *err, size_t errsize) {
    rt_lan_limits l = effective_limits(limits);
    if (!m || !relpath || !source_path) { set_err(err, errsize, "invalid manifest argument"); return -1; }
    if (rt_lan_validate_relpath(relpath, err, errsize) < 0) return -1;
    for (size_t i = 0; i < m->file_count; ++i)
        if (!strcasecmp(m->files[i].path, relpath)) {
            set_err(err, errsize, "duplicate path in manifest: %s", relpath);
            return -1;
        }
    if (m->file_count >= l.max_files) {
        set_err(err, errsize, "too many files in manifest (limit %zu)", l.max_files);
        return -1;
    }
    char hash[65];
    uint64_t size = 0;
    if (rt_lan_sha256_file(source_path, hash, &size, err, errsize) < 0) return -1;
    if (size > l.max_file) {
        set_err(err, errsize, "file too large: %s (%llu bytes, limit %llu)", relpath,
                (unsigned long long)size, (unsigned long long)l.max_file);
        return -1;
    }
    if (size > l.max_total || m->total_bytes > l.max_total - size) {
        set_err(err, errsize, "manifest too large (limit %llu bytes)", (unsigned long long)l.max_total);
        return -1;
    }
    rt_lan_file *grown = realloc(m->files, (m->file_count + 1) * sizeof(*grown));
    if (!grown) { set_err(err, errsize, "out of memory"); return -1; }
    m->files = grown;
    rt_lan_file *f = &m->files[m->file_count++];
    memset(f, 0, sizeof(*f));
    snprintf(f->path, sizeof(f->path), "%s", relpath);
    f->size = size;
    snprintf(f->sha256, sizeof(f->sha256), "%s", hash);
    {
        char src_real[PATH_MAX];
        if (realpath(source_path, src_real)) snprintf(f->source, sizeof(f->source), "%s", src_real);
        else snprintf(f->source, sizeof(f->source), "%s", source_path);
    }
    m->total_bytes += size;
    return 0;
}

// ---- Small JSON writer/parser for the fixed manifest schema --------------
typedef struct {
    char *data;
    size_t len, cap;
    int oom;
} StrBuf;

static void sb_put(StrBuf *b, const char *s, size_t n) {
    if (b->oom) return;
    if (b->len + n + 1 > b->cap) {
        size_t cap = b->cap ? b->cap : 1024;
        while (cap < b->len + n + 1) cap *= 2;
        char *grown = realloc(b->data, cap);
        if (!grown) { b->oom = 1; return; }
        b->data = grown; b->cap = cap;
    }
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = 0;
}
static void sb_str(StrBuf *b, const char *s) { sb_put(b, s, strlen(s)); }
static void sb_fmt(StrBuf *b, const char *fmt, ...) {
    char tmp[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    if (n > 0) sb_put(b, tmp, (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1);
}
static void sb_json_string(StrBuf *b, const char *s) {
    sb_put(b, "\"", 1);
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        switch (*p) {
            case '"': sb_put(b, "\\\"", 2); break;
            case '\\': sb_put(b, "\\\\", 2); break;
            case '\b': sb_put(b, "\\b", 2); break;
            case '\f': sb_put(b, "\\f", 2); break;
            case '\n': sb_put(b, "\\n", 2); break;
            case '\r': sb_put(b, "\\r", 2); break;
            case '\t': sb_put(b, "\\t", 2); break;
            default:
                if (*p < 0x20) sb_fmt(b, "\\u%04x", *p);
                else sb_put(b, (const char *)p, 1);
        }
    }
    sb_put(b, "\"", 1);
}

int rt_lan_manifest_serialize(const rt_lan_manifest *m, char **out, size_t *out_len) {
    if (!m || !out) return -1;
    StrBuf b = {0};
    sb_fmt(&b, "{\"v\":%d,\"game\":", m->v);
    sb_json_string(&b, m->game);
    sb_str(&b, ",\"mod\":");
    sb_json_string(&b, m->mod);
    sb_str(&b, ",\"host\":");
    sb_json_string(&b, m->host);
    sb_str(&b, ",\"state\":");
    sb_json_string(&b, m->state);
    sb_str(&b, ",\"map\":");
    sb_json_string(&b, m->map);
    if (m->map_name[0]) { sb_str(&b, ",\"map_name\":"); sb_json_string(&b, m->map_name); }
    if (m->map_title[0]) { sb_str(&b, ",\"map_title\":"); sb_json_string(&b, m->map_title); }
    if (m->map_pack[0]) { sb_str(&b, ",\"map_pack\":"); sb_json_string(&b, m->map_pack); }
    if (m->workshop_id[0]) { sb_str(&b, ",\"workshop_id\":"); sb_json_string(&b, m->workshop_id); }
    if (m->map_builtin) sb_fmt(&b, ",\"map_builtin\":%d", m->map_builtin ? 1 : 0);
    sb_fmt(&b, ",\"udp_port\":%d,\"total_bytes\":%llu,\"files\":[",
           m->udp_port, (unsigned long long)m->total_bytes);
    uint64_t total = 0;
    for (size_t i = 0; i < m->file_count; ++i) {
        const rt_lan_file *f = &m->files[i];
        total += f->size;
        if (i) sb_put(&b, ",", 1);
        sb_str(&b, "{\"path\":");
        sb_json_string(&b, f->path);
        sb_fmt(&b, ",\"size\":%llu,\"sha256\":", (unsigned long long)f->size);
        sb_json_string(&b, f->sha256);
        sb_put(&b, "}", 1);
    }
    sb_fmt(&b, "]}");
    if (b.oom) { free(b.data); return -1; }
    if (total != m->total_bytes) {
        // Keep serialized doc consistent with file entries if caller built it by hand.
        free(b.data);
        return -1;
    }
    *out = b.data;
    if (out_len) *out_len = b.len;
    return 0;
}

typedef struct {
    const char *s;
    size_t len, pos;
    char *err;
    size_t errsize;
} JsonParser;

static void jp_err(JsonParser *p, const char *msg) {
    if (!p->err || !p->errsize || p->err[0]) return;
    set_err(p->err, p->errsize, "invalid manifest at byte %zu: %s", p->pos, msg);
}

static void jp_ws(JsonParser *p) {
    while (p->pos < p->len && (p->s[p->pos] == ' ' || p->s[p->pos] == '\t' ||
           p->s[p->pos] == '\n' || p->s[p->pos] == '\r')) ++p->pos;
}
static int jp_char(JsonParser *p, char c) {
    jp_ws(p);
    if (p->pos < p->len && p->s[p->pos] == c) { ++p->pos; return 0; }
    jp_err(p, "unexpected character");
    return -1;
}
static int hexval(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}
static int append_utf8(char *out, size_t cap, size_t *used, uint32_t cp) {
    unsigned char bytes[4];
    size_t n;
    if (cp < 0x80) { bytes[0] = (unsigned char)cp; n = 1; }
    else if (cp < 0x800) { bytes[0] = (unsigned char)(0xc0 | (cp >> 6)); bytes[1] = (unsigned char)(0x80 | (cp & 0x3f)); n = 2; }
    else if (cp < 0x10000) { bytes[0] = (unsigned char)(0xe0 | (cp >> 12)); bytes[1] = (unsigned char)(0x80 | ((cp >> 6) & 0x3f)); bytes[2] = (unsigned char)(0x80 | (cp & 0x3f)); n = 3; }
    else { bytes[0] = (unsigned char)(0xf0 | (cp >> 18)); bytes[1] = (unsigned char)(0x80 | ((cp >> 12) & 0x3f)); bytes[2] = (unsigned char)(0x80 | ((cp >> 6) & 0x3f)); bytes[3] = (unsigned char)(0x80 | (cp & 0x3f)); n = 4; }
    if (*used + n + 1 > cap) return -1;
    memcpy(out + *used, bytes, n);
    *used += n;
    out[*used] = 0;
    return 0;
}

static int jp_string(JsonParser *p, char *out, size_t cap) {
    jp_ws(p);
    if (p->pos >= p->len || p->s[p->pos] != '"') { jp_err(p, "expected string"); return -1; }
    ++p->pos;
    size_t used = 0;
    if (out && cap) out[0] = 0;
    while (p->pos < p->len) {
        unsigned char c = (unsigned char)p->s[p->pos++];
        if (c == '"') { if (out && used < cap) out[used] = 0; return 0; }
        if (c < 0x20) { jp_err(p, "control character in string"); return -1; }
        if (c != '\\') {
            if (out) {
                if (used + 2 > cap) { jp_err(p, "string too long"); return -1; }
                out[used++] = (char)c;
            }
            continue;
        }
        if (p->pos >= p->len) { jp_err(p, "truncated escape"); return -1; }
        char e = p->s[p->pos++];
        char decoded = 0;
        switch (e) {
            case '"': decoded = '"'; break;
            case '\\': decoded = '\\'; break;
            case '/': decoded = '/'; break;
            case 'b': decoded = '\b'; break;
            case 'f': decoded = '\f'; break;
            case 'n': decoded = '\n'; break;
            case 'r': decoded = '\r'; break;
            case 't': decoded = '\t'; break;
            case 'u': {
                if (p->pos + 4 > p->len) { jp_err(p, "truncated unicode escape"); return -1; }
                uint32_t cp = 0;
                for (int i = 0; i < 4; ++i) {
                    int h = hexval(p->s[p->pos++]);
                    if (h < 0) { jp_err(p, "bad unicode escape"); return -1; }
                    cp = (cp << 4) | (uint32_t)h;
                }
                if (cp >= 0xd800 && cp <= 0xdbff) {
                    if (p->pos + 6 > p->len || p->s[p->pos] != '\\' || p->s[p->pos + 1] != 'u') {
                        jp_err(p, "bad surrogate pair"); return -1;
                    }
                    p->pos += 2;
                    uint32_t lo = 0;
                    for (int i = 0; i < 4; ++i) {
                        int h = hexval(p->s[p->pos++]);
                        if (h < 0) { jp_err(p, "bad unicode escape"); return -1; }
                        lo = (lo << 4) | (uint32_t)h;
                    }
                    if (lo < 0xdc00 || lo > 0xdfff) { jp_err(p, "bad surrogate pair"); return -1; }
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                } else if (cp >= 0xdc00 && cp <= 0xdfff) {
                    jp_err(p, "unexpected low surrogate"); return -1;
                }
                if (!cp) { jp_err(p, "NUL in string"); return -1; }
                if (out) {
                    if (used >= cap) { jp_err(p, "string too long"); return -1; }
                    if (append_utf8(out, cap, &used, cp) < 0) { jp_err(p, "string too long"); return -1; }
                }
                continue;
            }
            default: jp_err(p, "bad escape"); return -1;
        }
        if (out) {
            if (used + 2 > cap) { jp_err(p, "string too long"); return -1; }
            out[used++] = decoded;
            out[used] = 0;
        }
    }
    jp_err(p, "unterminated string");
    return -1;
}

static int jp_u64(JsonParser *p, uint64_t *out) {
    jp_ws(p);
    if (p->pos >= p->len || p->s[p->pos] < '0' || p->s[p->pos] > '9') { jp_err(p, "expected number"); return -1; }
    if (p->s[p->pos] == '0' && p->pos + 1 < p->len && p->s[p->pos + 1] >= '0' && p->s[p->pos + 1] <= '9') {
        jp_err(p, "leading zero"); return -1;
    }
    uint64_t v = 0;
    while (p->pos < p->len && p->s[p->pos] >= '0' && p->s[p->pos] <= '9') {
        uint64_t digit = (uint64_t)(p->s[p->pos] - '0');
        if (v > (UINT64_MAX - digit) / 10) { jp_err(p, "number too large"); return -1; }
        v = v * 10 + digit;
        ++p->pos;
    }
    *out = v;
    return 0;
}

static int valid_sha256(const char *s) {
    if (strlen(s) != 64) return 0;
    for (int i = 0; i < 64; ++i) if (hexval(s[i]) < 0) return 0;
    return 1;
}

static int jp_manifest_object(JsonParser *p, rt_lan_manifest *out, const rt_lan_limits *limits) {
    enum { F_V = 1, F_GAME = 2, F_MOD = 4, F_HOST = 8, F_STATE = 16, F_MAP = 32,
           F_UDP = 64, F_TOTAL = 128, F_FILES = 256, F_ALL = 511,
           F_MAP_NAME = 512, F_MAP_TITLE = 1024, F_MAP_PACK = 2048, F_WORKSHOP = 4096,
           F_MAP_BUILTIN = 8192 };
    unsigned seen = 0;
    uint64_t files_sum = 0;
    int have_files = 0;
    if (jp_char(p, '{') < 0) return -1;
    jp_ws(p);
    if (p->pos < p->len && p->s[p->pos] == '}') { jp_err(p, "empty object"); return -1; }
    for (;;) {
        char key[32];
        if (jp_string(p, key, sizeof(key)) < 0) return -1;
        if (jp_char(p, ':') < 0) return -1;
        if (!strcmp(key, "v")) {
            if (seen & F_V) { jp_err(p, "duplicate v"); return -1; }
            seen |= F_V;
            uint64_t v;
            if (jp_u64(p, &v) < 0) return -1;
            if (v != RT_LAN_VERSION) { jp_err(p, "unsupported manifest version"); return -1; }
            out->v = (int)v;
        } else if (!strcmp(key, "game")) {
            if (seen & F_GAME) { jp_err(p, "duplicate game"); return -1; }
            seen |= F_GAME;
            if (jp_string(p, out->game, sizeof(out->game)) < 0) return -1;
            if (!out->game[0]) { jp_err(p, "empty game"); return -1; }
        } else if (!strcmp(key, "mod")) {
            if (seen & F_MOD) { jp_err(p, "duplicate mod"); return -1; }
            seen |= F_MOD;
            if (jp_string(p, out->mod, sizeof(out->mod)) < 0) return -1;
            if (!out->mod[0]) { jp_err(p, "empty mod"); return -1; }
        } else if (!strcmp(key, "host")) {
            if (seen & F_HOST) { jp_err(p, "duplicate host"); return -1; }
            seen |= F_HOST;
            if (jp_string(p, out->host, sizeof(out->host)) < 0) return -1;
        } else if (!strcmp(key, "state")) {
            if (seen & F_STATE) { jp_err(p, "duplicate state"); return -1; }
            seen |= F_STATE;
            if (jp_string(p, out->state, sizeof(out->state)) < 0) return -1;
            if (strcmp(out->state, "idle") && strcmp(out->state, "hosting")) {
                jp_err(p, "invalid state"); return -1;
            }
        } else if (!strcmp(key, "map")) {
            if (seen & F_MAP) { jp_err(p, "duplicate map"); return -1; }
            seen |= F_MAP;
            if (jp_string(p, out->map, sizeof(out->map)) < 0) return -1;
        } else if (!strcmp(key, "map_name")) {
            if (seen & F_MAP_NAME) { jp_err(p, "duplicate map_name"); return -1; }
            seen |= F_MAP_NAME;
            if (jp_string(p, out->map_name, sizeof(out->map_name)) < 0) return -1;
        } else if (!strcmp(key, "map_title")) {
            if (seen & F_MAP_TITLE) { jp_err(p, "duplicate map_title"); return -1; }
            seen |= F_MAP_TITLE;
            if (jp_string(p, out->map_title, sizeof(out->map_title)) < 0) return -1;
        } else if (!strcmp(key, "map_pack")) {
            if (seen & F_MAP_PACK) { jp_err(p, "duplicate map_pack"); return -1; }
            seen |= F_MAP_PACK;
            if (jp_string(p, out->map_pack, sizeof(out->map_pack)) < 0) return -1;
        } else if (!strcmp(key, "workshop_id")) {
            if (seen & F_WORKSHOP) { jp_err(p, "duplicate workshop_id"); return -1; }
            seen |= F_WORKSHOP;
            if (jp_string(p, out->workshop_id, sizeof(out->workshop_id)) < 0) return -1;
        } else if (!strcmp(key, "map_builtin")) {
            if (seen & F_MAP_BUILTIN) { jp_err(p, "duplicate map_builtin"); return -1; }
            seen |= F_MAP_BUILTIN;
            uint64_t flag;
            if (jp_u64(p, &flag) < 0) return -1;
            if (flag > 1) { jp_err(p, "invalid map_builtin"); return -1; }
            out->map_builtin = (int)flag;
        } else if (!strcmp(key, "udp_port")) {
            if (seen & F_UDP) { jp_err(p, "duplicate udp_port"); return -1; }
            seen |= F_UDP;
            uint64_t port;
            if (jp_u64(p, &port) < 0) return -1;
            if (port > 65535) { jp_err(p, "invalid udp_port"); return -1; }
            out->udp_port = (int)port;
        } else if (!strcmp(key, "total_bytes")) {
            if (seen & F_TOTAL) { jp_err(p, "duplicate total_bytes"); return -1; }
            seen |= F_TOTAL;
            if (jp_u64(p, &out->total_bytes) < 0) return -1;
        } else if (!strcmp(key, "files")) {
            if (seen & F_FILES) { jp_err(p, "duplicate files"); return -1; }
            seen |= F_FILES;
            if (jp_char(p, '[') < 0) return -1;
            jp_ws(p);
            uint64_t sum = 0;
            if (p->pos < p->len && p->s[p->pos] == ']') {
                ++p->pos;
            } else {
                for (;;) {
                    if (out->file_count >= limits->max_files) {
                        jp_err(p, "too many files"); return -1;
                    }
                    rt_lan_file f;
                    memset(&f, 0, sizeof(f));
                    unsigned seen_f = 0;
                    if (jp_char(p, '{') < 0) return -1;
                    jp_ws(p);
                    if (p->pos < p->len && p->s[p->pos] == '}') { jp_err(p, "empty file object"); return -1; }
                    for (;;) {
                        char fkey[32];
                        if (jp_string(p, fkey, sizeof(fkey)) < 0) return -1;
                        if (jp_char(p, ':') < 0) return -1;
                        if (!strcmp(fkey, "path")) {
                            if (seen_f & 1) { jp_err(p, "duplicate path"); return -1; }
                            seen_f |= 1;
                            if (jp_string(p, f.path, sizeof(f.path)) < 0) return -1;
                        } else if (!strcmp(fkey, "size")) {
                            if (seen_f & 2) { jp_err(p, "duplicate size"); return -1; }
                            seen_f |= 2;
                            if (jp_u64(p, &f.size) < 0) return -1;
                        } else if (!strcmp(fkey, "sha256")) {
                            if (seen_f & 4) { jp_err(p, "duplicate sha256"); return -1; }
                            seen_f |= 4;
                            if (jp_string(p, f.sha256, sizeof(f.sha256)) < 0) return -1;
                            if (!valid_sha256(f.sha256)) { jp_err(p, "invalid sha256"); return -1; }
                            for (int i = 0; i < 64; ++i)
                                if (f.sha256[i] >= 'A' && f.sha256[i] <= 'F') f.sha256[i] = (char)(f.sha256[i] - 'A' + 'a');
                        } else { jp_err(p, "unknown file field"); return -1; }
                        jp_ws(p);
                        if (p->pos < p->len && p->s[p->pos] == ',') { ++p->pos; continue; }
                        if (jp_char(p, '}') < 0) return -1;
                        break;
                    }
                    if (seen_f != 7) { jp_err(p, "missing file field"); return -1; }
                    if (rt_lan_validate_relpath(f.path, p->err, p->errsize) < 0) {
                        if (p->err && !p->err[0]) jp_err(p, "invalid path");
                        return -1;
                    }
                    if (f.size > limits->max_file) { jp_err(p, "file too large"); return -1; }
                    if (f.size > limits->max_total || sum > limits->max_total - f.size) {
                        jp_err(p, "manifest exceeds total size limit"); return -1;
                    }
                    for (size_t i = 0; i < out->file_count; ++i)
                        if (!strcasecmp(out->files[i].path, f.path)) {
                            jp_err(p, "duplicate path"); return -1;
                        }
                    sum += f.size;
                    rt_lan_file *grown = realloc(out->files, (out->file_count + 1) * sizeof(*grown));
                    if (!grown) { jp_err(p, "out of memory"); return -1; }
                    out->files = grown;
                    out->files[out->file_count++] = f;
                    jp_ws(p);
                    if (p->pos < p->len && p->s[p->pos] == ',') { ++p->pos; continue; }
                    if (jp_char(p, ']') < 0) return -1;
                    break;
                }
            }
            files_sum = sum;
            have_files = 1;
        } else {
            jp_err(p, "unknown field"); return -1;
        }
        jp_ws(p);
        if (p->pos < p->len && p->s[p->pos] == ',') { ++p->pos; continue; }
        if (jp_char(p, '}') < 0) return -1;
        break;
    }
    if ((seen & F_ALL) != F_ALL) { jp_err(p, "missing required field"); return -1; }
    if (have_files && out->total_bytes != files_sum) {
        jp_err(p, "total_bytes does not match files"); return -1;
    }
    return 0;
}

int rt_lan_manifest_parse(const char *json, size_t len, rt_lan_manifest *out,
                          const rt_lan_limits *limits, char *err, size_t errsize) {
    if (!json || !out) return -1;
    if (err && errsize) err[0] = 0;
    rt_lan_limits l = effective_limits(limits);
    rt_lan_manifest_init(out);
    JsonParser p = {json, len, 0, err, errsize};
    if (jp_manifest_object(&p, out, &l) < 0) goto fail;
    jp_ws(&p);
    if (p.pos != p.len) { jp_err(&p, "trailing data"); goto fail; }
    return 0;
fail:
    rt_lan_manifest_free(out);
    return -1;
}

// ---- Path validation ------------------------------------------------------
int rt_lan_validate_relpath(const char *relpath, char *err, size_t errsize) {
    if (!relpath || !*relpath) { set_err(err, errsize, "empty path"); return -1; }
    size_t len = strlen(relpath);
    if (len >= RT_LAN_PATH_MAX) { set_err(err, errsize, "path too long"); return -1; }
    if (relpath[0] == '/') { set_err(err, errsize, "absolute path rejected"); return -1; }
    if (strchr(relpath, '\\')) { set_err(err, errsize, "backslash rejected"); return -1; }
    const char *p = relpath;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t clen = slash ? (size_t)(slash - p) : strlen(p);
        if (clen == 0) { set_err(err, errsize, "empty path component"); return -1; }
        if (clen > 255) { set_err(err, errsize, "path component too long"); return -1; }
        if ((clen == 1 && p[0] == '.') || (clen == 2 && p[0] == '.' && p[1] == '.')) {
            set_err(err, errsize, "dot path component rejected"); return -1;
        }
        for (size_t i = 0; i < clen; ++i) {
            unsigned char c = (unsigned char)p[i];
            if (c < 0x20 || c == 0x7f) { set_err(err, errsize, "control character in path"); return -1; }
        }
        if (!slash) break;
        p = slash + 1;
        if (!*p) { set_err(err, errsize, "trailing slash rejected"); return -1; }
    }
    return 0;
}

static int is_ci_ext(const char *path, const char *const *exts, size_t ext_count) {
    const char *dot = strrchr(path, '.');
    if (!dot) return 0;
    for (size_t i = 0; i < ext_count; ++i)
        if (!strcasecmp(dot, exts[i])) return 1;
    return 0;
}

// Only files needed to load/play a map may be received or staged. This keeps
// manifests from writing cfg/, bin/, saves, or other arbitrary game files.
int rt_lan_path_allowed(const char *relpath, char *err, size_t errsize) {
    if (rt_lan_validate_relpath(relpath, err, errsize) < 0) return -1;
    const char *slash = strchr(relpath, '/');
    if (!slash) { set_err(err, errsize, "file must be inside an asset directory: %s", relpath); return -1; }
    size_t dlen = (size_t)(slash - relpath);
    const char *file = slash + 1;
    static const char *const map_exts[] = {".bsp"};
    static const char *const mat_exts[] = {".vmt", ".vtf", ".vmat", ".png", ".jpg", ".jpeg", ".tga"};
    static const char *const model_exts[] = {".mdl", ".vvd", ".vtx", ".phy", ".ani", ".vta"};
    static const char *const sound_exts[] = {".wav", ".mp3", ".ogg", ".txt"};
    static const char *const particle_exts[] = {".pcf"};
    static const char *const script_exts[] = {".txt", ".vdf", ".nut", ".res", ".lst"};
    static const char *const resource_exts[] = {".res", ".txt", ".dat"};
    static const char *const scene_exts[] = {".vcd"};
    const char *const *exts = NULL;
    size_t ext_count = 0;
    if (dlen == 4 && !strncasecmp(relpath, "maps", 4)) { exts = map_exts; ext_count = 1; }
    else if (dlen == 9 && !strncasecmp(relpath, "materials", 9)) { exts = mat_exts; ext_count = sizeof(mat_exts)/sizeof(*mat_exts); }
    else if (dlen == 6 && !strncasecmp(relpath, "models", 6)) { exts = model_exts; ext_count = sizeof(model_exts)/sizeof(*model_exts); }
    else if (dlen == 5 && !strncasecmp(relpath, "sound", 5)) { exts = sound_exts; ext_count = sizeof(sound_exts)/sizeof(*sound_exts); }
    else if (dlen == 9 && !strncasecmp(relpath, "particles", 9)) { exts = particle_exts; ext_count = 1; }
    else if (dlen == 7 && !strncasecmp(relpath, "scripts", 7)) { exts = script_exts; ext_count = sizeof(script_exts)/sizeof(*script_exts); }
    else if (dlen == 8 && !strncasecmp(relpath, "resource", 8)) { exts = resource_exts; ext_count = sizeof(resource_exts)/sizeof(*resource_exts); }
    else if (dlen == 6 && !strncasecmp(relpath, "scenes", 6)) { exts = scene_exts; ext_count = 1; }
    if (!exts || !is_ci_ext(file, exts, ext_count)) {
        set_err(err, errsize, "file type not allowed for map transfer: %s", relpath);
        return -1;
    }
    return 0;
}

static int component_exact(const char *dir, const char *name) {
    DIR *d = opendir(dir);
    if (!d) return -1;
    int found = 0;
    struct dirent *ent;
    while ((ent = readdir(d))) {
        if (!strcmp(ent->d_name, name)) { found = 1; break; }
    }
    closedir(d);
    return found;
}

int rt_lan_resolve_under_root(const char *root, const char *relpath, int for_write,
                              char *resolved, size_t resolved_size, char *err, size_t errsize) {
    if (!root || !resolved || !resolved_size) { set_err(err, errsize, "invalid path argument"); return -1; }
    if (rt_lan_validate_relpath(relpath, err, errsize) < 0) return -1;
    char root_real[PATH_MAX];
    if (!realpath(root, root_real)) { set_err(err, errsize, "root unavailable: %s", strerror(errno)); return -1; }
    size_t root_len = strlen(root_real);
    while (root_len > 1 && root_real[root_len - 1] == '/') root_real[--root_len] = 0;

    char prefix[PATH_MAX];
    if (snprintf(prefix, sizeof(prefix), "%s", root_real) >= (int)sizeof(prefix)) {
        set_err(err, errsize, "path too long"); return -1;
    }
    const char *p = relpath;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t clen = slash ? (size_t)(slash - p) : strlen(p);
        int last = slash == NULL;
        char comp[256];
        if (clen >= sizeof(comp)) { set_err(err, errsize, "path component too long"); return -1; }
        memcpy(comp, p, clen); comp[clen] = 0;
        char next[PATH_MAX];
        int n = snprintf(next, sizeof(next), "%s/%s", prefix, comp);
        if (n < 0 || n >= (int)sizeof(next)) { set_err(err, errsize, "path too long"); return -1; }
        struct stat st;
        if (lstat(next, &st) == 0) {
            if (component_exact(prefix, comp) != 1) {
                set_err(err, errsize, "path case mismatch: %s", relpath); return -1;
            }
            if (S_ISLNK(st.st_mode)) {
                if (for_write) { set_err(err, errsize, "symlink component rejected: %s", relpath); return -1; }
            } else if (!last && !S_ISDIR(st.st_mode)) {
                set_err(err, errsize, "path component is not a directory: %s", relpath); return -1;
            }
        } else if (errno == ENOENT) {
            if (!for_write) { set_err(err, errsize, "file not found: %s", relpath); return -1; }
        } else {
            set_err(err, errsize, "cannot inspect path: %s", strerror(errno)); return -1;
        }
        memcpy(prefix, next, (size_t)n + 1);
        if (last) break;
        p = slash + 1;
    }

    if (!for_write) {
        char real[PATH_MAX];
        if (!realpath(prefix, real)) { set_err(err, errsize, "file not found: %s", relpath); return -1; }
        if (strncmp(real, root_real, root_len) ||
            (real[root_len] != '/' && real[root_len] != 0)) {
            set_err(err, errsize, "path escapes root: %s", relpath); return -1;
        }
        struct stat st;
        if (stat(real, &st) != 0 || !S_ISREG(st.st_mode)) {
            set_err(err, errsize, "not a regular file: %s", relpath); return -1;
        }
        if (strlen(real) + 1 > resolved_size) { set_err(err, errsize, "resolved path too long"); return -1; }
        memcpy(resolved, real, strlen(real) + 1);
        return 0;
    }

    struct stat st;
    if (lstat(prefix, &st) == 0 && !S_ISREG(st.st_mode)) {
        set_err(err, errsize, "destination is not a regular file: %s", relpath); return -1;
    }
    if (strlen(prefix) + 1 > resolved_size) { set_err(err, errsize, "resolved path too long"); return -1; }
    memcpy(resolved, prefix, strlen(prefix) + 1);
    return 0;
}

// ---- Local IP & UDP probe -------------------------------------------------
int rt_lan_ipv4_score(const char *ifname, uint32_t addr) {
    if (!addr || (addr >> 24) == 0 || (addr >> 24) == 127) return -1; // loopback / unspecified
    int score;
    if ((addr >> 16) == 0xa9fe) score = 0;                          // 169.254 link-local
    else if ((addr >> 24) == 10 || (addr >> 16) == 0xc0a8 ||
             (addr >> 20) == 0xac1) score = 10;                    // private LAN
    else score = 3;
    if (ifname) {
        if (!strncmp(ifname, "en", 2)) score += 2;
        if (!strcmp(ifname, "en0")) score += 1;
    }
    return score;
}

int rt_lan_local_ip(char *out, size_t size) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return -1;
    int result = -1;
    char best[INET_ADDRSTRLEN] = "";
    int best_score = -1;
    for (struct ifaddrs *ifa = list; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        char ip[INET_ADDRSTRLEN];
        if (!inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof(ip))) continue;
        int score = rt_lan_ipv4_score(ifa->ifa_name, ntohl(sin->sin_addr.s_addr));
        if (score > best_score) {
            best_score = score;
            snprintf(best, sizeof(best), "%s", ip);
        }
    }
    freeifaddrs(list);
    if (best_score >= 0) {
        if (snprintf(out, size, "%s", best) < (int)size) result = 0;
    }
    return result;
}

// Source A2S_INFO probe: wait until the host's listen server answers on UDP
// before queuing `connect`.
int rt_lan_host_udp_ready(const char *host, int port) {
    if (!host || !*host || port <= 0 || port > 65535) return 0;
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_DGRAM;
    if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return 0;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) { freeaddrinfo(res); return 0; }
    struct timeval tv = {0, 300000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr = ((const struct sockaddr_in *)res->ai_addr)->sin_addr;
    freeaddrinfo(res);
    static const unsigned char query[] = {
        0xff, 0xff, 0xff, 0xff, 'T', 'S', 'o', 'u', 'r', 'c', 'e', ' ',
        'E', 'n', 'g', 'i', 'n', 'e', ' ', 'Q', 'u', 'e', 'r', 'y', 0
    };
    unsigned char reply[64];
    int ready = 0;
    sendto(fd, query, sizeof(query), 0, (const struct sockaddr *)&addr, sizeof(addr));
    ssize_t n = recv(fd, reply, sizeof(reply), 0);
    if (n >= 9 && reply[0] == 0xff && reply[1] == 0xff && reply[2] == 0xff && reply[3] == 0xff && reply[4] == 'A') {
        unsigned char challenged[sizeof(query) + 4];
        memcpy(challenged, query, sizeof(query));
        memcpy(challenged + sizeof(query), reply + 5, 4);
        sendto(fd, challenged, sizeof(challenged), 0, (const struct sockaddr *)&addr, sizeof(addr));
        n = recv(fd, reply, sizeof(reply), 0);
    }
    if (n >= 5 && reply[0] == 0xff && reply[1] == 0xff && reply[2] == 0xff && reply[3] == 0xff) ready = 1;
    close(fd);
    return ready;
}

int rt_lan_generate_pairing_code(char *out, size_t out_size) {
    if (!out || out_size < 5) return -1;
    unsigned char bytes[4] = {0};
    int fd = open("/dev/urandom", O_RDONLY);
    int got = 0;
    if (fd >= 0) {
        ssize_t n = read(fd, bytes, sizeof(bytes));
        if (n > 0) got = 1;
        close(fd);
    }
    if (!got) {
        uint64_t t = (uint64_t)time(NULL) ^ ((uint64_t)getpid() << 16);
        memcpy(bytes, &t, sizeof(bytes));
    }
    uint32_t v = ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
                 ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
    snprintf(out, out_size, "%04u", (unsigned)(v % 10000u));
    return 0;
}

// ---- HTTP server ----------------------------------------------------------
struct rt_lan_server {
    int listen_fd;
    int port;
    int active_fd;
    int stopping;
    int session_done;
    pthread_t thread;
    pthread_mutex_t lock;
    char *root;
    rt_lan_limits limits;
    rt_lan_manifest manifest;
    int has_manifest;
    char *manifest_json;
    size_t manifest_len;
    char pairing_code[32];
    int failed_pairing_attempts;
    uint64_t session_deadline_ms;
};

static int send_all(int fd, const void *data, size_t len) {
    const char *p = data;
    while (len) {
        ssize_t n = send(fd, p, len, 0);
        if (n < 0) { if (errno == EINTR) continue; return -1; }
        if (n == 0) return -1;
        p += n; len -= (size_t)n;
    }
    return 0;
}

static int send_simple(int fd, int status, const char *reason, const char *body) {
    char head[512];
    size_t blen = body ? strlen(body) : 0;
    int n = snprintf(head, sizeof(head),
                     "HTTP/1.1 %d %s\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
                     status, reason, blen);
    if (n <= 0 || n >= (int)sizeof(head)) return -1;
    if (send_all(fd, head, (size_t)n) < 0) return -1;
    if (body && blen && send_all(fd, body, blen) < 0) return -1;
    return 0;
}

static int hexdigit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int percent_decode(const char *in, char *out, size_t cap) {
    size_t used = 0;
    for (const char *p = in; *p; ++p) {
        char c = *p;
        if (c == '%') {
            int hi = hexdigit(p[1]), lo = p[1] ? hexdigit(p[2]) : -1;
            if (hi < 0 || lo < 0) return -1;
            c = (char)((hi << 4) | lo);
            p += 2;
        }
        if (!c) return -1;
        if (used + 2 > cap) return -1;
        out[used++] = c;
    }
    out[used] = 0;
    return 0;
}

static void append_url_encoded(StrBuf *b, const char *path) {
    static const char hex[] = "0123456789ABCDEF";
    for (const unsigned char *p = (const unsigned char *)path; *p; ++p) {
        unsigned char c = *p;
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == '-' || c == '_' || c == '.' || c == '~' || c == '/') {
            sb_put(b, (const char *)p, 1);
        } else {
            char esc[3] = {'%', hex[c >> 4], hex[c & 15]};
            sb_put(b, esc, 3);
        }
    }
}

static int request_header_value(const char *req, const char *name, char *out, size_t cap) {
    if (!req || !name || !out || !cap) return 0;
    const char *p = strchr(req, '\n');
    if (!p) return 0;
    p++;
    size_t nlen = strlen(name);
    while (*p) {
        const char *eol = strchr(p, '\n');
        const char *end = eol ? eol : p + strlen(p);
        if (end > p && end[-1] == '\r') --end;
        if (end == p) break;
        if ((size_t)(end - p) > nlen && !strncasecmp(p, name, nlen) && p[nlen] == ':') {
            const char *v = p + nlen + 1;
            while (v < end && (*v == ' ' || *v == '\t')) ++v;
            const char *ve = end;
            while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t')) --ve;
            size_t len = (size_t)(ve - v);
            if (len >= cap) len = cap - 1;
            memcpy(out, v, len);
            out[len] = 0;
            return 1;
        }
        if (!eol) break;
        p = eol + 1;
    }
    return 0;
}

static void server_handle(rt_lan_server *s, int fd) {
    uint64_t now = mono_ms();
    uint64_t header_deadline = now + RT_LAN_HEADER_TIMEOUT_MS;
    uint64_t request_deadline = now + RT_LAN_REQUEST_TIMEOUT_MS;
    char req[RT_LAN_MAX_REQUEST + 1];
    size_t used = 0;
    int header_done = 0;
    while (used < RT_LAN_MAX_REQUEST) {
        uint64_t t = mono_ms();
        if (t >= header_deadline) {
            send_simple(fd, 408, "Request Timeout", "request header timeout\n");
            fprintf(stderr, "[lan] request header timeout\n");
            return;
        }
        struct pollfd pfd = {fd, POLLIN, 0};
        int pr = poll(&pfd, 1, (int)(header_deadline - t));
        if (pr < 0) { if (errno == EINTR) continue; return; }
        if (pr == 0) {
            send_simple(fd, 408, "Request Timeout", "request header timeout\n");
            fprintf(stderr, "[lan] request header timeout\n");
            return;
        }
        ssize_t n = recv(fd, req + used, RT_LAN_MAX_REQUEST - used, 0);
        if (n < 0) { if (errno == EINTR) continue; return; }
        if (n == 0) break;
        used += (size_t)n;
        req[used] = 0;
        if (strstr(req, "\r\n\r\n") || strstr(req, "\n\n")) { header_done = 1; break; }
    }
    if (!header_done) {
        send_simple(fd, 400, "Bad Request", "incomplete request\n");
        fprintf(stderr, "[lan] bad request (incomplete)\n");
        return;
    }
    req[used] = 0;
    // Keep req intact (including headers) for the pairing-code check.
    char *line_end = strstr(req, "\r\n");
    if (!line_end) line_end = strchr(req, '\n');
    char method[16], target[RT_LAN_PATH_MAX * 3 + 32], version[16];
    char *sp1 = line_end ? memchr(req, ' ', (size_t)(line_end - req)) : NULL;
    char *sp2 = sp1 ? memchr(sp1 + 1, ' ', (size_t)(line_end - (sp1 + 1))) : NULL;
    if (!line_end || !sp1 || !sp2 || sp1 - req >= (ptrdiff_t)sizeof(method) ||
        sp2 - (sp1 + 1) >= (ptrdiff_t)sizeof(target) ||
        (size_t)(line_end - (sp2 + 1)) >= sizeof(version)) {
        send_simple(fd, 400, "Bad Request", "bad request line\n");
        fprintf(stderr, "[lan] bad request line\n");
        return;
    }
    memcpy(method, req, (size_t)(sp1 - req));
    method[sp1 - req] = 0;
    memcpy(target, sp1 + 1, (size_t)(sp2 - (sp1 + 1)));
    target[sp2 - (sp1 + 1)] = 0;
    memcpy(version, sp2 + 1, (size_t)(line_end - (sp2 + 1)));
    version[line_end - (sp2 + 1)] = 0;
    if (strcmp(method, "GET")) {
        send_simple(fd, 405, "Method Not Allowed", "only GET supported\n");
        fprintf(stderr, "[lan] %s %s -> 405\n", method, target);
        return;
    }
    if (strcmp(version, "HTTP/1.1") && strcmp(version, "HTTP/1.0")) {
        send_simple(fd, 400, "Bad Request", "bad HTTP version\n");
        fprintf(stderr, "[lan] %s %s -> 400\n", method, target);
        return;
    }
    {
        char got_code[64] = "", want_code[64] = "";
        int have = request_header_value(req, "X-Pairing-Code", got_code, sizeof(got_code));
        int rotate = 0;
        pthread_mutex_lock(&s->lock);
        snprintf(want_code, sizeof(want_code), "%s", s->pairing_code);
        if (want_code[0] && have && !strcmp(got_code, want_code)) {
            s->failed_pairing_attempts = 0;
        } else if (want_code[0] && have && got_code[0] &&
                   ++s->failed_pairing_attempts >= RT_LAN_PAIRING_MAX_ATTEMPTS) {
            // Too many wrong codes: switch to a fresh one so a guessed code
            // cannot keep knocking. The host UI picks the rotation up and
            // shows the new code.
            rt_lan_generate_pairing_code(want_code, sizeof(want_code));
            snprintf(s->pairing_code, sizeof(s->pairing_code), "%s", want_code);
            s->failed_pairing_attempts = 0;
            rotate = 1;
        }
        pthread_mutex_unlock(&s->lock);
        if (rotate)
            fprintf(stderr, "[lan] pairing code rotated after %d failed attempts\n",
                    RT_LAN_PAIRING_MAX_ATTEMPTS);
        if (!want_code[0] || !have || strcmp(got_code, want_code) != 0) {
            send_simple(fd, 401, "Unauthorized", "pairing code required\n");
            fprintf(stderr, "[lan] %s %s -> 401 (pairing code)\n", method, target);
            return;
        }
    }
    {
        pthread_mutex_lock(&s->lock);
        int expired = mono_ms() >= s->session_deadline_ms;
        pthread_mutex_unlock(&s->lock);
        if (expired) {
            send_simple(fd, 503, "Service Unavailable", "LAN session expired\n");
            fprintf(stderr, "[lan] %s %s -> 503 (session expired)\n", method, target);
            return;
        }
    }
    if (!strcmp(target, "/v1/info")) {
        char *json = NULL;
        size_t len = 0;
        pthread_mutex_lock(&s->lock);
        if (s->has_manifest && s->manifest_json) {
            len = s->manifest_len;
            json = malloc(len ? len : 1);
            if (json) memcpy(json, s->manifest_json, len);
        }
        pthread_mutex_unlock(&s->lock);
        if (!json) {
            send_simple(fd, 503, "Service Unavailable", "no active session\n");
            fprintf(stderr, "[lan] GET /v1/info -> 503\n");
            return;
        }
        char head[256];
        int n = snprintf(head, sizeof(head),
                         "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
                         len);
        int ok = n > 0 && n < (int)sizeof(head) && send_all(fd, head, (size_t)n) == 0 && send_all(fd, json, len) == 0;
        fprintf(stderr, "[lan] GET /v1/info -> %s (%zu bytes)\n", ok ? "200" : "error", len);
        free(json);
        return;
    }
    if (!strcmp(target, "/v1/done")) {
        // Mark the session done only after the acknowledgement is sent, so
        // the host UI cannot close the server before the client receives it.
        int ok = send_simple(fd, 200, "OK", "done\n") == 0;
        if (ok) {
            pthread_mutex_lock(&s->lock);
            s->session_done = 1;
            pthread_mutex_unlock(&s->lock);
        }
        fprintf(stderr, "[lan] GET /v1/done -> %s\n", ok ? "200 (transfer complete)" : "send failed");
        return;
    }
    static const char prefix[] = "/v1/file/";
    if (!strncmp(target, prefix, sizeof(prefix) - 1)) {
        char decoded[RT_LAN_PATH_MAX];
        if (percent_decode(target + sizeof(prefix) - 1, decoded, sizeof(decoded)) < 0) {
            send_simple(fd, 400, "Bad Request", "bad path encoding\n");
            fprintf(stderr, "[lan] GET %s -> 400 (encoding)\n", target);
            return;
        }
        if (rt_lan_validate_relpath(decoded, NULL, 0) < 0) {
            send_simple(fd, 400, "Bad Request", "invalid path\n");
            fprintf(stderr, "[lan] GET %s -> 400 (path)\n", target);
            return;
        }
        char resolved[PATH_MAX];
        int listed = 0;
        int override_source = 0;
        pthread_mutex_lock(&s->lock);
        if (s->has_manifest) {
            for (size_t i = 0; i < s->manifest.file_count; ++i) {
                if (!strcmp(s->manifest.files[i].path, decoded)) {
                    listed = 1;
                    if (s->manifest.files[i].source[0]) {
                        snprintf(resolved, sizeof(resolved), "%s", s->manifest.files[i].source);
                        override_source = 1;
                    }
                    break;
                }
            }
        }
        pthread_mutex_unlock(&s->lock);
        if (!listed) {
            send_simple(fd, 404, "Not Found", "file not in manifest\n");
            fprintf(stderr, "[lan] GET %s -> 404\n", target);
            return;
        }
        if (override_source) {
            char real[PATH_MAX];
            struct stat ost;
            if (!realpath(resolved, real) || stat(real, &ost) != 0 || !S_ISREG(ost.st_mode)) {
                send_simple(fd, 404, "Not Found", "file unavailable\n");
                fprintf(stderr, "[lan] GET %s -> 404 (source)\n", target);
                return;
            }
            snprintf(resolved, sizeof(resolved), "%s", real);
        } else if (rt_lan_resolve_under_root(s->root, decoded, 0, resolved, sizeof(resolved), NULL, 0) < 0) {
            send_simple(fd, 404, "Not Found", "file unavailable\n");
            fprintf(stderr, "[lan] GET %s -> 404 (resolve)\n", target);
            return;
        }
        int file_fd = open(resolved, O_RDONLY);
        if (file_fd < 0) {
            send_simple(fd, 404, "Not Found", "cannot open file\n");
            fprintf(stderr, "[lan] GET %s -> 404 (open)\n", target);
            return;
        }
        struct stat st;
        if (fstat(file_fd, &st) != 0 || !S_ISREG(st.st_mode)) {
            close(file_fd);
            send_simple(fd, 404, "Not Found", "not a file\n");
            fprintf(stderr, "[lan] GET %s -> 404 (stat)\n", target);
            return;
        }
        uint64_t size = (uint64_t)st.st_size;
        if (size > s->limits.max_file) {
            close(file_fd);
            send_simple(fd, 413, "Payload Too Large", "file too large\n");
            fprintf(stderr, "[lan] GET %s -> 413\n", target);
            return;
        }
        char head[256];
        int n = snprintf(head, sizeof(head),
                         "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: %llu\r\nConnection: close\r\n\r\n",
                         (unsigned long long)size);
        if (n <= 0 || n >= (int)sizeof(head) || send_all(fd, head, (size_t)n) < 0) {
            close(file_fd);
            return;
        }
        uint64_t sent = 0;
        char buf[65536];
        int ok = 1;
        while (sent < size) {
            pthread_mutex_lock(&s->lock);
            int stop = s->stopping || mono_ms() >= s->session_deadline_ms;
            pthread_mutex_unlock(&s->lock);
            if (stop || mono_ms() >= request_deadline) { ok = 0; break; }
            size_t want = sizeof(buf);
            if ((uint64_t)want > size - sent) want = (size_t)(size - sent);
            ssize_t r = read(file_fd, buf, want);
            if (r < 0) { if (errno == EINTR) continue; ok = 0; break; }
            if (r == 0) { ok = 0; break; }
            if (send_all(fd, buf, (size_t)r) < 0) { ok = 0; break; }
            sent += (uint64_t)r;
        }
        close(file_fd);
        fprintf(stderr, "[lan] GET %s -> %s (%llu bytes)\n", target, ok ? "200" : "aborted",
                (unsigned long long)sent);
        return;
    }
    send_simple(fd, 404, "Not Found", "not found\n");
    fprintf(stderr, "[lan] GET %s -> 404\n", target);
}

static void *server_main(void *arg) {
    rt_lan_server *s = arg;
    while (1) {
        pthread_mutex_lock(&s->lock);
        int stop = s->stopping;
        pthread_mutex_unlock(&s->lock);
        if (stop) break;
        struct pollfd pfd = {s->listen_fd, POLLIN, 0};
        int ready = poll(&pfd, 1, 100);
        if (ready <= 0) continue;
        int fd = accept(s->listen_fd, NULL, NULL);
        if (fd < 0) continue;
        set_nosigpipe(fd);
        struct timeval tv = {5, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        pthread_mutex_lock(&s->lock);
        if (s->stopping) {
            pthread_mutex_unlock(&s->lock);
            close(fd);
            break;
        }
        s->active_fd = fd;
        pthread_mutex_unlock(&s->lock);
        server_handle(s, fd);
        pthread_mutex_lock(&s->lock);
        if (s->active_fd == fd) s->active_fd = -1;
        pthread_mutex_unlock(&s->lock);
        close(fd);
    }
    return NULL;
}

int rt_lan_server_start(rt_lan_server **out, const char *bind_ip, int port, const char *root,
                        const rt_lan_limits *limits, char *err, size_t errsize) {
    if (!out || !root) { set_err(err, errsize, "invalid server argument"); return -1; }
    *out = NULL;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { set_err(err, errsize, "socket: %s", strerror(errno)); return -1; }
    set_nosigpipe(fd);
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (!bind_ip || !*bind_ip) {
        set_err(err, errsize, "explicit bind address required");
        close(fd);
        return -1;
    }
    if (inet_pton(AF_INET, bind_ip, &addr.sin_addr) != 1 || addr.sin_addr.s_addr == htonl(INADDR_ANY)) {
        set_err(err, errsize, "invalid bind address: %s", bind_ip);
        close(fd);
        return -1;
    }
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        set_err(err, errsize, "bind port %d failed: %s", port, strerror(errno));
        close(fd);
        return -1;
    }
    if (listen(fd, 8) < 0) {
        set_err(err, errsize, "listen: %s", strerror(errno));
        close(fd);
        return -1;
    }
    socklen_t alen = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &alen) != 0) {
        set_err(err, errsize, "getsockname: %s", strerror(errno));
        close(fd);
        return -1;
    }
    rt_lan_server *s = calloc(1, sizeof(*s));
    if (!s) { set_err(err, errsize, "out of memory"); close(fd); return -1; }
    s->listen_fd = fd;
    s->active_fd = -1;
    s->session_deadline_ms = mono_ms() + RT_LAN_SESSION_TIMEOUT_MS;
    s->port = ntohs(addr.sin_port);
    s->limits = effective_limits(limits);
    char root_real[PATH_MAX];
    if (!realpath(root, root_real)) {
        set_err(err, errsize, "root unavailable: %s", strerror(errno));
        close(fd); free(s); return -1;
    }
    s->root = strdup(root_real);
    if (!s->root) { close(fd); free(s); set_err(err, errsize, "out of memory"); return -1; }
    pthread_mutex_init(&s->lock, NULL);
    if (pthread_create(&s->thread, NULL, server_main, s) != 0) {
        set_err(err, errsize, "pthread_create failed");
        pthread_mutex_destroy(&s->lock);
        close(fd); free(s->root); free(s);
        return -1;
    }
    *out = s;
    return 0;
}

int rt_lan_server_port(const rt_lan_server *server) {
    return server ? server->port : 0;
}

int rt_lan_server_set_pairing_code(rt_lan_server *server, const char *code,
                                   char *err, size_t errsize) {
    if (!server || !code || strlen(code) < 4 || strlen(code) >= sizeof(server->pairing_code)) {
        set_err(err, errsize, "pairing code must be 4-31 characters");
        return -1;
    }
    pthread_mutex_lock(&server->lock);
    snprintf(server->pairing_code, sizeof(server->pairing_code), "%s", code);
    server->failed_pairing_attempts = 0;
    pthread_mutex_unlock(&server->lock);
    return 0;
}

// Current pairing code, for the host UI to display (it rotates after too
// many failed attempts). Returns 0 or -1.
int rt_lan_server_pairing_code(rt_lan_server *server, char *out, size_t out_size) {
    if (!server || !out || !out_size) return -1;
    pthread_mutex_lock(&server->lock);
    snprintf(out, out_size, "%s", server->pairing_code);
    pthread_mutex_unlock(&server->lock);
    return out[0] ? 0 : -1;
}

int rt_lan_server_done(const rt_lan_server *server) {
    if (!server) return 0;
    pthread_mutex_lock((pthread_mutex_t *)&server->lock);
    int done = server->session_done;
    pthread_mutex_unlock((pthread_mutex_t *)&server->lock);
    return done;
}

int rt_lan_server_expired(const rt_lan_server *server) {
    if (!server) return 1;
    pthread_mutex_lock((pthread_mutex_t *)&server->lock);
    int expired = mono_ms() >= server->session_deadline_ms;
    pthread_mutex_unlock((pthread_mutex_t *)&server->lock);
    return expired;
}

int rt_lan_server_set_manifest(rt_lan_server *server, const rt_lan_manifest *manifest,
                               char *err, size_t errsize) {
    if (!server || !manifest) { set_err(err, errsize, "invalid manifest argument"); return -1; }
    char *json = NULL;
    size_t len = 0;
    if (rt_lan_manifest_serialize(manifest, &json, &len) < 0) {
        set_err(err, errsize, "cannot serialize manifest (inconsistent total_bytes)");
        return -1;
    }
    rt_lan_manifest copy;
    if (rt_lan_copy_manifest(&copy, manifest) < 0) {
        free(json);
        set_err(err, errsize, "out of memory");
        return -1;
    }
    pthread_mutex_lock(&server->lock);
    free(server->manifest.files);
    server->manifest = copy;
    server->has_manifest = 1;
    server->session_done = 0;
    free(server->manifest_json);
    server->manifest_json = json;
    server->manifest_len = len;
    server->session_deadline_ms = mono_ms() + RT_LAN_SESSION_TIMEOUT_MS;
    pthread_mutex_unlock(&server->lock);
    return 0;
}

void rt_lan_server_stop(rt_lan_server *server) {
    if (!server) return;
    pthread_mutex_lock(&server->lock);
    server->stopping = 1;
    if (server->active_fd >= 0) shutdown(server->active_fd, SHUT_RDWR);
    pthread_mutex_unlock(&server->lock);
    pthread_join(server->thread, NULL);
    shutdown(server->listen_fd, SHUT_RDWR);
    close(server->listen_fd);
    pthread_mutex_lock(&server->lock);
    free(server->manifest.files);
    free(server->manifest_json);
    free(server->root);
    pthread_mutex_unlock(&server->lock);
    pthread_mutex_destroy(&server->lock);
    free(server);
}

// ---- HTTP client ----------------------------------------------------------
void rt_lan_client_options_default(rt_lan_client_options *options) {
    memset(options, 0, sizeof(*options));
    options->timeout_ms = 5000;
}

typedef struct {
    int fd;
    unsigned char buf[16384];
    size_t start, end;
    int status;
    int has_length;
    uint64_t content_length;
    uint64_t deadline_ms;
} HttpClient;

static int connect_ipv4(const char *host, int port, int timeout_ms, char *err, size_t errsize) {
    if (timeout_ms <= 0) timeout_ms = 5000;
    char portstr[16];
    snprintf(portstr, sizeof(portstr), "%d", port);
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    int gai = getaddrinfo(host, portstr, &hints, &res);
    if (gai != 0) {
        set_err(err, errsize, "host unreachable: %s", gai_strerror(gai));
        return -1;
    }
    int result = -1;
    int last_errno = 0;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) { last_errno = errno; continue; }
        set_nosigpipe(fd);
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc < 0 && errno == EINPROGRESS) {
            struct pollfd pfd = {fd, POLLOUT, 0};
            rc = poll(&pfd, 1, timeout_ms);
            if (rc == 0) {
                set_err(err, errsize, "host unreachable: connection timed out");
                close(fd);
                last_errno = ETIMEDOUT;
                continue;
            }
            int so_error = 0;
            socklen_t slen = sizeof(so_error);
            if (rc < 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_error, &slen) < 0 || so_error) {
                last_errno = rc < 0 ? errno : so_error;
                close(fd);
                continue;
            }
            rc = 0;
        }
        if (rc < 0) {
            last_errno = errno;
            close(fd);
            continue;
        }
        fcntl(fd, F_SETFL, flags);
        struct timeval tv;
        tv.tv_sec = timeout_ms / 1000;
        tv.tv_usec = (timeout_ms % 1000) * 1000;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        result = fd;
        break;
    }
    freeaddrinfo(res);
    if (result < 0) {
        if (last_errno == ETIMEDOUT) set_err(err, errsize, "host unreachable: connection timed out");
        else if (last_errno) set_err(err, errsize, "host unreachable: %s", strerror(last_errno));
        else set_err(err, errsize, "host unreachable");
    }
    return result;
}

static int http_open(const char *host, int port, const char *target, int timeout_ms,
                     uint64_t request_timeout_ms, const char *pairing_code,
                     HttpClient *c, char *err, size_t errsize) {
    memset(c, 0, sizeof(*c));
    c->fd = -1;
    c->deadline_ms = mono_ms() + request_timeout_ms;
    int fd = connect_ipv4(host, port, timeout_ms, err, errsize);
    if (fd < 0) return -1;
    char req[RT_LAN_PATH_MAX * 3 + 384];
    int n = snprintf(req, sizeof(req),
                     "GET %s HTTP/1.1\r\nHost: %s:%d\r\nX-Pairing-Code: %s\r\nConnection: close\r\n\r\n",
                     target, host, port, pairing_code ? pairing_code : "");
    if (n < 0 || n >= (int)sizeof(req) || send_all(fd, req, (size_t)n) < 0) {
        set_err(err, errsize, "failed to send request");
        close(fd);
        return -1;
    }
    size_t used = 0;
    char *head = NULL;
    while (used + 1 < sizeof(c->buf)) {
        if (mono_ms() >= c->deadline_ms) {
            set_err(err, errsize, "request timed out");
            close(fd);
            return -1;
        }
        ssize_t r = recv(fd, c->buf + used, sizeof(c->buf) - 1 - used, 0);
        if (r < 0) {
            if (errno == EINTR) continue;
            set_err(err, errsize, "host unreachable: %s",
                    errno == EAGAIN || errno == EWOULDBLOCK ? "receive timed out" : strerror(errno));
            close(fd);
            return -1;
        }
        if (r == 0) break;
        used += (size_t)r;
        c->buf[used] = 0;
        head = strstr((char *)c->buf, "\r\n\r\n");
        if (head) break;
    }
    if (!head) {
        set_err(err, errsize, "invalid HTTP response (no headers)");
        close(fd);
        return -1;
    }
    size_t header_len = (size_t)(head - (char *)c->buf) + 4;
    char *header = malloc(header_len + 1);
    if (!header) { set_err(err, errsize, "out of memory"); close(fd); return -1; }
    memcpy(header, c->buf, header_len);
    header[header_len] = 0;
    char *line_end = strstr(header, "\r\n");
    if (line_end) *line_end = 0;
    if (strncmp(header, "HTTP/1.", 7) != 0) {
        set_err(err, errsize, "invalid HTTP response");
        free(header); close(fd); return -1;
    }
    char *sp = strchr(header, ' ');
    if (!sp || sscanf(sp + 1, "%d", &c->status) != 1) {
        set_err(err, errsize, "invalid HTTP status line");
        free(header); close(fd); return -1;
    }
    if (line_end) {
        char *p = line_end + 2;
        while (p && *p) {
            char *nl = strstr(p, "\r\n");
            if (nl) *nl = 0;
            if (!*p) break;
            char *colon = strchr(p, ':');
            if (colon) {
                *colon = 0;
                char *val = colon + 1;
                while (*val == ' ' || *val == '\t') ++val;
                if (!strcasecmp(p, "Content-Length")) {
                    char *endp = NULL;
                    unsigned long long cl = strtoull(val, &endp, 10);
                    if (!endp || *endp || endp == val) {
                        set_err(err, errsize, "invalid Content-Length");
                        free(header); close(fd); return -1;
                    }
                    c->content_length = (uint64_t)cl;
                    c->has_length = 1;
                } else if (!strcasecmp(p, "Transfer-Encoding")) {
                    set_err(err, errsize, "unsupported Transfer-Encoding");
                    free(header); close(fd); return -1;
                }
            }
            if (!nl) break;
            p = nl + 2;
        }
    }
    free(header);
    c->start = header_len;
    c->end = used;
    c->fd = fd;
    return 0;
}

static ssize_t http_read_body(HttpClient *c, void *out, size_t cap) {
    if (mono_ms() >= c->deadline_ms) {
        errno = ETIMEDOUT;
        return -1;
    }
    if (c->end > c->start) {
        size_t avail = c->end - c->start;
        if (avail > cap) avail = cap;
        memcpy(out, c->buf + c->start, avail);
        c->start += avail;
        return (ssize_t)avail;
    }
    while (1) {
        ssize_t r = recv(c->fd, out, cap, 0);
        if (r < 0 && errno == EINTR) continue;
        return r;
    }
}

static void http_close(HttpClient *c) {
    if (c->fd >= 0) close(c->fd);
    c->fd = -1;
}

int rt_lan_client_fetch_info(const char *host, int port, const rt_lan_limits *limits,
                             const char *expect_game, const char *expect_mod,
                             rt_lan_manifest *out, const rt_lan_client_options *options,
                             char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    int timeout = options && options->timeout_ms > 0 ? options->timeout_ms : 5000;
    HttpClient c;
    uint64_t req_timeout = (uint64_t)(timeout > 10000 ? timeout * 4 : 40000);
    if (req_timeout > RT_LAN_REQUEST_TIMEOUT_MS) req_timeout = RT_LAN_REQUEST_TIMEOUT_MS;
    if (http_open(host, port, "/v1/info", timeout, req_timeout,
                  options ? options->pairing_code : NULL, &c, err, errsize) < 0) return -1;
    if (c.status != 200) {
        set_err(err, errsize, "server returned HTTP %d", c.status);
        http_close(&c);
        return -1;
    }
    if (!c.has_length) {
        set_err(err, errsize, "manifest has no Content-Length");
        http_close(&c);
        return -1;
    }
    if (c.content_length > RT_LAN_MAX_MANIFEST_BYTES) {
        set_err(err, errsize, "manifest too large (%llu bytes)", (unsigned long long)c.content_length);
        http_close(&c);
        return -1;
    }
    size_t len = (size_t)c.content_length;
    char *body = malloc(len + 1);
    if (!body) { set_err(err, errsize, "out of memory"); http_close(&c); return -1; }
    size_t got = 0;
    while (got < len) {
        ssize_t r = http_read_body(&c, body + got, len - got);
        if (r < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) set_err(err, errsize, "receive timed out");
            else set_err(err, errsize, "transfer interrupted: %s", strerror(errno));
            free(body); http_close(&c); return -1;
        }
        if (r == 0) { set_err(err, errsize, "manifest truncated"); free(body); http_close(&c); return -1; }
        got += (size_t)r;
    }
    body[len] = 0;
    http_close(&c);
    int rc = rt_lan_manifest_parse(body, len, out, limits, err, errsize);
    free(body);
    if (rc < 0) return -1;
    if (expect_game && *expect_game && strcmp(out->game, expect_game)) {
        set_err(err, errsize, "different game: host offers %s, this is %s", out->game, expect_game);
        rt_lan_manifest_free(out);
        return -1;
    }
    if (expect_mod && *expect_mod && strcmp(out->mod, expect_mod)) {
        set_err(err, errsize, "different mod: host offers %s, this is %s", out->mod, expect_mod);
        rt_lan_manifest_free(out);
        return -1;
    }
    return 0;
}

static int ensure_parent_dirs(const char *root, const char *relpath, char *err, size_t errsize) {
    if (rt_lan_validate_relpath(relpath, err, errsize) < 0) return -1;
    char path[PATH_MAX];
    int n = snprintf(path, sizeof(path), "%s/%s", root, relpath);
    if (n < 0 || n >= (int)sizeof(path)) { set_err(err, errsize, "path too long"); return -1; }
    char *last = strrchr(path, '/');
    if (!last) return 0;
    *last = 0;
    size_t root_len = strlen(root);
    for (char *p = path + root_len + 1; *p; ++p) {
        if (*p != '/') continue;
        *p = 0;
        struct stat st;
        if (lstat(path, &st) != 0) {
            if (errno != ENOENT || mkdir(path, 0755) != 0) {
                if (errno != EEXIST) {
                    set_err(err, errsize, "cannot create directory %s: %s", path, strerror(errno));
                    return -1;
                }
            }
        } else if (S_ISLNK(st.st_mode) || !S_ISDIR(st.st_mode)) {
            set_err(err, errsize, "unsafe parent component: %s", path);
            return -1;
        }
        *p = '/';
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (mkdir(path, 0755) != 0 && errno != EEXIST) {
            set_err(err, errsize, "cannot create directory %s: %s", path, strerror(errno));
            return -1;
        }
    } else if (S_ISLNK(st.st_mode) || !S_ISDIR(st.st_mode)) {
        set_err(err, errsize, "unsafe parent component: %s", path);
        return -1;
    }
    return 0;
}

static int mkdir_p_abs(const char *path, char *err, size_t errsize) {
    char tmp[PATH_MAX];
    int n = snprintf(tmp, sizeof(tmp), "%s", path);
    if (n < 0 || n >= (int)sizeof(tmp)) { set_err(err, errsize, "path too long"); return -1; }
    size_t len = strlen(tmp);
    while (len > 1 && tmp[len - 1] == '/') tmp[--len] = 0;
    for (char *p = tmp + 1; *p; ++p) {
        if (*p != '/') continue;
        *p = 0;
        if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
            set_err(err, errsize, "cannot create %s: %s", tmp, strerror(errno));
            return -1;
        }
        *p = '/';
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
        set_err(err, errsize, "cannot create %s: %s", tmp, strerror(errno));
        return -1;
    }
    return 0;
}

static int write_all_fd(int fd, const void *data, size_t len) {
    const char *p = data;
    while (len) {
        ssize_t n = write(fd, p, len);
        if (n < 0) { if (errno == EINTR) continue; return -1; }
        if (n == 0) return -1;
        p += n; len -= (size_t)n;
    }
    return 0;
}

int rt_lan_write_sidecar_text(const char *root, const char *dir, const char *name,
                              const char *suffix, const char *value, char *err, size_t errsize) {
    char d[PATH_MAX], path[PATH_MAX], tmp[PATH_MAX];
    if (snprintf(d, sizeof(d), "%s/%s", root, dir) >= (int)sizeof(d) ||
        snprintf(path, sizeof(path), "%s/%s%s", d, name, suffix) >= (int)sizeof(path) ||
        snprintf(tmp, sizeof(tmp), "%s.lanpart.%ld", path, (long)getpid()) >= (int)sizeof(tmp)) {
        set_err(err, errsize, "metadata path too long");
        return -1;
    }
    if (mkdir_p_abs(d, err, errsize) < 0) return -1;
    FILE *f = fopen(tmp, "wb");
    if (!f) { set_err(err, errsize, "cannot write %s: %s", path, strerror(errno)); return -1; }
    int ok = fprintf(f, "%s\n", value) > 0;
    if (fclose(f) != 0) ok = 0;
    if (!ok || rename(tmp, path) != 0) {
        unlink(tmp);
        set_err(err, errsize, "cannot write metadata %s", path);
        return -1;
    }
    return 0;
}

int rt_lan_read_sidecar_text(const char *root, const char *dir, const char *name,
                             const char *suffix, char *out, size_t out_size) {
    if (!root || !dir || !name || !suffix || !out || !out_size) return 0;
    out[0] = 0;
    char path[PATH_MAX];
    if (snprintf(path, sizeof(path), "%s/%s/%s%s", root, dir, name, suffix) >= (int)sizeof(path)) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    char buf[512];
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    buf[n] = 0;
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ' || buf[n - 1] == '\t'))
        buf[--n] = 0;
    if (!n) return 0;
    snprintf(out, out_size, "%s", buf);
    return 1;
}

void rt_lan_remove_tree(const char *path) {
    if (!path || !*path) return;
    struct stat st;
    if (lstat(path, &st) != 0) return;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (d) {
            struct dirent *ent;
            while ((ent = readdir(d))) {
                if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
                char child[PATH_MAX];
                if (snprintf(child, sizeof(child), "%s/%s", path, ent->d_name) < (int)sizeof(child))
                    rt_lan_remove_tree(child);
            }
            closedir(d);
        }
        rmdir(path);
    } else {
        unlink(path);
    }
}

static int write_download_metadata(const char *root, const rt_lan_manifest *m,
                                   char *err, size_t errsize) {
    if (!root || !m) { set_err(err, errsize, "invalid metadata arguments"); return -1; }
    size_t bsp_count = 0;
    for (size_t i = 0; i < m->file_count; ++i) {
        const char *path = m->files[i].path;
        size_t n = strlen(path);
        if (n > 4 && !strcasecmp(path + n - 4, ".bsp")) ++bsp_count;
    }
    int rc = 0;
    for (size_t i = 0; i < m->file_count; ++i) {
        const char *path = m->files[i].path;
        size_t n = strlen(path);
        if (n <= 4 || strcasecmp(path + n - 4, ".bsp")) continue;
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        size_t stem_len = n - (size_t)(base - path) - 4;
        if (!stem_len || stem_len >= 128) continue;
        char map_name[128];
        memcpy(map_name, base, stem_len);
        map_name[stem_len] = 0;
        if (strchr(map_name, '/') || strchr(map_name, '\\')) continue;
        int primary = (m->map_name[0] && !strcmp(map_name, m->map_name)) ||
                      (!m->map_name[0] && bsp_count == 1);
        if (rt_lan_write_sidecar_text(root, "lan_coop", map_name, ".coop", "1",
                                      rc == 0 ? err : NULL, rc == 0 ? errsize : 0) < 0)
            rc = -1;
        if (primary) {
            const char *pack = m->workshop_id[0] ? m->workshop_id : m->map_pack;
            if (pack && *pack && strcmp(pack, "local") != 0)
                if (rt_lan_write_sidecar_text(root, "lan_packs", map_name, ".pack", pack,
                                              rc == 0 ? err : NULL, rc == 0 ? errsize : 0) < 0)
                    rc = -1;
            if (m->map_title[0])
                if (rt_lan_write_sidecar_text(root, "lan_titles", map_name, ".title", m->map_title,
                                              rc == 0 ? err : NULL, rc == 0 ? errsize : 0) < 0)
                    rc = -1;
        }
    }
    return rc;
}

int rt_lan_client_sync(const char *host, int port, const char *root, const rt_lan_manifest *manifest,
                       const rt_lan_limits *limits, const rt_lan_client_options *options,
                       char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!host || !root || !manifest) { set_err(err, errsize, "invalid sync argument"); return -1; }
    uint64_t session_deadline = mono_ms() + RT_LAN_SESSION_TIMEOUT_MS;
    rt_lan_limits l = effective_limits(limits);
    rt_lan_client_options def;
    if (!options) { rt_lan_client_options_default(&def); options = &def; }
    int timeout = options->timeout_ms > 0 ? options->timeout_ms : 5000;

    char root_real[PATH_MAX];
    if (!realpath(root, root_real)) {
        if (errno == ENOENT) {
            if (mkdir_p_abs(root, err, errsize) < 0) return -1;
            if (!realpath(root, root_real)) {
                set_err(err, errsize, "overlay folder unavailable: %s", strerror(errno));
                return -1;
            }
        } else {
            set_err(err, errsize, "overlay folder unavailable: %s", strerror(errno));
            return -1;
        }
    }
    struct stat root_st;
    if (stat(root_real, &root_st) != 0 || !S_ISDIR(root_st.st_mode)) {
        set_err(err, errsize, "overlay path is not a directory");
        return -1;
    }
    if (manifest->v != RT_LAN_VERSION) { set_err(err, errsize, "unsupported manifest version"); return -1; }

    uint64_t total_size = 0;
    for (size_t i = 0; i < manifest->file_count; ++i) {
        const rt_lan_file *f = &manifest->files[i];
        if (rt_lan_path_allowed(f->path, err, errsize) < 0) return -1;
        if (f->size > l.max_file) { set_err(err, errsize, "file too large: %s", f->path); return -1; }
        if (f->size > l.max_total || total_size > l.max_total - f->size) {
            set_err(err, errsize, "manifest exceeds total size limit");
            return -1;
        }
        total_size += f->size;
    }
    if (manifest->file_count > l.max_files) { set_err(err, errsize, "too many files in manifest"); return -1; }

    unsigned char *skip = calloc(manifest->file_count ? manifest->file_count : 1, 1);
    if (!skip) { set_err(err, errsize, "out of memory"); return -1; }
    uint64_t needed = 0;
    for (size_t i = 0; i < manifest->file_count; ++i) {
        const rt_lan_file *f = &manifest->files[i];
        char dest[PATH_MAX];
        if (rt_lan_resolve_under_root(root_real, f->path, 1, dest, sizeof(dest), err, errsize) < 0) {
            free(skip);
            return -1;
        }
        struct stat st;
        if (lstat(dest, &st) == 0) {
            if (S_ISREG(st.st_mode) && (uint64_t)st.st_size == f->size) {
                char hash[65];
                if (rt_lan_sha256_file(dest, hash, NULL, NULL, 0) == 0 && !strcmp(hash, f->sha256)) {
                    skip[i] = 1;
                    continue;
                }
            }
            set_err(err, errsize, "destination already exists, refusing to replace: %s", f->path);
            free(skip);
            return -1;
        }
        if (needed > UINT64_MAX - f->size) { free(skip); set_err(err, errsize, "total size overflow"); return -1; }
        needed += f->size;
    }

    if (needed > 0) {
        struct statvfs vfs;
        if (statvfs(root_real, &vfs) == 0) {
            uint64_t free_bytes = (uint64_t)vfs.f_bavail * (uint64_t)vfs.f_frsize;
            if (needed > free_bytes) {
                set_err(err, errsize, "disk full: need %llu bytes, %llu available",
                        (unsigned long long)needed, (unsigned long long)free_bytes);
                free(skip);
                return -1;
            }
        }
    }

    // Download into a private staging folder under the mod root. Nothing is
    // moved into the game folders until every file has been verified.
    char staging_parent[PATH_MAX], staging[PATH_MAX];
    if (snprintf(staging_parent, sizeof(staging_parent), "%s/lan_coop", root_real) >= (int)sizeof(staging_parent) ||
        snprintf(staging, sizeof(staging), "%s/.staging-XXXXXX", staging_parent) >= (int)sizeof(staging)) {
        set_err(err, errsize, "staging path too long"); free(skip); return -1;
    }
    if (mkdir_p_abs(staging_parent, err, errsize) < 0) { free(skip); return -1; }
    if (!mkdtemp(staging)) {
        set_err(err, errsize, "cannot create staging folder: %s", strerror(errno));
        free(skip); return -1;
    }

    uint64_t completed = 0;
    int result = 0;
    for (size_t i = 0; i < manifest->file_count; ++i) {
        const rt_lan_file *f = &manifest->files[i];
        if (mono_ms() >= session_deadline) {
            set_err(err, errsize, "transfer session timed out");
            result = -1; break;
        }
        if (options->cancelled && options->cancelled(options->ctx)) {
            set_err(err, errsize, "cancelled");
            result = -2;
            break;
        }
        if (skip[i]) {
            completed += f->size;
            if (options->progress)
                options->progress(options->ctx, f->path, f->size, f->size, completed, total_size, i, manifest->file_count);
            continue;
        }
        if (ensure_parent_dirs(staging, f->path, err, errsize) < 0) { result = -1; break; }
        char sdest[PATH_MAX];
        if (snprintf(sdest, sizeof(sdest), "%s/%s", staging, f->path) >= (int)sizeof(sdest)) {
            set_err(err, errsize, "staging path too long for %s", f->path);
            result = -1; break;
        }
        int out_fd = open(sdest, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644);
        if (out_fd < 0) {
            set_err(err, errsize, "cannot create staged %s: %s", f->path, strerror(errno));
            result = -1; break;
        }
        StrBuf target = {0};
        sb_str(&target, "/v1/file/");
        append_url_encoded(&target, f->path);
        if (target.oom) {
            free(target.data); close(out_fd);
            set_err(err, errsize, "out of memory");
            result = -1; break;
        }
        HttpClient c;
        if (mono_ms() >= session_deadline) {
            free(target.data); close(out_fd);
            set_err(err, errsize, "transfer session timed out");
            result = -1; break;
        }
        if (http_open(host, port, target.data, timeout, RT_LAN_REQUEST_TIMEOUT_MS,
                      options->pairing_code, &c, err, errsize) < 0) {
            free(target.data); close(out_fd);
            result = -1; break;
        }
        free(target.data);
        if (c.status != 200) {
            set_err(err, errsize, "download failed for %s: HTTP %d", f->path, c.status);
            http_close(&c); close(out_fd);
            result = -1; break;
        }
        if (!c.has_length) {
            set_err(err, errsize, "download failed for %s: no Content-Length", f->path);
            http_close(&c); close(out_fd);
            result = -1; break;
        }
        if (c.content_length != f->size) {
            set_err(err, errsize, "size mismatch for %s: manifest %llu, server %llu",
                    f->path, (unsigned long long)f->size, (unsigned long long)c.content_length);
            http_close(&c); close(out_fd);
            result = -1; break;
        }
        uint64_t file_done = 0;
        int file_ok = 1;
        unsigned char buf[65536];
        while (file_done < f->size) {
            if (mono_ms() >= session_deadline) {
                set_err(err, errsize, "transfer session timed out");
                result = -1; file_ok = 0; break;
            }
            if (options->cancelled && options->cancelled(options->ctx)) {
                set_err(err, errsize, "cancelled");
                result = -2; file_ok = 0; break;
            }
            size_t want = sizeof(buf);
            if ((uint64_t)want > f->size - file_done) want = (size_t)(f->size - file_done);
            ssize_t r = http_read_body(&c, buf, want);
            if (r < 0) {
                if (errno == EAGAIN || errno == EWOULDBLOCK) set_err(err, errsize, "download timed out for %s", f->path);
                else set_err(err, errsize, "transfer interrupted for %s: %s", f->path, strerror(errno));
                result = -1; file_ok = 0; break;
            }
            if (r == 0) {
                set_err(err, errsize, "incomplete transfer for %s (%llu of %llu bytes)",
                        f->path, (unsigned long long)file_done, (unsigned long long)f->size);
                result = -1; file_ok = 0; break;
            }
            if (write_all_fd(out_fd, buf, (size_t)r) < 0) {
                set_err(err, errsize, "cannot write %s: %s", f->path, strerror(errno));
                result = -1; file_ok = 0; break;
            }
            file_done += (uint64_t)r;
            if (options->progress)
                options->progress(options->ctx, f->path, file_done, f->size, completed + file_done,
                                  total_size, i, manifest->file_count);
        }
        http_close(&c);
        if (close(out_fd) != 0 && file_ok) {
            set_err(err, errsize, "cannot close %s: %s", f->path, strerror(errno));
            result = -1; file_ok = 0;
        }
        if (!file_ok) break;
        char hash[65];
        uint64_t hash_size = 0;
        char hash_err[128] = "";
        if (rt_lan_sha256_file(sdest, hash, &hash_size, hash_err, sizeof(hash_err)) < 0 || hash_size != f->size) {
            set_err(err, errsize, "verification failed for %s: %s", f->path, hash_err[0] ? hash_err : "size mismatch");
            result = -1; break;
        }
        if (strcmp(hash, f->sha256)) {
            set_err(err, errsize, "hash mismatch for %s", f->path);
            result = -1; break;
        }
        completed += f->size;
    }

    // Everything verified: install the whole set with hard links (atomic
    // no-replace) and roll back newly installed files if any link fails.
    if (result == 0) {
        char **installed = calloc(manifest->file_count ? manifest->file_count : 1, sizeof(*installed));
        size_t installed_count = 0;
        if (!installed) {
            set_err(err, errsize, "out of memory");
            result = -1;
        } else {
            for (size_t i = 0; i < manifest->file_count && result == 0; ++i) {
                if (skip[i]) continue;
                const rt_lan_file *f = &manifest->files[i];
                if (ensure_parent_dirs(root_real, f->path, err, errsize) < 0) { result = -1; break; }
                char dest[PATH_MAX], src[PATH_MAX];
                if (rt_lan_resolve_under_root(root_real, f->path, 1, dest, sizeof(dest), err, errsize) < 0) {
                    result = -1; break;
                }
                if (snprintf(src, sizeof(src), "%s/%s", staging, f->path) >= (int)sizeof(src)) {
                    set_err(err, errsize, "staging path too long for %s", f->path);
                    result = -1; break;
                }
                if (link(src, dest) != 0) {
                    if (errno == EEXIST) set_err(err, errsize, "destination already exists, refusing to replace: %s", f->path);
                    else set_err(err, errsize, "cannot install %s: %s", f->path, strerror(errno));
                    result = -1; break;
                }
                installed[installed_count] = strdup(dest);
                if (!installed[installed_count]) {
                    unlink(dest);
                    set_err(err, errsize, "out of memory");
                    result = -1; break;
                }
                ++installed_count;
            }
            if (result != 0) {
                for (size_t i = 0; i < installed_count; ++i) unlink(installed[i]);
            }
            for (size_t i = 0; i < installed_count; ++i) free(installed[i]);
            free(installed);
        }
    }
    rt_lan_remove_tree(staging);
    free(skip);

    if (result == 0) {
        // Remember downloaded maps as Workshop/local maps with their pack and
        // title so the client can host them later from its own map list.
        char meta_err[256] = "";
        if (write_download_metadata(root_real, manifest, meta_err, sizeof(meta_err)) < 0)
            fprintf(stderr, "[lan] map metadata: %s\n", meta_err);
        rt_paths_invalidate();
        // Completion is only confirmed once the host acknowledges /v1/done.
        result = rt_lan_client_confirm_done(host, port, options ? options->pairing_code : NULL,
                                            timeout, err, errsize);
    }
    return result;
}

int rt_lan_client_confirm_done(const char *host, int port, const char *pairing_code,
                               int timeout_ms, char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    int timeout = timeout_ms > 0 ? timeout_ms : 5000;
    HttpClient done;
    char derr[160] = "";
    if (http_open(host, port, "/v1/done", timeout, RT_LAN_REQUEST_TIMEOUT_MS,
                  pairing_code, &done, derr, sizeof(derr)) < 0) {
        set_err(err, errsize, "host did not confirm completion: %s", derr[0] ? derr : "connection failed");
        return -1;
    }
    int result = 0;
    if (done.status != 200) {
        set_err(err, errsize, "host did not confirm completion: HTTP %d", done.status);
        result = -1;
    } else if (!done.has_length || done.content_length > 64) {
        set_err(err, errsize, "host sent an invalid completion reply");
        result = -1;
    } else {
        size_t want = (size_t)done.content_length, got = 0;
        char ack[65];
        while (got < want) {
            ssize_t r = http_read_body(&done, ack + got, want - got);
            if (r <= 0) { set_err(err, errsize, "host closed before confirming completion"); result = -1; break; }
            got += (size_t)r;
        }
        if (result == 0 && (want != 5 || memcmp(ack, "done\n", 5))) {
            set_err(err, errsize, "unexpected completion acknowledgement");
            result = -1;
        }
    }
    http_close(&done);
    return result;
}
