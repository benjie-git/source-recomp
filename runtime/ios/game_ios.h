// iOS build profile (mod/user-data folders and ICvar slots come from the
// shared runtime/game_profile.c; this adds the touch layout and back-tap
// defaults). tools/build_ios.py writes the profile name into P2Game of the
// Info.plist; nothing is guessed at run time.
#pragma once
#include "../game_profile.h"

typedef enum { RT_IOS_LAYOUT_PORTAL2, RT_IOS_LAYOUT_HL2 } rt_ios_layout;

typedef struct {
    const rt_game_profile *profile;
    rt_ios_layout layout;   // touch_controls.c layout
    int back_taps;          // back taps on by default (P2_BACKTAP absent)
} rt_ios_game;

// Profile of this name; Portal 2 for NULL, "" or an unknown name (builds
// without P2Game).
const rt_ios_game *rt_ios_game_named(const char *name);
// Profile of the running app (Info.plist, read once); Portal 2 outside iOS.
const rt_ios_game *rt_ios_current_game(void);
