// LAN co-op transfer protocol: manifest generation/parsing, SHA-256, path
// validation, and an HTTP/1.1 server/client used by the Mac host panel and
// the iPad join panel. Host sockets and host files only; never touches guest
// memory and is safe on background threads.
#pragma once
#include <stdint.h>
#include <stddef.h>

#define RT_LAN_VERSION 1
#define RT_LAN_PATH_MAX 512
#define RT_LAN_MAX_FILES 4096
#define RT_LAN_MAX_MANIFEST_BYTES (4u * 1024u * 1024u)
#define RT_LAN_MAX_REQUEST 8192
#define RT_LAN_UDP_PORT_DEFAULT 27015
// Consecutive wrong pairing codes accepted before the server rotates to a
// freshly generated one.
#define RT_LAN_PAIRING_MAX_ATTEMPTS 5
#define RT_LAN_HTTP_PORT_DEFAULT 27016
#define RT_LAN_DEFAULT_MAX_FILE (1024ull * 1024ull * 1024ull)
#define RT_LAN_DEFAULT_MAX_TOTAL (4ull * 1024ull * 1024ull * 1024ull)

// Received LAN map packs live in per-manifest subdirectories under
// <mod_root>/lan_coop/received/<pack-id>; ephemeral host-staged external
// Workshop files live under <mod_root>/lan_coop/sessions/<pack-id>.
// runtime/paths.c exposes only the active session's directory during LAN play.
#define RT_LAN_OVERLAY_DIR "lan_coop/received"
#define RT_LAN_SESSIONS_DIR "lan_coop/sessions"
int rt_lan_overlay_root(const char *mod_root, char *out, size_t out_size);

typedef struct {
    uint64_t max_file;
    uint64_t max_total;
    size_t max_files;
} rt_lan_limits;

void rt_lan_default_limits(rt_lan_limits *limits);

typedef struct {
    char path[RT_LAN_PATH_MAX];   // relative to the mod root, '/' separators
    uint64_t size;
    char sha256[65];              // lowercase hex
    char source[RT_LAN_PATH_MAX]; // host-only override for files outside root (not serialized)
} rt_lan_file;

typedef struct {
    int v;
    char game[32];
    char mod[32];
    char host[128];
    char state[16];               // "idle" or "hosting"
    char map[128];                // display map name when hosting (may be empty when idle)
    // Optional metadata for the primary map (also used by clients to remember
    // a downloaded map as a Workshop/local map that can be hosted later).
    char map_name[128];           // engine map name (basename without .bsp)
    char map_title[256];          // Workshop/display title
    char map_pack[128];           // Workshop folder/handle or "local"
    char workshop_id[32];         // Steam Workshop publishedfileid when known
    int map_builtin;              // 1 for a built-in VPK co-op map
    int udp_port;
    uint64_t total_bytes;
    size_t file_count;
    rt_lan_file *files;
} rt_lan_manifest;

void rt_lan_manifest_init(rt_lan_manifest *m);
void rt_lan_manifest_free(rt_lan_manifest *m);
int rt_lan_copy_manifest(rt_lan_manifest *dst, const rt_lan_manifest *src);
// Deterministic 16-hex-char identifier derived from the manifest's sorted
// (path, sha256) entries so each host/version gets an isolated overlay folder.
int rt_lan_manifest_id(const rt_lan_manifest *m, char out[17]);
int rt_lan_received_pack_root(const char *mod_root, const rt_lan_manifest *m, char *out, size_t out_size);
int rt_lan_session_stage_root(const char *mod_root, const rt_lan_manifest *m, char *out, size_t out_size);
void rt_lan_remove_tree(const char *path);

// Hashing / manifest building.
void rt_lan_sha256_bytes(const void *data, size_t len, char out_hex[65]);
int rt_lan_sha256_file(const char *path, char out_hex[65], uint64_t *size_out, char *err, size_t errsize);
// Adds a file (hashed from source_path); relpath is the manifest destination.
// Rejects oversized files, duplicate paths (case-insensitive) and totals over limit.
int rt_lan_manifest_add_file(rt_lan_manifest *m, const char *relpath, const char *source_path,
                             const rt_lan_limits *limits, char *err, size_t errsize);

int rt_lan_manifest_serialize(const rt_lan_manifest *m, char **out, size_t *out_len);
int rt_lan_manifest_parse(const char *json, size_t len, rt_lan_manifest *out,
                          const rt_lan_limits *limits, char *err, size_t errsize);

