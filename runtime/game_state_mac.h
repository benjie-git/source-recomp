// macOS game-menu visibility (IEngineVGui::IsGameUIVisible), same query as
// the iOS build (runtime/ios/game_state.c). Called from the SDL_PollEvent shim
// on the game thread, guest lock held, at most once per 100 ms.
#pragma once
#include "rt.h"

int rt_mac_game_ui_visible(void);
void rt_mac_game_state_poll(CPU *c, uint64_t now_ms);
