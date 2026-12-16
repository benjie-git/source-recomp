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
    rt_lan_scan_options opt = {mod_root, workshop, 0};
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
    assert(rt_lan_server_set_manifest(server, &m, err, sizeof(err)) == 0);
    char dst[1100];
    snprintf(dst, sizeof(dst), "%s/ipad/portal2", base);
    assert(rt_lan_client_sync("127.0.0.1", port, dst, &m, &limits, NULL, err, sizeof(err)) == 0);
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
