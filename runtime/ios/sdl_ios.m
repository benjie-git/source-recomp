// SDL sur iOS : tailles en pixels pour le jeu (voir sdl_ios.h).
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <SDL.h>
#include <SDL_syswm.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "lifecycle_ios.h"
#include "scene_ios.h"
#include "lan_ui.h"
#include "settings.h"

// Échelle points -> pixels. Sur simulateur (rendu OpenGL ES logiciel,
// 0,5 image/s en 2622×1206), 1 par défaut. Sur appareil, 2 par défaut (voir
// plus bas), l'échelle native de l'écran étant 3. P2_IOS_RENDER_SCALE=1, =native
// ou une valeur entre les deux (1,5…) : moins de pixels, agrandis par l'écran
// (la vue GL prend cette échelle : rt_ios_gl_create_context, gl_ios.m).
// Sur le thread principal, directement ; sinon en attendant qu'il ait fini.
static void on_main(dispatch_block_t block) {
    if ([NSThread isMainThread]) block();
    else dispatch_sync(dispatch_get_main_queue(), block);
}
float rt_ios_render_scale(void) {
    static float scale;
    if (scale > 0) return scale;
    const char *e = getenv("P2_IOS_RENDER_SCALE");
    int native_requested = e && !strcmp(e, "native");
    float requested = e && *e && !native_requested ? (float)atof(e) : 0;
    if (e && *e && !native_requested && requested <= 1.0f) return scale = 1.0f;
#if TARGET_OS_SIMULATOR
    if (!native_requested && requested <= 1.0f) return scale = 1.0f;
#endif
    __block CGFloat native = 1;
    on_main(^{ native = UIScreen.mainScreen.nativeScale; });
    if (native <= 1) return scale = 1.0f;
    // Par défaut 2 (iPhone 15 Pro Max : 1864×860 au lieu de 2796×1290) : sans
    // plafond d'écran, 154 i/s contre 90 en natif dans sp_a2_laser_stairs ; le
    // GPU limite (mesuré par tools/ios_bench.py).
    if (!requested && !native_requested) requested = 2.0f;
    return scale = requested > 1.0f && requested < native ? requested : (float)native;
}
static int up(int v) { return (int)lroundf((float)v * rt_ios_render_scale()); }
// Taille de rendu en paysage : écran en points × échelle (résolution du jeu, ios/main_ios.c).
void rt_ios_render_size(int *w, int *h) {
    __block CGSize size = CGSizeZero;
    on_main(^{ size = UIScreen.mainScreen.bounds.size; });
    *w = up((int)fmax(size.width, size.height));
    *h = up((int)fmin(size.width, size.height));
}
static int down(int v) { return (int)lroundf((float)v / rt_ios_render_scale()); }
// Le moteur tourne en plein écran à la taille du mode d'affichage de bureau que SDL lui a donné au
// lancement (il ne reprend pas les changements de taille de la fenêtre). Quand la fenêtre n'a plus
// cette taille (moitié haute du portrait sur le Duo, écran déplié après un lancement replié), les
// positions de souris doivent être ramenées à ce que le moteur croit : sans cela, les touchers
// tombaient à côté des boutons des menus. 1 quand la fenêtre a la taille du mode.
static SDL_Window *game_window;   // pour rt_ios_scene_resync
static void engine_ratio(double *rx, double *ry) {
    *rx = *ry = 1;
    SDL_DisplayMode mode;
    int w = 0, h = 0;
    if (!game_window || SDL_GetDesktopDisplayMode(0, &mode) || mode.w <= 0 || mode.h <= 0) return;
    SDL_GetWindowSize(game_window, &w, &h);
    if (w > 0 && h > 0) { *rx = (double)mode.w / w; *ry = (double)mode.h / h; }
}
static int up_by(int v, double ratio) { return (int)lround(v * (double)rt_ios_render_scale() * ratio); }
static int down_by(int v, double ratio) { return (int)lround(v / (double)rt_ios_render_scale() / ratio); }
void rt_ios_view_set_scale(void *uiview, float wanted) {
    UIView *view = (__bridge UIView *)uiview;
    if (!view || fabs(view.contentScaleFactor - wanted) <= 0.01) return;
    view.contentScaleFactor = wanted;   // contentsScale de la couche (et drawableSize par SDL)
    [view setNeedsLayout];
    [view layoutIfNeeded];
}

