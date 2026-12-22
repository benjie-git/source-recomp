// Map library tests: co-op filter, hidden non-coop maps, pack grouping,
// filename collisions, imports, and manifest generation (including loose
// assets served from an external Workshop item).
#include "checks.h"
#include "lan_library.h"
#include <dirent.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static void tmp_root(char *out, size_t size) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    snprintf(out, size, "%s/p2libXXXXXX", tmp);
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
            if (*p == '/') { *p = 0; mkdir(tmp, 0755); *p = '/'; }
        }
        mkdir(tmp, 0755);
    }
    FILE *f = fopen(path, "wb");
    assert(f);
    assert(fwrite(data, 1, len, f) == len);
    assert(fclose(f) == 0);
}

static void write_bsp(const char *path, const char *entities) {
    unsigned char header[1032] = {0};
    memcpy(header, "VBSP", 4);
    uint32_t version = 20, offset = sizeof(header), length = (uint32_t)strlen(entities);
    memcpy(header + 4, &version, 4);
    memcpy(header + 8, &offset, 4);
    memcpy(header + 12, &length, 4);
    size_t total = sizeof(header) + length;
    unsigned char *buf = malloc(total);
    assert(buf);
    memcpy(buf, header, sizeof(header));
    memcpy(buf + sizeof(header), entities, length);
    write_file(path, buf, total);
    free(buf);
}

static void write_fake_vpk(const char *path, const char *const *map_names, size_t map_count) {
    unsigned char tree[4096];
    size_t used = 0;
    memcpy(tree + used, "bsp", 4); used += 4;
    memcpy(tree + used, "maps", 5); used += 5;
    for (size_t i = 0; i < map_count; ++i) {
        size_t n = strlen(map_names[i]) + 1;
        assert(used + n + 18 < sizeof(tree));
        memcpy(tree + used, map_names[i], n); used += n;
        unsigned char *e = tree + used;
        memset(e, 0, 18);
        e[4] = 0; e[5] = 0;             // preload bytes
        e[6] = 0xff; e[7] = 0x7f;       // inline data
        e[16] = 0xff; e[17] = 0xff;     // terminator
        used += 18;
    }
    tree[used++] = 0;   // end of file names
    tree[used++] = 0;   // end of paths
    tree[used++] = 0;   // end of extensions
    unsigned char header[12];
    uint32_t sig = 0x55aa1234u, version = 1, tree_size = (uint32_t)used;
    memcpy(header, &sig, 4);
    memcpy(header + 4, &version, 4);
    memcpy(header + 8, &tree_size, 4);
    unsigned char *buf = malloc(sizeof(header) + used);
    assert(buf);
    memcpy(buf, header, sizeof(header));
    memcpy(buf + sizeof(header), tree, used);
    write_file(path, buf, sizeof(header) + used);
    free(buf);
}

static const rt_lan_map *find_map(const rt_lan_library *lib, const char *rel) {
    for (size_t i = 0; i < lib->count; ++i)
        if (!strcmp(lib->maps[i].rel_path, rel)) return &lib->maps[i];
    return NULL;
}

static int manifest_has(const rt_lan_manifest *m, const char *path) {
    for (size_t i = 0; i < m->file_count; ++i)
        if (!strcmp(m->files[i].path, path)) return 1;
    return 0;
}

