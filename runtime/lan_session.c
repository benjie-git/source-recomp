#include "lan_session.h"
#include "game_profile.h"
#include "modules.h"
#include "posix.h"
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#define LAN_PENDING_MS 60000ull
// Disconnect grace: the engine keeps tearing the map down (sound streams,
// materials) after IsInGame/IsConnected drop, and removing the session files
// mid-shutdown leaves the old map's audio looping in the main menu. Anchor
// the countdown on the main menu actually being visible (the moment the old
// GameUI-based flow used) and only detach one second later.
#define LAN_DISCONNECT_GRACE_MS 1000ull
// Safety net when the menu never becomes visible after a disconnect.
#define LAN_DISCONNECT_MAX_MS 60000ull
#define VENGINECLIENT_IFACE "VEngineClient015"

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int session_state;   // 0 idle, 1 pending connection, 2 connected
static uint64_t started_ms, disconnect_ms, disconnected_ms;
static uint32_t engine_client;
static uint64_t next_lookup;
static _Atomic int connection = -1;

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000ull);
}

int rt_lan_overlay_session_begin_at(const char *root, uint64_t now) {
    if (!root || !*root) {
        rt_lan_overlay_session_end();
        return 0;
    }
    if (rt_paths_lan_overlay_activate(root) < 0) return -1;
    pthread_mutex_lock(&lock);
    session_state = 1;
    started_ms = now;
    disconnect_ms = 0;
    pthread_mutex_unlock(&lock);
    return 0;
}

int rt_lan_overlay_session_begin(const char *root) {
    return rt_lan_overlay_session_begin_at(root, now_ms());
}

void rt_lan_overlay_session_end(void) {
    pthread_mutex_lock(&lock);
    int had = session_state != 0;
    session_state = 0;
    started_ms = 0;
    disconnect_ms = 0;
    pthread_mutex_unlock(&lock);
    if (had) rt_paths_lan_overlay_deactivate();
}

int rt_lan_overlay_session_active(void) {
    pthread_mutex_lock(&lock);
    int active = session_state != 0;
    pthread_mutex_unlock(&lock);
    return active;
}

void rt_lan_overlay_session_tick_at(int connected, int menu_visible, uint64_t now) {
    int deactivate = 0, old_state;
    pthread_mutex_lock(&lock);
    old_state = session_state;
    if (session_state == 1) {
        if (connected > 0) {
            session_state = 2;
            disconnect_ms = 0;
            disconnected_ms = 0;
        } else if (now > started_ms && now - started_ms > LAN_PENDING_MS) {
            session_state = 0;
            started_ms = 0;
            deactivate = 1;
        }
    } else if (session_state == 2) {
        if (connected > 0) {
            disconnect_ms = 0;
            disconnected_ms = 0;
        } else {
            if (!disconnected_ms) disconnected_ms = now;
            if (menu_visible && !disconnect_ms) disconnect_ms = now;
            if ((disconnect_ms && now >= disconnect_ms &&
                 now - disconnect_ms >= LAN_DISCONNECT_GRACE_MS) ||
                (now >= disconnected_ms && now - disconnected_ms >= LAN_DISCONNECT_MAX_MS)) {
                session_state = 0;
                started_ms = 0;
                disconnect_ms = 0;
                disconnected_ms = 0;
                deactivate = 1;
            }
        }
    }
    pthread_mutex_unlock(&lock);
    if (old_state != session_state)
        fprintf(stderr, "[lan] overlay session %d -> %d\n", old_state, session_state);
    if (deactivate) rt_paths_lan_overlay_deactivate();
}

void rt_lan_connection_poll(CPU *c, int menu_visible) {
    if (!c) return;
    const rt_game_profile *profile = rt_game_profile_current();
    if (!profile || !profile->name || strcmp(profile->name, "portal2")) {
        atomic_store(&connection, -1);
        return;
    }
    uint64_t now = now_ms();
    if (!engine_client) {
        if (now >= next_lookup) {
            next_lookup = now + 1000;
            const GuestModule *engine = rt_find_module("engine.so");
            uint32_t create = engine ? rt_module_symbol(engine, "CreateInterface") : 0;
            static uint32_t name;
            if (!name && (name = rt_alloc(sizeof(VENGINECLIENT_IFACE))))
                memcpy(GPTR(name), VENGINECLIENT_IFACE, sizeof(VENGINECLIENT_IFACE));
            if (create && name) {
                uint32_t args[2] = {name, 0};
                engine_client = rt_invoke(c, create, args, 2);
            }
        }
        if (!engine_client) {
            rt_lan_overlay_session_tick_at(atomic_load(&connection), menu_visible, now);
            return;
        }
    }
    uint32_t vtable = R32(engine_client);
    // Portal 2 VEngineClient015: IsInGame=25, IsConnected=26,
    // IsDrawingLoadingImage=27. Together they cover the whole LAN session,
    // including loading and level transitions.
    uint32_t in_game = R32(vtable + 25 * 4);
    uint32_t connected = R32(vtable + 26 * 4);
    uint32_t loading = R32(vtable + 27 * 4);
    if (!in_game || !connected || !loading) {
        rt_lan_overlay_session_tick_at(atomic_load(&connection), menu_visible, now);
        return;
    }
    uint32_t args[1] = {engine_client};
    int active = ((rt_invoke(c, in_game, args, 1) | rt_invoke(c, connected, args, 1) |
                   rt_invoke(c, loading, args, 1)) & 0xff) != 0;
    int previous = atomic_exchange(&connection, active ? 1 : 0);
    if (previous != (active ? 1 : 0))
        fprintf(stderr, "[lan] engine connection %d -> %d\n", previous, active ? 1 : 0);
    rt_lan_overlay_session_tick_at(active, menu_visible, now);
}

int rt_lan_connection_state(void) { return atomic_load(&connection); }