// Path safety.
int rt_lan_validate_relpath(const char *relpath, char *err, size_t errsize);
// Restrict received/staged files to asset types maps actually need.
int rt_lan_path_allowed(const char *relpath, char *err, size_t errsize);
// Validate relpath and resolve it under root. for_write rejects symlink
// components and allows missing tail components; for_read requires an existing
// file whose realpath stays under root. Exact case of existing components is
// required (rejects case variants even on case-insensitive volumes).
int rt_lan_resolve_under_root(const char *root, const char *relpath, int for_write,
                              char *resolved, size_t resolved_size, char *err, size_t errsize);

// Local LAN IPv4 address (prefers en0/private ranges); 0 on success.
int rt_lan_local_ip(char *out, size_t size);
// Score an IPv4 address in host byte order (private > other > link-local > loopback/0).
// If ifname is non-NULL, prefers en* and en0 interfaces. Returns -1 for invalid/loopback.
int rt_lan_ipv4_score(const char *ifname, uint32_t host_order_ip);
// Source A2S_INFO UDP probe with challenge retry; returns 1 when the host answers.
int rt_lan_host_udp_ready(const char *host, int port);
// Generate a numeric pairing code (at least 6 digits) for LAN sessions.
int rt_lan_generate_pairing_code(char *out, size_t out_size);
// Atomic sidecar text file I/O under <root>/<dir>/<name><suffix>.
int rt_lan_write_sidecar_text(const char *root, const char *dir, const char *name,
                              const char *suffix, const char *value, char *err, size_t errsize);
int rt_lan_read_sidecar_text(const char *root, const char *dir, const char *name,
                             const char *suffix, char *out, size_t out_size);

// ---- Server ---------------------------------------------------------------
typedef struct rt_lan_server rt_lan_server;

// Bind to bind_ip (NULL/"" = 0.0.0.0); port 0 picks an ephemeral port.
int rt_lan_server_start(rt_lan_server **out, const char *bind_ip, int port, const char *root,
                        const rt_lan_limits *limits, char *err, size_t errsize);
int rt_lan_server_port(const rt_lan_server *server);
// Require this pairing code on every HTTP request (info/file/done). The
// server rejects all requests until a non-empty code is set.
int rt_lan_server_set_pairing_code(rt_lan_server *server, const char *code,
                                   char *err, size_t errsize);
// After RT_LAN_PAIRING_MAX_ATTEMPTS consecutive wrong codes the server
// rotates to a freshly generated one; the host UI re-reads the current code
// with this to keep displaying it.
int rt_lan_server_pairing_code(rt_lan_server *server, char *out, size_t out_size);
// Replace the active session manifest served by /v1/info and /v1/file/.
int rt_lan_server_set_manifest(rt_lan_server *server, const rt_lan_manifest *manifest,
                               char *err, size_t errsize);
// 1 once a client finished syncing (GET /v1/done); the host UI can then stop
// the HTTP server while keeping the game server running.
int rt_lan_server_done(const rt_lan_server *server);
// 1 once the server's overall sharing-session deadline has passed.
int rt_lan_server_expired(const rt_lan_server *server);
// Stop listening, close active connections and join the server thread.
void rt_lan_server_stop(rt_lan_server *server);

// ---- Client ---------------------------------------------------------------
typedef void (*rt_lan_progress_fn)(void *ctx, const char *path, uint64_t file_done, uint64_t file_size,
                                  uint64_t total_done, uint64_t total_size, size_t file_index, size_t file_count);
typedef int (*rt_lan_cancel_fn)(void *ctx);

typedef struct {
    int timeout_ms;             // per connect/read operation; 0 = 5000
    char pairing_code[32];      // must match rt_lan_server_set_pairing_code
    rt_lan_progress_fn progress;
    rt_lan_cancel_fn cancelled; // return non-zero to abort with -2
    void *ctx;
} rt_lan_client_options;

void rt_lan_client_options_default(rt_lan_client_options *options);

// GET /v1/info, parse and check version/game/mod and limits. Returns 0 or -1.
int rt_lan_client_fetch_info(const char *host, int port, const rt_lan_limits *limits,
                             const char *expect_game, const char *expect_mod,
                             rt_lan_manifest *out, const rt_lan_client_options *options,
                             char *err, size_t errsize);

// Confirm a zero-file/built-in session by requesting GET /v1/done with the
// pairing code; the host starts the map when this succeeds. Returns 0 or -1.
int rt_lan_client_confirm_done(const char *host, int port, const char *pairing_code,
                               int timeout_ms, char *err, size_t errsize);

// Compare manifest with files under root, download missing/changed files to a
// temporary sibling, verify size+SHA-256 and rename into place. Returns 0 on
// success, -1 on error and -2 when cancelled.
int rt_lan_client_sync(const char *host, int port, const char *root, const rt_lan_manifest *manifest,
                       const rt_lan_limits *limits, const rt_lan_client_options *options,
                       char *err, size_t errsize);