RT_CHECK(lan_library_scan_and_manifest) {
    char base[1024], mod_root[1100], workshop[1100];
    tmp_root(base, sizeof(base));
    snprintf(mod_root, sizeof(mod_root), "%s/userdata/portal2", base);
    snprintf(workshop, sizeof(workshop), "%s/workshop", base);
    char p[1200];
    const char *bsp = "BSPDATA";
    snprintf(p, sizeof(p), "%s/maps/mp_coop_a.bsp", mod_root); write_file(p, bsp, 8);
    snprintf(p, sizeof(p), "%s/maps/mp_coop_b.bsp", mod_root); write_file(p, bsp, 8);
    snprintf(p, sizeof(p), "%s/maps/custom_single.bsp", mod_root); write_file(p, bsp, 8);
    snprintf(p, sizeof(p), "%s/maps/workshop/111/mp_coop_cache.bsp", mod_root); write_file(p, bsp, 8);
    snprintf(p, sizeof(p), "%s/materials/x.vmt", mod_root); write_file(p, "x", 1);
    snprintf(p, sizeof(p), "%s/models/test.mdl", mod_root); write_file(p, "mdl", 3);
    snprintf(p, sizeof(p), "%s/lan_packs/mp_coop_a.pack", mod_root); write_file(p, "Campaign X\n", 11);
    snprintf(p, sizeof(p), "%s/lan_packs/mp_coop_b.pack", mod_root); write_file(p, "Campaign X\n", 11);
    // Workshop item 222 with loose assets.
    snprintf(p, sizeof(p), "%s/222/maps/mp_coop_steam.bsp", workshop); write_file(p, bsp, 8);
    snprintf(p, sizeof(p), "%s/222/materials/steam.vmt", workshop); write_file(p, "steam", 5);
    // Item 333 collides by filename with local map and with item 222's steam map.
    snprintf(p, sizeof(p), "%s/333/maps/mp_coop_a.bsp", workshop); write_file(p, "other", 5);
    snprintf(p, sizeof(p), "%s/333/maps/mp_coop_steam.bsp", workshop); write_file(p, "other", 5);
    // Item 444 uses the flat Workshop layout: <item>/<map>.bsp + loose assets.
    snprintf(p, sizeof(p), "%s/444/mp_coop_flat.bsp", workshop); write_file(p, bsp, 8);
    snprintf(p, sizeof(p), "%s/444/materials/flat.vmt", workshop); write_file(p, "flat", 4);
    // Item 555 is a co-op map with no mp_coop_ filename prefix; only its
    // info_coop_spawn entity identifies it.
    snprintf(p, sizeof(p), "%s/555/favorite_coop.bsp", workshop);
    write_bsp(p, "{\n\"classname\" \"worldspawn\"\n}\n{\n\"classname\" \"info_coop_spawn\"\n}\n");
    snprintf(p, sizeof(p), "%s/555/materials/favorite.vmt", workshop); write_file(p, "fav", 3);
    // Numeric Workshop filename: use the worldspawn title as a display name.
    snprintf(p, sizeof(p), "%s/666/123456789.bsp", workshop);
    write_bsp(p, "{\n\"classname\" \"worldspawn\"\n\"message\" \"My Co-op Map\"\n}\n{\n\"classname\" \"info_coop_spawn\"\n}\n");

    rt_lan_library lib;
    rt_lan_scan_options opt = { .mod_root = mod_root, .workshop_root = workshop, .show_all = 0 };
    char err[256] = "";
    assert(rt_lan_library_scan(&lib, &opt, err, sizeof(err)) == 0);
    assert(lib.count == 7);
    const rt_lan_map *a = find_map(&lib, "maps/mp_coop_a.bsp");
    const rt_lan_map *b = find_map(&lib, "maps/mp_coop_b.bsp");
    const rt_lan_map *cache = find_map(&lib, "maps/mp_coop_cache.bsp");
    const rt_lan_map *steam = find_map(&lib, "maps/mp_coop_steam.bsp");
    const rt_lan_map *flat = find_map(&lib, "maps/mp_coop_flat.bsp");
    const rt_lan_map *favorite = find_map(&lib, "maps/favorite_coop.bsp");
    const rt_lan_map *numeric = find_map(&lib, "maps/123456789.bsp");
    assert(a && b && cache && steam && flat && favorite && numeric);
    assert(favorite->co_op && favorite->source == RT_LAN_MAP_STEAM_WORKSHOP && !strcmp(favorite->pack, "555"));
    assert(numeric->co_op && !strcmp(numeric->title, "My Co-op Map"));
    assert(flat->source == RT_LAN_MAP_STEAM_WORKSHOP && !strcmp(flat->pack, "444"));
    assert(!strcmp(a->name, "mp_coop_a") && a->co_op && !strcmp(a->pack, "Campaign X"));
    assert(!strcmp(b->name, "mp_coop_b") && b->co_op && !strcmp(b->pack, "Campaign X"));
    assert(cache->source == RT_LAN_MAP_WORKSHOP_CACHE && !strcmp(cache->pack, "111"));
    assert(steam->source == RT_LAN_MAP_STEAM_WORKSHOP && !strcmp(steam->pack, "222"));
    assert(steam->size == 8);
    // Non-coop hidden by default; workshop collisions kept the higher priority copies.
    assert(!find_map(&lib, "maps/custom_single.bsp"));
    assert(find_map(&lib, "maps/mp_coop_a.bsp")->source == RT_LAN_MAP_LOCAL);

    rt_lan_library lib_all;
    opt.show_all = 1;
    assert(rt_lan_library_scan(&lib_all, &opt, err, sizeof(err)) == 0);
    const rt_lan_map *single = find_map(&lib_all, "maps/custom_single.bsp");
    assert(single && !single->co_op);
    assert(find_map(&lib_all, "maps/favorite_coop.bsp")->co_op);
    assert(lib_all.count == 8);
    rt_lan_library_free(&lib_all);

    // Steam workshop collision: only item 222's copy exists.
    assert(!strcmp(steam->pack, "222") && steam->size == 8);

    // Build manifest for local map a + external steam maps (both layouts): includes BSPs and loose assets.
    rt_lan_map selected[3];
    selected[0] = *a;
    selected[1] = *steam;
    selected[2] = *flat;
    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest m;
    assert(rt_lan_library_build_manifest(&lib, selected, 3, "Test Mac", "hosting", "mp_coop_a",
                                         27015, &limits, &m, err, sizeof(err)) == 0);
    assert(!strcmp(m.game, "portal2") && !strcmp(m.mod, "portal2") && m.udp_port == 27015);
    assert(manifest_has(&m, "maps/mp_coop_a.bsp"));
    assert(manifest_has(&m, "materials/x.vmt"));
    assert(manifest_has(&m, "models/test.mdl"));
    assert(manifest_has(&m, "maps/mp_coop_steam.bsp"));
    assert(manifest_has(&m, "materials/steam.vmt"));
    assert(manifest_has(&m, "maps/mp_coop_flat.bsp"));
    assert(manifest_has(&m, "materials/flat.vmt"));
    assert(m.file_count == 7);

    // The host stages external Workshop map/assets into its overlay so the
    // engine can load maps/<name>.bsp by name.
    char host_stage[1100];
    snprintf(host_stage, sizeof(host_stage), "%s/host-overlay", base);
    assert(rt_lan_library_stage_manifest(host_stage, &m, err, sizeof(err)) == 0);
    char staged[1200], sbuf[16] = "";
    FILE *sf;
    snprintf(staged, sizeof(staged), "%s/maps/mp_coop_steam.bsp", host_stage);
    sf = fopen(staged, "rb");
    assert(sf && fread(sbuf, 1, 8, sf) == 8 && !memcmp(sbuf, "BSPDATA", 8));
    fclose(sf);
    snprintf(staged, sizeof(staged), "%s/materials/steam.vmt", host_stage);
    sf = fopen(staged, "rb");
    assert(sf && fread(sbuf, 1, 5, sf) == 5 && !memcmp(sbuf, "steam", 5));
    fclose(sf);
    snprintf(staged, sizeof(staged), "%s/maps/mp_coop_flat.bsp", host_stage);
    sf = fopen(staged, "rb");
    assert(sf && fread(sbuf, 1, 8, sf) == 8 && !memcmp(sbuf, "BSPDATA", 8));
    fclose(sf);
    // Local files already at the source path are not needlessly duplicated.
    snprintf(staged, sizeof(staged), "%s/maps/mp_coop_a.bsp", host_stage);
    sf = fopen(staged, "rb");
    assert(sf && fread(sbuf, 1, 8, sf) == 8 && !memcmp(sbuf, "BSPDATA", 8));
    fclose(sf);

    // Serve the manifest rooted at mod_root; steam BSP/assets come from source override.
    rt_lan_server *server = NULL;
    assert(rt_lan_server_start(&server, "127.0.0.1", 0, mod_root, &limits, err, sizeof(err)) == 0);
    int port = rt_lan_server_port(server);
    assert(rt_lan_server_set_pairing_code(server, "135790", err, sizeof(err)) == 0);
    assert(rt_lan_server_set_manifest(server, &m, err, sizeof(err)) == 0);
    char dst[1100];
    snprintf(dst, sizeof(dst), "%s/ipad/portal2", base);
    rt_lan_client_options auth;
    rt_lan_client_options_default(&auth);
    snprintf(auth.pairing_code, sizeof(auth.pairing_code), "135790");
    assert(rt_lan_client_sync("127.0.0.1", port, dst, &m, &limits, &auth, err, sizeof(err)) == 0);
    char got[1200];
    snprintf(got, sizeof(got), "%s/maps/mp_coop_steam.bsp", dst);
    char buf[16] = "";
    FILE *f = fopen(got, "rb");
    assert(f && fread(buf, 1, 8, f) == 8 && !memcmp(buf, "BSPDATA", 8));
    fclose(f);
    snprintf(got, sizeof(got), "%s/materials/steam.vmt", dst);
    f = fopen(got, "rb");
    assert(f && fread(buf, 1, 5, f) == 5 && !memcmp(buf, "steam", 5));
    fclose(f);
    snprintf(got, sizeof(got), "%s/maps/mp_coop_flat.bsp", dst);
    f = fopen(got, "rb");
    assert(f && fread(buf, 1, 8, f) == 8 && !memcmp(buf, "BSPDATA", 8));
    fclose(f);
    snprintf(got, sizeof(got), "%s/materials/flat.vmt", dst);
    f = fopen(got, "rb");
    assert(f && fread(buf, 1, 4, f) == 4 && !memcmp(buf, "flat", 4));
    fclose(f);
    rt_lan_server_stop(server);
    rt_lan_manifest_free(&m);

    // Folder import: copies maps + loose assets and groups them as one pack.
    char folder[1100];
    snprintf(folder, sizeof(folder), "%s/ImportPack", base);
    snprintf(p, sizeof(p), "%s/maps/mp_coop_imp.bsp", folder); write_file(p, "IMP", 3);
    snprintf(p, sizeof(p), "%s/materials/imp/wall.vmt", folder); write_file(p, "wall", 4);
    snprintf(p, sizeof(p), "%s/scripts/imp.txt", folder); write_file(p, "script", 6);
    snprintf(p, sizeof(p), "%s/outside.txt", base); write_file(p, "outside", 7);
    char link[1200];
    snprintf(link, sizeof(link), "%s/materials/linkdir", folder);
    assert(symlink(base, link) == 0);
    char pack[128] = "";
    assert(rt_lan_library_import_folder(mod_root, folder, pack, sizeof(pack), err, sizeof(err)) == 0);
    assert(!strcmp(pack, "ImportPack"));

    rt_lan_library rescan;
    opt.show_all = 0;
    assert(rt_lan_library_scan(&rescan, &opt, err, sizeof(err)) == 0);
    const rt_lan_map *imp = find_map(&rescan, "maps/mp_coop_imp.bsp");
    assert(imp && !strcmp(imp->pack, "ImportPack") && imp->source == RT_LAN_MAP_LOCAL);
    snprintf(got, sizeof(got), "%s/materials/imp/wall.vmt", mod_root);
    struct stat st;
    assert(stat(got, &st) == 0 && st.st_size == 4);
    snprintf(got, sizeof(got), "%s/materials/linkdir/maps/mp_coop_a.bsp", mod_root);
    assert(lstat(got, &st) != 0); // symlink not followed/copied
    rt_lan_library_free(&rescan);

    // Single BSP import; refusing to clobber different content.
    char single_bsp[1100];
    snprintf(single_bsp, sizeof(single_bsp), "%s/mp_coop_single.bsp", base);
    write_file(single_bsp, "SINGLE", 6);
    char map_name[128] = "";
    assert(rt_lan_library_import_bsp(mod_root, single_bsp, map_name, sizeof(map_name), err, sizeof(err)) == 0);
    assert(!strcmp(map_name, "mp_coop_single"));
    snprintf(got, sizeof(got), "%s/maps/mp_coop_single.bsp", mod_root);
    assert(stat(got, &st) == 0 && st.st_size == 6);
    assert(rt_lan_library_import_bsp(mod_root, single_bsp, map_name, sizeof(map_name), err, sizeof(err)) == 0);
    write_file(single_bsp, "DIFFER", 6);
    assert(rt_lan_library_import_bsp(mod_root, single_bsp, map_name, sizeof(map_name), err, sizeof(err)) < 0);
    assert(strstr(err, "already exists"));

    rt_lan_library_free(&lib);
    rm_rf(base);
}

