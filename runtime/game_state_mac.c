#include "game_state_mac.h"
#include "lan_session.h"
#include "modules.h"
#include "posix.h"
#include <TargetConditionals.h>
#include <stdio.h>
#if !TARGET_OS_IPHONE

static uint32_t engine_vgui;      // guest IEngineVGui (0: not looked up yet)
static int ui_visible = 1;        // menus at startup
static uint64_t next_query, next_lookup;

int rt_mac_game_ui_visible(void) { return ui_visible; }

static void poll_ui(CPU *c, uint64_t now) {
    if (now < next_query) return;
    next_query = now + 100;
    if (!engine_vgui) {
        if (now < next_lookup) return;
        next_lookup = now + 1000;
        const GuestModule *engine = rt_find_module("engine.so");
        uint32_t create = engine ? rt_module_symbol(engine, "CreateInterface") : 0;
        static uint32_t name;
        if (!name && (name = rt_alloc(sizeof("VEngineVGui001"))))
            memcpy(GPTR(name), "VEngineVGui001", sizeof("VEngineVGui001"));
        if (!create || !name) return;
        uint32_t args[2] = {name, 0};
        engine_vgui = rt_invoke(c, create, args, 2);
        if (!engine_vgui) return;
    }
    uint32_t method = R32(R32(engine_vgui) + 3 * 4);
    int visible = (rt_invoke(c, method, &engine_vgui, 1) & 0xff) != 0;
    if (visible != ui_visible) {
        fprintf(stderr, "[lan] game UI %s\n", visible ? "visible" : "hidden");
        ui_visible = visible;
    }
    rt_lan_connection_poll(c, visible);
}

void rt_mac_game_state_poll(CPU *c, uint64_t now_ms) {
    if (!c) return;
    poll_ui(c, now_ms);
}

#else
int rt_mac_game_ui_visible(void) { return 1; }
void rt_mac_game_state_poll(CPU *c, uint64_t now_ms) { (void)c; (void)now_ms; }
#endif
