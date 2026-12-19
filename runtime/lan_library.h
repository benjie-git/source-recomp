// Community co-op map library: scans the user overlay and Workshop folders,
// applies the mp_coop_ filter, groups maps into packs, imports local .bsp or
// folders, and builds the share manifest for the Mac host panel.
#pragma once
#include "lan_coop.h"

typedef enum {
    RT_LAN_MAP_LOCAL = 0,          // <mod_root>/maps/<name>.bsp
    RT_LAN_MAP_WORKSHOP_CACHE = 1, // <mod_root>/maps/workshop/<id>/<name>.bsp
    RT_LAN_MAP_STEAM_WORKSHOP = 2, // Steam workshop/content/620/<id>/maps/<name>.bsp
    RT_LAN_MAP_BUILTIN = 3,        // portal2/maps/mp_coop_*.bsp inside the game VPKs
    RT_LAN_MAP_RECEIVED = 4,       // <mod_root>/lan_coop/received/<pack-id>/maps/<name>.bsp
} rt_lan_map_source;

typedef struct {
    char name[128];                  // map name, basename without .bsp
    char title[256];                 // optional display title from the BSP (may be empty)
    char rel_path[RT_LAN_PATH_MAX];  // destination path under the mod root
    char source_path[RT_LAN_PATH_MAX]; // host file to serve
    uint64_t size;
    rt_lan_map_source source;
    char pack[128];                  // pack group/folder id (import name, workshop folder, or "local")
    char workshop_id[32];            // Steam Workshop publishedfileid, resolved from workshop folder/manifest
    int co_op;                       // mp_coop_ filename or info_coop_spawn entity
    int order;                       // built-in campaign order (0 for file maps)
} rt_lan_map;

typedef struct {
    rt_lan_map *maps;
    size_t count;
    char mod_root[RT_LAN_PATH_MAX];
    char workshop_root[RT_LAN_PATH_MAX];
} rt_lan_library;

typedef struct {
    const char *mod_root;      // <user_root>/<mod>, e.g. .../userdata/portal2
    const char *workshop_root; // optional steamapps/workshop/content/620
    int show_all;              // include maps outside the mp_coop_ filter
    int include_builtin;       // include the built-in Portal 2 co-op campaign
    int builtin_only;          // scan only the built-in Portal 2 co-op campaign
    int include_default_workshop_roots; // also scan all known Steam Workshop roots
} rt_lan_scan_options;

int rt_lan_library_scan(rt_lan_library *lib, const rt_lan_scan_options *options,
                        char *err, size_t errsize);
void rt_lan_library_free(rt_lan_library *lib);

// Import helpers: write into mod_root (never touches the installed depot).
int rt_lan_library_import_bsp(const char *mod_root, const char *bsp_path,
                              char *map_name, size_t map_name_size,
                              char *err, size_t errsize);
int rt_lan_library_import_folder(const char *mod_root, const char *folder,
                                 char *pack_name, size_t pack_name_size,
                                 char *err, size_t errsize);

// Copy external manifest sources into mod_root (maps/<name>.bsp, loose assets)
// so the host engine can load Workshop/legacy maps with `map <name>`.
int rt_lan_library_stage_manifest(const char *mod_root, const rt_lan_manifest *manifest,
                                  char *err, size_t errsize);

// How a hosting selection maps to directories:
// - RT_LAN_HOST_MOD_ROOT: only local/builtin maps; serve <mod_root>, no
//   overlay session needed (the engine loads the mod root directly).
// - RT_LAN_HOST_PACK: every non-builtin map lives in the same received pack
//   (<mod_root>/lan_coop/received/<pack-id>); serve and overlay that pack
//   without copying anything.
// - RT_LAN_HOST_STAGE: mixed sources (local + external, several packs,
//   Workshop + received, ...); stage the whole manifest into an isolated
//   sessions/<pack-id> directory and serve + overlay it from there.
typedef enum {
    RT_LAN_HOST_MOD_ROOT = 0,
    RT_LAN_HOST_PACK = 1,
    RT_LAN_HOST_STAGE = 2,
} rt_lan_host_mode;
rt_lan_host_mode rt_lan_host_mode_for(const rt_lan_map *selected, size_t count);

// The received pack root (<mod_root>/lan_coop/received/<pack-id>) that a
// received map's BSP source path lives in; -1 for other sources.
int rt_lan_received_pack_root_of_source(const char *source_path, char *out, size_t out_size);

// Map name to run on the host and serve to the client. Keep the original
// basename so local, Workshop-cache and Steam Workshop copies of the same map
// share one library entry and previously downloaded files are reused.
int rt_lan_library_host_map_name(const rt_lan_map *map, char *out, size_t out_size);

// Remember which pack/Workshop item a map came from after staging it into the
// local overlay, so a later scan can still fetch its Workshop title.
int rt_lan_library_set_map_pack(const char *mod_root, const char *map_name, const char *pack,
                                char *err, size_t errsize);
int rt_lan_library_set_map_title(const char *mod_root, const char *map_name, const char *title,
                                 char *err, size_t errsize);

// Build the manifest for selected maps (and their loose assets). `map_name`
// and `state` ("hosting" or "idle") are written into the manifest header.
int rt_lan_library_build_manifest(const rt_lan_library *lib, const rt_lan_map *selected,
                                  size_t selected_count, const char *host,
                                  const char *state, const char *map_name, int udp_port,
                                  const rt_lan_limits *limits, rt_lan_manifest *out,
                                  char *err, size_t errsize);

// If the manifest's primary map already exists locally (imported, previously
// downloaded, or in a Workshop cache), make it available at its destination
// path without downloading it again. Returns 1 if reused, 0 if not found.
int rt_lan_library_reuse_existing_map(const char *mod_root, const rt_lan_manifest *manifest,
                                      char *err, size_t errsize);
// Same, but link/copy the reused map into dest_root (the LAN-only overlay).
int rt_lan_library_reuse_existing_map_into(const char *mod_root, const char *dest_root,
                                           const rt_lan_manifest *manifest,
                                           char *err, size_t errsize);

// Standard macOS Workshop path (best effort); returns 1 if it exists.
int rt_lan_default_workshop_root(char *out, size_t size);
// 1 when s looks like a Steam Workshop publishedfileid (5-13 ASCII digits).
int rt_lan_workshop_id_plausible(const char *s);