RT_CHECK(lan_library_builtin_coop) {
    char root[1024], game[1100], linux_root[1100], user[1100], mod_root[1200], vpk[1200], keep[1300];
    tmp_root(root, sizeof(root));
    snprintf(game, sizeof(game), "%s/game", root);
    snprintf(linux_root, sizeof(linux_root), "%s/linux", root);
    snprintf(user, sizeof(user), "%s/userdata", root);
    snprintf(mod_root, sizeof(mod_root), "%s/portal2", user);
    snprintf(keep, sizeof(keep), "%s/keep", linux_root);
    write_file(keep, "x", 1);
    snprintf(keep, sizeof(keep), "%s/keep", mod_root);
    write_file(keep, "x", 1);

    const char *vpk_base[] = {"mp_coop_beta", "not_a_coop_map", "mp_coop_alpha"};
    const char *vpk_dlc[] = {"mp_coop_alpha", "mp_coop_gamma"};
    snprintf(vpk, sizeof(vpk), "%s/portal2/pak01_dir.vpk", game);
    write_fake_vpk(vpk, vpk_base, sizeof(vpk_base) / sizeof(*vpk_base));
    snprintf(vpk, sizeof(vpk), "%s/portal2_dlc1/pak01_dir.vpk", game);
    write_fake_vpk(vpk, vpk_dlc, sizeof(vpk_dlc) / sizeof(*vpk_dlc));
    assert(rt_paths_init(game, linux_root, user) == 0);

    char err[256] = "";
    rt_lan_library lib;
    rt_lan_scan_options opt = { .mod_root = mod_root, .workshop_root = NULL, .show_all = 0, .include_builtin = 1 };
    assert(rt_lan_library_scan(&lib, &opt, err, sizeof(err)) == 0);
    assert(lib.count == 3);
    const rt_lan_map *alpha = find_map(&lib, "maps/mp_coop_alpha.bsp");
    const rt_lan_map *beta = find_map(&lib, "maps/mp_coop_beta.bsp");
    const rt_lan_map *gamma = find_map(&lib, "maps/mp_coop_gamma.bsp");
    assert(alpha && beta && gamma);
    assert(alpha->source == RT_LAN_MAP_BUILTIN && beta->source == RT_LAN_MAP_BUILTIN && gamma->source == RT_LAN_MAP_BUILTIN);
    assert(alpha->co_op && beta->co_op && gamma->co_op);
    assert(!strcmp(alpha->name, "mp_coop_alpha") && !strcmp(alpha->title, "Alpha"));
    assert(!strcmp(beta->name, "mp_coop_beta") && !strcmp(beta->title, "Beta"));
    assert(!strcmp(gamma->name, "mp_coop_gamma") && !strcmp(gamma->title, "Gamma"));
    assert(alpha->order == 0 && beta->order == 1 && gamma->order == 2);

    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest m;
    assert(rt_lan_library_build_manifest(&lib, alpha, 1, "Mac", "hosting", alpha->title,
                                         RT_LAN_UDP_PORT_DEFAULT, &limits, &m, err, sizeof(err)) == 0);
    assert(m.file_count == 0 && m.total_bytes == 0);
    assert(!strcmp(m.map, alpha->title));
    char *json = NULL;
    size_t len = 0;
    assert(rt_lan_manifest_serialize(&m, &json, &len) == 0);
    rt_lan_manifest parsed;
    assert(rt_lan_manifest_parse(json, len, &parsed, &limits, err, sizeof(err)) == 0);
    assert(parsed.file_count == 0 && !strcmp(parsed.map, alpha->title));
    free(json);
    rt_lan_manifest_free(&parsed);
    rt_lan_manifest_free(&m);

    // The built-in tab hides local/Workshop maps even when they are installed.
    char local_bsp[1300];
    snprintf(local_bsp, sizeof(local_bsp), "%s/maps/mp_coop_local_only.bsp", mod_root);
    write_bsp(local_bsp, "{\n\"classname\" \"worldcoop\"\n}\n{\n\"classname\" \"info_coop_spawn\"\n}\n");
    rt_lan_scan_options builtin_only = {
        .mod_root = mod_root, .workshop_root = NULL, .show_all = 0,
        .include_builtin = 1, .builtin_only = 1,
    };
    rt_lan_library builtins;
    assert(rt_lan_library_scan(&builtins, &builtin_only, err, sizeof(err)) == 0);
    assert(builtins.count == 3);
    assert(!find_map(&builtins, "maps/mp_coop_local_only.bsp"));
    assert(find_map(&builtins, "maps/mp_coop_alpha.bsp"));
    rt_lan_library_free(&builtins);

    rt_lan_library_free(&lib);
    rm_rf(root);
}

