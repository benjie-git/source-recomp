#include "lan_library.h"
#include "game_profile.h"
#include "posix.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef PATH_MAX
#define PATH_MAX 1024
#endif

extern const char *rt_linux_root(void);   // paths.c
extern const char *rt_game_root(void);

static void set_err(char *err, size_t errsize, const char *fmt, ...) {
    if (!err || !errsize) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, errsize, fmt, ap);
    va_end(ap);
}

static int ends_with_bsp(const char *name) {
    size_t n = strlen(name);
    return n > 4 && !strcasecmp(name + n - 4, ".bsp");
}

static void map_name_from_file(const char *file, char *out, size_t out_size) {
    size_t n = strlen(file);
    if (n > 4 && !strcasecmp(file + n - 4, ".bsp")) n -= 4;
    if (n >= out_size) n = out_size - 1;
    memcpy(out, file, n);
    out[n] = 0;
}

static int is_coop_name(const char *name) {
    return !strncasecmp(name, "mp_coop_", 8);
}

static uint32_t read_le32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// Read BSP lump 0 (the entity text). Returns a NUL-terminated buffer to free.
static char *bsp_read_entities(const char *path, size_t *length_out) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    unsigned char header[1032];
    if (fread(header, 1, sizeof(header), f) != sizeof(header) || memcmp(header, "VBSP", 4)) {
        fclose(f); return NULL;
    }
    uint32_t offset = read_le32(header + 8), length = read_le32(header + 12);
    if (offset < sizeof(header) || length == 0 || length > 16u * 1024u * 1024u) { fclose(f); return NULL; }
    char *lump = malloc((size_t)length + 1);
    if (!lump) { fclose(f); return NULL; }
    if (fseek(f, (long)offset, SEEK_SET) != 0 || fread(lump, 1, length, f) != length) {
        free(lump); fclose(f); return NULL;
    }
    fclose(f);
    lump[length] = 0;
    if (length_out) *length_out = length;
    return lump;
}

