// iOS build profiles (see game_ios.h). The game data (mod, userdata, appid,
// ICvar interface/index) lives in the shared runtime/game_profile.c; this file
// only adds the iOS touch layout and back-tap default and reads the P2Game
// key from the Info.plist.
#include "game_ios.h"
#include <TargetConditionals.h>
#include <stddef.h>
#include <string.h>
#if TARGET_OS_IPHONE
#include <CoreFoundation/CoreFoundation.h>
#endif

static const struct {
    const char *name;
    int back_taps;
    rt_ios_layout layout;
} ios_profiles[] = {
    // Back taps off for Half-Life 2: automatic weapons are fired by holding
    // the trigger, and an accidental shot costs ammo or alerts enemies.
    // P2_BACKTAP=1 restores them.
    {"portal2", 1, RT_IOS_LAYOUT_PORTAL2},
    {"hl2", 0, RT_IOS_LAYOUT_HL2},
    // Portal 1 uses the Source 2013 ICvar (shared profile) and Portal 2's
    // two-button portal layout.
    {"portal1", 1, RT_IOS_LAYOUT_PORTAL2},
};

static const rt_ios_game *ios_named(const rt_game_profile *profile) {
    for (size_t i = 0; profile && i < sizeof(ios_profiles) / sizeof(*ios_profiles); ++i)
        if (!strcmp(ios_profiles[i].name, profile->name)) {
            static rt_ios_game games[3];
            games[i].profile = profile;
            games[i].layout = ios_profiles[i].layout;
            games[i].back_taps = ios_profiles[i].back_taps;
            return &games[i];
        }
    return NULL;
}

const rt_ios_game *rt_ios_game_named(const char *name) {
    // Legacy builds without a P2Game key (or with an empty value) are Portal 2;
    // an unknown non-empty name has no profile (e.g. Portal Stories: Mel).
    if (!name || !name[0]) name = "portal2";
    return ios_named(rt_game_profile_named(name));
}

const rt_ios_game *rt_ios_current_game(void) {
    static const rt_ios_game *current;
    if (current) return current;
#if TARGET_OS_IPHONE
    char name[32] = "";
    CFBundleRef bundle = CFBundleGetMainBundle();
    CFTypeRef value = bundle ? CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("P2Game")) : NULL;
    if (value && CFGetTypeID(value) == CFStringGetTypeID())
        CFStringGetCString((CFStringRef)value, name, sizeof(name), kCFStringEncodingUTF8);
    rt_game_profile_set_current(name[0] ? name : "portal2");
#endif
    current = ios_named(rt_game_profile_current());
    return current;
}