RT_CHECK(lan_library_downloaded_workshop_map) {
    char root[1024], mod_root[1200], p[1300];
    tmp_root(root, sizeof(root));
    snprintf(mod_root, sizeof(mod_root), "%s/userdata/portal2", root);
    // A downloaded map may have an arbitrary name and no mp_coop_ prefix;
    // the sidecars written by rt_lan_client_sync identify it as a co-op
    // Workshop map, give it a display title and preserve its Workshop id.
    snprintf(p, sizeof(p), "%s/maps/1498758877.bsp", mod_root);
    write_file(p, "BSPDATA", 7);
    snprintf(p, sizeof(p), "%s/lan_coop/1498758877.coop", mod_root); write_file(p, "1\n", 2);
    snprintf(p, sizeof(p), "%s/lan_packs/1498758877.pack", mod_root); write_file(p, "292066663\n", 10);
    snprintf(p, sizeof(p), "%s/lan_titles/1498758877.title", mod_root); write_file(p, "This is Teamwork 2\n", 19);

    char err[256] = "";
    rt_lan_library lib;
    rt_lan_scan_options opt = { .mod_root = mod_root, .workshop_root = NULL, .show_all = 0 };
    assert(rt_lan_library_scan(&lib, &opt, err, sizeof(err)) == 0);
    assert(lib.count == 1);
    const rt_lan_map *m = find_map(&lib, "maps/1498758877.bsp");
    assert(m && m->source == RT_LAN_MAP_LOCAL && m->co_op);
    assert(!strcmp(m->title, "This is Teamwork 2"));
    assert(!strcmp(m->pack, "292066663"));
    assert(!strcmp(m->workshop_id, "292066663"));

    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest manifest;
    assert(rt_lan_library_build_manifest(&lib, m, 1, "iPad", "hosting", m->title,
                                         RT_LAN_UDP_PORT_DEFAULT, &limits, &manifest, err, sizeof(err)) == 0);
    assert(!strcmp(manifest.map_name, "1498758877"));
    assert(!strcmp(manifest.map_title, "This is Teamwork 2"));
    assert(!strcmp(manifest.workshop_id, "292066663"));
    assert(manifest.map_builtin == 0 && manifest.file_count == 1);
    rt_lan_manifest_free(&manifest);
    rt_lan_library_free(&lib);
    rm_rf(root);
}

