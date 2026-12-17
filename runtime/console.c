// Console command queue and ICvar/ConCommand execution shared by macOS and
// iOS. UI threads enqueue command lines; the game thread drains them and
// invokes the engine's ConCommand callbacks or sets ConVars through ICvar.
#include "console.h"
#include "game_profile.h"
#include "modules.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CONSOLE_QUEUE_MAX 64
#define CONSOLE_LINE_MAX 512

typedef struct ConsoleItem {
    char line[CONSOLE_LINE_MAX];
    struct ConsoleItem *next;
} ConsoleItem;

static pthread_mutex_t queue_lock = PTHREAD_MUTEX_INITIALIZER;
static ConsoleItem *head, *tail;
static int queued;

int rt_console_pending(void) {
    pthread_mutex_lock(&queue_lock);
    int n = queued;
    pthread_mutex_unlock(&queue_lock);
    return n;
}

void rt_console_clear(void) {
    pthread_mutex_lock(&queue_lock);
    while (head) {
        ConsoleItem *next = head->next;
        free(head);
        head = next;
    }
    tail = NULL;
    queued = 0;
    pthread_mutex_unlock(&queue_lock);
}

int rt_console_cancel_command(const char *name) {
    if (!name || !*name) return 0;
    size_t nlen = strlen(name);
    int removed = 0;
    pthread_mutex_lock(&queue_lock);
    ConsoleItem **pp = &head;
    ConsoleItem *prev = NULL;
    while (*pp) {
        ConsoleItem *item = *pp;
        const char *line = item->line;
        while (*line == ' ' || *line == '\t') ++line;
        int match = !strncmp(line, name, nlen) &&
                    (line[nlen] == 0 || line[nlen] == ' ' || line[nlen] == '\t');
        if (match) {
            *pp = item->next;
            if (tail == item) tail = prev;
            free(item);
            --queued;
            ++removed;
        } else {
            prev = item;
            pp = &item->next;
        }
    }
    pthread_mutex_unlock(&queue_lock);
    return removed;
}

int rt_console_queue_command(const char *name, const char *arg) {
    if (!name) return 0;
    while (*name == ' ' || *name == '\t') ++name;
    size_t name_len = 0;
    while (name[name_len] && name[name_len] != ' ' && name[name_len] != '\t') ++name_len;
    if (!name_len) return 0;
    // An explicitly empty argument is sent as "" so ConVars like sv_password
    // can be cleared; NULL still means no argument at all.
    const char *arg_text = arg ? (*arg ? arg : "\"\"") : NULL;
    int n = snprintf(NULL, 0, "%.*s%s%s", (int)name_len, name, arg_text ? " " : "", arg_text ? arg_text : "");
    if (n <= 0 || n >= CONSOLE_LINE_MAX) return 0;
    ConsoleItem *item = calloc(1, sizeof(*item));
    if (!item) return 0;
    snprintf(item->line, sizeof(item->line), "%.*s%s%s", (int)name_len, name, arg_text ? " " : "", arg_text ? arg_text : "");
    for (char *p = item->line; *p; ++p)
        if (*p == '\n' || *p == '\r') { free(item); return 0; }
    pthread_mutex_lock(&queue_lock);
    if (queued >= CONSOLE_QUEUE_MAX) {
        pthread_mutex_unlock(&queue_lock);
        free(item);
        return 0;
    }
    if (tail) tail->next = item; else head = item;
    tail = item;
    ++queued;
    pthread_mutex_unlock(&queue_lock);
    return 1;
}

static int pop_line(char *line, size_t size) {
    pthread_mutex_lock(&queue_lock);
    ConsoleItem *item = head;
    if (!item) { pthread_mutex_unlock(&queue_lock); return 0; }
    head = item->next;
    if (!head) tail = NULL;
    --queued;
    snprintf(line, size, "%s", item->line);
    free(item);
    pthread_mutex_unlock(&queue_lock);
    return 1;
}

// ---- ICvar / ConCommand helpers ------------------------------------------
static uint32_t icvar;            // 0: not looked up yet (retry on next call)

uint32_t rt_console_guest_text(const char *text) {
    uint32_t address = rt_alloc((uint32_t)strlen(text) + 1);
    if (address) memcpy(GPTR(address), text, strlen(text) + 1);
    return address;
}
static int plausible(uint32_t address) { return address >= 0x10000 && address < RT_IMPORT_BASE - 64; }

uint32_t rt_console_icvar(CPU *c) {
    if (!icvar) {
        const rt_game_profile *profile = rt_game_profile_current();
        if (!profile) return 0;
        const GuestModule *vstdlib = rt_find_module("libvstdlib.so");
        uint32_t create = vstdlib ? rt_module_symbol(vstdlib, "CreateInterface") : 0;
        uint32_t text = create ? rt_console_guest_text(profile->cvar_interface) : 0;
        uint32_t args[2] = {text, 0};
        icvar = text ? rt_invoke(c, create, args, 2) : 0;
        rt_free(text);
        // Do not cache failure: libvstdlib may not be loaded yet on an early
        // call, and the interface becomes available once the engine starts.
    }
    return icvar;
}

uint32_t rt_console_find_convar(CPU *c, const char *name) {
    uint32_t cv = rt_console_icvar(c);
    if (!cv) return 0;
    uint32_t text = rt_console_guest_text(name);
    if (!text) return 0;
    uint32_t args[2] = {cv, text};
    const rt_game_profile *profile = rt_game_profile_current();
    if (!profile) { rt_free(text); return 0; }
    uint32_t base = rt_invoke(c, R32(R32(cv) + profile->find_command_base * 4), args, 2);
    rt_free(text);
    if (!plausible(base) || !plausible(R32(base + 12)) || strcmp(GPTR(R32(base + 12)), name) ||
        !plausible(R32(base + 28))) return 0;
    return base;
}

