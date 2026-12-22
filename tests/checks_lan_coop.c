// LAN co-op protocol tests: SHA-256, manifest JSON, path safety, loopback
// HTTP server/client, interrupted/wrong-hash transfers and console queue.
#include "checks.h"
#include "console.h"
#include <arpa/inet.h>
#include <netinet/in.h>
#include "game_profile.h"
#include "lan_coop.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

static void tmp_root(char *out, size_t size) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    snprintf(out, size, "%s/p2lanXXXXXX", tmp);
    assert(mkdtemp(out) != NULL);
}

static void rm_rf(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0) return;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (d) {
            struct dirent *ent;
            while ((ent = readdir(d))) {
                if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
                char child[1024];
                snprintf(child, sizeof(child), "%s/%s", path, ent->d_name);
                rm_rf(child);
            }
            closedir(d);
        }
        rmdir(path);
    } else {
        unlink(path);
    }
}

static void write_file(const char *path, const void *data, size_t len) {
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s", path);
    char *slash = strrchr(dir, '/');
    if (slash) {
        *slash = 0;
        char tmp[1024];
        snprintf(tmp, sizeof(tmp), "%s", dir);
        for (char *p = tmp + 1; *p; ++p) {
            if (*p == '/') {
                *p = 0;
                mkdir(tmp, 0755);
                *p = '/';
            }
        }
        mkdir(tmp, 0755);
    }
    FILE *f = fopen(path, "wb");
    assert(f);
    assert(fwrite(data, 1, len, f) == len);
    assert(fclose(f) == 0);
}

static void fill_pattern(unsigned char *buf, size_t len, unsigned seed) {
    for (size_t i = 0; i < len; ++i) buf[i] = (unsigned char)((i * 73u + seed * 19u + (i >> 8)) & 0xff);
}

