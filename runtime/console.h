// Thread-safe console command queue and shared ICvar/ConCommand helpers.
// UI threads only enqueue commands; the game thread drains the queue with the
// guest lock held (SDL_PollEvent on macOS, game_state.c poll on iOS).
#pragma once
#include "rt.h"

// Enqueue "name [arg]". Safe from any thread; never touches guest memory.
// Returns 1 if queued, 0 if rejected (empty/invalid/too long/queue full).
int rt_console_queue_command(const char *name, const char *arg);
// Commands waiting to run.
int rt_console_pending(void);
// Run at most `max` queued commands immediately on the current guest CPU.
// Returns the number executed.
int rt_console_drain(CPU *c, int max);
// Run one command line directly (used by the iOS autoexec diagnostic).
int rt_console_execute(CPU *c, const char *line);
// Drop queued commands (tests / teardown).
void rt_console_clear(void);
// Remove queued commands whose command name matches (e.g. "connect", "map").
// Returns the number removed.
int rt_console_cancel_command(const char *name);

// Copy a host string into guest memory for console/ICvar calls.
uint32_t rt_console_guest_text(const char *text);
// ICvar helpers (libvstdlib.so, game profile slots). Return 0 when the
// interface/command is not ready yet or fails validation.
uint32_t rt_console_icvar(CPU *c);
uint32_t rt_console_find_convar(CPU *c, const char *name);
const char *rt_console_convar_string(uint32_t convar);
int rt_console_set_convar(CPU *c, uint32_t convar, const char *value);

// Forget cached interface pointers and queued commands (tests).
void rt_console_reset(void);
