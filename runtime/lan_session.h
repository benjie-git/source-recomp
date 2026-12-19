// LAN received-map session: owns when the received overlay is exposed.
// Activation happens before map/connect; it stays on while connecting/loading/
// connected and ends on disconnect, failed attempt, cancel or explicit stop.
#pragma once
#include "rt.h"
#include <stdint.h>

int rt_lan_overlay_session_begin(const char *root);
int rt_lan_overlay_session_begin_at(const char *root, uint64_t now_ms);
void rt_lan_overlay_session_end(void);
void rt_lan_overlay_session_tick_at(int connected, int menu_visible, uint64_t now_ms);
int rt_lan_overlay_session_active(void);
void rt_lan_connection_poll(CPU *c, int menu_visible);   // menu_visible: main menu (GameUI) currently shown
int rt_lan_connection_state(void);   // -1 unknown, 0 disconnected, 1 connected/in game
