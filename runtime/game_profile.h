// Shared game profiles: mod/user-data folder names and the ICvar interface
// used to reach ConVars and ConCommands. The iOS build adds its touch layout
// and back-tap defaults on top (runtime/ios/game_ios.c).
#pragma once

typedef struct {
    const char *name;            // "portal2", "hl2", "portal1"
    const char *mod;             // -game folder / overlay folder name
    const char *userdata;        // folder inside Documents (iOS)
    const char *app_id;          // SteamAppId
    const char *cvar_interface;  // ICvar CreateInterface name in libvstdlib.so
    unsigned find_command_base;  // FindCommandBase slot in its vtable
} rt_game_profile;

// Profile of this name; Portal 2 for NULL, "" or an unknown name.
const rt_game_profile *rt_game_profile_named(const char *name);
// Currently running game (set by src/main.c on macOS and by the Info.plist
// reader on iOS); Portal 2 until set.
const rt_game_profile *rt_game_profile_current(void);
// Choose the current profile by name; unknown names keep Portal 2.
void rt_game_profile_set_current(const char *name);