RT_CHECK(lan_sha256_and_manifest) {
    char hash[65];
    rt_lan_sha256_bytes("abc", 3, hash);
    assert(!strcmp(hash, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    rt_lan_sha256_bytes("", 0, hash);
    assert(!strcmp(hash, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"));

    char root[1024], path[1200];
    tmp_root(root, sizeof(root));
    snprintf(path, sizeof(path), "%s/maps/mp_coop_test.bsp", root);
    const char *data = "portal two map bytes\n";
    write_file(path, data, strlen(data));

    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest m;
    rt_lan_manifest_init(&m);
    snprintf(m.game, sizeof(m.game), "portal2");
    snprintf(m.mod, sizeof(m.mod), "portal2");
    snprintf(m.host, sizeof(m.host), "Ben & \"Co's\" <Mac> \\ path");
    snprintf(m.state, sizeof(m.state), "hosting");
    snprintf(m.map, sizeof(m.map), "mp_coop_test");
    m.udp_port = 27015;
    char err[256] = "";
    assert(rt_lan_manifest_add_file(&m, "maps/mp_coop_test.bsp", path, &limits, err, sizeof(err)) == 0);
    char *json = NULL;
    size_t json_len = 0;
    assert(rt_lan_manifest_serialize(&m, &json, &json_len) == 0 && json && json_len);
    assert(strstr(json, "Ben & \\\"Co's\\\" <Mac> \\\\ path"));

    rt_lan_manifest parsed;
    assert(rt_lan_manifest_parse(json, json_len, &parsed, &limits, err, sizeof(err)) == 0);
    assert(parsed.v == 1 && parsed.file_count == 1 && parsed.total_bytes == strlen(data));
    assert(!strcmp(parsed.host, m.host) && !strcmp(parsed.map, "mp_coop_test"));
    assert(!strcmp(parsed.files[0].path, "maps/mp_coop_test.bsp") && parsed.files[0].size == strlen(data));
    assert(!strcmp(parsed.files[0].sha256, m.files[0].sha256));
    rt_lan_manifest_free(&parsed);

    // Optional map metadata survives the JSON round trip (used to remember
    // downloaded Workshop maps for later hosting).
    snprintf(m.map_name, sizeof(m.map_name), "mp_coop_test");
    snprintf(m.map_title, sizeof(m.map_title), "Workshop Test Title");
    snprintf(m.map_pack, sizeof(m.map_pack), "1234567890");
    snprintf(m.workshop_id, sizeof(m.workshop_id), "1234567890");
    m.map_builtin = 0;
    free(json);
    json = NULL;
    json_len = 0;
    assert(rt_lan_manifest_serialize(&m, &json, &json_len) == 0);
    assert(rt_lan_manifest_parse(json, json_len, &parsed, &limits, err, sizeof(err)) == 0);
    assert(!strcmp(parsed.map_name, "mp_coop_test") && !strcmp(parsed.map_title, "Workshop Test Title"));
    assert(!strcmp(parsed.map_pack, "1234567890") && !strcmp(parsed.workshop_id, "1234567890"));
    assert(parsed.map_builtin == 0);
    rt_lan_manifest_free(&parsed);
    // Field order is irrelevant: files may precede total_bytes.
    const char *files_first =
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\","
        "\"udp_port\":1,\"files\":[{\"path\":\"a\",\"size\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}],\"total_bytes\":1}";
    assert(rt_lan_manifest_parse(files_first, strlen(files_first), &parsed, &limits, err, sizeof(err)) == 0);
    assert(parsed.file_count == 1 && parsed.total_bytes == 1);
    rt_lan_manifest_free(&parsed);

    // Malformed / unknown / missing / duplicate / bad values.
    const char *bad_docs[] = {
        "{",
        "[]",
        "{\"v\":1}",
        "{\"v\":2,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":0,\"files\":[]}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"weird\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":0,\"files\":[]}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":0,\"files\":[],\"extra\":1}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":0,\"files\":[]} trailing",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":70000,\"total_bytes\":0,\"files\":[]}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":5,\"files\":[]}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":9,\"files\":[{\"path\":\"../x\",\"size\":9,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}]}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":1,\"files\":[{\"path\":\"a\",\"size\":1,\"sha256\":\"zz\"}]}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":2,\"files\":[{\"path\":\"a\",\"size\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"},{\"path\":\"a\",\"size\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}]}",
        "{\"v\":1,\"game\":\"portal2\",\"mod\":\"portal2\",\"host\":\"h\",\"state\":\"hosting\",\"map\":\"m\",\"udp_port\":1,\"total_bytes\":1,\"files\":[{\"path\":\"a\",\"size\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"x\":1}]}",
    };
    for (size_t i = 0; i < sizeof(bad_docs) / sizeof(*bad_docs); ++i) {
        rt_lan_manifest bad;
        assert(rt_lan_manifest_parse(bad_docs[i], strlen(bad_docs[i]), &bad, &limits, err, sizeof(err)) < 0);
    }
    // Limits: oversized file and total.
    rt_lan_limits small = limits;
    small.max_file = 4;
    assert(rt_lan_manifest_parse(json, json_len, &parsed, &small, err, sizeof(err)) < 0);
    small = limits;
    small.max_total = 4;
    assert(rt_lan_manifest_parse(json, json_len, &parsed, &small, err, sizeof(err)) < 0);
    // A file count at the limit is accepted.
    rt_lan_limits tiny = limits;
    tiny.max_file = 1024;
    tiny.max_total = 1024;
    tiny.max_files = 1;
    assert(rt_lan_manifest_parse(json, json_len, &parsed, &tiny, err, sizeof(err)) == 0);
    rt_lan_manifest_free(&parsed);

    free(json);
    rt_lan_manifest_free(&m);
    rm_rf(root);
}

RT_CHECK(lan_path_safety) {
    char err[256] = "";
    assert(rt_lan_validate_relpath("maps/mp_coop_x.bsp", err, sizeof(err)) == 0);
    assert(rt_lan_validate_relpath("materials/a b/c.vmt", err, sizeof(err)) == 0);
    assert(rt_lan_path_allowed("maps/mp_coop_x.bsp", err, sizeof(err)) == 0);
    assert(rt_lan_path_allowed("materials/a b/c.vmt", err, sizeof(err)) == 0);
    assert(rt_lan_path_allowed("cfg/autoexec.cfg", err, sizeof(err)) < 0);
    assert(rt_lan_path_allowed("materials/payload.cfg", err, sizeof(err)) < 0);
    assert(rt_lan_path_allowed("bin/client.dll", err, sizeof(err)) < 0);
    const char *bad[] = {"", "/abs", "../x", "a/../b", "a/./b", "a//b", "a/", "a\\b", "a/\001b"};
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); ++i)
        assert(rt_lan_validate_relpath(bad[i], err, sizeof(err)) < 0);

    char base[1024], root[1100], outside[1100], link[1100], resolved[1100];
    tmp_root(base, sizeof(base));
    snprintf(root, sizeof(root), "%s/root", base);
    snprintf(outside, sizeof(outside), "%s/outside", base);
    mkdir(root, 0755); mkdir(outside, 0755);
    char f[1200];
    snprintf(f, sizeof(f), "%s/secret.txt", outside);
    write_file(f, "secret", 6);
    snprintf(link, sizeof(link), "%s/escape", root);
    assert(symlink(outside, link) == 0);
    assert(rt_lan_resolve_under_root(root, "escape/secret.txt", 0, resolved, sizeof(resolved), err, sizeof(err)) < 0);
    assert(rt_lan_resolve_under_root(root, "escape/secret.txt", 1, resolved, sizeof(resolved), err, sizeof(err)) < 0);
    snprintf(f, sizeof(f), "%s/maps/Foo.bsp", root);
    write_file(f, "map", 3);
    assert(rt_lan_resolve_under_root(root, "maps/Foo.bsp", 0, resolved, sizeof(resolved), err, sizeof(err)) == 0);
    // maps/foo.bsp names the same file as maps/Foo.bsp only on a
    // case-insensitive volume; a case-sensitive one allows creating it.
    int case_insensitive = access(f, F_OK) == 0;
    assert(rt_lan_resolve_under_root(root, "maps/foo.bsp", 0, resolved, sizeof(resolved), err, sizeof(err)) < 0);
    int lower_write = rt_lan_resolve_under_root(root, "maps/foo.bsp", 1, resolved, sizeof(resolved), err, sizeof(err));
    assert(case_insensitive ? lower_write < 0 : lower_write == 0);
    assert(rt_lan_resolve_under_root(root, "maps/New.bsp", 1, resolved, sizeof(resolved), err, sizeof(err)) == 0);
    // Symlink destination rejected even if it points inside.
    snprintf(link, sizeof(link), "%s/maps/link.bsp", root);
    snprintf(f, sizeof(f), "%s/maps/Foo.bsp", root);
    assert(symlink(f, link) == 0);
    assert(rt_lan_resolve_under_root(root, "maps/link.bsp", 1, resolved, sizeof(resolved), err, sizeof(err)) < 0);
    rm_rf(base);
}

typedef struct {
    int progress_calls;
    uint64_t last_total_done, last_total_size;
    int cancel_after;
    int cancel_calls;
} ProgressState;

static void progress_cb(void *ctx, const char *path, uint64_t done, uint64_t size,
                        uint64_t total_done, uint64_t total_size, size_t index, size_t count) {
    ProgressState *st = ctx;
    (void)path; (void)size; (void)index; (void)count;
    ++st->progress_calls;
    st->last_total_done = total_done;
    st->last_total_size = total_size;
    assert(done <= size);
}

static int cancel_cb(void *ctx) {
    ProgressState *st = ctx;
    ++st->cancel_calls;
    return st->cancel_after > 0 && st->cancel_calls >= st->cancel_after;
}

typedef struct {
    int listen_fd;
    int port;
    pthread_t thread;
} RawServer;

static void *raw_server_main(void *arg) {
    RawServer *r = arg;
    int fd = accept(r->listen_fd, NULL, NULL);
    if (fd >= 0) {
        char buf[2048];
        recv(fd, buf, sizeof(buf), 0);
        const char *head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 100\r\nConnection: close\r\n\r\n";
        send(fd, head, strlen(head), 0);
        send(fd, "0123456789", 10, 0);
        close(fd);
    }
    close(r->listen_fd);
    return NULL;
}

static void raw_server_start(RawServer *r) {
    memset(r, 0, sizeof(*r));
    r->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    assert(r->listen_fd >= 0);
    int one = 1;
    setsockopt(r->listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = 0;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(r->listen_fd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    assert(listen(r->listen_fd, 1) == 0);
    socklen_t alen = sizeof(addr);
    assert(getsockname(r->listen_fd, (struct sockaddr *)&addr, &alen) == 0);
    r->port = ntohs(addr.sin_port);
    assert(pthread_create(&r->thread, NULL, raw_server_main, r) == 0);
}

RT_CHECK(lan_server_client_roundtrip) {
    char base[1024], src[1100], dst[1100];
    tmp_root(base, sizeof(base));
    snprintf(src, sizeof(src), "%s/src", base);
    snprintf(dst, sizeof(dst), "%s/dst", base);
    mkdir(src, 0755);
    char p1[1200], p2[1200], p3[1200];
    snprintf(p1, sizeof(p1), "%s/maps/mp_coop_lan.bsp", src);
    snprintf(p2, sizeof(p2), "%s/materials/test/wall.vmt", src);
    snprintf(p3, sizeof(p3), "%s/materials/test/a b#1.vmt", src);
    size_t n1 = 200000;
    unsigned char *data1 = malloc(n1);
    assert(data1);
    fill_pattern(data1, n1, 3);
    write_file(p1, data1, n1);
    const char *vmt = "\"LightmappedGeneric\" { \"$basetexture\" \"test/wall\" }\n";
    write_file(p2, vmt, strlen(vmt));
    const char *odd = "odd filename\n";
    write_file(p3, odd, strlen(odd));

    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest m;
    rt_lan_manifest_init(&m);
    snprintf(m.game, sizeof(m.game), "portal2");
    snprintf(m.mod, sizeof(m.mod), "portal2");
    snprintf(m.host, sizeof(m.host), "Test Mac");
    snprintf(m.state, sizeof(m.state), "hosting");
    snprintf(m.map, sizeof(m.map), "mp_coop_lan");
    snprintf(m.map_name, sizeof(m.map_name), "mp_coop_lan");
    snprintf(m.map_title, sizeof(m.map_title), "LAN Workshop Test");
    snprintf(m.map_pack, sizeof(m.map_pack), "292066663");
    snprintf(m.workshop_id, sizeof(m.workshop_id), "292066663");
    m.udp_port = 27015;
    char err[256] = "";
    assert(rt_lan_manifest_add_file(&m, "maps/mp_coop_lan.bsp", p1, &limits, err, sizeof(err)) == 0);
    assert(rt_lan_manifest_add_file(&m, "materials/test/wall.vmt", p2, &limits, err, sizeof(err)) == 0);
    assert(rt_lan_manifest_add_file(&m, "materials/test/a b#1.vmt", p3, &limits, err, sizeof(err)) == 0);

    rt_lan_server *server = NULL;
    assert(rt_lan_server_start(&server, "127.0.0.1", 0, src, &limits, err, sizeof(err)) == 0);
    int port = rt_lan_server_port(server);
    assert(port > 0);
    assert(rt_lan_server_set_pairing_code(server, "135790", err, sizeof(err)) == 0);
    assert(rt_lan_server_set_manifest(server, &m, err, sizeof(err)) == 0);
    assert(rt_lan_server_done(server) == 0);

    rt_lan_client_options auth;
    rt_lan_client_options_default(&auth);
    snprintf(auth.pairing_code, sizeof(auth.pairing_code), "135790");

    // Five consecutive wrong codes rotate the server to a fresh code: the
    // stale code stops working and only the new one authenticates.
    rt_lan_manifest info;
    char old_code[32] = "";
    assert(rt_lan_server_pairing_code(server, old_code, sizeof(old_code)) == 0);
    rt_lan_client_options wrong;
    rt_lan_client_options_default(&wrong);
    snprintf(wrong.pairing_code, sizeof(wrong.pairing_code), "0000");
    // Empty/missing codes (the Join tab probing hosts before the player types
    // the code) must not count as failed attempts or rotate the code.
    for (int attempt = 0; attempt < RT_LAN_PAIRING_MAX_ATTEMPTS + 2; ++attempt) {
        assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2",
                                        &info, NULL, err, sizeof(err)) < 0);
        assert(strstr(err, "HTTP 401"));
    }
    rt_lan_client_options empty;
    rt_lan_client_options_default(&empty);
    for (int attempt = 0; attempt < RT_LAN_PAIRING_MAX_ATTEMPTS + 2; ++attempt) {
        assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2",
                                        &info, &empty, err, sizeof(err)) < 0);
        assert(strstr(err, "HTTP 401"));
    }
    char after_empty[32] = "";
    assert(rt_lan_server_pairing_code(server, after_empty, sizeof(after_empty)) == 0);
    assert(!strcmp(after_empty, old_code));
    for (int attempt = 0; attempt < RT_LAN_PAIRING_MAX_ATTEMPTS; ++attempt) {
        assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2",
                                        &info, &wrong, err, sizeof(err)) < 0);
        assert(strstr(err, "HTTP 401"));
    }
    char rotated[32] = "";
    assert(rt_lan_server_pairing_code(server, rotated, sizeof(rotated)) == 0);
    assert(strlen(rotated) == 4 && strcmp(rotated, old_code) != 0);
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2",
                                    &info, &auth, err, sizeof(err)) < 0);
    assert(strstr(err, "HTTP 401"));
    snprintf(auth.pairing_code, sizeof(auth.pairing_code), "%s", rotated);
    // A failed attempt against the new code must not immediately rotate it.
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2",
                                    &info, &wrong, err, sizeof(err)) < 0);
    char after_one[32] = "";
    assert(rt_lan_server_pairing_code(server, after_one, sizeof(after_one)) == 0);
    assert(!strcmp(after_one, rotated));

    assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2", &info, NULL, err, sizeof(err)) < 0);
    assert(strstr(err, "HTTP 401"));
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2", &info, &auth, err, sizeof(err)) == 0);
    assert(info.file_count == 3 && info.total_bytes == m.total_bytes);
    assert(!strcmp(info.host, "Test Mac") && !strcmp(info.map, "mp_coop_lan"));
    assert(!strcmp(info.map_name, "mp_coop_lan") && !strcmp(info.map_title, "LAN Workshop Test"));
    assert(!strcmp(info.workshop_id, "292066663") && !strcmp(info.map_pack, "292066663"));
    rt_lan_manifest_free(&info);

    // Wrong game / mod rejected.
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "hl2", "hl2", &info, &auth, err, sizeof(err)) < 0);
    assert(strstr(err, "different game"));
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "hl2", &info, &auth, err, sizeof(err)) < 0);
    // Oversized manifest under a small limit.
    rt_lan_limits tiny = limits;
    tiny.max_total = 100;
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &tiny, "portal2", "portal2", &info, &auth, err, sizeof(err)) < 0);
    rt_lan_limits tiny_file = limits;
    tiny_file.max_file = 100;
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &tiny_file, "portal2", "portal2", &info, &auth, err, sizeof(err)) < 0);

    // Full transfer.
    ProgressState ps = {0};
    rt_lan_client_options opt;
    rt_lan_client_options_default(&opt);
    memcpy(opt.pairing_code, auth.pairing_code, sizeof(opt.pairing_code));
    opt.progress = progress_cb;
    opt.ctx = &ps;
    assert(rt_lan_client_sync("127.0.0.1", port, dst, &m, &limits, &opt, err, sizeof(err)) == 0);
    assert(ps.progress_calls > 0 && ps.last_total_done == m.total_bytes && ps.last_total_size == m.total_bytes);
    assert(rt_lan_server_done(server) == 1);
    char d1[1200], d2[1200], d3[1200];
    snprintf(d1, sizeof(d1), "%s/maps/mp_coop_lan.bsp", dst);
    snprintf(d2, sizeof(d2), "%s/materials/test/wall.vmt", dst);
    snprintf(d3, sizeof(d3), "%s/materials/test/a b#1.vmt", dst);
    char hash[65];
    assert(rt_lan_sha256_file(d1, hash, NULL, NULL, 0) == 0 && !strcmp(hash, m.files[0].sha256));
    // Download metadata sidecars remember the map as a Workshop map.
    char sidecar[1200], sbuf[128] = "";
    snprintf(sidecar, sizeof(sidecar), "%s/lan_packs/mp_coop_lan.pack", dst);
    FILE *sf = fopen(sidecar, "rb");
    assert(sf && fgets(sbuf, sizeof(sbuf), sf) && !strcmp(sbuf, "292066663\n"));
    fclose(sf);
    snprintf(sidecar, sizeof(sidecar), "%s/lan_titles/mp_coop_lan.title", dst);
    sf = fopen(sidecar, "rb");
    assert(sf && fgets(sbuf, sizeof(sbuf), sf) && !strcmp(sbuf, "LAN Workshop Test\n"));
    fclose(sf);
    snprintf(sidecar, sizeof(sidecar), "%s/lan_coop/mp_coop_lan.coop", dst);
    assert(access(sidecar, F_OK) == 0);
    char buf[64] = "";
    FILE *f = fopen(d2, "rb");
    assert(f && fread(buf, 1, sizeof(buf) - 1, f) == strlen(vmt));
    fclose(f);
    assert(!strcmp(buf, vmt));
    // No temporary files left behind.
    DIR *dd = opendir(dst);
    assert(dd);
    struct dirent *ent;
    while ((ent = readdir(dd))) assert(!strstr(ent->d_name, ".lanpart"));
    closedir(dd);

    // Unchanged file is skipped (mtime preserved).
    struct timeval old_times[2] = {{1000000000, 0}, {1000000000, 0}};
    assert(utimes(d1, old_times) == 0);
    struct stat before, after;
    assert(stat(d1, &before) == 0);
    assert(rt_lan_client_sync("127.0.0.1", port, dst, &m, &limits, &auth, err, sizeof(err)) == 0);
    assert(stat(d1, &after) == 0 && before.st_ino == after.st_ino && before.st_mtime == after.st_mtime);

    // Existing local file with different content is never replaced.
    write_file(d2, "corrupt", 7);
    assert(rt_lan_client_sync("127.0.0.1", port, dst, &m, &limits, &auth, err, sizeof(err)) < 0);
    assert(strstr(err, "refusing to replace"));
    assert(rt_lan_sha256_file(d2, hash, NULL, NULL, 0) == 0 && strcmp(hash, m.files[1].sha256));
    unlink(d2);
    assert(rt_lan_client_sync("127.0.0.1", port, dst, &m, &limits, &auth, err, sizeof(err)) == 0);
    assert(rt_lan_sha256_file(d2, hash, NULL, NULL, 0) == 0 && !strcmp(hash, m.files[1].sha256));

    // Cancel mid-sync returns -2 and installs no files from the partial set.
    char dst_cancel[1100];
    snprintf(dst_cancel, sizeof(dst_cancel), "%s/dst_cancel", base);
    ProgressState cancel_state = {0};
    cancel_state.cancel_after = 1;
    opt.cancelled = cancel_cb;
    opt.ctx = &cancel_state;
    assert(rt_lan_client_sync("127.0.0.1", port, dst_cancel, &m, &limits, &opt, err, sizeof(err)) == -2);
    char cancel_file[1200];
    snprintf(cancel_file, sizeof(cancel_file), "%s/maps/mp_coop_lan.bsp", dst_cancel);
    struct stat cancel_st;
    assert(lstat(cancel_file, &cancel_st) != 0);
    opt.cancelled = NULL;
    opt.ctx = &ps;
    opt.progress = progress_cb;
    assert(rt_lan_client_sync("127.0.0.1", port, dst_cancel, &m, &limits, &opt, err, sizeof(err)) == 0);

    // File in client manifest but absent on the server -> HTTP 404.
    rt_lan_manifest m_missing;
    assert(rt_lan_copy_manifest(&m_missing, &m) == 0);
    char extra[1200];
    snprintf(extra, sizeof(extra), "%s/maps/missing.bsp", src);
    write_file(extra, "x", 1);
    assert(rt_lan_manifest_add_file(&m_missing, "maps/missing.bsp", extra, &limits, err, sizeof(err)) == 0);
    char dst_missing[1100];
    snprintf(dst_missing, sizeof(dst_missing), "%s/dst_missing", base);
    assert(rt_lan_client_sync("127.0.0.1", port, dst_missing, &m_missing, &limits, &auth, err, sizeof(err)) < 0);
    assert(strstr(err, "HTTP 404"));
    rt_lan_manifest_free(&m_missing);

    // Wrong hash on the wire (server file modified after manifest was built).
    unsigned char *tampered = malloc(n1);
    assert(tampered);
    fill_pattern(tampered, n1, 4);
    write_file(p1, tampered, n1);
    char dst_hash[1100];
    snprintf(dst_hash, sizeof(dst_hash), "%s/dst_hash", base);
    assert(rt_lan_client_sync("127.0.0.1", port, dst_hash, &m, &limits, &auth, err, sizeof(err)) < 0);
    assert(strstr(err, "hash mismatch"));
    char absent[1200];
    snprintf(absent, sizeof(absent), "%s/maps/mp_coop_lan.bsp", dst_hash);
    struct stat absent_st;
    assert(lstat(absent, &absent_st) != 0);

    // Smaller file on the wire -> size mismatch.
    write_file(p1, tampered, 100);
    char dst_size[1100];
    snprintf(dst_size, sizeof(dst_size), "%s/dst_size", base);
    assert(rt_lan_client_sync("127.0.0.1", port, dst_size, &m, &limits, &auth, err, sizeof(err)) < 0);
    assert(strstr(err, "size mismatch"));

    // Interrupted transfer from a raw server (declares 100 bytes, sends 10).
    RawServer raw;
    raw_server_start(&raw);
    char raw_file[1200];
    snprintf(raw_file, sizeof(raw_file), "%s/raw.bin", base);
    unsigned char hundred[100];
    fill_pattern(hundred, 100, 9);
    write_file(raw_file, hundred, 100);
    rt_lan_manifest raw_m;
    rt_lan_manifest_init(&raw_m);
    snprintf(raw_m.game, sizeof(raw_m.game), "portal2");
    snprintf(raw_m.mod, sizeof(raw_m.mod), "portal2");
    snprintf(raw_m.state, sizeof(raw_m.state), "hosting");
    assert(rt_lan_manifest_add_file(&raw_m, "maps/raw.bsp", raw_file, &limits, err, sizeof(err)) == 0);
    char dst_raw[1100];
    snprintf(dst_raw, sizeof(dst_raw), "%s/dst_raw", base);
    assert(rt_lan_client_sync("127.0.0.1", raw.port, dst_raw, &raw_m, &limits, NULL, err, sizeof(err)) < 0);
    assert(strstr(err, "incomplete"));
    pthread_join(raw.thread, NULL);
    rt_lan_manifest_free(&raw_m);

    rt_lan_server_stop(server);
    // Server is gone after stop.
    assert(rt_lan_client_fetch_info("127.0.0.1", port, &limits, "portal2", "portal2", &info, &opt, err, sizeof(err)) < 0);

    free(data1);
    free(tampered);
    rt_lan_manifest_free(&m);
    rm_rf(base);
}