RT_CHECK(lan_library_host_mode_selection) {
    // Hand-built selections: the hosting mode decides which directory the
    // transfer server roots at and which one the overlay session exposes.
    rt_lan_map local, recv_a, recv_b, workshop, builtin;
    memset(&local, 0, sizeof local); memset(&recv_a, 0, sizeof recv_a);
    memset(&recv_b, 0, sizeof recv_b); memset(&workshop, 0, sizeof workshop);
    memset(&builtin, 0, sizeof builtin);
    local.source = RT_LAN_MAP_LOCAL;
    snprintf(local.source_path, sizeof(local.source_path),
             "/tmp/mod/maps/mp_coop_local.bsp");
    recv_a.source = RT_LAN_MAP_RECEIVED;
    snprintf(recv_a.source_path, sizeof(recv_a.source_path),
             "/tmp/mod/lan_coop/received/pack1/maps/mp_coop_a.bsp");
    recv_b.source = RT_LAN_MAP_RECEIVED;
    snprintf(recv_b.source_path, sizeof(recv_b.source_path),
             "/tmp/mod/lan_coop/received/pack2/maps/mp_coop_b.bsp");
    workshop.source = RT_LAN_MAP_STEAM_WORKSHOP;
    snprintf(workshop.source_path, sizeof(workshop.source_path),
             "/tmp/workshop/123/maps/mp_coop_ws.bsp");
    builtin.source = RT_LAN_MAP_BUILTIN;
    snprintf(builtin.source_path, sizeof(builtin.source_path), "builtin");

    char pack[RT_LAN_PATH_MAX];
    assert(rt_lan_received_pack_root_of_source(recv_a.source_path, pack, sizeof(pack)) == 0);
    assert(!strcmp(pack, "/tmp/mod/lan_coop/received/pack1"));
    assert(rt_lan_received_pack_root_of_source(local.source_path, pack, sizeof(pack)) < 0);
    assert(rt_lan_received_pack_root_of_source("relative/maps/x.bsp", pack, sizeof(pack)) < 0);

    assert(rt_lan_host_mode_for(&builtin, 1) == RT_LAN_HOST_MOD_ROOT);
    assert(rt_lan_host_mode_for(&local, 1) == RT_LAN_HOST_MOD_ROOT);
    assert(rt_lan_host_mode_for(&recv_a, 1) == RT_LAN_HOST_PACK);
    assert(rt_lan_host_mode_for(&workshop, 1) == RT_LAN_HOST_STAGE);
    rt_lan_map pair[2];
    pair[0] = builtin; pair[1] = local;
    assert(rt_lan_host_mode_for(pair, 2) == RT_LAN_HOST_MOD_ROOT);
    pair[0] = recv_a; pair[1] = recv_a;   // two maps from the same pack
    assert(rt_lan_host_mode_for(pair, 2) == RT_LAN_HOST_PACK);
    pair[0] = recv_a; pair[1] = recv_b;   // two different packs
    assert(rt_lan_host_mode_for(pair, 2) == RT_LAN_HOST_STAGE);
    pair[0] = local; pair[1] = recv_a;    // local mixed with received
    assert(rt_lan_host_mode_for(pair, 2) == RT_LAN_HOST_STAGE);
    pair[0] = recv_a; pair[1] = workshop; // received mixed with Workshop
    assert(rt_lan_host_mode_for(pair, 2) == RT_LAN_HOST_STAGE);
    pair[0] = local; pair[1] = workshop;  // local mixed with Workshop
    assert(rt_lan_host_mode_for(pair, 2) == RT_LAN_HOST_STAGE);
    rt_lan_map trio[3];
    trio[0] = builtin; trio[1] = recv_a; trio[2] = recv_a;
    assert(rt_lan_host_mode_for(trio, 3) == RT_LAN_HOST_PACK);
    trio[0] = builtin; trio[1] = local; trio[2] = workshop;
    assert(rt_lan_host_mode_for(trio, 3) == RT_LAN_HOST_STAGE);
}