void rt_ios_touch_controls_attach(SDL_Window *window);
void rt_ios_game_state_poll(void);
int rt_ios_game_ui_visible(void);   // game_state.c: menus/loading or gameplay
int rt_ios_lan_panel_open(void);   // lan_ui.m: LAN co-op panel displayed
int rt_ios_pointer_active(void);   // touch_controls.m: pointer hover has reached the overlay
void rt_input_nudge_mouse(void);   // sdl_input.c: switch Source out of gamepad input mode
void rt_ios_hw_input_note(void);
int rt_ios_hw_input_recent(void);
extern int SDL_SendMouseMotion(SDL_Window *, int, int, int, int);
extern int SDL_SendKeyboardKey(Uint8, SDL_Scancode);
extern SDL_bool SDL_HasGCKeyboard(void);
// Hardware keyboard text input. SDL only produces SDL_TEXTINPUT from its own
// hidden text field, which is never focused while the on-screen keyboard hint
// is off: GCKeyboard then delivers key events (Enter worked) but no characters.
// This small first-responder field with an empty input view receives hardware
// key text without ever raising the on-screen keyboard and posts SDL_TEXTINPUT
// directly. Backspace and Enter still arrive as ordinary key events through
// SDL's GCKeyboard handler.
API_AVAILABLE(ios(13.0))
@interface P2HardwareTextInput : UITextField
@end
static NSString *last_text_sent;
static CFTimeInterval last_text_at;
static void push_text_input(NSString *text) {
    if (!text.length) return;
    CFTimeInterval now = CACurrentMediaTime();
    // insertText: and pressesBegan: can both report the same keystroke; send once.
    if ([last_text_sent isEqualToString:text] && now - last_text_at < 0.03) return;
    last_text_sent = text;
    last_text_at = now;
    for (NSUInteger i = 0; i < text.length; ) {
        NSRange range = [text rangeOfComposedCharacterSequenceAtIndex:i];
        NSString *chunk = [text substringWithRange:range];
        i = NSMaxRange(range);
        const char *utf8 = chunk.UTF8String;
        if (!utf8 || !utf8[0] || (unsigned char)utf8[0] < ' ' || strlen(utf8) >= sizeof(((SDL_TextInputEvent *)0)->text)) continue;
        SDL_Event event;
        SDL_zero(event);
        event.type = SDL_TEXTINPUT;
        event.text.windowID = game_window ? SDL_GetWindowID(game_window) : 0;
        strcpy(event.text.text, utf8);
        SDL_PushEvent(&event);
    }
}
@implementation P2HardwareTextInput
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)insertText:(NSString *)text {
    rt_ios_hw_input_note();
    if (rt_ios_lan_panel_open()) return;
    push_text_input(text);
}
// When SDL has no GCKeyboard it receives keys from SDL_uikitview's presses
// handlers; while this field is first responder those presses come here
// instead, so forward them as SDL key events. UIPress.key.characters also
// gives the typed text with the keyboard layout and modifiers applied.
- (void)forwardPresses:(NSSet<UIPress *> *)presses down:(BOOL)down {
    if (@available(iOS 13.4, *)) {
        for (UIPress *press in presses) {
            if (!press.key) continue;
            if (down) {
                rt_ios_hw_input_note();
                if (!rt_ios_lan_panel_open()) push_text_input(press.key.characters);
            }
            if (!SDL_HasGCKeyboard())
                SDL_SendKeyboardKey(down ? SDL_PRESSED : SDL_RELEASED, (SDL_Scancode)press.key.keyCode);
        }
    }
}
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    [self forwardPresses:presses down:YES];
    [super pressesBegan:presses withEvent:event];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    [self forwardPresses:presses down:NO];
    [super pressesEnded:presses withEvent:event];
}
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    [self forwardPresses:presses down:NO];
    [super pressesCancelled:presses withEvent:event];
}
@end
static P2HardwareTextInput *hardware_text_field;
static int text_field_focus_state = -1;   // -1 unknown, 0 not focused, 1 focused
static void sync_hardware_keyboard(SDL_Window *window) {
    if (!window) return;
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT) return;
    UIWindow *uiwindow = info.info.uikit.window;
    if (!uiwindow) return;
    // P2_SCREEN_KEYBOARD=1 keeps the on-screen keyboard: SDL's own field is used.
    if (SDL_GetHintBoolean(SDL_HINT_ENABLE_SCREEN_KEYBOARD, SDL_TRUE)) return;
    // Always keep a text input responder ready: some iPad keyboards deliver
    // key presses through UIKit without appearing in GCKeyboard.coalescedKeyboard.
    if (!hardware_text_field) {
        hardware_text_field = [[P2HardwareTextInput alloc] initWithFrame:CGRectMake(-2, -2, 1, 1)];
        hardware_text_field.backgroundColor = UIColor.clearColor;
        hardware_text_field.alpha = 0.01;
        hardware_text_field.autocorrectionType = UITextAutocorrectionTypeNo;
        hardware_text_field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        hardware_text_field.spellCheckingType = UITextSpellCheckingTypeNo;
        hardware_text_field.smartQuotesType = UITextSmartQuotesTypeNo;
        hardware_text_field.smartDashesType = UITextSmartDashesTypeNo;
        hardware_text_field.inputView = [[UIView alloc] init];   // never show the on-screen keyboard
        hardware_text_field.inputAssistantItem.leadingBarButtonGroups = @[];
        hardware_text_field.inputAssistantItem.trailingBarButtonGroups = @[];
        [uiwindow addSubview:hardware_text_field];
    } else if (hardware_text_field.superview != uiwindow) {
        [hardware_text_field removeFromSuperview];
        [uiwindow addSubview:hardware_text_field];
    }
    // Keep text input enabled even if SDL's hidden field or a keyboard
    // notification turned it off.
    SDL_EventState(SDL_TEXTINPUT, SDL_ENABLE);
    SDL_EventState(SDL_TEXTEDITING, SDL_ENABLE);
    if (!hardware_text_field.isFirstResponder) {
        hardware_text_field.hidden = NO;
        [hardware_text_field becomeFirstResponder];
    }
    int focus = hardware_text_field.isFirstResponder ? 1 : 0;
    if (focus != text_field_focus_state) {
        text_field_focus_state = focus;
        fprintf(stderr, "[ios] hardware text input field %s (GCKeyboard %d)\n",
                focus ? "focused" : "not focused", SDL_HasGCKeyboard() ? 1 : 0);
    }
}
// Mouse and trackpad. SDL's own GCMouse motion handler only sends events in
// relative mouse mode, and UIPointerInteraction never reaches SDL's view while
// the touch overlay covers it. Wrap each connected GCMouse's movement handler
// to send relative motion directly in gameplay; menus keep SDL's absolute
// pointer. The touch overlay has its own UIPointerInteraction for trackpads
// reported as pointer touches rather than GCMouse. Buttons and scroll stay
// with SDL's GCMouse handlers.
static void (^wrapped_mouse_handler)(GCMouseInput *, float, float);
static int wrapped_mice_count;
static _Atomic Uint64 gcmouse_motion_ms;
int rt_ios_gcmouse_recent(void) {
    Uint64 at = atomic_load(&gcmouse_motion_ms);
    return at && SDL_GetTicks64() - at < 200;
}
static BOOL pointer_motion_wanted(void) {
    return !rt_ios_game_ui_visible() && !rt_ios_app_state() && !rt_ios_lan_panel_open();
}
static _Atomic int pointer_lock_requested;
static Uint64 pointer_lock_retry_ms;
static _Atomic int keyboard_attached, mouse_attached;
static NSMutableSet<GCMouse *> *attached_mice;
static id keyboard_connect_observer, keyboard_disconnect_observer;
static id mouse_connect_observer, mouse_disconnect_observer;
static _Atomic Uint64 hw_activity_ms;
void rt_ios_hw_input_note(void) { atomic_store(&hw_activity_ms, SDL_GetTicks64()); }
int rt_ios_hw_input_recent(void) {
    Uint64 at = atomic_load(&hw_activity_ms);
    return at && SDL_GetTicks64() - at < 1000;
}
// Xcode 27's Device Hub "Simulate Hardware Keyboard" exposes a virtual
// "Generic Keyboard" even with no keyboard attached; real keyboard events then
// lose their connect/disconnect notifications. Ignore that virtual device.
static BOOL keyboard_is_real(GCKeyboard *keyboard) {
    if (!keyboard) return NO;
    NSString *vendor = keyboard.vendorName;
    return !(vendor && [vendor isEqualToString:@"Generic Keyboard"]);
}
int rt_ios_keyboard_attached(void) { return atomic_load(&keyboard_attached); }
int rt_ios_mouse_attached(void) { return atomic_load(&mouse_attached); }
int rt_ios_pointing_input_attached(void) {
    return rt_ios_keyboard_attached() || rt_ios_mouse_attached() || rt_ios_pointer_active();
}
// Track attachment from the GameController notifications: coalescedKeyboard
// and mice can stay non-nil after a keyboard/trackpad is detached, so polling
// them alone keeps the touch controls hidden forever.
static void init_device_notifications(void) {
    if (keyboard_connect_observer) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSOperationQueue *main = NSOperationQueue.mainQueue;
    if (@available(iOS 14.0, *)) {
        GCKeyboard *keyboard = GCKeyboard.coalescedKeyboard;
        atomic_store(&keyboard_attached, keyboard_is_real(keyboard));
        if (keyboard) fprintf(stderr, "[ios] keyboard at startup: %s (vendor %s)\n",
                              keyboard_is_real(keyboard) ? "real" : "ignored virtual",
                              keyboard.vendorName.UTF8String ?: "(nil)");
        attached_mice = [NSMutableSet setWithArray:GCMouse.mice];
        atomic_store(&mouse_attached, attached_mice.count > 0);
        fprintf(stderr, "[ios] devices at startup: %d mouse(s)\n", (int)attached_mice.count);
        keyboard_connect_observer = [center addObserverForName:GCKeyboardDidConnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                GCKeyboard *k = [note.object isKindOfClass:GCKeyboard.class] ? note.object : GCKeyboard.coalescedKeyboard;
                if (keyboard_is_real(k)) atomic_store(&keyboard_attached, 1);
                fprintf(stderr, "[ios] keyboard %s (vendor %s)\n",
                        keyboard_is_real(k) ? "attached" : "ignored virtual", k.vendorName.UTF8String ?: "(nil)");
            }];
        keyboard_disconnect_observer = [center addObserverForName:GCKeyboardDidDisconnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                (void)note;
                atomic_store(&keyboard_attached, keyboard_is_real(GCKeyboard.coalescedKeyboard));
                fprintf(stderr, "[ios] keyboard detached\n");
            }];
        mouse_connect_observer = [center addObserverForName:GCMouseDidConnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                if (note.object) [attached_mice addObject:note.object];
                atomic_store(&mouse_attached, attached_mice.count > 0);
                fprintf(stderr, "[ios] mouse/trackpad attached\n");
            }];
        mouse_disconnect_observer = [center addObserverForName:GCMouseDidDisconnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                if (note.object) [attached_mice removeObject:note.object];
                atomic_store(&mouse_attached, attached_mice.count > 0);
                fprintf(stderr, "[ios] mouse/trackpad detached\n");
            }];
    }
}
static void install_pointer_lock(UIViewController *controller) {
    if (!controller) return;
    if (@available(iOS 14.0, *)) {
        static Class done;
        Class cls = [controller class];
        if (done == cls) return;
        done = cls;
        SEL sel = @selector(prefersPointerLocked);
        Method method = class_getInstanceMethod(cls, sel);
        if (!method) return;
        IMP original = method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^BOOL(id self) {
            if (atomic_load(&pointer_lock_requested)) return YES;
            return ((BOOL (*)(id, SEL))original)(self, sel);
        });
        method_setImplementation(method, replacement);
    }
}
static void sync_pointer(SDL_Window *window) {
    if (!window) return;
    BOOL gcmouse = NO;
    if (@available(iOS 14.0, *)) gcmouse = GCMouse.mice.count > 0;
    if (gcmouse) {
        if (!wrapped_mouse_handler) {
            wrapped_mouse_handler = ^(GCMouseInput *mouseInput, float deltaX, float deltaY) {
                (void)mouseInput;
                if (!pointer_motion_wanted() || !game_window) return;
                rt_ios_hw_input_note();
                atomic_store(&gcmouse_motion_ms, SDL_GetTicks64());
                SDL_SendMouseMotion(game_window, 0, 1, (int)lroundf(deltaX), (int)lroundf(-deltaY));
            };
        }
        int count = 0;
        for (GCMouse *m in GCMouse.mice) {
            if (!m.mouseInput) continue;
            ++count;
            if (m.mouseInput.mouseMovedHandler != wrapped_mouse_handler)
                m.mouseInput.mouseMovedHandler = wrapped_mouse_handler;
        }
        if (count != wrapped_mice_count) {
            wrapped_mice_count = count;
            fprintf(stderr, "[ios] mouse connected: relative motion in gameplay (%d)\n", count);
        }
    } else if (wrapped_mice_count) {
        wrapped_mice_count = 0;
        atomic_store(&gcmouse_motion_ms, 0);
        fprintf(stderr, "[ios] mouse disconnected\n");
    }
    // Pointer lock: keeps the pointer hidden and gives unbounded motion (the
    // cursor can no longer reach a screen edge). Requested only during gameplay,
    // when a keyboard, mouse/trackpad or pointer hover is present; menus keep
    // the absolute pointer.
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    UIWindow *uiwindow = NULL;
    UIViewController *controller = nil;
    BOOL locked = NO;
    if (SDL_GetWindowWMInfo(window, &info) && info.subsystem == SDL_SYSWM_UIKIT && info.info.uikit.window) {
        uiwindow = info.info.uikit.window;
        controller = uiwindow.rootViewController;
        if (@available(iOS 14.0, *)) locked = uiwindow.windowScene.pointerLockState.isLocked;
    }
    BOOL mouse = rt_ios_mouse_attached(), keyboard = rt_ios_keyboard_attached();
    BOOL pointer = mouse || keyboard || rt_ios_pointer_active();
    BOOL want_relative = pointer && pointer_motion_wanted();
    static int relative = -1;
    if ((int)want_relative != relative) {
        if (SDL_SetRelativeMouseMode(want_relative ? SDL_TRUE : SDL_FALSE) == 0) {
            relative = want_relative;
            if (want_relative) rt_input_nudge_mouse();   // leave Source's gamepad input mode
            fprintf(stderr, "[ios] pointer lock %s (%s)\n", want_relative ? "requested" : "released",
                    mouse ? "mouse" : keyboard ? "keyboard" : "trackpad");
        }
    }
    // SDL only requests UIKit's pointer lock when its GCMouse path is active;
    // trackpads reported as pointer touches never enable it. Request pointer
    // lock on the SDL view controller directly: it keeps the cursor hidden and
    // gives unbounded relative motion instead of stopping at the screen edge.
    if (uiwindow && controller) {
        if (@available(iOS 14.0, *)) {
            install_pointer_lock(controller);
            int wanted = want_relative ? 1 : 0;
            Uint64 now = SDL_GetTicks64();
            BOOL changed = atomic_load(&pointer_lock_requested) != wanted;
            // UIKit can refuse or drop the lock (app switch, system UI, LAN
            // panel): keep asking periodically while gameplay wants it.
            BOOL retry = wanted && !locked && now - pointer_lock_retry_ms >= 500;
            if (changed || retry) {
                atomic_store(&pointer_lock_requested, wanted);
                [controller setNeedsUpdateOfPrefersPointerLocked];
                if (retry) pointer_lock_retry_ms = now;
            }
            static int logged_lock = -1;
            if ((int)locked != logged_lock) {
                logged_lock = locked;
                fprintf(stderr, "[ios] pointer lock %s\n", locked ? "locked" : "unlocked");
            }
        }
    }
}
SDL_Window *rt_ios_create_window(const char *title, int x, int y, int w, int h, Uint32 flags) {
    if (rt_ios_render_scale() > 1) flags |= SDL_WINDOW_ALLOW_HIGHDPI;
    rt_ios_lifecycle_init();   // pause en arrière-plan (lifecycle_ios.m)
    // SDK 27 : la fenêtre doit appartenir à la scène (scene_ios.m), sinon elle
    // reste détachée (noire) et en portrait. SDL 2.30 crée l'UIWindow sans scène :
    // on attend la scène avant, et on l'y rattache dès la création.
    rt_ios_scene_wait(5);
    rt_ios_scene_ignore_screen_changes();   // plier le Duo débranche un écran : SDL plantait
    init_device_notifications();
    SDL_Window *window = SDL_CreateWindow(title, x, y, down(w), down(h), flags);
    rt_ios_scene_adopt(window);
    game_window = window;
    rt_ios_touch_controls_attach(window);   // commandes tactiles (touch_controls.m)
    rt_ios_lan_ui_attach(window);           // LAN co-op (lan_ui.m), au-dessus
    return window;
}
void rt_ios_get_window_size(SDL_Window *window, int *w, int *h) {
    int pw = 0, ph = 0;
    SDL_GetWindowSize(window, &pw, &ph);
    if (w) *w = up(pw);
    if (h) *h = up(ph);
}
void rt_ios_set_window_size(SDL_Window *window, int w, int h) { SDL_SetWindowSize(window, down(w), down(h)); }
static void mode_up(SDL_DisplayMode *mode) { mode->w = up(mode->w); mode->h = up(mode->h); }
int rt_ios_set_window_display_mode(SDL_Window *window, const SDL_DisplayMode *mode) {
    if (!mode) return SDL_SetWindowDisplayMode(window, NULL);
    SDL_DisplayMode m = *mode; m.w = down(m.w); m.h = down(m.h);
    return SDL_SetWindowDisplayMode(window, &m);
}
int rt_ios_get_window_display_mode(SDL_Window *window, SDL_DisplayMode *mode) {
    int r = SDL_GetWindowDisplayMode(window, mode); if (!r && mode) mode_up(mode); return r;
}
int rt_ios_get_current_display_mode(int display, SDL_DisplayMode *mode) {
    int r = SDL_GetCurrentDisplayMode(display, mode); if (!r && mode) mode_up(mode); return r;
}
int rt_ios_get_desktop_display_mode(int display, SDL_DisplayMode *mode) {
    int r = SDL_GetDesktopDisplayMode(display, mode); if (!r && mode) mode_up(mode); return r;
}
int rt_ios_get_display_bounds(int display, SDL_Rect *rect) {
    int r = SDL_GetDisplayBounds(display, rect);
    if (!r && rect) { rect->x = up(rect->x); rect->y = up(rect->y); rect->w = up(rect->w); rect->h = up(rect->h); }
    return r;
}
Uint32 rt_ios_get_mouse_state(int *x, int *y) {
    int px = 0, py = 0;
    Uint32 buttons = SDL_GetMouseState(&px, &py);
    double rx, ry;
    engine_ratio(&rx, &ry);
    if (x) *x = up_by(px, rx);
    if (y) *y = up_by(py, ry);
    return buttons;
}
void rt_ios_warp_mouse_in_window(SDL_Window *window, int x, int y) {
    double rx, ry;
    engine_ratio(&rx, &ry);
    SDL_WarpMouseInWindow(window, down_by(x, rx), down_by(y, ry));
}