// Portal 2 marks co-op maps with info_coop_spawn entities; Workshop authors
// often upload co-op maps whose .bsp filename does not start with mp_coop_.
static int bsp_has_class(const char *path, const char *wanted) {
    size_t length = 0;
    char *lump = bsp_read_entities(path, &length);
    if (!lump) return 0;
    const char *end = lump + length;
    size_t want_len = strlen(wanted);
    int found = 0, check_next_value = 0;
    for (const char *p = lump; p < end && !found; ) {
        if (*p == 0 || *p == '{' || *p == '}' || *p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') { ++p; continue; }
        if (*p != '"') { ++p; continue; }
        const char *start = ++p;
        while (p < end && *p != '"' && *p != 0) ++p;
        const char *finish = p;
        if (p < end && *p == '"') ++p;
        if (check_next_value) {
            if ((size_t)(finish - start) == want_len && !strncasecmp(start, wanted, want_len)) found = 1;
            check_next_value = 0;
        } else if ((size_t)(finish - start) == 9 && !strncasecmp(start, "classname", 9)) {
            check_next_value = 1;
        }
    }
    free(lump);
    return found;
}

static void sanitize_title(const char *src, size_t len, char *out, size_t out_size) {
    size_t used = 0;
    int space = 0;
    for (size_t i = 0; i < len && used + 1 < out_size; ++i) {
        unsigned char c = (unsigned char)src[i];
        if (c == '\r' || c == '\n' || c == '\t' || c == ' ' || c < 0x20) {
            if (used) space = 1;
            continue;
        }
        if (space && used + 1 < out_size) { out[used++] = ' '; space = 0; }
        out[used++] = (char)c;
    }
    while (used && (out[used - 1] == ' ')) --used;
    out[used] = 0;
}

// Many Workshop BSPs are named after their numeric Workshop id; their title is
// not stored next to the file, but authors often leave it in worldspawn.message.
static void bsp_world_title(const char *path, char *out, size_t out_size) {
    out[0] = 0;
    size_t length = 0;
    char *lump = bsp_read_entities(path, &length);
    if (!lump) return;
    const char *p = lump, *end = lump + length;
    while (p < end && *p != '{') ++p;
    if (p < end) ++p;
    char last_key[64] = "", last_text[512] = "";
    char title[512] = "";
    int have_value = 0;
    // Only inspect the first entity (worldspawn).
    while (p < end && *p != '}') {
        if (*p == 0 || *p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') { ++p; continue; }
        if (*p != '"') { ++p; continue; }
        const char *start = ++p;
        while (p < end && *p != '"' && *p != 0) ++p;
        const char *finish = p;
        if (p < end && *p == '"') ++p;
        if (!have_value) {
            size_t klen = (size_t)(finish - start);
            if (klen >= sizeof(last_key)) klen = sizeof(last_key) - 1;
            memcpy(last_key, start, klen); last_key[klen] = 0;
            have_value = 1;
        } else {
            size_t vlen = (size_t)(finish - start);
            if (vlen >= sizeof(last_text)) vlen = sizeof(last_text) - 1;
            memcpy(last_text, start, vlen); last_text[vlen] = 0;
            if ((!strcasecmp(last_key, "message") || !strcasecmp(last_key, "chaptertitle")) && !title[0]) {
                sanitize_title(last_text, vlen, title, sizeof(title));
            }
            have_value = 0;
        }
    }
    if (title[0]) snprintf(out, out_size, "%s", title);
    free(lump);
}

static int name_is_opaque(const char *name) {
    size_t n = strlen(name);
    if (n < 5) return 0;
    int digits = 0, hex = 1;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = (unsigned char)name[i];
        if (c >= '0' && c <= '9') { ++digits; continue; }
        hex = 0;
        if (!((c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) return 0;
    }
    if (digits == (int)n) return 1;
    return hex && n >= 12 && digits > 0;
}

int rt_lan_library_host_map_name(const rt_lan_map *map, char *out, size_t out_size) {
    if (!map || !out || !out_size) return -1;
    if (snprintf(out, out_size, "%s", map->name) >= (int)out_size) {
        snprintf(out, out_size, "%.*s", (int)out_size - 1, map->name);
        return -1;
    }
    return 0;
}

static int path_exists_dir(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

static void scan_steam_workshop_roots(rt_lan_library *lib, const char *preferred, int show_all,
                                      char *err, size_t errsize, int *failed);

static void read_pack_sidecar(const char *mod_root, const char *map_name, char *pack, size_t pack_size) {
    snprintf(pack, pack_size, "local");
    char path[PATH_MAX];
    int n = snprintf(path, sizeof(path), "%s/lan_packs/%s.pack", mod_root, map_name);
    if (n < 0 || n >= (int)sizeof(path)) return;
    FILE *f = fopen(path, "r");
    if (!f) return;
    char line[256];
    if (fgets(line, sizeof(line), f)) {
        size_t len = strlen(line);
        while (len && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = 0;
        if (len) snprintf(pack, pack_size, "%s", line);
    }
    fclose(f);
}

static int read_title_sidecar(const char *mod_root, const char *map_name, char *title, size_t title_size) {
    char path[PATH_MAX];
    if (snprintf(path, sizeof(path), "%s/lan_titles/%s.title", mod_root, map_name) >= (int)sizeof(path)) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[512];
    int ok = 0;
    if (fgets(line, sizeof(line), f)) {
        size_t len = strlen(line);
        while (len && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = 0;
        if (len) { snprintf(title, title_size, "%s", line); ok = 1; }
    }
    fclose(f);
    return ok;
}

static int has_coop_sidecar(const char *mod_root, const char *map_name) {
    char path[PATH_MAX];
    if (snprintf(path, sizeof(path), "%s/lan_coop/%s.coop", mod_root, map_name) >= (int)sizeof(path)) return 0;
    return access(path, F_OK) == 0;
}

static int add_map(rt_lan_library *lib, const rt_lan_map *map, char *err, size_t errsize) {
    for (size_t i = 0; i < lib->count; ++i) {
        if (!strcasecmp(lib->maps[i].rel_path, map->rel_path)) {
            // Prefer the higher-priority source already collected (local >
            // workshop cache > steam workshop); silently skip collisions.
            // A local map staged from a Workshop item (or copied by an earlier
            // host session) shadows the Workshop copy; bring its pack/item id
            // over when the local copy has none, so the UI can still fetch the
            // Steam Workshop display title.
            rt_lan_map *keep = &lib->maps[i];
            if ((keep->source == RT_LAN_MAP_LOCAL || keep->source == RT_LAN_MAP_RECEIVED) &&
                (map->source == RT_LAN_MAP_WORKSHOP_CACHE || map->source == RT_LAN_MAP_STEAM_WORKSHOP) &&
                map->pack[0] && strcmp(map->pack, "local") != 0 &&
                (!keep->pack[0] || !strcmp(keep->pack, "local") || !strcmp(keep->pack, keep->name))) {
                snprintf(keep->pack, sizeof(keep->pack), "%s", map->pack);
            }
            return 0;
        }
    }
    rt_lan_map *grown = realloc(lib->maps, (lib->count + 1) * sizeof(*grown));
    if (!grown) { set_err(err, errsize, "out of memory"); return -1; }
    lib->maps = grown;
    lib->maps[lib->count++] = *map;
    return 0;
}

static void resolve_workshop_ids(rt_lan_library *lib);

static void scan_flat_maps(rt_lan_library *lib, const char *dir, const char *rel_prefix,
                           const char *pack, rt_lan_map_source source, int show_all,
                           char *err, size_t errsize, int *failed) {
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *ent;
    while ((ent = readdir(d))) {
        if (ent->d_name[0] == '.') continue;
        if (!ends_with_bsp(ent->d_name)) continue;
        char full[PATH_MAX], real[PATH_MAX];
        int n = snprintf(full, sizeof(full), "%s/%s", dir, ent->d_name);
        if (n < 0 || n >= (int)sizeof(full)) continue;
        struct stat st;
        if (lstat(full, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (!realpath(full, real)) continue;
        rt_lan_map tmp;
        memset(&tmp, 0, sizeof(tmp));
        int metadata_map = source == RT_LAN_MAP_LOCAL || source == RT_LAN_MAP_RECEIVED;
        char meta_root[PATH_MAX];
        snprintf(meta_root, sizeof(meta_root), "%s", lib->mod_root);
        char received_root[PATH_MAX];
        if (source == RT_LAN_MAP_RECEIVED && rt_lan_overlay_root(lib->mod_root, received_root, sizeof(received_root)) == 0)
            snprintf(meta_root, sizeof(meta_root), "%s", received_root);
        map_name_from_file(ent->d_name, tmp.name, sizeof(tmp.name));
        tmp.co_op = is_coop_name(tmp.name);
        if (!tmp.co_op && metadata_map)
            tmp.co_op = has_coop_sidecar(meta_root, tmp.name);
        if (!tmp.co_op) tmp.co_op = bsp_has_class(real, "info_coop_spawn");
        if (!tmp.co_op && !show_all) continue;
        if (name_is_opaque(tmp.name)) bsp_world_title(real, tmp.title, sizeof(tmp.title));
        if (metadata_map && tmp.source != RT_LAN_MAP_BUILTIN)
            read_title_sidecar(meta_root, tmp.name, tmp.title, sizeof(tmp.title));
        char rel[RT_LAN_PATH_MAX];
        if (rel_prefix && *rel_prefix) snprintf(rel, sizeof(rel), "%s/%s", rel_prefix, ent->d_name);
        else snprintf(rel, sizeof(rel), "%s", ent->d_name);
        if (rt_lan_validate_relpath(rel, NULL, 0) < 0) continue;
        snprintf(tmp.rel_path, sizeof(tmp.rel_path), "%s", rel);
        snprintf(tmp.source_path, sizeof(tmp.source_path), "%s", real);
        tmp.size = (uint64_t)st.st_size;
        tmp.source = source;
        snprintf(tmp.pack, sizeof(tmp.pack), "%s", pack);
        if (metadata_map) read_pack_sidecar(meta_root, tmp.name, tmp.pack, sizeof(tmp.pack));
        if (add_map(lib, &tmp, err, errsize) < 0) { *failed = 1; break; }
    }
    closedir(d);
}

static int compare_names(const void *a, const void *b) {
    return strcmp(*(const char *const *)a, *(const char *const *)b);
}

// Sorted subdirectory names, so pack priority is deterministic (lowest id wins).
static char **list_subdirs(const char *dir, size_t *count_out) {
    *count_out = 0;
    DIR *d = opendir(dir);
    if (!d) return NULL;
    char **names = NULL;
    size_t count = 0;
    struct dirent *ent;
    while ((ent = readdir(d))) {
        if (ent->d_name[0] == '.') continue;
        char sub[PATH_MAX];
        if (snprintf(sub, sizeof(sub), "%s/%s", dir, ent->d_name) >= (int)sizeof(sub)) continue;
        struct stat st;
        if (lstat(sub, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        char **grown = realloc(names, (count + 1) * sizeof(*grown));
        if (!grown) break;
        names = grown;
        names[count] = strdup(ent->d_name);
        if (!names[count]) break;
        ++count;
    }
    closedir(d);
    if (count > 1) qsort(names, count, sizeof(*names), compare_names);
    *count_out = count;
    return names;
}

static void scan_nested_maps(rt_lan_library *lib, const char *dir, const char *rel_prefix,
                             int show_all, char *err, size_t errsize, int *failed) {
    size_t count = 0;
    char **names = list_subdirs(dir, &count);
    for (size_t i = 0; i < count && !*failed; ++i) {
        const char *name = names[i];
        char sub[PATH_MAX];
        int n = snprintf(sub, sizeof(sub), "%s/%s", dir, name);
        if (n < 0 || n >= (int)sizeof(sub)) continue;
        // Destination is always maps/<name>.bsp so both the host engine and
        // the iPad can load it with `map <name>` without Workshop UGC state.
        scan_flat_maps(lib, sub, rel_prefix, name, RT_LAN_MAP_WORKSHOP_CACHE, show_all, err, errsize, failed);
    }
    for (size_t i = 0; i < count; ++i) free(names[i]);
    free(names);
}

static void scan_steam_workshop(rt_lan_library *lib, const char *workshop_root, int show_all,
                                char *err, size_t errsize, int *failed) {
    size_t count = 0;
    char **names = list_subdirs(workshop_root, &count);
    for (size_t i = 0; i < count && !*failed; ++i) {
        const char *name = names[i];
        char item[PATH_MAX], maps[PATH_MAX];
        if (snprintf(item, sizeof(item), "%s/%s", workshop_root, name) >= (int)sizeof(item)) continue;
        // Portal 2 Workshop items come both as <item>/maps/<map>.bsp and as
        // a flat <item>/<map>.bsp. Either way the engine path is maps/<map>.bsp.
        if (snprintf(maps, sizeof(maps), "%s/maps", item) < (int)sizeof(maps) && path_exists_dir(maps))
            scan_flat_maps(lib, maps, "maps", name, RT_LAN_MAP_STEAM_WORKSHOP, show_all, err, errsize, failed);
        if (!*failed)
            scan_flat_maps(lib, item, "maps", name, RT_LAN_MAP_STEAM_WORKSHOP, show_all, err, errsize, failed);
    }
    for (size_t i = 0; i < count; ++i) free(names[i]);
    free(names);
}

static int compare_maps(const void *a, const void *b) {
    const rt_lan_map *ma = a, *mb = b;
    if (ma->source == RT_LAN_MAP_BUILTIN && mb->source == RT_LAN_MAP_BUILTIN)
        return ma->order < mb->order ? -1 : ma->order > mb->order ? 1 : 0;
    int c = strcasecmp(ma->pack, mb->pack);
    if (c) return c;
    c = strcasecmp(ma->name, mb->name);
    if (c) return c;
    return strcasecmp(ma->rel_path, mb->rel_path);
}

// Portal 2 ships its co-op campaign inside the game VPKs. Enumerate
// maps/mp_coop_*.bsp directly from the mounted mod/DLC VPK directory trees (and
// any loose maps) so the list follows whatever game data is installed instead
// of hard-coding map names. No files are transferred for these maps: both
// devices already have the game VPKs.
typedef struct {
    char **names;
    size_t count, cap;
} builtin_name_list;

static void builtin_list_add(builtin_name_list *list, const char *name) {
    if (!name || strncasecmp(name, "mp_coop_", 8) != 0) return;
    for (size_t i = 0; i < list->count; ++i)
        if (!strcmp(list->names[i], name)) return;
    if (list->count == list->cap) {
        size_t cap = list->cap ? list->cap * 2 : 64;
        char **grown = realloc(list->names, cap * sizeof(*grown));
        if (!grown) return;
        list->names = grown;
        list->cap = cap;
    }
    list->names[list->count] = strdup(name);
    if (list->names[list->count]) ++list->count;
}

static int builtin_compare_names(const void *a, const void *b) {
    return strcasecmp(*(const char *const *)a, *(const char *const *)b);
}

static void scan_builtin_vpk(builtin_name_list *list, const char *vpk_path) {
    FILE *f = fopen(vpk_path, "rb");
    if (!f) return;
    unsigned char header[28];
    if (fread(header, 1, 12, f) != 12 || read_le32(header) != 0x55aa1234u) { fclose(f); return; }
    uint32_t version = read_le32(header + 4);
    uint32_t tree_size = read_le32(header + 8);
    if (version == 2) {
        if (fread(header + 12, 1, 16, f) != 16) { fclose(f); return; }
    } else if (version != 1) {
        fclose(f);
        return;
    }
    if (tree_size == 0 || tree_size > 64u * 1024u * 1024u) { fclose(f); return; }
    unsigned char *tree = malloc(tree_size);
    if (!tree) { fclose(f); return; }
    if (fread(tree, 1, tree_size, f) != tree_size) { free(tree); fclose(f); return; }
    fclose(f);
    const unsigned char *p = tree, *end = tree + tree_size;
    int done = 0;
    while (p < end && !done) {
        const char *ext = (const char *)p;
        size_t ext_len = strnlen(ext, (size_t)(end - p));
        if (p + ext_len >= end) break;
        p += ext_len + 1;
        if (!*ext) break;
        while (p < end && !done) {
            const char *dir = (const char *)p;
            size_t dir_len = strnlen(dir, (size_t)(end - p));
            if (p + dir_len >= end) { done = 1; break; }
            p += dir_len + 1;
            if (!*dir) break;
            while (p < end) {
                const char *file = (const char *)p;
                size_t file_len = strnlen(file, (size_t)(end - p));
                if (p + file_len >= end) { done = 1; break; }
                p += file_len + 1;
                if (!*file) break;
                if (p + 18 > end) { done = 1; break; }
                uint16_t preload = (uint16_t)(p[4] | (p[5] << 8));
                p += 18;
                if (preload > (size_t)(end - p)) { done = 1; break; }
                p += preload;
                if (!strcasecmp(ext, "bsp") &&
                    (!strcasecmp(dir, "maps") || !strcasecmp(dir, "maps/")) &&
                    !strncasecmp(file, "mp_coop_", 8))
                    builtin_list_add(list, file);
            }
        }
    }
    free(tree);
}

static void scan_builtin_dir(builtin_name_list *list, const char *dir) {
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *ent;
    while ((ent = readdir(d))) {
        const char *name = ent->d_name;
        if (name[0] == '.') continue;
        char path[PATH_MAX];
        if (snprintf(path, sizeof(path), "%s/%s", dir, name) >= (int)sizeof(path)) continue;
        struct stat st;
        if (stat(path, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            // Look for loose maps/mp_coop_*.bsp next to the VPKs.
            continue;
        }
        if (!S_ISREG(st.st_mode)) continue;
        size_t n = strlen(name);
        if (n > 8 && !strcasecmp(name + n - 8, "_dir.vpk"))
            scan_builtin_vpk(list, path);
    }
    closedir(d);
    // Loose map files (some custom game installs extract them).
    char maps[PATH_MAX];
    if (snprintf(maps, sizeof(maps), "%s/maps", dir) < (int)sizeof(maps)) {
        DIR *md = opendir(maps);
        if (md) {
            while ((ent = readdir(md))) {
                const char *name = ent->d_name;
                size_t n = strlen(name);
                if (n > 4 && !strcasecmp(name + n - 4, ".bsp") && !strncasecmp(name, "mp_coop_", 8)) {
                    char base[256];
                    size_t stem = n - 4;
                    if (stem >= sizeof(base)) continue;
                    memcpy(base, name, stem);
                    base[stem] = 0;
                    builtin_list_add(list, base);
                }
            }
            closedir(md);
        }
    }
}

static void builtin_title_from_name(const char *map_name, char *out, size_t out_size) {
    const char *s = map_name;
    if (!strncasecmp(s, "mp_coop_", 8)) s += 8;
    size_t used = 0;
    int start_word = 1;
    for (; *s && used + 1 < out_size; ++s) {
        unsigned char c = (unsigned char)*s;
        if (c == '_' || c == '-' || c == ' ') {
            if (used && out[used - 1] != ' ') out[used++] = ' ';
            start_word = 1;
            continue;
        }
        if (start_word && c >= 'a' && c <= 'z') c = (unsigned char)(c - 'a' + 'A');
        out[used++] = (char)c;
        start_word = 0;
    }
    while (used && out[used - 1] == ' ') --used;
    out[used] = 0;
    if (!used) snprintf(out, out_size, "%s", map_name);
}

static void scan_builtin_maps(rt_lan_library *lib, char *err, size_t errsize, int *failed) {
    builtin_name_list list = {0};
    const char *game_root = rt_game_root();
    const char *mod_name = strrchr(lib->mod_root, '/');
    mod_name = mod_name ? mod_name + 1 : lib->mod_root;
    if (game_root && *game_root && mod_name && *mod_name) {
        DIR *root_dir = opendir(game_root);
        if (root_dir) {
            size_t mod_len = strlen(mod_name);
            struct dirent *ent;
            while ((ent = readdir(root_dir))) {
                const char *name = ent->d_name;
                int is_mod = strncmp(name, mod_name, mod_len) == 0 &&
                             (name[mod_len] == 0 || name[mod_len] == '_');
                if (!is_mod && strcasecmp(name, "update") != 0) continue;
                char dir[PATH_MAX];
                if (snprintf(dir, sizeof(dir), "%s/%s", game_root, name) < (int)sizeof(dir))
                    scan_builtin_dir(&list, dir);
            }
            closedir(root_dir);
        }
        // Some layouts place the VPKs directly under the game root.
        scan_builtin_dir(&list, game_root);
    }
    if (list.count > 1) qsort(list.names, list.count, sizeof(*list.names), builtin_compare_names);
    for (size_t i = 0; i < list.count && !*failed; ++i) {
        rt_lan_map m;
        memset(&m, 0, sizeof(m));
        snprintf(m.name, sizeof(m.name), "%s", list.names[i]);
        builtin_title_from_name(list.names[i], m.title, sizeof(m.title));
        snprintf(m.rel_path, sizeof(m.rel_path), "maps/%s.bsp", list.names[i]);
        snprintf(m.pack, sizeof(m.pack), "Built-in co-op");
        m.source = RT_LAN_MAP_BUILTIN;
        m.size = 0;
        m.co_op = 1;
        m.order = (int)i;
        if (add_map(lib, &m, err, errsize) < 0) *failed = 1;
    }
    for (size_t i = 0; i < list.count; ++i) free(list.names[i]);
    free(list.names);
}

int rt_lan_library_scan(rt_lan_library *lib, const rt_lan_scan_options *options,
                        char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!lib || !options || !options->mod_root) {
        set_err(err, errsize, "invalid scan options");
        return -1;
    }
    memset(lib, 0, sizeof(*lib));
    char real[PATH_MAX];
    if (!realpath(options->mod_root, real)) {
        if (errno == ENOENT) return 0; // library not created yet
        set_err(err, errsize, "cannot open map library: %s", strerror(errno));
        return -1;
    }
    snprintf(lib->mod_root, sizeof(lib->mod_root), "%s", real);
    if (options->workshop_root && *options->workshop_root) {
        if (realpath(options->workshop_root, real))
            snprintf(lib->workshop_root, sizeof(lib->workshop_root), "%s", real);
    }
    int failed = 0;
    char maps_dir[PATH_MAX], workshop_cache[PATH_MAX];
    if (!options->builtin_only) {
        snprintf(maps_dir, sizeof(maps_dir), "%s/maps", lib->mod_root);
        scan_flat_maps(lib, maps_dir, "maps", "local", RT_LAN_MAP_LOCAL, options->show_all, err, errsize, &failed);
        if (!failed) {
            char received_root[PATH_MAX], received_maps[PATH_MAX];
            if (rt_lan_overlay_root(lib->mod_root, received_root, sizeof(received_root)) == 0 &&
                snprintf(received_maps, sizeof(received_maps), "%s/maps", received_root) < (int)sizeof(received_maps))
                scan_flat_maps(lib, received_maps, "maps", "local", RT_LAN_MAP_RECEIVED,
                               options->show_all, err, errsize, &failed);
        }
        if (!failed) {
            snprintf(workshop_cache, sizeof(workshop_cache), "%s/maps/workshop", lib->mod_root);
            scan_nested_maps(lib, workshop_cache, "maps", options->show_all, err, errsize, &failed);
        }
        if (!failed && options->include_default_workshop_roots)
            scan_steam_workshop_roots(lib, options->workshop_root, options->show_all, err, errsize, &failed);
        else if (!failed && lib->workshop_root[0])
            scan_steam_workshop(lib, lib->workshop_root, options->show_all, err, errsize, &failed);
        if (!failed) {
            // Older Portal 2 Workshop installs keep downloaded maps next to the
            // game in <game or linux root>/<mod>/maps/workshop/<id>/<map>.bsp.
            const char *mod_name = strrchr(lib->mod_root, '/');
            mod_name = mod_name ? mod_name + 1 : lib->mod_root;
            const char *roots[] = {rt_game_root(), rt_linux_root()};
            for (size_t i = 0; i < 2 && !failed; ++i) {
                const char *root = roots[i];
                if (!root || !*root) continue;
                if (i == 1 && roots[0] && !strcmp(roots[0], root)) continue;
                char dir[PATH_MAX];
                if (snprintf(dir, sizeof(dir), "%s/%s/maps/workshop", root, mod_name) >= (int)sizeof(dir)) continue;
                if (path_exists_dir(dir))
                    scan_steam_workshop(lib, dir, options->show_all, err, errsize, &failed);
            }
        }
    }
    if (!failed && (options->include_builtin || options->builtin_only))
        scan_builtin_maps(lib, err, errsize, &failed);
    if (!failed)
        resolve_workshop_ids(lib);
    if (!failed && lib->count > 1)
        qsort(lib->maps, lib->count, sizeof(*lib->maps), compare_maps);
    if (failed) {
        rt_lan_library_free(lib);
        return -1;
    }
    return 0;
}

void rt_lan_library_free(rt_lan_library *lib) {
    if (!lib) return;
    free(lib->maps);
    memset(lib, 0, sizeof(*lib));
}

// ---- Import ---------------------------------------------------------------
static int mkdir_p(const char *path, char *err, size_t errsize) {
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

static int write_pack_sidecar(const char *mod_root, const char *map_name, const char *pack,
                              char *err, size_t errsize) {
    char dir[PATH_MAX], path[PATH_MAX];
    if (snprintf(dir, sizeof(dir), "%s/lan_packs", mod_root) >= (int)sizeof(dir) ||
        snprintf(path, sizeof(path), "%s/lan_packs/%s.pack", mod_root, map_name) >= (int)sizeof(path)) {
        set_err(err, errsize, "path too long");
        return -1;
    }
    if (mkdir_p(dir, err, errsize) < 0) return -1;
    FILE *f = fopen(path, "w");
    if (!f) { set_err(err, errsize, "cannot write pack metadata: %s", strerror(errno)); return -1; }
    fprintf(f, "%s\n", pack);
    if (fclose(f) != 0) { set_err(err, errsize, "cannot write pack metadata"); return -1; }
    return 0;
}

int rt_lan_library_set_map_pack(const char *mod_root, const char *map_name, const char *pack,
                                char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!mod_root || !map_name || !*map_name || !pack || !*pack) {
        set_err(err, errsize, "invalid map pack argument");
        return -1;
    }
    char root_real[PATH_MAX];
    if (!realpath(mod_root, root_real)) {
        if (errno == ENOENT) {
            if (mkdir_p(mod_root, err, errsize) < 0) return -1;
            if (!realpath(mod_root, root_real)) { set_err(err, errsize, "overlay unavailable"); return -1; }
        } else {
            set_err(err, errsize, "overlay unavailable: %s", strerror(errno));
            return -1;
        }
    }
    return write_pack_sidecar(root_real, map_name, pack, err, errsize);
}

static int copy_file(const char *src, const char *dst, char *err, size_t errsize) {
    int in = open(src, O_RDONLY);
    if (in < 0) { set_err(err, errsize, "cannot open %s: %s", src, strerror(errno)); return -1; }
    struct stat st;
    if (fstat(in, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(in); set_err(err, errsize, "not a regular file: %s", src); return -1;
    }
    int out = open(dst, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644);
    if (out < 0) {
        set_err(err, errsize, "cannot create %s: %s", dst, strerror(errno));
        close(in);
        return -1;
    }
    char buf[65536];
    ssize_t n;
    int ok = 0;
    while ((n = read(in, buf, sizeof(buf))) > 0) {
        char *p = buf;
        ssize_t left = n;
        while (left > 0) {
            ssize_t w = write(out, p, (size_t)left);
            if (w < 0) { if (errno == EINTR) continue; ok = -1; break; }
            p += w; left -= w;
        }
        if (ok < 0) break;
    }
    if (n < 0) ok = -1;
    if (close(out) != 0) ok = -1;
    close(in);
    if (ok < 0) {
        set_err(err, errsize, "copy failed for %s: %s", src, strerror(errno));
        unlink(dst);
        return -1;
    }
    return 0;
}

static int same_file_content(const char *a, const char *b, int *same);

static int copy_tree_relative(const char *src_root, const char *rel_dir, const char *dst_root,
                              char *err, size_t errsize) {
    char src_dir[PATH_MAX], dst_dir[PATH_MAX];
    if (snprintf(src_dir, sizeof(src_dir), "%s/%s", src_root, rel_dir) >= (int)sizeof(src_dir) ||
        snprintf(dst_dir, sizeof(dst_dir), "%s/%s", dst_root, rel_dir) >= (int)sizeof(dst_dir)) {
        set_err(err, errsize, "path too long");
        return -1;
    }
    DIR *d = opendir(src_dir);
    if (!d) return 0;
    struct dirent *ent;
    int rc = 0;
    while ((ent = readdir(d))) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        char child_rel[PATH_MAX], src[PATH_MAX], dst[PATH_MAX];
        if (snprintf(child_rel, sizeof(child_rel), "%s/%s", rel_dir, ent->d_name) >= (int)sizeof(child_rel) ||
            snprintf(src, sizeof(src), "%s/%s", src_root, child_rel) >= (int)sizeof(src) ||
            snprintf(dst, sizeof(dst), "%s/%s", dst_root, child_rel) >= (int)sizeof(dst)) {
            set_err(err, errsize, "path too long");
            rc = -1; break;
        }
        struct stat st;
        if (lstat(src, &st) != 0) continue;
        if (S_ISLNK(st.st_mode)) continue; // never follow or copy symlinks from a pack
        if (S_ISDIR(st.st_mode)) {
            if (mkdir_p(dst, err, errsize) < 0) { rc = -1; break; }
            if (copy_tree_relative(src_root, child_rel, dst_root, err, errsize) < 0) { rc = -1; break; }
        } else if (S_ISREG(st.st_mode)) {
            char parent[PATH_MAX];
            snprintf(parent, sizeof(parent), "%s", dst);
            char *slash = strrchr(parent, '/');
            if (slash) {
                *slash = 0;
                if (mkdir_p(parent, err, errsize) < 0) { rc = -1; break; }
            }
            struct stat dst_st;
            if (lstat(dst, &dst_st) == 0) {
                if (S_ISLNK(dst_st.st_mode) || !S_ISREG(dst_st.st_mode)) {
                    set_err(err, errsize, "unsafe destination: %s", child_rel);
                    rc = -1; break;
                }
                int same = 0;
                if (same_file_content(src, dst, &same) < 0 || !same) {
                    set_err(err, errsize, "a file named %s already exists; refusing to overwrite it", child_rel);
                    rc = -1; break;
                }
            } else if (copy_file(src, dst, err, errsize) < 0) { rc = -1; break; }
        }
    }
    closedir(d);
    return rc;
}

static int check_tree_conflicts(const char *src_root, const char *rel_dir, const char *dst_root,
                                char *err, size_t errsize) {
    char src_dir[PATH_MAX];
    if (snprintf(src_dir, sizeof(src_dir), "%s/%s", src_root, rel_dir) >= (int)sizeof(src_dir)) {
        set_err(err, errsize, "path too long"); return -1;
    }
    DIR *d = opendir(src_dir);
    if (!d) return 0;
    int rc = 0;
    struct dirent *ent;
    while ((ent = readdir(d))) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        char rel[PATH_MAX], src[PATH_MAX], dst[PATH_MAX];
        if (snprintf(rel, sizeof(rel), "%s/%s", rel_dir, ent->d_name) >= (int)sizeof(rel) ||
            snprintf(src, sizeof(src), "%s/%s", src_root, rel) >= (int)sizeof(src) ||
            snprintf(dst, sizeof(dst), "%s/%s", dst_root, rel) >= (int)sizeof(dst)) {
            set_err(err, errsize, "path too long"); rc = -1; break;
        }
        struct stat st;
        if (lstat(src, &st) != 0) continue;
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            if (check_tree_conflicts(src_root, rel, dst_root, err, errsize) < 0) { rc = -1; break; }
        } else if (S_ISREG(st.st_mode)) {
            struct stat dst_st;
            if (lstat(dst, &dst_st) == 0) {
                if (S_ISLNK(dst_st.st_mode) || !S_ISREG(dst_st.st_mode)) {
                    set_err(err, errsize, "unsafe destination: %s", rel);
                    rc = -1; break;
                }
                int same = 0;
                if (same_file_content(src, dst, &same) < 0 || !same) {
                    set_err(err, errsize, "a file named %s already exists; refusing to overwrite it", rel);
                    rc = -1; break;
                }
            }
        }
    }
    closedir(d);
    return rc;
}

static int same_file_content(const char *a, const char *b, int *same) {
    *same = 0;
    struct stat sa, sb;
    if (stat(a, &sa) != 0 || stat(b, &sb) != 0) return -1;
    if (sa.st_size != sb.st_size) return 0;
    char ha[65], hb[65];
    if (rt_lan_sha256_file(a, ha, NULL, NULL, 0) < 0) return -1;
    if (rt_lan_sha256_file(b, hb, NULL, NULL, 0) < 0) return -1;
    *same = !strcmp(ha, hb);
    return 0;
}

int rt_lan_library_set_map_title(const char *mod_root, const char *map_name, const char *title,
                                 char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!mod_root || !map_name || !*map_name || !title || !*title) {
        set_err(err, errsize, "invalid map title argument");
        return -1;
    }
    char root_real[PATH_MAX];
    if (!realpath(mod_root, root_real)) {
        if (errno == ENOENT) {
            if (mkdir_p(mod_root, err, errsize) < 0) return -1;
            if (!realpath(mod_root, root_real)) { set_err(err, errsize, "overlay unavailable"); return -1; }
        } else { set_err(err, errsize, "overlay unavailable: %s", strerror(errno)); return -1; }
    }
    char dir[PATH_MAX], path[PATH_MAX];
    if (snprintf(dir, sizeof(dir), "%s/lan_titles", root_real) >= (int)sizeof(dir) ||
        snprintf(path, sizeof(path), "%s/lan_titles/%s.title", root_real, map_name) >= (int)sizeof(path)) {
        set_err(err, errsize, "path too long");
        return -1;
    }
    if (mkdir_p(dir, err, errsize) < 0) return -1;
    FILE *f = fopen(path, "w");
    if (!f) { set_err(err, errsize, "cannot write title metadata: %s", strerror(errno)); return -1; }
    fprintf(f, "%s\n", title);
    if (fclose(f) != 0) { set_err(err, errsize, "cannot write title metadata"); return -1; }
    return 0;
}

int rt_lan_library_import_bsp(const char *mod_root, const char *bsp_path,
                              char *map_name, size_t map_name_size,
                              char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!mod_root || !bsp_path) { set_err(err, errsize, "invalid import argument"); return -1; }
    const char *base = strrchr(bsp_path, '/');
    base = base ? base + 1 : bsp_path;
    if (!ends_with_bsp(base)) { set_err(err, errsize, "file is not a .bsp map"); return -1; }
    char real_src[PATH_MAX];
    if (!realpath(bsp_path, real_src)) { set_err(err, errsize, "cannot open %s: %s", bsp_path, strerror(errno)); return -1; }
    struct stat st;
    if (stat(real_src, &st) != 0 || !S_ISREG(st.st_mode)) {
        set_err(err, errsize, "not a regular file: %s", bsp_path); return -1;
    }
    char root_real[PATH_MAX];
    if (!realpath(mod_root, root_real)) {
        if (errno == ENOENT) {
            if (mkdir_p(mod_root, err, errsize) < 0) return -1;
            if (!realpath(mod_root, root_real)) { set_err(err, errsize, "overlay unavailable"); return -1; }
        } else { set_err(err, errsize, "overlay unavailable: %s", strerror(errno)); return -1; }
    }
    char dest_dir[PATH_MAX], dest[PATH_MAX];
    snprintf(dest_dir, sizeof(dest_dir), "%s/maps", root_real);
    if (mkdir_p(dest_dir, err, errsize) < 0) return -1;
    if (snprintf(dest, sizeof(dest), "%s/maps/%s", root_real, base) >= (int)sizeof(dest)) {
        set_err(err, errsize, "path too long"); return -1;
    }
    char name[128];
    map_name_from_file(base, name, sizeof(name));
    if (rt_lan_validate_relpath(base, err, errsize) < 0) return -1;
    struct stat dst_st;
    if (lstat(dest, &dst_st) == 0) {
        int same = 0;
        if (same_file_content(real_src, dest, &same) < 0 || !same) {
            set_err(err, errsize, "a map named %s already exists; refusing to overwrite it", base);
            return -1;
        }
    } else {
        if (copy_file(real_src, dest, err, errsize) < 0) return -1;
    }
    if (write_pack_sidecar(root_real, name, name, err, errsize) < 0) return -1;
    rt_paths_invalidate();
    if (map_name) snprintf(map_name, map_name_size, "%s", name);
    return 0;
}

int rt_lan_library_import_folder(const char *mod_root, const char *folder,
                                 char *pack_name, size_t pack_name_size,
                                 char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!mod_root || !folder) { set_err(err, errsize, "invalid import argument"); return -1; }
    char folder_real[PATH_MAX];
    if (!realpath(folder, folder_real)) { set_err(err, errsize, "cannot open folder: %s", strerror(errno)); return -1; }
    struct stat st;
    if (stat(folder_real, &st) != 0 || !S_ISDIR(st.st_mode)) {
        set_err(err, errsize, "not a folder: %s", folder); return -1;
    }
    char maps_src[PATH_MAX];
    snprintf(maps_src, sizeof(maps_src), "%s/maps", folder_real);
    DIR *md = opendir(maps_src);
    if (!md) { set_err(err, errsize, "folder has no maps/ directory: %s", folder); return -1; }
    // Collect map filenames and check collisions before modifying the overlay.
    char **names = NULL;
    size_t count = 0;
    struct dirent *ent;
    int failed = 0;
    char root_real[PATH_MAX];
    if (!realpath(mod_root, root_real)) {
        if (errno == ENOENT) {
            if (mkdir_p(mod_root, err, errsize) < 0) { closedir(md); return -1; }
            if (!realpath(mod_root, root_real)) {
                set_err(err, errsize, "overlay unavailable"); closedir(md); return -1;
            }
        } else { set_err(err, errsize, "overlay unavailable: %s", strerror(errno)); closedir(md); return -1; }
    }
    while ((ent = readdir(md))) {
        if (ent->d_name[0] == '.' || !ends_with_bsp(ent->d_name)) continue;
        char src[PATH_MAX];
        if (snprintf(src, sizeof(src), "%s/%s", maps_src, ent->d_name) >= (int)sizeof(src)) continue;
        struct stat fst;
        if (lstat(src, &fst) != 0 || !S_ISREG(fst.st_mode)) continue;
        char dst[PATH_MAX];
        if (snprintf(dst, sizeof(dst), "%s/maps/%s", root_real, ent->d_name) >= (int)sizeof(dst)) continue;
        if (lstat(dst, &fst) == 0) {
            int same = 0;
            if (same_file_content(src, dst, &same) < 0 || !same) {
                set_err(err, errsize, "a map named %s already exists; refusing to overwrite it", ent->d_name);
                failed = 1; break;
            }
        }
        char **grown = realloc(names, (count + 1) * sizeof(*grown));
        if (!grown) { set_err(err, errsize, "out of memory"); failed = 1; break; }
        names = grown;
        names[count] = strdup(ent->d_name);
        if (!names[count]) { set_err(err, errsize, "out of memory"); failed = 1; break; }
        ++count;
    }
    closedir(md);
    if (!failed && count == 0) {
        set_err(err, errsize, "folder contains no maps/*.bsp");
        failed = 1;
    }
    const char *pack_base = strrchr(folder_real, '/');
    pack_base = pack_base ? pack_base + 1 : folder_real;
    char pack[128];
    snprintf(pack, sizeof(pack), "%s", pack_base[0] ? pack_base : "import");
    static const char *asset_dirs[] = {"materials", "models", "sound", "particles", "scripts", "resource"};
    if (!failed) {
        for (size_t i = 0; !failed && i < sizeof(asset_dirs) / sizeof(*asset_dirs); ++i) {
            if (check_tree_conflicts(folder_real, asset_dirs[i], root_real, err, errsize) < 0) failed = 1;
        }
    }
    if (!failed) {
        char dst_maps[PATH_MAX];
        snprintf(dst_maps, sizeof(dst_maps), "%s/maps", root_real);
        if (mkdir_p(dst_maps, err, errsize) < 0) failed = 1;
        for (size_t i = 0; !failed && i < count; ++i) {
            char src[PATH_MAX], dst[PATH_MAX];
            snprintf(src, sizeof(src), "%s/maps/%s", folder_real, names[i]);
            snprintf(dst, sizeof(dst), "%s/maps/%s", root_real, names[i]);
            struct stat dst_st;
            if (lstat(dst, &dst_st) == 0) {
                int same = 0;
                if (same_file_content(src, dst, &same) == 0 && same) continue;
                set_err(err, errsize, "a map named %s already exists; refusing to overwrite it", names[i]);
                failed = 1; break;
            }
            if (copy_file(src, dst, err, errsize) < 0) failed = 1;
        }
        for (size_t i = 0; !failed && i < sizeof(asset_dirs) / sizeof(*asset_dirs); ++i) {
            if (copy_tree_relative(folder_real, asset_dirs[i], root_real, err, errsize) < 0) failed = 1;
        }
        for (size_t i = 0; !failed && i < count; ++i) {
            char name[128];
            map_name_from_file(names[i], name, sizeof(name));
            if (write_pack_sidecar(root_real, name, pack, err, errsize) < 0) failed = 1;
        }
    }
    for (size_t i = 0; i < count; ++i) free(names[i]);
    free(names);
    if (failed) return -1;
    rt_paths_invalidate();
    if (pack_name) snprintf(pack_name, pack_name_size, "%s", pack);
    return 0;
}

// ---- Manifest builder -----------------------------------------------------
static int manifest_has_path(const rt_lan_manifest *m, const char *path) {
    for (size_t i = 0; i < m->file_count; ++i)
        if (!strcasecmp(m->files[i].path, path)) return 1;
    return 0;
}

static int add_asset_tree(rt_lan_manifest *out, const char *root, const char *rel_dir,
                          const rt_lan_limits *limits, char *err, size_t errsize) {
    char dir[PATH_MAX];
    if (snprintf(dir, sizeof(dir), "%s/%s", root, rel_dir) >= (int)sizeof(dir)) {
        set_err(err, errsize, "path too long"); return -1;
    }
    // Open the directory without following a symlink at any level: a linked
    // folder could otherwise publish arbitrary files from elsewhere.
    int dfd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dfd < 0) {
        if (errno == ENOENT) return 0;
        if (errno == ELOOP) {
            set_err(err, errsize, "symlinked asset folder rejected: %s", rel_dir);
            return -1;
        }
        set_err(err, errsize, "cannot open asset folder %s: %s", rel_dir, strerror(errno));
        return -1;
    }
    DIR *d = fdopendir(dfd);
    if (!d) { close(dfd); set_err(err, errsize, "cannot read asset folder %s: %s", rel_dir, strerror(errno)); return -1; }
    struct dirent *ent;
    int rc = 0;
    while ((ent = readdir(d))) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        char rel[RT_LAN_PATH_MAX], full[PATH_MAX];
        if (snprintf(rel, sizeof(rel), "%s/%s", rel_dir, ent->d_name) >= (int)sizeof(rel) ||
            snprintf(full, sizeof(full), "%s/%s", root, rel) >= (int)sizeof(full)) {
            set_err(err, errsize, "path too long"); rc = -1; break;
        }
        struct stat st;
        if (lstat(full, &st) != 0) continue;
        if (S_ISLNK(st.st_mode)) {
            set_err(err, errsize, "symlink rejected in asset folder: %s", rel);
            rc = -1; break;
        }
        if (S_ISDIR(st.st_mode)) {
            if (add_asset_tree(out, root, rel, limits, err, errsize) < 0) { rc = -1; break; }
        } else if (S_ISREG(st.st_mode)) {
            char perr[128];
            if (rt_lan_path_allowed(rel, perr, sizeof(perr)) < 0) {
                fprintf(stderr, "[lan] skipping non-asset file: %s\n", rel);
                continue;
            }
            if (manifest_has_path(out, rel)) continue;
            if (rt_lan_manifest_add_file(out, rel, full, limits, err, errsize) < 0) { rc = -1; break; }
        }
    }
    closedir(d);
    return rc;
}

static int add_loose_assets(rt_lan_manifest *out, const char *root, const rt_lan_limits *limits,
                            char *err, size_t errsize) {
    static const char *asset_dirs[] = {"materials", "models", "sound", "particles", "scripts", "resource"};
    for (size_t i = 0; i < sizeof(asset_dirs) / sizeof(*asset_dirs); ++i) {
        if (add_asset_tree(out, root, asset_dirs[i], limits, err, errsize) < 0) return -1;
    }
    return 0;
}

// Materialise external manifest sources (Workshop maps/assets, legacy
// <game>/maps/workshop files) into the host's mod root so the host engine can
// load the selected map by name without Steam Workshop mounts. Files already
// in the root with the right content are left untouched.
int rt_lan_library_stage_manifest(const char *mod_root, const rt_lan_manifest *m,
                                  char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!mod_root || !m) { set_err(err, errsize, "invalid manifest argument"); return -1; }
    char root[PATH_MAX];
    if (!realpath(mod_root, root)) {
        if (mkdir_p(mod_root, err, errsize) < 0) return -1;
        if (!realpath(mod_root, root)) { set_err(err, errsize, "cannot resolve %s: %s", mod_root, strerror(errno)); return -1; }
    }
    for (size_t i = 0; i < m->file_count; ++i) {
        const rt_lan_file *f = &m->files[i];
        if (!f->source[0]) continue;
        if (rt_lan_path_allowed(f->path, err, errsize) < 0) return -1;
        char src[PATH_MAX];
        if (!realpath(f->source, src)) { set_err(err, errsize, "source missing: %s", f->source); return -1; }
        char dst[PATH_MAX];
        if (rt_lan_resolve_under_root(root, f->path, 1, dst, sizeof(dst), err, errsize) < 0) return -1;
        struct stat dst_st;
        if (lstat(dst, &dst_st) == 0) {
            if (S_ISLNK(dst_st.st_mode) || !S_ISREG(dst_st.st_mode)) {
                set_err(err, errsize, "unsafe destination: %s", f->path);
                return -1;
            }
            char dst_real[PATH_MAX];
            if (realpath(dst, dst_real) && !strcmp(src, dst_real)) continue;
            int same = 0;
            if (same_file_content(src, dst, &same) == 0 && same) continue;
            set_err(err, errsize, "destination already exists, refusing to overwrite: %s", f->path);
            return -1;
        }
        char parent[PATH_MAX];
        snprintf(parent, sizeof(parent), "%s", dst);
        char *slash = strrchr(parent, '/');
        if (slash) {
            *slash = 0;
            if (mkdir_p(parent, err, errsize) < 0) return -1;
        }
        char tmp[PATH_MAX + 32];
        if (snprintf(tmp, sizeof(tmp), "%s.lan-tmp-%ld", dst, (long)getpid()) >= (int)sizeof(tmp)) {
            set_err(err, errsize, "path too long");
            return -1;
        }
        if (copy_file(src, tmp, err, errsize) < 0) return -1;
        if (rename(tmp, dst) != 0) {
            set_err(err, errsize, "cannot stage %s: %s", f->path, strerror(errno));
            unlink(tmp);
            return -1;
        }
        fprintf(stderr, "[lan] staged %s from %s\n", f->path, src);
    }
    rt_paths_invalidate();
    return 0;
}

int rt_lan_library_reuse_existing_map_into(const char *mod_root, const char *dest_root,
                                           const rt_lan_manifest *manifest,
                                           char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!mod_root || !dest_root || !manifest || manifest->map_builtin || !manifest->map_name[0]) return 0;
    char rel[RT_LAN_PATH_MAX];
    if (snprintf(rel, sizeof(rel), "maps/%s.bsp", manifest->map_name) >= (int)sizeof(rel)) return 0;
    const rt_lan_file *wanted = NULL;
    for (size_t i = 0; i < manifest->file_count; ++i)
        if (!strcmp(manifest->files[i].path, rel)) { wanted = &manifest->files[i]; break; }
    if (!wanted) return 0;
    char root[PATH_MAX];
    if (!realpath(dest_root, root)) {
        if (mkdir_p(dest_root, err, errsize) < 0) return 0;
        if (!realpath(dest_root, root)) return 0;
    }
    char dest[PATH_MAX];
    if (rt_lan_resolve_under_root(root, rel, 1, dest, sizeof(dest), err, errsize) < 0) return 0;
    struct stat st;
    if (lstat(dest, &st) == 0) return 0; // client sync will verify/skip it
    char workshop_root[PATH_MAX] = "";
    rt_lan_default_workshop_root(workshop_root, sizeof(workshop_root));
    rt_lan_scan_options opt = {
        .mod_root = mod_root,
        .workshop_root = workshop_root[0] ? workshop_root : NULL,
        .show_all = 1,
    };
    rt_lan_library lib;
    if (rt_lan_library_scan(&lib, &opt, err, errsize) < 0) return 0;
    int reused = 0;
    for (size_t i = 0; i < lib.count && !reused; ++i) {
        const rt_lan_map *m = &lib.maps[i];
        if (m->source == RT_LAN_MAP_BUILTIN || m->size != wanted->size) continue;
        if (strcmp(m->name, manifest->map_name) && strcmp(m->rel_path, rel)) continue;
        char src_real[PATH_MAX];
        if (!realpath(m->source_path, src_real) || !strcmp(src_real, dest)) continue;
        char hash[65];
        if (rt_lan_sha256_file(src_real, hash, NULL, NULL, 0) < 0 || strcmp(hash, wanted->sha256)) continue;
        char parent[PATH_MAX];
        snprintf(parent, sizeof(parent), "%s", dest);
        char *slash = strrchr(parent, '/');
        if (slash) { *slash = 0; if (mkdir_p(parent, err, errsize) < 0) break; }
        if (link(src_real, dest) != 0) {
            if (copy_file(src_real, dest, err, errsize) < 0) break;
        }
        fprintf(stderr, "[lan] reusing local map %s for %s\n", m->source_path, rel);
        rt_paths_invalidate();
        reused = 1;
    }
    rt_lan_library_free(&lib);
    if (err && errsize) err[0] = 0;
    return reused;
}

int rt_lan_library_reuse_existing_map(const char *mod_root, const rt_lan_manifest *manifest,
                                      char *err, size_t errsize) {
    return rt_lan_library_reuse_existing_map_into(mod_root, mod_root, manifest, err, errsize);
}

int rt_lan_library_build_manifest(const rt_lan_library *lib, const rt_lan_map *selected,
                                  size_t selected_count, const char *host,
                                  const char *state, const char *map_name, int udp_port,
                                  const rt_lan_limits *limits, rt_lan_manifest *out,
                                  char *err, size_t errsize) {
    if (err && errsize) err[0] = 0;
    if (!lib || !out || (selected_count && !selected)) {
        set_err(err, errsize, "invalid manifest argument");
        return -1;
    }
    rt_lan_manifest_init(out);
    out->v = RT_LAN_VERSION;
    const rt_game_profile *profile = rt_game_profile_current();
    snprintf(out->game, sizeof(out->game), "%s", profile ? profile->name : "portal2");
    snprintf(out->mod, sizeof(out->mod), "%s", profile ? profile->mod : "portal2");
    snprintf(out->host, sizeof(out->host), "%s", host ? host : "");
    snprintf(out->state, sizeof(out->state), "%s", state && *state ? state : "hosting");
    snprintf(out->map, sizeof(out->map), "%s", map_name ? map_name : "");
    char primary_name[128] = "";
    if (selected_count && selected) {
        const rt_lan_map *primary = &selected[0];
        rt_lan_library_host_map_name(primary, primary_name, sizeof(primary_name));
        snprintf(out->map_name, sizeof(out->map_name), "%s", primary_name);
        snprintf(out->map_title, sizeof(out->map_title), "%s", primary->title);
        snprintf(out->map_pack, sizeof(out->map_pack), "%s", primary->pack);
        snprintf(out->workshop_id, sizeof(out->workshop_id), "%s", primary->workshop_id);
        out->map_builtin = primary->source == RT_LAN_MAP_BUILTIN;
    }
    out->udp_port = udp_port > 0 ? udp_port : RT_LAN_UDP_PORT_DEFAULT;

    int local_assets_done = 0, received_assets_done = 0;
    for (size_t i = 0; i < selected_count; ++i) {
        const rt_lan_map *m = &selected[i];
        if (m->source == RT_LAN_MAP_BUILTIN) continue;
        char host_name[128];
        rt_lan_library_host_map_name(m, host_name, sizeof(host_name));
        char rel[RT_LAN_PATH_MAX];
        snprintf(rel, sizeof(rel), "maps/%s.bsp", host_name);
        if (rt_lan_validate_relpath(rel, err, errsize) < 0) {
            rt_lan_manifest_free(out); return -1;
        }
        if (!manifest_has_path(out, rel) &&
            rt_lan_manifest_add_file(out, rel, m->source_path, limits, err, errsize) < 0) {
            rt_lan_manifest_free(out); return -1;
        }
        if (m->source == RT_LAN_MAP_LOCAL && !local_assets_done) {
            if (add_loose_assets(out, lib->mod_root, limits, err, errsize) < 0) {
                rt_lan_manifest_free(out); return -1;
            }
            local_assets_done = 1;
        } else if (m->source == RT_LAN_MAP_RECEIVED && !received_assets_done) {
            char received_root[PATH_MAX];
            if (rt_lan_overlay_root(lib->mod_root, received_root, sizeof(received_root)) < 0 ||
                add_loose_assets(out, received_root, limits, err, errsize) < 0) {
                rt_lan_manifest_free(out); return -1;
            }
            received_assets_done = 1;
        } else if (m->source == RT_LAN_MAP_STEAM_WORKSHOP) {
            // The item root is the BSP's parent, or its grandparent when the
            // BSP lives in the item's maps/ directory. This covers Workshop
            // content roots as well as legacy <game>/<mod>/maps/workshop.
            char item_root[PATH_MAX];
            snprintf(item_root, sizeof(item_root), "%s", m->source_path);
            char *slash = strrchr(item_root, '/');
            if (slash) *slash = 0;
            const char *base = strrchr(item_root, '/');
            base = base ? base + 1 : item_root;
            if (!strcmp(base, "maps") && (slash = strrchr(item_root, '/'))) *slash = 0;
            if (add_loose_assets(out, item_root, limits, err, errsize) < 0) {
                rt_lan_manifest_free(out); return -1;
            }
        } else if (m->source == RT_LAN_MAP_WORKSHOP_CACHE) {
            // Loose assets cached alongside the BSP in maps/workshop/<id>/.
            char pack_root[PATH_MAX];
            snprintf(pack_root, sizeof(pack_root), "%s", lib->mod_root);
            char cache[PATH_MAX];
            snprintf(cache, sizeof(cache), "%s/maps/workshop/%s", pack_root, m->pack);
            // Include the cache's loose asset trees under mod-root-relative paths.
            if (add_loose_assets(out, cache, limits, err, errsize) < 0) {
                rt_lan_manifest_free(out); return -1;
            }
        }
    }
    return 0;
}

static int dir_has_subdir(const char *path) {
    DIR *d = opendir(path);
    if (!d) return 0;
    struct dirent *ent;
    int found = 0;
    while ((ent = readdir(d))) {
        if (ent->d_name[0] == '.') continue;
        char sub[PATH_MAX];
        if (snprintf(sub, sizeof(sub), "%s/%s", path, ent->d_name) >= (int)sizeof(sub)) continue;
        struct stat st;
        if (lstat(sub, &st) == 0 && S_ISDIR(st.st_mode)) { found = 1; break; }
    }
    closedir(d);
    return found;
}

// Steam on macOS can keep steamapps either in the native Steam folder or
// inside Steam.AppBundle; this checkout's Portal 2 data (linux_root/game_root)
// points at the active steamapps folder, so derive the Workshop root from it
// first. Keep the standard locations as fallbacks.
static int workshop_from_steamapps_path(const char *path, char *out, size_t size) {
    if (!path || !*path) return 0;
    const char *marker = strstr(path, "/steamapps/");
    if (!marker) marker = strstr(path, "/steamapps");
    if (!marker) return 0;
    size_t prefix = (size_t)(marker - path) + strlen("/steamapps");
    char candidate[PATH_MAX];
    if (snprintf(candidate, sizeof(candidate), "%.*s/workshop/content/620", (int)prefix, path) >= (int)sizeof(candidate))
        return 0;
    if (!path_exists_dir(candidate)) return 0;
    snprintf(out, size, "%s", candidate);
    return 1;
}

static int consider_workshop_candidate(char chosen[PATH_MAX], const char *candidate) {
    if (!path_exists_dir(candidate)) return 0;
    int has_items = dir_has_subdir(candidate);
    if (!chosen[0] || has_items) snprintf(chosen, PATH_MAX, "%s", candidate);
    return has_items ? 2 : 1;   // 2: found items, can stop looking
}

static void workshop_roots_add(char roots[][PATH_MAX], size_t *count, size_t max, const char *path) {
    if (!path || !*path || *count >= max || !path_exists_dir(path)) return;
    char real[PATH_MAX];
    if (!realpath(path, real)) return;
    for (size_t i = 0; i < *count; ++i)
        if (!strcmp(roots[i], real)) return;
    snprintf(roots[(*count)++], PATH_MAX, "%s", real);
}

static void scan_steam_workshop_roots(rt_lan_library *lib, const char *preferred, int show_all,
                                      char *err, size_t errsize, int *failed) {
    char roots[8][PATH_MAX];
    size_t count = 0;
    char candidate[PATH_MAX];
    workshop_roots_add(roots, &count, sizeof(roots) / sizeof(*roots), preferred);
    if (workshop_from_steamapps_path(rt_linux_root(), candidate, sizeof(candidate)))
        workshop_roots_add(roots, &count, sizeof(roots) / sizeof(*roots), candidate);
    if (workshop_from_steamapps_path(rt_game_root(), candidate, sizeof(candidate)))
        workshop_roots_add(roots, &count, sizeof(roots) / sizeof(*roots), candidate);
    const char *home = getenv("HOME");
    if (home && *home) {
        const char *forms[] = {
            "%s/Library/Application Support/Steam/steamapps/workshop/content/620",
            "%s/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/workshop/content/620",
            "%s/.steam/steam/steamapps/workshop/content/620",
        };
        for (size_t i = 0; i < sizeof(forms) / sizeof(*forms); ++i) {
            if (snprintf(candidate, sizeof(candidate), forms[i], home) < (int)sizeof(candidate))
                workshop_roots_add(roots, &count, sizeof(roots) / sizeof(*roots), candidate);
        }
    }
    for (size_t i = 0; i < count && !*failed; ++i)
        scan_steam_workshop(lib, roots[i], show_all, err, errsize, failed);
}

int rt_lan_default_workshop_root(char *out, size_t size) {
    if (!out || !size) return 0;
    char chosen[PATH_MAX] = "";
    char candidate[PATH_MAX];
    if (workshop_from_steamapps_path(rt_linux_root(), candidate, sizeof(candidate)) &&
        consider_workshop_candidate(chosen, candidate) == 2) goto done;
    if (workshop_from_steamapps_path(rt_game_root(), candidate, sizeof(candidate)) &&
        consider_workshop_candidate(chosen, candidate) == 2) goto done;
    const char *home = getenv("HOME");
    if (home) {
        const char *forms[] = {
            "%s/Library/Application Support/Steam/steamapps/workshop/content/620",
            "%s/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/workshop/content/620",
        };
        for (size_t i = 0; i < sizeof(forms) / sizeof(*forms); ++i) {
            if (snprintf(candidate, sizeof(candidate), forms[i], home) >= (int)sizeof(candidate)) continue;
            if (consider_workshop_candidate(chosen, candidate) == 2) break;
        }
    }
done:
    if (!chosen[0]) return 0;
    snprintf(out, size, "%s", chosen);
    return 1;
}

// ---- Steam Workshop item id resolution ------------------------------------
// Portal 2's legacy portal2/maps/workshop/<folder> directories are named after
// the downloaded UGC content/manifest id, not the publishedfileid, and the BSP
// filenames are map timestamps. Steam's appworkshop_<appid>.acf maps each
// publishedfileid to its manifest, so parse it to recover the Workshop id for
// title lookups.
typedef struct {
    char manifest[32];
    char published[32];
} workshop_manifest_entry;

typedef struct {
    const char *p;
    const char *end;
    char stack[6][64];
    int depth;
    workshop_manifest_entry *entries;
    size_t count;
    size_t cap;
} acf_parser;

static int acf_is_space(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }

// Returns 1 for a string/token (copied to out), 2 for '{', 3 for '}', 0 at EOF.
static int acf_next(acf_parser *ps, char *out, size_t out_size) {
    const char *p = ps->p;
    while (p < ps->end) {
        if (acf_is_space(*p)) { ++p; continue; }
        if (p + 1 < ps->end && p[0] == '/' && p[1] == '/') {
            while (p < ps->end && *p != '\n') ++p;
            continue;
        }
        break;
    }
    ps->p = p;
    if (p >= ps->end) return 0;
    if (*p == '{') { ++ps->p; return 2; }
    if (*p == '}') { ++ps->p; return 3; }
    size_t used = 0;
    if (*p == '"') {
        ++p;
        while (p < ps->end && *p != '"') {
            char c = *p++;
            if (c == '\\' && p < ps->end) c = *p++;
            if (used + 1 < out_size) out[used++] = c;
        }
        if (p < ps->end && *p == '"') ++p;
    } else {
        while (p < ps->end && !acf_is_space(*p) && *p != '{' && *p != '}') {
            if (used + 1 < out_size) out[used++] = *p;
            ++p;
        }
    }
    out[used] = 0;
    ps->p = p;
    return 1;
}

static void acf_add_entry(acf_parser *ps, const char *manifest, const char *published) {
    if (!manifest[0] || !published[0]) return;
    for (size_t i = 0; i < ps->count; ++i) {
        if (!strcmp(ps->entries[i].manifest, manifest)) {
            snprintf(ps->entries[i].published, sizeof(ps->entries[i].published), "%s", published);
            return;
        }
    }
    if (ps->count == ps->cap) {
        size_t cap = ps->cap ? ps->cap * 2 : 64;
        workshop_manifest_entry *grown = realloc(ps->entries, cap * sizeof(*grown));
        if (!grown) return;
        ps->entries = grown;
        ps->cap = cap;
    }
    snprintf(ps->entries[ps->count].manifest, sizeof(ps->entries[ps->count].manifest), "%s", manifest);
    snprintf(ps->entries[ps->count].published, sizeof(ps->entries[ps->count].published), "%s", published);
    ++ps->count;
}

static void parse_appworkshop_acf(const char *path, workshop_manifest_entry **out, size_t *count_out) {
    *out = NULL;
    *count_out = 0;
    FILE *f = fopen(path, "rb");
    if (!f) return;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return; }
    long len = ftell(f);
    if (len <= 0 || len > 32 * 1024 * 1024) { fclose(f); return; }
    rewind(f);
    char *buf = malloc((size_t)len + 1);
    if (!buf) { fclose(f); return; }
    size_t got = fread(buf, 1, (size_t)len, f);
    fclose(f);
    buf[got] = 0;
    acf_parser ps;
    memset(&ps, 0, sizeof(ps));
    ps.p = buf;
    ps.end = buf + got;
    char tok[512];
    char pending_key[64] = "";
    int has_pending = 0;
    int rc;
    while ((rc = acf_next(&ps, tok, sizeof(tok))) != 0) {
        if (rc == 2) {
            if (has_pending && ps.depth < 6) {
                snprintf(ps.stack[ps.depth], sizeof(ps.stack[ps.depth]), "%s", pending_key);
                ++ps.depth;
            }
            has_pending = 0;
        } else if (rc == 3) {
            if (ps.depth > 0) --ps.depth;
            has_pending = 0;
        } else if (!has_pending) {
            snprintf(pending_key, sizeof(pending_key), "%s", tok);
            has_pending = 1;
        } else {
            // key/value pair: pending_key is the key in the current block.
            if (ps.depth >= 2 && (!strcasecmp(pending_key, "manifest") || !strcasecmp(pending_key, "latest_manifest"))) {
                const char *section = ps.stack[ps.depth - 2];
                const char *item = ps.stack[ps.depth - 1];
                if (!strcasecmp(section, "WorkshopItemDetails") || !strcasecmp(section, "WorkshopItemsInstalled"))
                    acf_add_entry(&ps, tok, item);
            }
            has_pending = 0;
        }
    }
    free(buf);
    *out = ps.entries;
    *count_out = ps.count;
}

