#include "game_profile.h"
#include <stddef.h>
#include <stdio.h>
#include <string.h>

static const rt_game_profile profiles[] = {
    // Portal 2: IAppSystem has 8 entries, then AllocateDLLIdentifier,
    // Register/UnregisterConCommand, UnregisterConCommands, GetCommandLineValue:
    // FindCommandBase is slot 13 (checked in the translated code and SAR).
    {"portal2", "portal2", "portal2-userdata", "620", "VEngineCvar007", 13, "Portal 2 Natif"},
    // Source 2013 (Half-Life 2, Portal 1): IAppSystem has 5 entries, so
    // FindCommandBase is slot 10; ICvar is VEngineCvar004.
    {"hl2", "hl2_complete", "hl2-userdata", "220", "VEngineCvar004", 10, "Half-Life 2 Natif"},
    {"portal1", "portal", "portal-userdata", "400", "VEngineCvar004", 10, "Portal Natif"},
};

static char current[32];

const rt_game_profile *rt_game_profile_named(const char *name) {
    for (size_t i = 0; name && name[0] && i < sizeof(profiles) / sizeof(*profiles); ++i)
        if (!strcmp(profiles[i].name, name)) return &profiles[i];
    return NULL;
}

void rt_game_profile_set_current(const char *name) {
    const rt_game_profile *profile = rt_game_profile_named(name);
    if (profile) snprintf(current, sizeof(current), "%s", profile->name);
    else current[0] = 0;
}

const rt_game_profile *rt_game_profile_current(void) {
    return rt_game_profile_named(current[0] ? current : NULL);
}