const char *rt_console_convar_string(uint32_t convar) {
    uint32_t text = R32(R32(convar + 28) + 36);
    return plausible(text) ? GPTR(text) : "";
}

int rt_console_set_convar(CPU *c, uint32_t convar, const char *value) {
    uint32_t text = rt_console_guest_text(value);
    if (!text) return 0;
    uint32_t args[2] = {convar + 24, text};
    rt_invoke(c, R32(R32(convar + 24)), args, 2);
    rt_free(text);
    return !strcmp(rt_console_convar_string(convar), value);
}

static int base_is_command(CPU *c, uint32_t base) {
    uint32_t vtable = R32(base);
    uint32_t is_command = plausible(vtable) ? R32(vtable + 2 * 4) : 0;
    if (!plausible(is_command)) return 1;
    uint32_t args[1] = {base};
    return (rt_invoke(c, is_command, args, 1) & 0xff) != 0;
}

// ConCommand: callback at +24, flags at +32 (bit 1: args callback, bit 2:
// interface callback). ConVar: IConVar vtable at +24 (SetValue at slot 0).
// CCommand = argc, argv[0] length, two 512-byte buffers, 64 pointers.
int rt_console_execute(CPU *c, const char *line) {
    if (!c || !line) return 0;
    enum { ARGV = 64, LENGTH = 512, SIZE = 8 + 2 * LENGTH + 4 * ARGV };
    char name[64] = {0};
    if (sscanf(line, "%63s", name) != 1 || !name[0] || strlen(line) >= LENGTH) return 0;
    uint32_t cv = rt_console_icvar(c);
    if (!cv) return 0;
    uint32_t text = rt_console_guest_text(name);
    if (!text) return 0;
    uint32_t args[2] = {cv, text};
    const rt_game_profile *profile = rt_game_profile_current();
    if (!profile) { rt_free(text); return 0; }
    uint32_t base = rt_invoke(c, R32(R32(cv) + profile->find_command_base * 4), args, 2);
    rt_free(text);
    if (!plausible(base) || !plausible(R32(base + 12)) || strcmp(GPTR(R32(base + 12)), name)) {
        fprintf(stderr, "[console] command %s not found\n", name);
        return 0;
    }
    if (!base_is_command(c, base)) {
        const char *value = line + strlen(name);
        while (*value == ' ' || *value == '\t') ++value;
        if (!*value) {
            fprintf(stderr, "[console] convar %s: missing value\n", name);
            return 0;
        }
        char unquoted[CONSOLE_LINE_MAX];
        if (value[0] == '"') {
            size_t vlen = strlen(value);
            if (vlen >= 2 && value[vlen - 1] == '"') {
                memcpy(unquoted, value + 1, vlen - 2);
                unquoted[vlen - 2] = 0;
                value = unquoted;
            }
        }
        fprintf(stderr, "[console] convar %s %s\n", name, value);
        if (!plausible(R32(base + 28))) return 0;
        int set_ok = rt_console_set_convar(c, base, value);
        if (!set_ok) fprintf(stderr, "[console] convar %s failed to set\n", name);
        return set_ok;
    }
    uint32_t callback = R32(base + 24);
    uint8_t bits = *(uint8_t *)GPTR(base + 32);
    if (!plausible(callback) || (bits & 4)) {
        fprintf(stderr, "[console] command %s: unexpected callback\n", name);
        return 0;
    }
    uint32_t command = rt_alloc(SIZE);
    if (!command) return 0;
    memset(GPTR(command), 0, SIZE);
    char *full = GPTR(command + 8), *argv = GPTR(command + 8 + LENGTH);
    snprintf(full, LENGTH, "%s", line);
    uint32_t argc = 0, at = 0;
    for (const char *p = line; *p && argc < ARGV;) {
        while (*p == ' ') ++p;
        if (!*p) break;
        W32(command + 8 + 2 * LENGTH + 4 * argc, command + 8 + LENGTH + at);
        while (*p && *p != ' ' && at < LENGTH - 1) argv[at++] = *p++;
        argv[at++] = 0;
        ++argc;
    }
    // m_nArgv0Size is the byte offset of the first argument in m_pArgSBuffer,
    // or 0 when there are no arguments. ArgS() returns the buffer starting at
    // this offset; it must skip the separating space so commands such as
    // `connect` receive the argument text rather than an empty string.
    const char *first_arg = line + strlen(name);
    while (*first_arg == ' ' || *first_arg == '\t') ++first_arg;
    W32(command, argc);
    W32(command + 4, argc > 1 ? (uint32_t)(first_arg - line) : 0);
    fprintf(stderr, "[console] command %s\n", line);
    if (bits & 2) rt_invoke(c, callback, &command, 1);
    else rt_invoke(c, callback, NULL, 0);
    rt_free(command);
    return 1;
}

int rt_console_drain(CPU *c, int max) {
    int ran = 0, attempts = 0;
    char line[CONSOLE_LINE_MAX];
    if (max <= 0) return 0;
    while (attempts < max && pop_line(line, sizeof(line))) {
        ++attempts;
        if (rt_console_execute(c, line)) ++ran;
    }
    return ran;
}

void rt_console_reset(void) {
    rt_console_clear();
    icvar = 0;
}