static int acf_find_published(const workshop_manifest_entry *entries, size_t count,
                              const char *manifest, char *out, size_t out_size) {
    if (!manifest || !*manifest) return 0;
    for (size_t i = 0; i < count; ++i) {
        if (!strcmp(entries[i].manifest, manifest)) {
            snprintf(out, out_size, "%s", entries[i].published);
            return 1;
        }
    }
    return 0;
}

static int numeric_id_plausible(const char *s) {
    if (!s || !*s) return 0;
    size_t n = strlen(s), digits = 0;
    for (size_t i = 0; i < n; ++i) {
        if (s[i] >= '0' && s[i] <= '9') ++digits;
        else return 0;
    }
    // PublishedFileIds are currently 10 digits, but allow a little headroom;
    // 18-digit UGC manifest handles are not published file ids.
    return n >= 5 && n <= 13 && digits == n;
}

static int find_appworkshop_acf(char *out, size_t out_size) {
    const rt_game_profile *profile = rt_game_profile_current();
    const char *appid = profile && profile->app_id && *profile->app_id ? profile->app_id : "620";
    char workshop_root[PATH_MAX];
    if (rt_lan_default_workshop_root(workshop_root, sizeof(workshop_root))) {
        char *content = strstr(workshop_root, "/content/");
        if (content) {
            size_t prefix = (size_t)(content - workshop_root);
            if (snprintf(out, out_size, "%.*s/appworkshop_%s.acf", (int)prefix, workshop_root, appid) < (int)out_size) {
                FILE *f = fopen(out, "rb");
                if (f) { fclose(f); return 1; }
            }
        }
    }
    const char *roots[] = {rt_linux_root(), rt_game_root()};
    for (size_t i = 0; i < 2; ++i) {
        const char *root = roots[i];
        if (!root || !*root) continue;
        const char *marker = strstr(root, "/steamapps/");
        if (!marker) marker = strstr(root, "/steamapps");
        if (!marker) continue;
        size_t prefix = (size_t)(marker - root) + strlen("/steamapps");
        if (snprintf(out, out_size, "%.*s/workshop/appworkshop_%s.acf", (int)prefix, root, appid) < (int)out_size) {
            FILE *f = fopen(out, "rb");
            if (f) { fclose(f); return 1; }
        }
    }
    const char *home = getenv("HOME");
    if (home && *home) {
        const char *rel[] = {
            "/Library/Application Support/Steam/steamapps/workshop/appworkshop_%s.acf",
            "/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/workshop/appworkshop_%s.acf",
        };
        for (size_t i = 0; i < sizeof(rel) / sizeof(*rel); ++i) {
            char tail[PATH_MAX];
            if (snprintf(tail, sizeof(tail), rel[i], appid) >= (int)sizeof(tail)) continue;
            if (snprintf(out, out_size, "%s%s", home, tail) < (int)out_size) {
                FILE *f = fopen(out, "rb");
                if (f) { fclose(f); return 1; }
            }
        }
    }
    return 0;
}

