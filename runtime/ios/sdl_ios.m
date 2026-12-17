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
int rt_sdl_request_relative(int on);   // sdl_input.c: guest SDL_SetRelativeMouseMode path
void rt_input_nudge_mouse(void);   // sdl_input.c: switch Source out of gamepad input mode
void rt_ios_log(const char *fmt, ...);   // game_state.c: stderr + in-app developer console
void rt_ios_hw_input_note(void);
int rt_ios_hw_input_recent(void);
int rt_ios_keyboard_attached(void);
int rt_ios_mouse_attached(void);
// SDL internals, not public API: SDL_SendMouseMotion, SDL_SendKeyboardKey,
// SDL_HasGCMouse and SDL_HasGCKeyboard. Our iOS build pins SDL to 2.30.9
// (ios/deps/build.sh); re-check these declarations and semantics when bumping SDL.
extern int SDL_SendMouseMotion(SDL_Window *, int, int, int, int);
extern int SDL_SendKeyboardKey(Uint8, SDL_Scancode);
extern SDL_bool SDL_HasGCKeyboard(void);
extern SDL_bool SDL_HasGCMouse(void);
// Hardware keyboard text input. SDL only produces SDL_TEXTINPUT from its own
// hidden text field, which is never focused while the on-screen keyboard hint
// is off: GCKeyboard then delivers key events (Enter worked) but no characters.
// This small first-responder field with an empty input view receives hardware
// key text without ever raising the on-screen keyboard and posts SDL_TEXTINPUT
// directly. It is used only while a hardware keyboard is present.
static BOOL printable_text(NSString *text) {
    NSUInteger n = text.length;
    for (NSUInteger i = 0; i < n; ++i) {
        unichar u = [text characterAtIndex:i];
        uint32_t c = u;
        if (u >= 0xD800 && u <= 0xDBFF) {
            if (++i >= n) return NO;
            unichar lo = [text characterAtIndex:i];
            if (lo < 0xDC00 || lo > 0xDFFF) return NO;
            c = 0x10000 + (((uint32_t)(u - 0xD800) << 10) | (uint32_t)(lo - 0xDC00));
        } else if (u >= 0xDC00 && u <= 0xDFFF) return NO;
        if (c < 0x20 || c == 0x7F) return NO;                 // C0 and DEL
        if (c >= 0x80 && c <= 0x9F) return NO;                // C1 controls
        if (c >= 0xE000 && c <= 0xF8FF) return NO;            // private use, incl. UIKeyInput constants
        if (c >= 0xF0000 && c <= 0xFFFFD) return NO;          // supplementary private use A
        if (c >= 0x100000 && c <= 0x10FFFD) return NO;        // supplementary private use B
        if (c == 0xFFFE || c == 0xFFFF) return NO;
    }
    return YES;
}
API_AVAILABLE(ios(13.0))
@interface P2HardwareTextInput : UITextField
@property (nonatomic, assign) BOOL suppressText;
@end
static BOOL special_key_text(NSString *text) {
    static NSSet<NSString *> *special;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableSet<NSString *> *s = [NSMutableSet setWithObjects:
            UIKeyInputUpArrow, UIKeyInputDownArrow, UIKeyInputLeftArrow, UIKeyInputRightArrow,
            UIKeyInputEscape, UIKeyInputPageUp, UIKeyInputPageDown, UIKeyInputHome, UIKeyInputEnd,
            UIKeyInputDelete, nil];
        if (@available(iOS 13.4, *)) {
            [s addObjectsFromArray:@[UIKeyInputF1, UIKeyInputF2, UIKeyInputF3, UIKeyInputF4,
                UIKeyInputF5, UIKeyInputF6, UIKeyInputF7, UIKeyInputF8, UIKeyInputF9, UIKeyInputF10,
                UIKeyInputF11, UIKeyInputF12]];
        }
        special = s;
    });
    return [special containsObject:text] || [text hasPrefix:@"UIKeyInput"];
}
static NSString *last_text_sent;
static CFTimeInterval last_text_at;
static void push_text_input(NSString *text) {
    if (!text.length || special_key_text(text)) return;
    // insertText: and pressesBegan: can both report the same keystroke; send once.
    CFTimeInterval now = CACurrentMediaTime();
    if ([last_text_sent isEqualToString:text] && now - last_text_at < 0.03) return;
    last_text_sent = text;
    last_text_at = now;
    for (NSUInteger i = 0; i < text.length; ) {
        NSRange range = [text rangeOfComposedCharacterSequenceAtIndex:i];
        NSString *chunk = [text substringWithRange:range];
        i = NSMaxRange(range);
        if (!printable_text(chunk)) continue;
        const char *utf8 = chunk.UTF8String;
        if (!utf8 || !utf8[0] || strlen(utf8) >= sizeof(((SDL_TextInputEvent *)0)->text)) continue;
        SDL_Event event;
        SDL_zero(event);
        event.type = SDL_TEXTINPUT;
        event.text.windowID = game_window ? SDL_GetWindowID(game_window) : 0;
        strcpy(event.text.text, utf8);
        SDL_PushEvent(&event);
    }
}
static BOOL presses_suppress_text(NSSet<UIPress *> *presses) {
    if (@available(iOS 13.4, *)) {
        for (UIPress *press in presses) {
            UIKey *key = press.key;
            if (key && (key.modifierFlags & (UIKeyModifierCommand | UIKeyModifierControl))) return YES;
        }
    }
    return NO;
}
@implementation P2HardwareTextInput
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)insertText:(NSString *)text {
    rt_ios_hw_input_note();
    if (self.suppressText) return;
    push_text_input(text);
}
// When SDL has no GCKeyboard it receives keys from SDL_uikitview's presses
// handlers; while this field is first responder those presses come here
// instead, so forward them as SDL key events. UIKit does not always call
// insertText: for hardware key events, so also take printable text from
// press.key.characters, rejecting UIKeyInput special keys and modifiers.
- (void)forwardPresses:(NSSet<UIPress *> *)presses down:(BOOL)down {
    BOOL suppress = presses_suppress_text(presses);
    self.suppressText = suppress;
    if (@available(iOS 13.4, *)) {
        for (UIPress *press in presses) {
            if (!press.key) continue;
            if (down) {
                rt_ios_hw_input_note();
                if (!suppress) push_text_input(press.key.characters);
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
static int external_text_input_focused;
static _Atomic int keyboard_focus_requested;
static _Atomic Uint64 uikit_keyboard_ms;
static _Atomic int keyboard_was_present;
// Find the window's current first responder without relying on private API.
static UIView *first_responder_in(UIView *view) {
    if (view.isFirstResponder) return view;
    for (UIView *sub in view.subviews) {
        UIView *found = first_responder_in(sub);
        if (found) return found;
    }
    return nil;
}
// A UIKit text field that becomes first responder (a dialog field, the LAN
// pairing code field...) must edit directly with hardware keys instead of
// being routed through P2HardwareTextInput, which would steal first responder
// and push the characters to SDL. True while a UIKit text input other than our
// hidden field is active.
static BOOL external_text_input_active(UIWindow *window, UIView *owner) {
    UIView *responder = first_responder_in(window);
    return responder && responder != owner && [responder conformsToProtocol:@protocol(UIKeyInput)];
}
static void sync_hardware_keyboard(SDL_Window *window) {
    if (!window) return;
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT) return;
    UIWindow *uiwindow = info.info.uikit.window;
    if (!uiwindow) return;
    // P2_SCREEN_KEYBOARD=1 keeps the on-screen keyboard: SDL's own field is used.
    BOOL screen_keyboard = SDL_GetHintBoolean(SDL_HINT_ENABLE_SCREEN_KEYBOARD, SDL_TRUE);
    BOOL present = !screen_keyboard && (rt_ios_keyboard_attached() ||
        (atomic_load(&uikit_keyboard_ms) && SDL_GetTicks64() - atomic_load(&uikit_keyboard_ms) < 30000));
    if (!present) {
        if (hardware_text_field) {
            BOOL was_focused = hardware_text_field.isFirstResponder;
            if (was_focused) [hardware_text_field resignFirstResponder];
            [hardware_text_field removeFromSuperview];
            hardware_text_field = nil;
            rt_ios_log("[ios] hardware text input field withdrawn%s\n", was_focused ? " (resigned)" : "");
        }
        atomic_store(&keyboard_was_present, 0);
        atomic_store(&keyboard_focus_requested, 0);
        text_field_focus_state = -1;
        external_text_input_focused = 0;
        return;
    }
    if (!atomic_load(&keyboard_was_present)) {
        atomic_store(&keyboard_was_present, 1);
        atomic_store(&keyboard_focus_requested, 1);
    }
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
        hardware_text_field.hidden = YES;
    }
    if (hardware_text_field.superview != uiwindow) {
        [hardware_text_field removeFromSuperview];
        [uiwindow addSubview:hardware_text_field];
        atomic_store(&keyboard_focus_requested, 1);
    }
    BOOL external = external_text_input_active(uiwindow, hardware_text_field);
    if (external != external_text_input_focused) {
        external_text_input_focused = external;
        if (external) {
            if (hardware_text_field.isFirstResponder) [hardware_text_field resignFirstResponder];
        } else {
            atomic_store(&keyboard_focus_requested, 1);   // regain text input after the UIKit field
        }
    }
    if (external) {
        atomic_store(&keyboard_focus_requested, 0);   // a UIKit text field owns the keyboard
    } else if (atomic_exchange(&keyboard_focus_requested, 0) && !hardware_text_field.isFirstResponder) {
        hardware_text_field.hidden = NO;
        [hardware_text_field becomeFirstResponder];
    }
    int focus = hardware_text_field.isFirstResponder ? 1 : 0;
    if (focus != text_field_focus_state) {
        text_field_focus_state = focus;
        rt_ios_log("[ios] hardware text input field %s (GCKeyboard %d)\n",
                focus ? "focused" : "not focused", SDL_HasGCKeyboard() ? 1 : 0);
    }
}
// Mouse and trackpad relative motion and pointer lock are owned by SDL's
// GCMouse path (enabled by UIApplicationSupportsIndirectInputEvents in
// Info.plist). The guest engine does not enable relative mouse mode on iOS
// (it only releases it for menus/plugins), so we request it on the transitions
// into and out of gameplay, through the guest's SDL_SetRelativeMouseMode path.
// Only transitions call SDL: a release by the engine or a native plugin is not
// undone by a cached request. SDL's own prefersPointerLocked and mouse handler
// then hide/lock the pointer and send relative motion.
static _Atomic int keyboard_attached, mouse_attached;
static NSMutableSet<GCMouse *> *attached_mice;
static GCKeyboard *attached_keyboard;
static id keyboard_connect_observer, keyboard_disconnect_observer;
static id mouse_connect_observer, mouse_disconnect_observer;
static id app_active_observer, app_inactive_observer;
static _Atomic Uint64 hw_activity_ms;
static _Thread_local int touch_event_push_depth;
// Events pushed by the touch overlay are synthetic, not hardware input.
void rt_ios_touch_event_push_begin(void) { ++touch_event_push_depth; }
void rt_ios_touch_event_push_end(void) { --touch_event_push_depth; }
void rt_ios_hw_input_note(void) { atomic_store(&hw_activity_ms, SDL_GetTicks64()); }
int rt_ios_hw_input_recent(void) {
    Uint64 at = atomic_load(&hw_activity_ms);
    return at && SDL_GetTicks64() - at < 1000;
}
// Note hardware input from SDL's own event producers without reading UI state
// or replacing any GCMouse handler. Keyboard events deliver text through
// P2HardwareTextInput; they also re-arm focus for a keyboard that UIKit does
// not expose through GCKeyboard.
static int SDLCALL hardware_event_watch(void *userdata, SDL_Event *event) {
    (void)userdata;
    if (!event || touch_event_push_depth) return 1;
    switch (event->type) {
    case SDL_KEYDOWN:
        atomic_store(&uikit_keyboard_ms, SDL_GetTicks64());
        atomic_store(&keyboard_focus_requested, 1);
        rt_ios_hw_input_note();
        break;
    case SDL_TEXTINPUT:
    case SDL_MOUSEMOTION:
    case SDL_MOUSEBUTTONDOWN:
    case SDL_MOUSEBUTTONUP:
    case SDL_MOUSEWHEEL:
        rt_ios_hw_input_note();
        break;
    default:
        break;
    }
    return 1;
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
    return rt_ios_keyboard_attached() || rt_ios_mouse_attached();
}
// Track attachment from the GameController notifications: coalescedKeyboard
// and mice can stay non-nil after a keyboard/trackpad is detached, so polling
// them alone keeps the touch controls hidden forever.
static void init_device_notifications(void) {
    if (keyboard_connect_observer) return;
    SDL_AddEventWatch(hardware_event_watch, NULL);
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSOperationQueue *main = NSOperationQueue.mainQueue;
    app_active_observer = [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:main
        usingBlock:^(NSNotification *note) {
            (void)note;
            if (rt_ios_keyboard_attached()) atomic_store(&keyboard_focus_requested, 1);
            if (game_window && SDL_GetRelativeMouseMode()) {
                if (@available(iOS 14.0, *)) {
                    SDL_SysWMinfo info;
                    SDL_VERSION(&info.version);
                    if (SDL_GetWindowWMInfo(game_window, &info) && info.subsystem == SDL_SYSWM_UIKIT && info.info.uikit.window)
                        [info.info.uikit.window.rootViewController setNeedsUpdateOfPrefersPointerLocked];
                }
            }
        }];
    app_inactive_observer = [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:main
        usingBlock:^(NSNotification *note) {
            (void)note;
            atomic_store(&uikit_keyboard_ms, 0);
            atomic_store(&keyboard_focus_requested, 0);
        }];
    if (@available(iOS 14.0, *)) {
        GCKeyboard *keyboard = GCKeyboard.coalescedKeyboard;
        atomic_store(&keyboard_attached, keyboard_is_real(keyboard));
        if (keyboard_is_real(keyboard)) attached_keyboard = keyboard;
        if (keyboard) rt_ios_log("[ios] keyboard at startup: %s (vendor %s)\n",
                              keyboard_is_real(keyboard) ? "real" : "ignored virtual",
                              keyboard.vendorName.UTF8String ?: "(nil)");
        attached_mice = [NSMutableSet setWithArray:GCMouse.mice];
        atomic_store(&mouse_attached, attached_mice.count > 0);
        rt_ios_log("[ios] devices at startup: %d mouse(s), SDL GCMouse %d\n", (int)attached_mice.count, (int)SDL_HasGCMouse());
        keyboard_connect_observer = [center addObserverForName:GCKeyboardDidConnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                GCKeyboard *k = [note.object isKindOfClass:GCKeyboard.class] ? note.object : GCKeyboard.coalescedKeyboard;
                if (keyboard_is_real(k)) {
                    attached_keyboard = k;
                    atomic_store(&keyboard_attached, 1);
                    atomic_store(&keyboard_focus_requested, 1);
                    atomic_store(&uikit_keyboard_ms, 0);
                }
                rt_ios_log("[ios] keyboard %s (vendor %s)\n",
                        keyboard_is_real(k) ? "attached" : "ignored virtual", k.vendorName.UTF8String ?: "(nil)");
            }];
        keyboard_disconnect_observer = [center addObserverForName:GCKeyboardDidDisconnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                GCKeyboard *k = [note.object isKindOfClass:GCKeyboard.class] ? note.object : nil;
                if (!attached_keyboard || !k || k == attached_keyboard) {
                    attached_keyboard = nil;
                    atomic_store(&keyboard_attached, 0);
                    atomic_store(&uikit_keyboard_ms, 0);
                }
                rt_ios_log("[ios] keyboard detached\n");
            }];
        mouse_connect_observer = [center addObserverForName:GCMouseDidConnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                if (note.object) [attached_mice addObject:note.object];
                atomic_store(&mouse_attached, attached_mice.count > 0);
                rt_ios_log("[ios] mouse/trackpad attached (SDL GCMouse %d)\n", (int)SDL_HasGCMouse());
            }];
        mouse_disconnect_observer = [center addObserverForName:GCMouseDidDisconnectNotification object:nil queue:main
            usingBlock:^(NSNotification *note) {
                if (note.object) [attached_mice removeObject:note.object];
                atomic_store(&mouse_attached, attached_mice.count > 0);
                rt_ios_log("[ios] mouse/trackpad detached (SDL GCMouse %d)\n", (int)SDL_HasGCMouse());
            }];
    }
}
// GCMouse motion on SDL's handler queue (org.libsdl.input.mouse): the main
// thread publishes whether gameplay wants relative motion and the window in
// atomics, so the handler never reads game_window or the UI state unsafely.
// Rounded deltas keep slow Magic Keyboard trackpad motion (SDL's own handler
// truncates each delta to int and uses SDL_GetMouseFocus(), which can be null).
static void (^wrapped_mouse_handler)(GCMouseInput *, float, float);
static int wrapped_mice_count;
static _Atomic int pointer_motion_wanted;   // gameplay transition, not SDL's state
static _Atomic(uintptr_t) pointer_motion_window;
static _Atomic int pointer_lock_requested;
static int pointer_last_ui = 1, pointer_last_app;
static int pointer_relative_wanted = -1;
static Uint64 pointer_lock_retry_ms;
static int pointer_lock_logged = -1;
// SDL answers prefersPointerLocked from SDL_GCMouseRelativeMode(). That flag
// can stay false when the guest or a shim enabled relative mode without the
// GCMouse hook, so answer directly from the gameplay request instead.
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
    int mouse = rt_ios_mouse_attached(), keyboard = rt_ios_keyboard_attached();
    int ui = rt_ios_game_ui_visible(), app = rt_ios_app_state();
    int want = (mouse || keyboard || SDL_HasGCMouse() || atomic_load(&uikit_keyboard_ms)) && !ui && !app;
    atomic_store(&pointer_motion_window, (uintptr_t)window);
    atomic_store(&pointer_motion_wanted, want);
    if (@available(iOS 14.0, *)) {
        if (!wrapped_mouse_handler) {
            wrapped_mouse_handler = ^(GCMouseInput *mouseInput, float deltaX, float deltaY) {
                (void)mouseInput;
                if (!atomic_load_explicit(&pointer_motion_wanted, memory_order_relaxed)) return;
                SDL_Window *target = (SDL_Window *)atomic_load_explicit(&pointer_motion_window, memory_order_relaxed);
                if (!target) return;
                rt_ios_hw_input_note();
                SDL_SendMouseMotion(target, 0, 1, (int)lroundf(deltaX), (int)lroundf(-deltaY));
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
            rt_ios_log("[ios] GCMouse relative motion handler: %d mouse(s)\n", count);
        }
    }
    if (want != pointer_relative_wanted) {
        pointer_relative_wanted = want;
        int rc = rt_sdl_request_relative(want);
        if (want) rt_input_nudge_mouse();   // leave Source's gamepad input mode
        rt_ios_log("[ios] pointer lock %s: mouse %d keyboard %d ui %d app %d gcmouse %d rc %d sdl_rel %d\n",
                   want ? "requested" : "released", mouse, keyboard, ui, app, (int)SDL_HasGCMouse(),
                   rc, (int)SDL_GetRelativeMouseMode());
    } else if (!want && !ui && !app && !(mouse || keyboard || SDL_HasGCMouse()) && (!pointer_last_ui || pointer_last_app)) {
        rt_ios_log("[ios] pointer lock unavailable: mouse 0 keyboard 0 gcmouse 0 uikit_key 0\n");
    }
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
    if (uiwindow && controller) {
        if (@available(iOS 14.0, *)) {
            install_pointer_lock(controller);
            int requested = want ? 1 : 0;
            Uint64 now = SDL_GetTicks64();
            BOOL changed = atomic_load(&pointer_lock_requested) != requested;
            BOOL retry = want && !locked && now - pointer_lock_retry_ms >= 500;
            if (changed || retry) {
                atomic_store(&pointer_lock_requested, requested);
                [controller setNeedsUpdateOfPrefersPointerLocked];
                if (retry) pointer_lock_retry_ms = now;
            }
            if ((int)locked != pointer_lock_logged) {
                pointer_lock_logged = locked;
                rt_ios_log("[ios] pointer lock %s (prefers %d)\n", locked ? "locked" : "unlocked",
                           (int)controller.prefersPointerLocked);
            }
        }
    }
    pointer_last_ui = ui;
    pointer_last_app = app;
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
    sync_pointer(game_window);
    sync_hardware_keyboard(game_window);   // clavier matériel : SDL_TEXTINPUT pour la console
    int got = SDL_PollEvent(event);
    if (!got || !event) return got;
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