RT_CHECK(lan_library_received_overlay_scan) {
    char root[1024], mod_root[1200], received[1300], pack_dir[1350], p[1450];
    tmp_root(root, sizeof(root));
    snprintf(mod_root, sizeof(mod_root), "%s/userdata/portal2", root);
    char err[256] = "";
    assert(rt_lan_overlay_root(mod_root, received, sizeof(received)) == 0);
    snprintf(pack_dir, sizeof(pack_dir), "%s/pack_alpha", received);
    snprintf(p, sizeof(p), "%s/maps/mp_coop_recv.bsp", pack_dir);
    write_bsp(p, "{\n\"classname\" \"info_coop_spawn\"\n}\n");
    snprintf(p, sizeof(p), "%s/materials/recv/wall.vmt", pack_dir); write_file(p, "recvwall", 8);
    snprintf(p, sizeof(p), "%s/lan_coop/mp_coop_recv.coop", pack_dir); write_file(p, "1\n", 2);
    snprintf(p, sizeof(p), "%s/lan_packs/mp_coop_recv.pack", pack_dir); write_file(p, "292066663\n", 10);
    snprintf(p, sizeof(p), "%s/lan_titles/mp_coop_recv.title", pack_dir); write_file(p, "Received Map\n", 13);

    // A second pack with its own script must not leak into pack_alpha's manifest.
    char other_pack[1350];
    snprintf(other_pack, sizeof(other_pack), "%s/pack_beta", received);
    snprintf(p, sizeof(p), "%s/maps/mp_coop_other.bsp", other_pack);
    write_bsp(p, "{\n\"classname\" \"info_coop_spawn\"\n}\n");
    snprintf(p, sizeof(p), "%s/scripts/vscripts/mapspawn.nut", other_pack); write_file(p, "beta()", 6);

    rt_lan_library lib;
    rt_lan_scan_options opt = { .mod_root = mod_root, .workshop_root = NULL, .show_all = 0 };
    assert(rt_lan_library_scan(&lib, &opt, err, sizeof(err)) == 0);
    const rt_lan_map *m = find_map(&lib, "maps/mp_coop_recv.bsp");
    assert(lib.count == 2 && m && m->source == RT_LAN_MAP_RECEIVED && m->co_op);
    assert(m->size > 0);
    assert(!strcmp(m->title, "Received Map") && !strcmp(m->pack, "292066663"));
    assert(!strcmp(m->workshop_id, "292066663"));

    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest manifest;
    assert(rt_lan_library_build_manifest(&lib, m, 1, "iPad", "hosting", m->title,
                                         RT_LAN_UDP_PORT_DEFAULT, &limits, &manifest, err, sizeof(err)) == 0);
    assert(!strcmp(manifest.map_name, "mp_coop_recv") && manifest.file_count == 2);
    assert(manifest.total_bytes > 0);
    assert(manifest_has(&manifest, "maps/mp_coop_recv.bsp"));
    assert(manifest_has(&manifest, "materials/recv/wall.vmt"));
    assert(!manifest_has(&manifest, "scripts/vscripts/mapspawn.nut"));
    // Round-trip the received map to a second client's per-manifest pack dir,
    // then scan it immediately (Refresh must see a just-downloaded map).
    rt_lan_server *server = NULL;
    char serr[256] = "";
    assert(rt_lan_server_start(&server, "127.0.0.1", 0, pack_dir, &limits, serr, sizeof(serr)) == 0);
    assert(rt_lan_server_set_pairing_code(server, "135790", serr, sizeof(serr)) == 0);
    assert(rt_lan_server_set_manifest(server, &manifest, serr, sizeof(serr)) == 0);
    char client_root[1024], client_mod[1200], client_pack[1350];
    snprintf(client_root, sizeof(client_root), "%s/client", root);
    assert(!mkdir(client_root, 0755));
    snprintf(client_mod, sizeof(client_mod), "%s/portal2", client_root);
    assert(!mkdir(client_mod, 0755));
    assert(rt_lan_received_pack_root(client_mod, &manifest, client_pack, sizeof(client_pack)) == 0);
    rt_lan_client_options client_opt;
    rt_lan_client_options_default(&client_opt);
    snprintf(client_opt.pairing_code, sizeof(client_opt.pairing_code), "135790");
    assert(rt_lan_client_sync("127.0.0.1", rt_lan_server_port(server), client_pack, &manifest,
                              &limits, &client_opt, serr, sizeof(serr)) == 0);
    rt_lan_server_stop(server);
    rt_lan_library client_lib;
    rt_lan_scan_options client_scan = { .mod_root = client_mod, .workshop_root = NULL, .show_all = 0 };
    assert(rt_lan_library_scan(&client_lib, &client_scan, serr, sizeof(serr)) == 0);
    const rt_lan_map *downloaded = find_map(&client_lib, "maps/mp_coop_recv.bsp");
    assert(client_lib.count == 1 && downloaded && downloaded->source == RT_LAN_MAP_RECEIVED);
    assert(downloaded->size == m->size && downloaded->co_op);
    assert(!strcmp(downloaded->title, "Received Map") && !strcmp(downloaded->pack, "292066663"));
    rt_lan_library_free(&client_lib);
    rt_lan_manifest_free(&manifest);
    rt_lan_library_free(&lib);

    // Two different manifests with conflicting content at the same path get
    // distinct pack roots and never collide.
    char host_a[1200], host_b[1200], pack_a[1350], pack_b[1350];
    snprintf(host_a, sizeof(host_a), "%s/host_a", root);
    snprintf(host_b, sizeof(host_b), "%s/host_b", root);
    snprintf(p, sizeof(p), "%s/scripts/vscripts/mapspawn.nut", host_a); write_file(p, "hostA()", 7);
    snprintf(p, sizeof(p), "%s/scripts/vscripts/mapspawn.nut", host_b); write_file(p, "hostB()", 7);
    rt_lan_manifest ma, mb;
    rt_lan_manifest_init(&ma); rt_lan_manifest_init(&mb);
    snprintf(p, sizeof(p), "%s/scripts/vscripts/mapspawn.nut", host_a);
    assert(rt_lan_manifest_add_file(&ma, "scripts/vscripts/mapspawn.nut", p, &limits, err, sizeof(err)) == 0);
    snprintf(p, sizeof(p), "%s/scripts/vscripts/mapspawn.nut", host_b);
    assert(rt_lan_manifest_add_file(&mb, "scripts/vscripts/mapspawn.nut", p, &limits, err, sizeof(err)) == 0);
    assert(rt_lan_received_pack_root(client_mod, &ma, pack_a, sizeof(pack_a)) == 0);
    assert(rt_lan_received_pack_root(client_mod, &mb, pack_b, sizeof(pack_b)) == 0);
    assert(strcmp(pack_a, pack_b) != 0);
    rt_lan_manifest_free(&ma); rt_lan_manifest_free(&mb);

    // Reuse into the LAN overlay: a map already present in the normal user
    // overlay is linked into the dedicated folder, not downloaded again.
    char dest[1300], host_bsp[1300];
    snprintf(p, sizeof(p), "%s/maps/mp_coop_local.bsp", mod_root);
    write_bsp(p, "{\n\"classname\" \"info_coop_spawn\"\n}\n");
    snprintf(host_bsp, sizeof(host_bsp), "%s/host.bsp", root);
    write_bsp(host_bsp, "{\n\"classname\" \"info_coop_spawn\"\n}\n");
    snprintf(dest, sizeof(dest), "%s/dest", root);
    rt_lan_manifest m2;
    rt_lan_manifest_init(&m2);
    m2.v = RT_LAN_VERSION;
    snprintf(m2.map_name, sizeof(m2.map_name), "mp_coop_local");
    assert(rt_lan_manifest_add_file(&m2, "maps/mp_coop_local.bsp", host_bsp, &limits, err, sizeof(err)) == 0);
    assert(rt_lan_library_reuse_existing_map_into(mod_root, dest, &m2, err, sizeof(err)) == 1);
    snprintf(p, sizeof(p), "%s/maps/mp_coop_local.bsp", dest);
    struct stat st;
    assert(stat(p, &st) == 0);
    rt_lan_manifest_free(&m2);
    rm_rf(root);
}