// Positions absolues et tailles de fenêtre en pixels ; les déplacements
// relatifs (visée) gardent leur échelle, pour ne pas tripler la sensibilité.
int rt_ios_poll_event(SDL_Event *event) {
    rt_ios_pause_while_inactive();   // app quittée : attendre son retour (lifecycle_ios.m)
    rt_ios_scene_resync(game_window);   // taille de la fenêtre SDL = celle de sa vue (scene_ios.m)
    rt_ios_game_state_poll();   // menus/chargement ou partie (game_state.c), pour les commandes tactiles
    sync_pointer(game_window);   // trackpad/souris : relatif en partie, absolu dans les menus
    sync_hardware_keyboard(game_window);   // clavier matériel : SDL_TEXTINPUT pour la console
    int got;
    for (;;) {
        got = SDL_PollEvent(event);
        if (!got || !event) return got;
        if (rt_ios_lan_panel_open()) {
            BOOL keyboard = event->type == SDL_KEYDOWN || event->type == SDL_KEYUP ||
                            event->type == SDL_TEXTINPUT || event->type == SDL_TEXTEDITING ||
                            event->type == SDL_KEYMAPCHANGED;
            if (keyboard) {
                if (event->type == SDL_KEYDOWN && !event->key.repeat) {
                    SDL_Keycode sym = event->key.keysym.sym;
                    SDL_Scancode sc = event->key.keysym.scancode;
                    if (sym == SDLK_RETURN || sym == SDLK_KP_ENTER ||
                        sc == SDL_SCANCODE_RETURN || sc == SDL_SCANCODE_KP_ENTER)
                        rt_ios_lan_ui_key_enter();
                    else if (sym == SDLK_ESCAPE || sc == SDL_SCANCODE_ESCAPE)
                        rt_ios_lan_ui_key_escape();
                }
                // The join panel owns the keyboard while open: don't pass
                // keys or text input through to the Source menus/HUD.
                continue;
            }
        }
        break;
    }
    double rx, ry;
    engine_ratio(&rx, &ry);
    if (rt_ios_render_scale() <= 1 && rx == 1 && ry == 1) return got;
    switch (event->type) {
    case SDL_MOUSEMOTION: event->motion.x = up_by(event->motion.x, rx); event->motion.y = up_by(event->motion.y, ry); break;
    case SDL_MOUSEBUTTONDOWN: case SDL_MOUSEBUTTONUP:
        event->button.x = up_by(event->button.x, rx); event->button.y = up_by(event->button.y, ry); break;
    case SDL_WINDOWEVENT:
        if (event->window.event == SDL_WINDOWEVENT_RESIZED || event->window.event == SDL_WINDOWEVENT_SIZE_CHANGED) {
            event->window.data1 = up(event->window.data1); event->window.data2 = up(event->window.data2);
        }
        break;
    default: break;
    }
    return got;
}
#endif
