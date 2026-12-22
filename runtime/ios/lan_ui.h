// iOS LAN co-op client panel (UIKit overlay): Bonjour discovery, manual
// address fallback, incremental map download and automatic connect.
#pragma once
#include <SDL.h>

// Attach the overlay to the SDL window (runtime/ios/sdl_ios.m, after the
// touch controls so it stays on top).
void rt_ios_lan_ui_attach(SDL_Window *window);
// 1 while the panel is open; touch controls hide and stop stealing touches.
int rt_ios_lan_panel_open(void);
// Keyboard actions while the panel is open (runtime/ios/sdl_ios.m).
void rt_ios_lan_ui_key_enter(void);
void rt_ios_lan_ui_key_escape(void);
// Keep the LAN overlay above the touch-controls view (called from its step).
void rt_ios_lan_ui_bring_to_front(void);