// Portal 2's downloaded Workshop folders contain a thumbnail named
// thumb<publishedfileid>.jpg (the BSP filename is only a map timestamp). Use
// that to recover the Workshop item id without any Steam metadata file.
static int workshop_id_from_thumb_dir(const char *dir, char *out, size_t out_size) {
    if (!dir || !*dir) return 0;
    DIR *d = opendir(dir);
    if (!d) return 0;
    int found = 0;
    struct dirent *ent;
    while ((ent = readdir(d))) {
        const char *name = ent->d_name;
        if (strncasecmp(name, "thumb", 5) != 0) continue;
        const char *p = name + 5;
        const char *digits = p;
        while (*p >= '0' && *p <= '9') ++p;
        if (p == digits) continue;
        const char *dot = strrchr(p, '.');
        if (!dot || strcasecmp(dot, ".jpg")) continue;
        size_t n = (size_t)(p - digits);
        if (n < 5 || n > 13) continue;
        char id[32];
        memcpy(id, digits, n);
        id[n] = 0;
        snprintf(out, out_size, "%s", id);
        found = 1;
        break;
    }
    closedir(d);
    return found;
}

static int resolve_workshop_id_from_thumbs(const rt_lan_library *lib, const rt_lan_map *m,
                                           char *out, size_t out_size) {
    if (!m->pack[0] || !strcmp(m->pack, "local")) return 0;
    char dir[PATH_MAX];
    if (snprintf(dir, sizeof(dir), "%s/maps/workshop/%s", lib->mod_root, m->pack) < (int)sizeof(dir) &&
        workshop_id_from_thumb_dir(dir, out, out_size))
        return 1;
    // Also inspect the directory containing the source BSP when it came from a
    // Workshop folder (e.g. Steam's workshop/content/620 path).
    char parent[PATH_MAX];
    snprintf(parent, sizeof(parent), "%s", m->source_path);
    char *slash = strrchr(parent, '/');
    if (slash) {
        *slash = 0;
        if (workshop_id_from_thumb_dir(parent, out, out_size)) return 1;
        if (strlen(parent) > 6 && !strcmp(parent + strlen(parent) - 6, "/maps")) {
            parent[strlen(parent) - 5] = 0;
            if (workshop_id_from_thumb_dir(parent, out, out_size)) return 1;
        }
    }
    return 0;
}