RT_CHECK(lan_console_queue) {
    rt_console_reset();
    assert(rt_console_pending() == 0);
    assert(rt_console_queue_command("sv_lan", "1") == 1);
    assert(rt_console_queue_command("map", "mp_coop_test") == 1);
    assert(rt_console_queue_command("disconnect", NULL) == 1);
    assert(rt_console_queue_command("", "x") == 0);
    assert(rt_console_queue_command("bad\nname", "x") == 0);
    assert(rt_console_queue_command("say", "line\nbreak") == 0);
    assert(rt_console_pending() == 3);
    char longarg[600];
    memset(longarg, 'x', sizeof(longarg) - 1);
    longarg[sizeof(longarg) - 1] = 0;
    assert(rt_console_queue_command("say", longarg) == 0);
    for (int i = 0; i < 61; ++i) assert(rt_console_queue_command("say", "ok") == 1);
    assert(rt_console_pending() == 64);
    assert(rt_console_queue_command("say", "overflow") == 0);
    CPU c;
    rt_cpu_reset(&c);
    assert(rt_console_drain(&c, 2) == 0); // no libvstdlib in unit test, but lines are consumed
    assert(rt_console_pending() == 62);
    rt_console_drain(&c, 1000);
    assert(rt_console_pending() == 0);
    rt_console_clear();

    const rt_game_profile *p2 = rt_game_profile_named("portal2");
    assert(!strcmp(p2->mod, "portal2") && !strcmp(p2->app_id, "620"));
    assert(!strcmp(p2->cvar_interface, "VEngineCvar007") && p2->find_command_base == 13);
    rt_game_profile_set_current("hl2");
    assert(!strcmp(rt_game_profile_current()->name, "hl2"));
    assert(!strcmp(rt_game_profile_named("portal1")->mod, "portal"));
    rt_game_profile_set_current("portal2");
    assert(!strcmp(p2->app_name, "Portal 2 Natif"));
    assert(rt_game_profile_named("unknown") == NULL);
    assert(rt_game_profile_named(NULL) == NULL);
    rt_game_profile_set_current("portalstoriesmel");
    assert(rt_game_profile_current() == NULL);
    rt_game_profile_set_current("portal2");
    assert(rt_game_profile_current() == p2);
}