RT_CHECK(lan_library_reuse_existing_map) {
    char base[1024], mod_root[1100], root[1100];
    tmp_root(base, sizeof(base));
    snprintf(root, sizeof(root), "%s/client", base);
    snprintf(mod_root, sizeof(mod_root), "%s/portal2", root);
    struct stat st;
    char err[256] = "";

    // An existing Workshop-cache copy is promoted into maps/<map>.bsp without
    // a network transfer so the client sync can skip downloading it.
    char cache_bsp[1200], host_bsp[1200];
    snprintf(cache_bsp, sizeof(cache_bsp), "%s/maps/workshop/292066663/999.bsp", mod_root);
    write_bsp(cache_bsp, "{\n\"classname\" \"info_coop_spawn\"\n}\n");
    snprintf(host_bsp, sizeof(host_bsp), "%s/host999.bsp", base);
    write_bsp(host_bsp, "{\n\"classname\" \"info_coop_spawn\"\n}\n");
    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest m;
    rt_lan_manifest_init(&m);
    m.v = RT_LAN_VERSION;
    snprintf(m.map_name, sizeof(m.map_name), "999");
    assert(rt_lan_manifest_add_file(&m, "maps/999.bsp", host_bsp, &limits, err, sizeof(err)) == 0);
    assert(rt_lan_library_reuse_existing_map(mod_root, &m, err, sizeof(err)) == 1);
    char dest[1200];
    snprintf(dest, sizeof(dest), "%s/maps/999.bsp", mod_root);
    assert(stat(dest, &st) == 0);
    {
        FILE *fa = fopen(cache_bsp, "rb"), *fb = fopen(dest, "rb");
        assert(fa && fb);
        int ca, cb;
        do { ca = fgetc(fa); cb = fgetc(fb); assert(ca == cb); } while (ca != EOF);
        fclose(fa); fclose(fb);
    }
    rt_lan_manifest_free(&m);
    rm_rf(base);
}