static void resolve_workshop_ids(rt_lan_library *lib) {
    workshop_manifest_entry *entries = NULL;
    size_t entry_count = 0;
    char acf[PATH_MAX] = "";
    int found_acf = find_appworkshop_acf(acf, sizeof(acf));
    if (found_acf)
        parse_appworkshop_acf(acf, &entries, &entry_count);
    size_t resolved_count = 0;
    for (size_t i = 0; i < lib->count; ++i) {
        rt_lan_map *m = &lib->maps[i];
        m->workshop_id[0] = 0;
        char resolved[32];
        if (acf_find_published(entries, entry_count, m->pack, resolved, sizeof(resolved))) {
            snprintf(m->workshop_id, sizeof(m->workshop_id), "%s", resolved);
            ++resolved_count;
        } else if (numeric_id_plausible(m->pack)) {
            snprintf(m->workshop_id, sizeof(m->workshop_id), "%s", m->pack);
            ++resolved_count;
        } else if (resolve_workshop_id_from_thumbs(lib, m, resolved, sizeof(resolved))) {
            snprintf(m->workshop_id, sizeof(m->workshop_id), "%s", resolved);
            ++resolved_count;
        }
    }
    if (lib->count) {
        fprintf(stderr, "[lan] Workshop ids: acf=%s mappings=%zu resolved=%zu/%zu\n",
                found_acf ? acf : "(not found)", entry_count, resolved_count, lib->count);
        for (size_t i = 0; i < lib->count && i < 8; ++i) {
            const rt_lan_map *m = &lib->maps[i];
            fprintf(stderr, "[lan] map name=%s source=%d pack=%s workshop_id=%s path=%s\n",
                    m->name, (int)m->source, m->pack, m->workshop_id, m->source_path);
        }
    }
    free(entries);
}
