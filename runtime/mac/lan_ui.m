// Mac LAN co-op panel: Host tab (map library, import, host/stop lifecycle, HTTP
// transfer server and Bonjour publication) and Join tab (Bonjour browsing,
// manifest sync and connect to another Mac host). UI callbacks
// only enqueue console commands; the game thread drains them in
// runtime/sdl_input.c. Host work that may block the emulated game runs while
// the guest lock is released.
#import <Cocoa/Cocoa.h>
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <stdbool.h>
#include <limits.h>
#include <netdb.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include "game_profile.h"
#include "game_state_mac.h"
#include "lan_coop.h"
#include "lan_library.h"
#include "lan_session.h"
#include "console.h"
#include "steam.h"

extern const char *rt_user_root(void);
extern int rt_client_dll_present(void);
extern unsigned rt_guest_suspend(void);
extern void rt_guest_resume(unsigned saved);
void rt_mac_lan_ui_poll(void);
void rt_mac_lan_ui_toggle(void);

static _Atomic int toggle_requested;
static void set_host_error(NSString *title, NSString *message);

static BOOL mac_lan_button_enabled(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:@"P2LanCoopButton"];
    if (value) return [value boolValue];
    const char *env = getenv("P2_LAN_UI");
    return env && *env && strcmp(env, "0") != 0;
}

static NSString *client_dll_missing_message(void) {
    if (rt_client_dll_present()) return nil;
    const char *user = rt_user_root();
    NSString *target = (user && *user)
        ? [NSString stringWithFormat:@"%s/portal2/bin/client.dll", user]
        : @"<user data>/portal2/bin/client.dll";
    return [NSString stringWithFormat:
        @"LAN co-op needs Portal 2's Windows client.dll (portal2/bin/client.dll) for the signon CRC check. "
        @"Single-player still works without it.\n"
        @"In the Steam console (steam://open/console), type download_depot 620 624, wait for "
        @"“Depot download complete”, then re-run ./setup.sh --game portal2 or rebuild the app.\n"
        @"Target file: %@", target];
}

static NSString *format_size(uint64_t bytes) {
    if (bytes >= 1024ull * 1024ull * 1024ull)
        return [NSString stringWithFormat:@"%.2f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0)];
    if (bytes >= 1024ull * 1024ull)
        return [NSString stringWithFormat:@"%.1f MB", (double)bytes / (1024.0 * 1024.0)];
    if (bytes >= 1024ull)
        return [NSString stringWithFormat:@"%.1f KB", (double)bytes / 1024.0];
    return [NSString stringWithFormat:@"%llu B", (unsigned long long)bytes];
}

// Ask the running Steam client which installed folder belongs to each
// subscribed Workshop item. Portal 2's legacy UGC folders are named by their
// UGC manifest handle, so the folder basename maps that handle back to a
// publishedfileid even when appworkshop_620.acf is absent.
static NSDictionary<NSString *, NSString *> *steam_subscribed_folder_ids(void) {
    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    const char *path = steam_dylib_path();
    if (!path || !*path) return map;
    void *h = dlopen(path, RTLD_NOLOAD | RTLD_NOW);
    if (!h) h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) return map;
    void *(*SteamUGC)(void) = (void *(*)(void))dlsym(h, "SteamAPI_SteamUGC_v016");
    if (!SteamUGC) SteamUGC = (void *(*)(void))dlsym(h, "SteamAPI_SteamUGC_v014");
    uint32_t (*num_subs)(void *) = (uint32_t (*)(void *))dlsym(h, "SteamAPI_ISteamUGC_GetNumSubscribedItems");
    uint32_t (*subs)(void *, uint64_t *, uint32_t) = (uint32_t (*)(void *, uint64_t *, uint32_t))dlsym(h, "SteamAPI_ISteamUGC_GetSubscribedItems");
    bool (*install)(void *, uint64_t, uint64_t *, char *, uint32_t, uint32_t *) =
        (bool (*)(void *, uint64_t, uint64_t *, char *, uint32_t, uint32_t *))dlsym(h, "SteamAPI_ISteamUGC_GetItemInstallInfo");
    if (!SteamUGC || !num_subs || !subs || !install) { dlclose(h); return map; }
    void *ugc = SteamUGC();
    if (!ugc) { dlclose(h); return map; }
    uint32_t n = num_subs(ugc);
    if (!n) { dlclose(h); return map; }
    uint64_t *ids = calloc(n, sizeof(*ids));
    if (!ids) { dlclose(h); return map; }
    uint32_t got = subs(ugc, ids, n);
    int logged = 0;
    for (uint32_t i = 0; i < got; ++i) {
        uint64_t size = 0;
        char folder[PATH_MAX] = "";
        uint32_t stamp = 0;
        if (!install(ugc, ids[i], &size, folder, sizeof(folder), &stamp)) continue;
        NSString *base = [[NSString stringWithUTF8String:folder] lastPathComponent];
        if (base.length) map[base] = [NSString stringWithFormat:@"%llu", (unsigned long long)ids[i]];
        if (logged < 8) {
            fprintf(stderr, "[lan] subscribed %llu folder=%s\n", (unsigned long long)ids[i], folder);
            ++logged;
        }
    }
    free(ids);
    dlclose(h);
    return map;
}

static NSString *host_name(void) {
    NSString *name = NSHost.currentHost.localizedName;
    if (!name.length) name = NSUserName();
    return name.length ? name : @"Mac";
}

static NSString *txt_value(NSDictionary<NSString *, NSData *> *txt, NSString *key) {
    NSData *d = txt[key];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}

// The map table's checkbox is purely visual: row clicks are handled by the
// NSTableView action so clicking anywhere in a row toggles the checkmark.
@interface P2ClickThroughButton : NSButton
@end
@implementation P2ClickThroughButton
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
@end

static const NSUInteger LAN_PAIRING_LENGTH = 4;

static NSString *pairing_digits(NSString *text) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length && out.length < LAN_PAIRING_LENGTH; ++i) {
        unichar c = [text characterAtIndex:i];
        if (c >= '0' && c <= '9') [out appendFormat:@"%C", c];
    }
    return out;
}

static int address_score(uint32_t ip) {
    if ((ip >> 24) == 127 || ip == 0 || (ip >> 24) == 0) return -1; // loopback / unspecified
    if ((ip >> 16) == 0xa9fe) return 0;                              // 169.254 link-local
    if ((ip >> 16) == 0xc0a8 || (ip >> 24) == 10 ||
        (ip >> 20) == 0xac1) return 3;                               // private LAN
    return 2;
}

// Source A2S_INFO probe: wait until the host's listen server answers on UDP
// before queuing `connect`.
static int host_udp_ready(const char *host, int port) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_DGRAM;
    if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return 0;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) { freeaddrinfo(res); return 0; }
    struct timeval tv = {0, 300000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr = ((const struct sockaddr_in *)res->ai_addr)->sin_addr;
    freeaddrinfo(res);
    static const unsigned char query[] = {
        0xff, 0xff, 0xff, 0xff, 'T', 'S', 'o', 'u', 'r', 'c', 'e', ' ',
        'E', 'n', 'g', 'i', 'n', 'e', ' ', 'Q', 'u', 'e', 'r', 'y', 0
    };
    unsigned char reply[64];
    int ready = 0;
    sendto(fd, query, sizeof(query), 0, (const struct sockaddr *)&addr, sizeof(addr));
    ssize_t n = recv(fd, reply, sizeof(reply), 0);
    if (n >= 9 && reply[0] == 0xff && reply[1] == 0xff && reply[2] == 0xff && reply[3] == 0xff && reply[4] == 'A') {
        unsigned char challenged[sizeof(query) + 4];
        memcpy(challenged, query, sizeof(query));
        memcpy(challenged + sizeof(query), reply + 5, 4);
        sendto(fd, challenged, sizeof(challenged), 0, (const struct sockaddr *)&addr, sizeof(addr));
        n = recv(fd, reply, sizeof(reply), 0);
    }
    if (n >= 5 && reply[0] == 0xff && reply[1] == 0xff && reply[2] == 0xff && reply[3] == 0xff) ready = 1;
    close(fd);
    return ready;
}

@interface P2MacJoinEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *mapName;
@property (nonatomic, copy) NSString *state;
@property (nonatomic, copy) NSString *error;
@property (nonatomic, copy) NSString *remoteGame;
@property (nonatomic, copy) NSString *remoteMod;
@property (nonatomic) int port;
@property (nonatomic) int udpPort;
@property (nonatomic) uint64_t totalBytes;
@property (nonatomic) size_t fileCount;
@property (nonatomic) BOOL infoValid;
@property (nonatomic) BOOL infoLoaded;
@property (nonatomic) BOOL infoFetching;
@property (nonatomic) int infoAttempts;
@property (nonatomic) BOOL builtinHost;   // hosted from TXT record, no HTTP server
@property (nonatomic) BOOL needsPairingCode;  // /v1/info answered HTTP 401 without a valid code
@end
@implementation P2MacJoinEntry
@end

@interface P2MacPendingBlock : NSObject
@property (nonatomic) NSTimeInterval deadline;
@property (nonatomic, copy) dispatch_block_t block;
@end
@implementation P2MacPendingBlock
@end

@interface P2MacLanManager : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSNetServiceDelegate,
                                      NSNetServiceBrowserDelegate, NSTabViewDelegate, NSWindowDelegate, NSTextFieldDelegate> {
@public
    _Atomic int _joinActive;
    _Atomic int _joinCancel;
}
@property (nonatomic, strong) NSWindow *gameWindow;
@property (nonatomic, strong) NSButton *overlayButton;
@property (nonatomic, strong) NSButton *showButtonCheckbox;
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSTabView *tabs;
@property (nonatomic, strong) NSTextField *clientDllWarning;
@property (nonatomic, strong) NSTabViewItem *hostTab;
@property (nonatomic, strong) NSTabViewItem *joinTab;
@property (nonatomic, strong) NSTableView *table;
@property (nonatomic, strong) NSScrollView *scroll;
@property (nonatomic, strong) NSTextField *summaryLabel;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSView *hostTopRow;
@property (nonatomic, strong) NSView *hostCodeContainer;
@property (nonatomic, strong) NSTextField *hostCodeLabel;
@property (nonatomic, strong) NSButton *hostButton;
@property (nonatomic, strong) NSButton *stopButton;
@property (nonatomic, strong) NSSegmentedControl *mapTabs;
@property (nonatomic, strong) NSButton *refreshButton;
@property (nonatomic, strong) NSButton *importButton;
@property (nonatomic, strong) NSNetService *service;
@property (nonatomic, copy) NSString *publishedHostName;
@property (nonatomic, copy) NSString *pairingCode;
@property (nonatomic, strong) NSString *localIP;
@property (nonatomic) BOOL panelFromF8;
@property (nonatomic) BOOL suppressJoinSelectionFocus;
@property (nonatomic) BOOL hosting;
@property (nonatomic) BOOL preparingHost;
@property (nonatomic) BOOL waitingForClient;
@property (nonatomic, copy) NSString *pendingMapName;
@property (nonatomic, copy) NSString *pendingMapDisplay;
@property (nonatomic) BOOL pendingMapIsBuiltin;
@property (nonatomic, copy) NSString *hostOverlayRoot;
@property (nonatomic, copy) NSString *hostStageDir;
@property (nonatomic) BOOL hostedMapStarted;
@property (nonatomic) BOOL hostSessionActive;
@property (nonatomic) BOOL hostConnectedOnce;
@property (nonatomic) BOOL hostDisconnectEnded;
// A join's connect command is queued right before the panel hides; keep the
// overlay session alive while the engine connects (window close must not end
// it), and drop the guard once connected or after the pending timeout.
@property (nonatomic) BOOL joinConnectPending;
@property (nonatomic) double joinConnectDeadline;
@property (nonatomic, copy) NSString *lastQueueError;
@property (nonatomic) int httpPort;
@property (nonatomic) rt_lan_server *server;
@property (nonatomic) rt_lan_manifest manifest;
@property (nonatomic) BOOL manifestValid;
@property (nonatomic) rt_lan_library library;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *checked;
@property (nonatomic, strong) NSString *modRoot;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *workshopTitles;
@property (nonatomic) NSUInteger titleRequestGeneration;
// Join tab.
@property (nonatomic, strong) NSTableView *joinTable;
@property (nonatomic, strong) NSScrollView *joinScroll;
@property (nonatomic, strong) NSButton *joinBrowseButton;
@property (nonatomic, strong) NSTextField *joinPairingField;
@property (nonatomic, strong) NSTextField *joinDetailLabel;
@property (nonatomic, strong) NSTextField *joinStatusLabel;
@property (nonatomic, strong) NSProgressIndicator *joinProgress;
@property (nonatomic, strong) NSButton *joinButton;
@property (nonatomic, strong) NSButton *cancelJoinButton;
@property (nonatomic, strong) NSMutableArray<P2MacJoinEntry *> *joinEntries;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNetService *> *joinServices;
@property (nonatomic, strong) NSNetServiceBrowser *browser;
@property (nonatomic, strong) P2MacJoinEntry *selectedJoinEntry;
@property (nonatomic) BOOL browsing;
@property (nonatomic) NSTimeInterval browseStartedAt;
@property (nonatomic) NSTimeInterval nextBrowseAttempt;
@property (nonatomic) NSUInteger joinGeneration;
@property (nonatomic) NSUInteger refreshGeneration;
// SDL pumps AppKit events with nextEventMatchingMask without running the main
// run loop/dispatch queue, so background work posts UI blocks here and -tick
// drains them on the game thread.
@property (nonatomic, strong) NSMutableArray<dispatch_block_t> *pendingMain;
@property (nonatomic, strong) NSMutableArray<P2MacPendingBlock *> *delayedMain;
@end

@implementation P2MacLanManager
+ (instancetype)shared {
    static P2MacLanManager *shared;
    if (!shared) shared = [P2MacLanManager new];
    return shared;
}
- (instancetype)init {
    self = [super init];
    if (self) {
        self.checked = [NSMutableArray array];
        self.workshopTitles = [NSMutableDictionary dictionary];
        self.joinEntries = [NSMutableArray array];
        self.joinServices = [NSMutableDictionary dictionary];
        self.pendingMain = [NSMutableArray array];
        self.delayedMain = [NSMutableArray array];
        rt_lan_manifest_init(&_manifest);
    }
    return self;
}

- (NSString *)computeModRoot {
    const rt_game_profile *profile = rt_game_profile_current();
    if (!profile) return nil;
    const char *user = rt_user_root();
    if (user && *user)
        return [NSString stringWithFormat:@"%s/%s", user, profile->mod];
    if (!profile->app_name) return nil;
    return [NSHomeDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/Application Support/%s/userdata/%s", profile->app_name, profile->mod]];
}

- (void)enqueueMain:(dispatch_block_t)block {
    if (!block) return;
    dispatch_block_t copied = [block copy];
    @synchronized(self) {
        [self.pendingMain addObject:copied];
    }
}

- (BOOL)queueConsoleCommand:(const char *)name arg:(const char *)arg {
    if (rt_console_queue_command(name, arg)) return YES;
    fprintf(stderr, "[lan] console queue failed: %s\n", name);
    self.lastQueueError = [NSString stringWithFormat:@"Could not queue console command: %s", name];
    return NO;
}

- (BOOL)restoreHostCvars {
    BOOL ok = YES;
    ok &= [self queueConsoleCommand:"sv_lan" arg:"0"];
    ok &= [self queueConsoleCommand:"sv_allowdownload" arg:"1"];
    ok &= [self queueConsoleCommand:"sv_password" arg:""];
    ok &= [self queueConsoleCommand:"sv_cheats" arg:"0"];
    ok &= [self queueConsoleCommand:"mp_wait_for_other_player_notconnecting_timeout" arg:"10"];
    ok &= [self queueConsoleCommand:"mp_wait_for_other_player_timeout" arg:"10"];
    return ok;
}

- (void)scheduleAfter:(NSTimeInterval)delay block:(dispatch_block_t)block {
    if (!block) return;
    P2MacPendingBlock *pending = [P2MacPendingBlock new];
    pending.deadline = NSDate.date.timeIntervalSinceReferenceDate + delay;
    pending.block = [block copy];
    @synchronized(self) {
        [self.delayedMain addObject:pending];
    }
}

- (void)drainMainWork {
    // Also service NSRunLoop sources (NSNetServiceBrowser/NSNetService
    // resolution) which SDL's event pump does not run.
    [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate date]];
    NSArray<dispatch_block_t> *blocks = nil;
    @synchronized(self) {
        blocks = [self.pendingMain copy];
        [self.pendingMain removeAllObjects];
    }
    for (dispatch_block_t block in blocks) block();
    NSTimeInterval now = NSDate.date.timeIntervalSinceReferenceDate;
    NSMutableArray<P2MacPendingBlock *> *due = nil;
    @synchronized(self) {
        for (P2MacPendingBlock *p in self.delayedMain) {
            if (p.deadline <= now) {
                if (!due) due = [NSMutableArray array];
                [due addObject:p];
            }
        }
        if (due) [self.delayedMain removeObjectsInArray:due];
    }
    for (P2MacPendingBlock *p in due) p.block();
}

- (void)ensureWindowAndButton {
    if (!self.gameWindow || !self.gameWindow.isVisible) {
        self.gameWindow = nil;
        for (NSWindow *w in NSApp.windows) {
            if (!w.isVisible || w == self.panel || [w isKindOfClass:NSPanel.class]) continue;
            if (w.contentView) { self.gameWindow = w; break; }
        }
    }
    if (!self.gameWindow) return;
    if (!mac_lan_button_enabled()) {
        self.overlayButton.hidden = YES;
        return;
    }
    if (self.overlayButton.superview != self.gameWindow.contentView) {
        if (!self.overlayButton) {
            self.overlayButton = [NSButton buttonWithTitle:@"LAN Co-op" target:self action:@selector(buttonClicked:)];
            self.overlayButton.bezelStyle = NSBezelStyleRounded;
            self.overlayButton.controlSize = NSControlSizeSmall;
            self.overlayButton.font = [NSFont systemFontOfSize:11];
        }
        [self.overlayButton removeFromSuperview];
        NSView *content = self.gameWindow.contentView;
        CGFloat w = 92, h = 24, margin = 10;
        self.overlayButton.frame = NSMakeRect(content.bounds.size.width - w - margin, content.bounds.size.height - h - margin, w, h);
        self.overlayButton.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
        [content addSubview:self.overlayButton];
    }
    BOOL inMenu = rt_mac_game_ui_visible() && rt_lan_connection_state() != 1 &&
                  !rt_lan_overlay_session_active() && !self.hostedMapStarted;
    BOOL showButton = inMenu && !(self.panel && self.panel.isVisible);
    self.overlayButton.hidden = !showButton;
}

- (NSButton *)makeButton:(NSString *)title action:(SEL)action {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:action];
    b.bezelStyle = NSBezelStyleRounded;
    return b;
}

- (void)buildPanelIfNeeded {
    if (self.panel) return;
    NSRect frame = NSMakeRect(0, 0, 620, 560);
    NSPanel *p = [[NSPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                     NSWindowStyleMaskUtilityWindow | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    p.title = @"LAN Co-op";
    p.releasedWhenClosed = NO;
    p.level = NSFloatingWindowLevel;
    p.minSize = NSMakeSize(520, 420);
    p.delegate = self;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationDidBecomeActive:)
                                                 name:NSApplicationDidBecomeActiveNotification
                                               object:nil];
    self.panel = p;

    NSView *content = p.contentView;
    self.showButtonCheckbox = [NSButton checkboxWithTitle:@"Show LAN Co-op button" target:self action:@selector(showButtonToggled:)];
    self.showButtonCheckbox.state = mac_lan_button_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    self.showButtonCheckbox.font = [NSFont systemFontOfSize:11];
    self.showButtonCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.showButtonCheckbox];
    self.tabs = [[NSTabView alloc] init];
    self.tabs.delegate = self;
    self.tabs.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.tabs];
    self.clientDllWarning = [NSTextField wrappingLabelWithString:@""];
    self.clientDllWarning.selectable = YES;
    self.clientDllWarning.font = [NSFont systemFontOfSize:11];
    self.clientDllWarning.textColor = NSColor.systemOrangeColor;
    self.clientDllWarning.hidden = YES;
    self.clientDllWarning.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.clientDllWarning];
    [NSLayoutConstraint activateConstraints:@[
        [self.tabs.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:8],
        [self.tabs.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-8],
        [self.tabs.topAnchor constraintEqualToAnchor:content.topAnchor constant:8],
        [self.tabs.bottomAnchor constraintEqualToAnchor:self.showButtonCheckbox.topAnchor constant:-4],
        [self.showButtonCheckbox.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:10],
        [self.showButtonCheckbox.bottomAnchor constraintEqualToAnchor:self.clientDllWarning.topAnchor constant:-4],
        [self.clientDllWarning.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:10],
        [self.clientDllWarning.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-10],
        [self.clientDllWarning.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8],
    ]];

    NSView *hostView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 580, 490)];
    self.hostTab = [[NSTabViewItem alloc] initWithIdentifier:@"host"];
    self.hostTab.label = @"Host";
    self.hostTab.view = hostView;
    [self.tabs addTabViewItem:self.hostTab];

    NSView *joinView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 580, 490)];
    self.joinTab = [[NSTabViewItem alloc] initWithIdentifier:@"join"];
    self.joinTab.label = @"Join";
    self.joinTab.view = joinView;
    [self.tabs addTabViewItem:self.joinTab];

    NSStackView *root = [[NSStackView alloc] init];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 8;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [hostView addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:hostView.leadingAnchor constant:8],
        [root.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor constant:-8],
        [root.topAnchor constraintEqualToAnchor:hostView.topAnchor constant:8],
        [root.bottomAnchor constraintEqualToAnchor:hostView.bottomAnchor constant:-8],
    ]];

    NSStackView *top = [[NSStackView alloc] init];
    top.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    top.spacing = 8;
    self.mapTabs = [NSSegmentedControl segmentedControlWithLabels:@[@"Built-in maps", @"Workshop maps"]
                                                     trackingMode:NSSegmentSwitchTrackingSelectOne
                                                           target:self
                                                           action:@selector(mapTabChanged:)];
    self.mapTabs.selectedSegment = 0;
    [top addArrangedSubview:self.mapTabs];
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [top addArrangedSubview:spacer];
    self.refreshButton = [self makeButton:@"Refresh" action:@selector(refreshClicked:)];
    self.importButton = [self makeButton:@"Import map…" action:@selector(importClicked:)];
    [top addArrangedSubview:self.refreshButton];
    [top addArrangedSubview:self.importButton];
    [root addArrangedSubview:top];
    [top.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;
    self.hostTopRow = top;

    self.table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    struct { NSString *ident, *title; CGFloat width; } cols[] = {
        {@"use", @"Use", 36}, {@"map", @"Map", 180}, {@"source", @"Source", 110},
        {@"size", @"Size", 72},
    };
    for (size_t i = 0; i < sizeof(cols) / sizeof(*cols); ++i) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:cols[i].ident];
        col.title = cols[i].title;
        col.width = cols[i].width;
        if ([cols[i].ident isEqualToString:@"use"]) col.resizingMask = NSTableColumnNoResizing;
        [self.table addTableColumn:col];
    }
    self.table.rowHeight = 22;
    self.table.usesAlternatingRowBackgroundColors = YES;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.target = self;
    self.table.action = @selector(tableRowClicked:);
    self.table.allowsMultipleSelection = NO;
    self.scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.scroll.documentView = self.table;
    self.scroll.hasVerticalScroller = YES;
    self.scroll.borderType = NSBezelBorder;
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:self.scroll];
    [self.scroll.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;
    [self.scroll.heightAnchor constraintGreaterThanOrEqualToConstant:200].active = YES;
    [self.scroll setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];

    // While hosting, the map chooser is replaced by a large centered pairing
    // code that the joining device types in.
    NSView *codeBox = [[NSView alloc] init];
    codeBox.translatesAutoresizingMaskIntoConstraints = NO;
    codeBox.hidden = YES;
    NSTextField *codeCaption = [NSTextField labelWithString:@"Pairing code"];
    codeCaption.font = [NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
    codeCaption.textColor = NSColor.secondaryLabelColor;
    codeCaption.alignment = NSTextAlignmentCenter;
    codeCaption.translatesAutoresizingMaskIntoConstraints = NO;
    self.hostCodeLabel = [NSTextField labelWithString:@""];
    self.hostCodeLabel.font = [NSFont monospacedDigitSystemFontOfSize:56 weight:NSFontWeightBold];
    self.hostCodeLabel.alignment = NSTextAlignmentCenter;
    self.hostCodeLabel.selectable = YES;
    self.hostCodeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [codeBox addSubview:codeCaption];
    [codeBox addSubview:self.hostCodeLabel];
    [root addArrangedSubview:codeBox];
    self.hostCodeContainer = codeBox;
    [NSLayoutConstraint activateConstraints:@[
        [codeBox.heightAnchor constraintEqualToConstant:200],
        [codeBox.widthAnchor constraintEqualToAnchor:root.widthAnchor],
        [codeCaption.centerXAnchor constraintEqualToAnchor:codeBox.centerXAnchor],
        [codeCaption.topAnchor constraintEqualToAnchor:codeBox.topAnchor constant:16],
        [self.hostCodeLabel.centerXAnchor constraintEqualToAnchor:codeBox.centerXAnchor],
        [self.hostCodeLabel.centerYAnchor constraintEqualToAnchor:codeBox.centerYAnchor constant:10],
    ]];

    self.summaryLabel = [NSTextField labelWithString:@"Offered: 0 maps, 0 MB"];
    [root addArrangedSubview:self.summaryLabel];

    NSStackView *buttons = [[NSStackView alloc] init];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    buttons.spacing = 8;
    self.hostButton = [self makeButton:@"Host selected" action:@selector(hostClicked:)];
    self.stopButton = [self makeButton:@"Stop hosting" action:@selector(stopClicked:)];
    self.stopButton.hidden = YES;
    [buttons addArrangedSubview:self.hostButton];
    [buttons addArrangedSubview:self.stopButton];
    [root addArrangedSubview:buttons];

    self.statusLabel = [NSTextField wrappingLabelWithString:@"Not hosting."];
    self.statusLabel.selectable = YES;
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.textColor = NSColor.secondaryLabelColor;
    [root addArrangedSubview:self.statusLabel];
    [self.statusLabel.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    [self buildJoinTab:joinView];
    [p center];
}

- (void)buildJoinTab:(NSView *)joinView {
    NSStackView *root = [[NSStackView alloc] init];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 8;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [joinView addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:joinView.leadingAnchor constant:8],
        [root.trailingAnchor constraintEqualToAnchor:joinView.trailingAnchor constant:-8],
        [root.topAnchor constraintEqualToAnchor:joinView.topAnchor constant:8],
        [root.bottomAnchor constraintEqualToAnchor:joinView.bottomAnchor constant:-8],
    ]];

    NSStackView *top = [[NSStackView alloc] init];
    top.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    top.spacing = 8;
    NSTextField *title = [NSTextField labelWithString:@"Nearby LAN games"];
    title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    [top addArrangedSubview:title];
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [top addArrangedSubview:spacer];
    self.joinBrowseButton = [self makeButton:@"Refresh" action:@selector(joinRefreshClicked:)];
    [top addArrangedSubview:self.joinBrowseButton];
    [root addArrangedSubview:top];
    [top.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    self.joinTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    struct { NSString *ident, *title; CGFloat width; } cols[] = {
        {@"host", @"Host", 160}, {@"map", @"Map", 140}, {@"state", @"State", 66},
        {@"size", @"Size", 66}, {@"address", @"Address", 130},
    };
    for (size_t i = 0; i < sizeof(cols) / sizeof(*cols); ++i) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:cols[i].ident];
        col.title = cols[i].title;
        col.width = cols[i].width;
        [self.joinTable addTableColumn:col];
    }
    self.joinTable.rowHeight = 22;
    self.joinTable.usesAlternatingRowBackgroundColors = YES;
    self.joinTable.dataSource = self;
    self.joinTable.delegate = self;
    self.joinTable.target = self;
    self.joinTable.action = @selector(joinTableClicked:);
    self.joinTable.allowsMultipleSelection = NO;
    self.joinScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.joinScroll.documentView = self.joinTable;
    self.joinScroll.hasVerticalScroller = YES;
    self.joinScroll.borderType = NSBezelBorder;
    self.joinScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:self.joinScroll];
    [self.joinScroll.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;
    [self.joinScroll.heightAnchor constraintGreaterThanOrEqualToConstant:200].active = YES;
    [self.joinScroll setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];

    NSStackView *codeRow = [[NSStackView alloc] init];
    codeRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    codeRow.spacing = 8;
    NSTextField *codeLabel = [NSTextField labelWithString:@"Pairing code:"];
    self.joinPairingField = [NSTextField textFieldWithString:@""];
    self.joinPairingField.placeholderString = @"Code shown on host";
    [self.joinPairingField.widthAnchor constraintEqualToConstant:180].active = YES;
    self.joinPairingField.delegate = self;
    [codeRow addArrangedSubview:codeLabel];
    [codeRow addArrangedSubview:self.joinPairingField];
    [root addArrangedSubview:codeRow];

    self.joinDetailLabel = [NSTextField wrappingLabelWithString:@"Select a nearby game."];
    self.joinDetailLabel.selectable = YES;
    self.joinDetailLabel.font = [NSFont systemFontOfSize:11];
    [root addArrangedSubview:self.joinDetailLabel];
    [self.joinDetailLabel.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    self.joinProgress = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.joinProgress.style = NSProgressIndicatorStyleBar;
    self.joinProgress.indeterminate = NO;
    self.joinProgress.minValue = 0;
    self.joinProgress.maxValue = 1;
    self.joinProgress.hidden = YES;
    self.joinProgress.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:self.joinProgress];
    [self.joinProgress.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    NSStackView *buttons = [[NSStackView alloc] init];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    buttons.spacing = 8;
    self.joinButton = [self makeButton:@"Download & Join" action:@selector(joinClicked:)];
    self.joinButton.enabled = NO;
    self.cancelJoinButton = [self makeButton:@"Cancel" action:@selector(cancelJoinClicked:)];
    self.cancelJoinButton.hidden = YES;
    [buttons addArrangedSubview:self.joinButton];
    [buttons addArrangedSubview:self.cancelJoinButton];
    [root addArrangedSubview:buttons];

    self.joinStatusLabel = [NSTextField wrappingLabelWithString:@""];
    self.joinStatusLabel.selectable = YES;
    self.joinStatusLabel.font = [NSFont systemFontOfSize:11];
    self.joinStatusLabel.textColor = NSColor.secondaryLabelColor;
    [root addArrangedSubview:self.joinStatusLabel];
    [self.joinStatusLabel.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;
}

static BOOL is_workshop_pack_id(NSString *s) {
    // PublishedFileIds are ~10 digits; legacy 18-digit UGC manifest handles
    // are not Workshop item ids (the library resolves those via the ACF).
    if (s.length < 5 || s.length > 13) return NO;
    for (NSUInteger i = 0; i < s.length; ++i) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}

- (NSString *)workshopTitleCachePath {
    return [self.modRoot stringByAppendingPathComponent:@"lan_workshop_titles.tsv"];
}

- (void)loadWorkshopTitles {
    [self.workshopTitles removeAllObjects];
    NSString *text = [NSString stringWithContentsOfFile:self.workshopTitleCachePath encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSRange tab = [line rangeOfString:@"\t"];
        if (tab.location == NSNotFound || tab.location == 0) continue;
        NSString *key = [line substringToIndex:tab.location];
        NSString *value = [line substringFromIndex:tab.location + 1];
        if (is_workshop_pack_id(key) && value.length) self.workshopTitles[key] = value;
    }
}

- (void)saveWorkshopTitles {
    NSMutableString *out = [NSMutableString string];
    for (NSString *key in self.workshopTitles) {
        NSString *v = self.workshopTitles[key];
        v = [v stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
        v = [v stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        v = [v stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
        [out appendFormat:@"%@\t%@\n", key, v];
    }
    [out writeToFile:self.workshopTitleCachePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)fetchWorkshopTitles {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (size_t i = 0; i < self.library.count; ++i) {
        // The library resolves the Workshop publishedfileid from the legacy
        // manifest handle via appworkshop_620.acf; fall back to a plain numeric
        // pack for installations that already use published ids as folders.
        NSString *candidates[2] = {
            [NSString stringWithUTF8String:self.library.maps[i].workshop_id],
            [NSString stringWithUTF8String:self.library.maps[i].pack],
        };
        for (size_t c = 0; c < 2; ++c) {
            NSString *key = candidates[c];
            if (!is_workshop_pack_id(key) || self.workshopTitles[key] || [seen containsObject:key]) continue;
            [seen addObject:key];
            [ids addObject:key];
        }
    }
    if (!ids.count) return;
    NSUInteger generation = self.titleRequestGeneration;
    NSUInteger idsCount = ids.count;
    fprintf(stderr, "[lan] requesting %lu Workshop titles\n", (unsigned long)idsCount);
    NSMutableString *body = [NSMutableString stringWithFormat:@"itemcount=%lu", (unsigned long)ids.count];
    for (NSUInteger i = 0; i < ids.count; ++i)
        [body appendFormat:@"&publishedfileids[%lu]=%@", (unsigned long)i, ids[i]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    request.timeoutInterval = 10;
    __weak P2MacLanManager *weakSelf = self;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error || !data) {
                fprintf(stderr, "[lan] workshop title fetch failed: %s\n",
                        error ? error.localizedDescription.UTF8String : "no data");
                return;
            }
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json isKindOfClass:NSDictionary.class]) {
                fprintf(stderr, "[lan] workshop title response was not JSON (HTTP %ld)\n",
                        (long)[(NSHTTPURLResponse *)response statusCode]);
                return;
            }
            id responseObj = json[@"response"];
            if (![responseObj isKindOfClass:NSDictionary.class]) return;
            id details = responseObj[@"publishedfiledetails"];
            if (![details isKindOfClass:NSArray.class]) return;
            P2MacLanManager *strong = weakSelf;
            if (!strong) return;
            [strong enqueueMain:^{
                if (generation != strong.titleRequestGeneration) return;
                BOOL changed = NO;
                for (id item in (NSArray *)details) {
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    id fid = item[@"publishedfileid"];
                    id title = item[@"title"];
                    if (![fid isKindOfClass:NSString.class] || ![title isKindOfClass:NSString.class]) continue;
                    NSString *clean = [(NSString *)title stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                    clean = [clean stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
                    clean = [clean stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                    if (!clean.length) continue;
                    strong.workshopTitles[(NSString *)fid] = clean;
                    changed = YES;
                }
                fprintf(stderr, "[lan] workshop titles: %zu entries from %lu ids\n",
                        strong.workshopTitles.count, (unsigned long)idsCount);
                if (changed) {
                    [strong saveWorkshopTitles];
                    [strong.table reloadData];
                }
            }];
        }];
    [task resume];
}

- (void)refreshLibrary {
    self.modRoot = [self computeModRoot];
    NSString *modRoot = self.modRoot;
    BOOL builtinTab = self.mapTabs.selectedSegment == 0;
    ++self.refreshGeneration;
    char workshop[1024] = "";
    if (!builtinTab) rt_lan_default_workshop_root(workshop, sizeof(workshop));
    rt_lan_scan_options opt = {
        .mod_root = modRoot.UTF8String,
        .workshop_root = builtinTab ? NULL : (workshop[0] ? workshop : NULL),
        .show_all = 0,
        .include_builtin = builtinTab ? 1 : 0,
        .builtin_only = builtinTab ? 1 : 0,
        .include_default_workshop_roots = builtinTab ? 0 : 1,
    };
    rt_lan_library next;
    char err[256] = "";
    int rc = rt_lan_library_scan(&next, &opt, err, sizeof(err));
    if (rc < 0) {
        [self showError:@"Map scan failed"
                 message:[NSString stringWithUTF8String:err]];
        return;
    }
    rt_lan_library_free(&_library);
    self.library = next;
    ++self.titleRequestGeneration;
    [self loadWorkshopTitles];
    [self.checked removeAllObjects];
    for (size_t i = 0; i < self.library.count; ++i)
        [self.checked addObject:@(0)];   // all unchecked: pick only the level(s) to host
    NSDictionary<NSString *, NSString *> *folderIds = steam_subscribed_folder_ids();
    if (folderIds.count) {
        for (size_t i = 0; i < self.library.count; ++i) {
            rt_lan_map *m = &self.library.maps[i];
            if (m->workshop_id[0]) continue;
            NSString *key = [NSString stringWithUTF8String:m->pack];
            NSString *fid = folderIds[key];
            if (fid.length)
                snprintf(m->workshop_id, sizeof(m->workshop_id), "%s", fid.UTF8String);
        }
    }
    [self.table reloadData];
    [self updateSummary];
    if (!self.hosting) {
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Refreshed: %zu maps. Workshop folder: %@",
            self.library.count,
            !builtinTab && workshop[0] ? [NSString stringWithUTF8String:workshop] : @"(not scanned for built-in tab)"];
    }
    [self fetchWorkshopTitles];
}
- (void)updateSummary {
    size_t selected = 0;
    uint64_t bytes = 0;
    for (size_t i = 0; i < self.library.count && i < self.checked.count; ++i) {
        if (self.checked[i].boolValue) {
            ++selected;
            bytes += self.library.maps[i].size;
        }
    }
    self.summaryLabel.stringValue = [NSString stringWithFormat:@"Offered: %zu maps, %@", selected, format_size(bytes)];
    BOOL canHost = selected > 0 && !self.hosting && !self.hostSessionActive;
    self.hostButton.enabled = canHost;
    self.stopButton.hidden = !(self.hosting || self.hostSessionActive);
    self.hostButton.hidden = self.hosting;
    BOOL hosting = self.hosting != NO;
    self.hostTopRow.hidden = hosting;
    self.scroll.hidden = hosting;
    self.summaryLabel.hidden = hosting;
    self.hostCodeContainer.hidden = !hosting;
    self.hostCodeLabel.stringValue = hosting ? (self.pairingCode ?: @"") : @"";
    self.mapTabs.enabled = !hosting;
    self.refreshButton.enabled = !hosting;
    self.importButton.enabled = !hosting;
    self.table.enabled = !hosting;
}

- (void)showError:(NSString *)title message:(NSString *)message {
    set_host_error(title, message);
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

static void set_host_error(NSString *title, NSString *message) {
    fprintf(stderr, "[lan] %s: %s\n", title.UTF8String, message.UTF8String);
}

- (void)buttonClicked:(id)sender {
    (void)sender;
    self.panelFromF8 = NO;
    [self showPanel];
}

- (void)showButtonToggled:(id)sender {
    (void)sender;
    BOOL enabled = self.showButtonCheckbox.state == NSControlStateValueOn;
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"P2LanCoopButton"];
    if (!enabled) self.overlayButton.hidden = YES;
}

- (void)focusGameWindow {
    if (!self.gameWindow || !self.gameWindow.isVisible) [self ensureWindowAndButton];
    if (self.gameWindow) [self.gameWindow makeKeyAndOrderFront:nil];
}

- (void)hidePanel {
    [self endAbandonedOverlaySession];
    if (self.hosting) [self stopHosting];
    if (self.panel.isVisible) [self.panel orderOut:nil];
    [self focusGameWindow];
    [self stopBrowsing];
}

// Closing or hiding the LAN window ends a leftover overlay (a failed or
// abandoned attempt), but never one still connecting or in a live session:
// the join flow itself hides the panel while the engine connects.
- (void)endAbandonedOverlaySession {
    if (self.hosting || self.hostSessionActive || self.joinConnectPending) return;
    if (rt_lan_connection_state() == 1) return;
    rt_lan_overlay_session_end();
}

- (void)togglePanel {
    if (self.panel && self.panel.isVisible) [self hidePanel];
    else { self.panelFromF8 = YES; [self showPanel]; }
}

- (void)updateClientDllWarning {
    NSString *message = client_dll_missing_message();
    self.clientDllWarning.stringValue = message ?: @"";
    self.clientDllWarning.hidden = message == nil;
}

- (void)showPanel {
    [self buildPanelIfNeeded];
    self.showButtonCheckbox.state = mac_lan_button_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    [self updateClientDllWarning];
    // Always rescan when the panel opens: a map received while the game was
    // running must be picked up without restarting the app.
    [self refreshLibrary];
    // Clear hosts from a previous session when reopening the LAN window.
    [self stopBrowsing];
    [self.joinEntries removeAllObjects];
    [self.joinServices removeAllObjects];
    self.selectedJoinEntry = nil;
    [self.joinTable reloadData];
    [self updateJoinDetail];
    [self updateSummary];
    [self.panel makeKeyAndOrderFront:nil];
    self.overlayButton.hidden = YES;
    if (self.tabs.selectedTabViewItem == self.joinTab) [self startBrowsing];
}

- (void)mapTabChanged:(id)sender {
    (void)sender;
    [self refreshLibrary];
}
- (void)refreshClicked:(id)sender {
    (void)sender;
    [self refreshLibrary];
}

- (NSString *)selectionKeyForMap:(const rt_lan_map *)m {
    return [NSString stringWithFormat:@"%s|%s|%d", m->rel_path, m->pack, (int)m->source];
}

- (void)refreshForActivation {
    if (!self.panel.isVisible || self.hosting || self.preparingHost) return;
    if (self.tabs.selectedTabViewItem != self.hostTab) return;
    NSMutableSet<NSString *> *checked = [NSMutableSet set];
    for (size_t i = 0; i < self.library.count && i < self.checked.count; ++i)
        if (self.checked[i].boolValue)
            [checked addObject:[self selectionKeyForMap:&self.library.maps[i]]];
    [self refreshLibrary];
    if (!checked.count) return;
    for (size_t i = 0; i < self.library.count && i < self.checked.count; ++i) {
        if ([checked containsObject:[self selectionKeyForMap:&self.library.maps[i]]])
            self.checked[i] = @(1);
    }
    [self.table reloadData];
    [self updateSummary];
}
- (void)importClicked:(id)sender {
    (void)sender;
    NSOpenPanel *open = [NSOpenPanel openPanel];
    open.canChooseFiles = YES;
    open.canChooseDirectories = YES;
    open.allowsMultipleSelection = NO;
    open.message = @"Choose a .bsp map or a folder containing maps/*.bsp and loose assets";
    if ([open runModal] != NSModalResponseOK) return;
    NSURL *url = open.URL;
    if (!url) return;
    NSString *path = [url.path copy];
    NSString *modRoot = [self computeModRoot];
    BOOL isDir = NO;
    [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
    __weak P2MacLanManager *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        P2MacLanManager *strong = weakSelf;
        if (!strong) return;
        char err[256] = "";
        char name[128] = "";
        int rc;
        if (isDir) rc = rt_lan_library_import_folder(modRoot.UTF8String, path.UTF8String, name, sizeof(name), err, sizeof(err));
        else rc = rt_lan_library_import_bsp(modRoot.UTF8String, path.UTF8String, name, sizeof(name), err, sizeof(err));
        NSString *errorText = rc < 0 ? [NSString stringWithUTF8String:err] : nil;
        NSString *imported = rc >= 0 ? [NSString stringWithUTF8String:name] : nil;
        [strong enqueueMain:^{
            P2MacLanManager *v = weakSelf;
            if (!v) return;
            if (rc < 0) {
                [v showError:@"Import failed" message:errorText];
                return;
            }
            // Imported maps are listed in the Workshop/local tab.
            v.mapTabs.selectedSegment = 1;
            [v refreshLibrary];
            v.statusLabel.stringValue = [NSString stringWithFormat:@"Imported %@.", imported];
        }];
    });
}

- (void)tableRowClicked:(id)sender {
    (void)sender;
    NSInteger row = self.table.clickedRow;
    if (row < 0) return;
    [self toggleRowAtIndex:row];
}

- (void)toggleRowAtIndex:(NSInteger)row {
    if (row < 0 || (NSUInteger)row >= self.library.count || (NSUInteger)row >= self.checked.count) return;
    BOOL on = ![self.checked[row] boolValue];
    if (!self.library.maps[row].co_op && on) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Not a co-op map";
        alert.informativeText = @"This map has no info_coop_spawn entities; it may not have co-op spawns or rules. Host it anyway?";
        [alert addButtonWithTitle:@"Host anyway"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
    }
    // Toggle only the clicked map; packs can be large and users may want to
    // offer just one level from a Workshop/campaign pack.
    self.checked[row] = @(on ? 1 : 0);
    [self.table reloadData];
    [self updateSummary];
}

- (void)hostClicked:(id)sender {
    (void)sender;
    if (self.hosting || self.preparingHost) return;
    size_t count = 0;
    for (NSNumber *n in self.checked) if (n.boolValue) ++count;
    if (!count) {
        [self showError:@"No map selected" message:@"Tick at least one co-op map first."];
        return;
    }
    NSString *missingClient = client_dll_missing_message();
    if (missingClient) {
        [self showError:@"Windows client.dll missing" message:missingClient];
        return;
    }
    if (!rt_mac_game_ui_visible()) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Start hosting?";
        alert.informativeText = @"This will leave your current game.";
        [alert addButtonWithTitle:@"Start hosting"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
    }
    rt_lan_map *selected = calloc(count, sizeof(*selected));
    if (!selected) return;
    size_t at = 0;
    for (size_t i = 0; i < self.library.count && i < self.checked.count; ++i)
        if (self.checked[i].boolValue) selected[at++] = self.library.maps[i];
    count = at;
    if (!count) { free(selected); return; }
    // Carry any Steam-fetched Workshop display titles into the manifest so
    // clients without Steam (iOS) can save the map under its Workshop name.
    for (size_t i = 0; i < count; ++i) {
        NSString *key = selected[i].workshop_id[0] ? [NSString stringWithUTF8String:selected[i].workshop_id]
                                                   : [NSString stringWithUTF8String:selected[i].pack];
        NSString *title = self.workshopTitles[key];
        if (title.length) snprintf(selected[i].title, sizeof(selected[i].title), "%s", title.UTF8String);
    }
    char host_map_name[128];
    rt_lan_library_host_map_name(&selected[0], host_map_name, sizeof(host_map_name));
    NSString *mapName = [NSString stringWithUTF8String:selected[0].name];
    NSString *hostMapName = [NSString stringWithUTF8String:host_map_name];
    NSString *manifestMap = selected[0].title[0] ? [NSString stringWithUTF8String:selected[0].title] : mapName;
    rt_lan_map_source primarySource = selected[0].source;
    BOOL builtin = primarySource == RT_LAN_MAP_BUILTIN;
    rt_lan_host_mode hostMode = rt_lan_host_mode_for(selected, count);
    NSString *receivedPackRoot = nil;
    char pack_buf[RT_LAN_PATH_MAX];
    if (hostMode == RT_LAN_HOST_PACK &&
        rt_lan_received_pack_root_of_source(selected[0].source_path, pack_buf, sizeof(pack_buf)) == 0)
        receivedPackRoot = [NSString stringWithUTF8String:pack_buf];
    NSString *modRoot = self.modRoot ?: [self computeModRoot];
    if (!modRoot.length) {
        free(selected);
        [self showError:@"Cannot prepare map share" message:@"User data folder unavailable."];
        return;
    }
    NSString *hostName = host_name();
    NSString *profileName = [NSString stringWithUTF8String:rt_game_profile_current()->name];
    NSString *profileMod = [NSString stringWithUTF8String:rt_game_profile_current()->mod];
    self.preparingHost = YES;
    self.hostButton.enabled = NO;
    self.statusLabel.stringValue = @"Preparing map and LAN service…";
    __weak P2MacLanManager *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        P2MacLanManager *strong = weakSelf;
        if (!strong) { free(selected); return; }
        rt_lan_limits limits;
        rt_lan_default_limits(&limits);
        char err[256] = "";
        __block rt_lan_manifest manifest;
        rt_lan_manifest_init(&manifest);
        rt_lan_library lib_copy;
        memset(&lib_copy, 0, sizeof(lib_copy));
        snprintf(lib_copy.mod_root, sizeof(lib_copy.mod_root), "%s", modRoot.UTF8String);
        const char *failTitle = "Cannot prepare map share";
        int rc = rt_lan_library_build_manifest(&lib_copy, selected, count, hostName.UTF8String,
                                               "hosting", manifestMap.UTF8String, RT_LAN_UDP_PORT_DEFAULT,
                                               &limits, &manifest, err, sizeof(err));
        NSString *overlayRoot = nil;
        NSString *stageDir = nil;
        NSString *serverRoot = modRoot;
        if (rc == 0) {
            if (hostMode == RT_LAN_HOST_PACK) {
                overlayRoot = receivedPackRoot;
                serverRoot = overlayRoot ?: modRoot;
            } else if (hostMode == RT_LAN_HOST_STAGE) {
                char stage[PATH_MAX];
                if (rt_lan_session_stage_root(modRoot.UTF8String, &manifest, stage, sizeof(stage)) < 0) {
                    snprintf(err, sizeof(err), "Cannot build session staging path.");
                    failTitle = "Cannot prepare host map files";
                    rc = -1;
                } else {
                    rt_lan_remove_tree(stage);
                    rc = rt_lan_library_stage_manifest(stage, &manifest, err, sizeof(err));
                    if (rc < 0) {
                        rt_lan_remove_tree(stage);
                        failTitle = "Cannot prepare host map files";
                    } else {
                        stageDir = [NSString stringWithUTF8String:stage];
                        overlayRoot = stageDir;
                        serverRoot = stageDir;
                    }
                }
            }
        }
        free(selected);
        char ip[64] = "0.0.0.0";
        char codebuf[16] = "";
        rt_lan_server *server = NULL;
        if (rc == 0 && (rt_lan_local_ip(ip, sizeof(ip)) < 0 || !strcmp(ip, "0.0.0.0"))) {
            snprintf(err, sizeof(err), "No LAN IPv4 address found.");
            failTitle = "Cannot host LAN game";
            rc = -1;
        }
        if (rc == 0) {
            rt_lan_generate_pairing_code(codebuf, sizeof(codebuf));
            if (rt_lan_server_start(&server, ip, RT_LAN_HTTP_PORT_DEFAULT, serverRoot.UTF8String,
                                    &limits, err, sizeof(err)) < 0) {
                server = NULL;
                if (rt_lan_server_start(&server, ip, 0, serverRoot.UTF8String,
                                        &limits, err, sizeof(err)) < 0)
                    server = NULL;
            }
            if (server && rt_lan_server_set_pairing_code(server, codebuf, err, sizeof(err)) < 0) {
                rt_lan_server_stop(server);
                server = NULL;
            }
            if (server && rt_lan_server_set_manifest(server, &manifest, err, sizeof(err)) < 0) {
                rt_lan_server_stop(server);
                server = NULL;
            }
            if (!server) {
                rc = -1;
                if (failTitle == NULL || !strcmp(failTitle, "Cannot prepare map share"))
                    failTitle = "Cannot start LAN service";
            }
        }
        if (rc < 0 && stageDir.length) {
            rt_lan_remove_tree(stageDir.UTF8String);
            stageDir = nil;
            overlayRoot = nil;
        }
        NSString *errorText = rc < 0 ? [NSString stringWithUTF8String:err] : nil;
        NSString *titleText = rc < 0 ? [NSString stringWithUTF8String:failTitle] : nil;
        if (rc < 0) { rt_lan_manifest_free(&manifest); rt_lan_manifest_init(&manifest); }
        NSString *ipString = rc == 0 ? [NSString stringWithUTF8String:ip] : nil;
        NSString *codeString = rc == 0 ? [NSString stringWithUTF8String:codebuf] : nil;
        P2MacLanManager *target = weakSelf;
        if (!target) {
            if (server) rt_lan_server_stop(server);
            rt_lan_manifest_free(&manifest);
            return;
        }
        [target enqueueMain:^{
            P2MacLanManager *v = weakSelf;
            if (!v) {
                if (server) rt_lan_server_stop(server);
                rt_lan_manifest_free(&manifest);
                return;
            }
            v.preparingHost = NO;
            if (rc < 0 || !server) {
                [v updateSummary];
                [v showError:titleText message:errorText];
                return;
            }
            v.localIP = ipString;
            v.pairingCode = codeString;
            v.hostOverlayRoot = overlayRoot;
            v.hostStageDir = stageDir;
            v.server = server;
            v.httpPort = rt_lan_server_port(server);
            rt_lan_manifest_free(&_manifest);
            v.manifest = manifest;
            v.manifestValid = YES;
            v.hosting = YES;
            [v updateJoinAvailability];

            // Bonjour advertisement.
            NSString *serviceName = [NSString stringWithFormat:@"Portal 2 — %@", hostName];
            v.publishedHostName = serviceName;
            NSNetService *service = [[NSNetService alloc] initWithDomain:@"local." type:@"_p2coop._tcp." name:serviceName port:v.httpPort];
            NSDictionary *txt = @{
                @"v": [@"1" dataUsingEncoding:NSUTF8StringEncoding],
                @"game": [profileName dataUsingEncoding:NSUTF8StringEncoding],
                @"mod": [profileMod dataUsingEncoding:NSUTF8StringEncoding],
                @"state": [@"waiting" dataUsingEncoding:NSUTF8StringEncoding],
                @"map": [manifestMap dataUsingEncoding:NSUTF8StringEncoding],
                @"udp": [[NSString stringWithFormat:@"%d", RT_LAN_UDP_PORT_DEFAULT] dataUsingEncoding:NSUTF8StringEncoding],
                @"ip": [v.localIP dataUsingEncoding:NSUTF8StringEncoding],
                @"size": [[NSString stringWithFormat:@"%llu", (unsigned long long)v.manifest.total_bytes] dataUsingEncoding:NSUTF8StringEncoding],
                @"files": [[NSString stringWithFormat:@"%zu", v.manifest.file_count] dataUsingEncoding:NSUTF8StringEncoding],
                @"builtin": [v.manifest.map_builtin ? @"1" : @"0" dataUsingEncoding:NSUTF8StringEncoding],
            };
            NSData *txtData = [NSNetService dataFromTXTRecordDictionary:txt];
            if (txtData) [service setTXTRecordData:txtData];
            service.delegate = v;
            [service scheduleInRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
            [service publish];
            v.service = service;

            v.waitingForClient = YES;
            v.pendingMapName = hostMapName;
            v.pendingMapDisplay = manifestMap;
            v.pendingMapIsBuiltin = builtin;
            if (builtin) {
                v.statusLabel.stringValue = [NSString stringWithFormat:
                    @"Waiting for a client to join %@ on %@:%d.\nBuilt-in co-op level: both devices already have the game data, so no files are sent. Tap Download & Join on the other device and enter the pairing code; the level then starts.",
                    v.pendingMapDisplay, v.localIP, v.httpPort];
            } else {
                v.statusLabel.stringValue = [NSString stringWithFormat:
                    @"Waiting for a client to download %@ on %@:%d.\nAvailable: %zu files, %@. Tap Download & Join on the other device and enter the pairing code; the level then starts and the HTTP server closes.",
                    v.pendingMapDisplay, v.localIP, v.httpPort,
                    v.manifest.file_count, format_size(v.manifest.total_bytes)];
            }
            [v updateSummary];
        }];
    });
}

- (void)startHostedMap {
    if (!self.hosting || !self.pendingMapName.length) return;
    self.lastQueueError = nil;
    BOOL needsOverlay = self.hostOverlayRoot.length > 0;
    if (needsOverlay) {
        if (rt_lan_overlay_session_begin(self.hostOverlayRoot.UTF8String) < 0) {
            self.statusLabel.stringValue = @"Cannot activate the LAN map folder.";
            return;
        }
    } else {
        rt_lan_overlay_session_end();
    }
    // Queued commands are drained on the game thread. Portal 2 picks the game
    // mode from the map name prefix (mp_coop_*), so force co-op explicitly for
    // Workshop maps with arbitrary numeric filenames. The wait timeouts are
    // cheat-protected and otherwise drop the host after ~10 s without a client.
    BOOL ok = YES;
    ok &= [self queueConsoleCommand:"sv_allowdownload" arg:"0"];
    ok &= [self queueConsoleCommand:"sv_lan" arg:"1"];
    // Do not use sv_password: Source clients stop at "requiring pw yes"
    // waiting for its password dialog unless SetConnectionPassword() ran.
    ok &= [self queueConsoleCommand:"sv_cheats" arg:"1"];
    ok &= [self queueConsoleCommand:"mp_wait_for_other_player_notconnecting_timeout" arg:"600"];
    ok &= [self queueConsoleCommand:"mp_wait_for_other_player_timeout" arg:"600"];
    char map_arg[512];
    snprintf(map_arg, sizeof(map_arg), "%s *mp", self.pendingMapName.UTF8String);
    ok &= [self queueConsoleCommand:"map" arg:map_arg];
    if (ok) {
        self.hostedMapStarted = YES;
        self.hostSessionActive = YES;
        self.hostConnectedOnce = NO;
        self.joinPairingField.stringValue = @"";
        [self updateJoinDetail];
        NSString *display = self.pendingMapDisplay.length ? self.pendingMapDisplay : self.pendingMapName;
        [self endHostingAfterMapStartWithDisplay:display];
    } else {
        // Some host cvars may already be queued; restore them right away. If
        // even the restore cannot be queued, keep the session flags so Stop
        // retries the restore.
        if (![self restoreHostCvars]) {
            self.hostSessionActive = YES;
            self.hostConnectedOnce = NO;
        }
        if (needsOverlay) rt_lan_overlay_session_end();
        self.statusLabel.stringValue = self.lastQueueError;
    }
}

// The pre-game hosting offer (Bonjour + HTTP transfer server) is only needed
// until the map starts. Keep the LAN cvars for the listen server, but end the
// dialog's hosting state so the Host controls and Join tab are usable again
// once the match is over.
- (void)endHostingAfterMapStartWithDisplay:(NSString *)display {
    if (self.service) {
        [self.service stop];
        [self.service removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        self.service = nil;
    }
    if (self.server) {
        unsigned saved = rt_guest_suspend();
        rt_lan_server_stop(self.server);
        rt_guest_resume(saved);
        self.server = NULL;
    }
    self.hosting = NO;
    self.waitingForClient = NO;
    self.pendingMapName = nil;
    self.pendingMapDisplay = nil;
    self.pendingMapIsBuiltin = NO;
    self.publishedHostName = nil;
    self.pairingCode = nil;
    self.httpPort = 0;
    self.statusLabel.stringValue = [NSString stringWithFormat:
        @"Starting %@ (LAN UDP %d). Waiting for the other player to finish loading…",
        display.length ? display : @"map", RT_LAN_UDP_PORT_DEFAULT];
    [self updateJoinAvailability];
    [self updateSummary];
}

- (void)stopClicked:(id)sender {
    (void)sender;
    [self stopHosting];
}

- (void)stopHosting {
    if (self.service) {
        [self.service stop];
        [self.service removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        self.service = nil;
    }
    if (self.server) {
        unsigned saved = rt_guest_suspend();
        rt_lan_server_stop(self.server);
        rt_guest_resume(saved);
        self.server = NULL;
    }
    rt_console_cancel_command("map");
    BOOL hadSession = self.hostSessionActive || self.hostedMapStarted;
    BOOL hadStarted = self.hostedMapStarted;
    BOOL restoreOk = YES;
    if (hadSession) {
        restoreOk = [self restoreHostCvars];
        if (hadStarted && !self.hostDisconnectEnded)
            restoreOk &= [self queueConsoleCommand:"disconnect" arg:NULL];
    }
    self.hostDisconnectEnded = NO;
    self.hosting = NO;
    self.waitingForClient = NO;
    self.pendingMapName = nil;
    self.pendingMapDisplay = nil;
    self.pendingMapIsBuiltin = NO;
    self.publishedHostName = nil;
    self.pairingCode = nil;
    self.httpPort = 0;
    if (restoreOk) {
        self.hostSessionActive = NO;
        self.hostedMapStarted = NO;
        self.hostConnectedOnce = NO;
    }
    self.statusLabel.stringValue = !restoreOk
        ? @"Not hosting. Could not queue the console restore (queue full); stop again to retry."
        : (self.lastQueueError.length
            ? [NSString stringWithFormat:@"Not hosting. %@", self.lastQueueError] : @"Not hosting.");
    self.lastQueueError = nil;
    // Keep the overlay while the restore could not be queued: Stop retries it.
    if (restoreOk || !hadSession) {
        rt_lan_overlay_session_end();
        if (self.hostStageDir.length) {
            rt_lan_remove_tree(self.hostStageDir.UTF8String);
            self.hostStageDir = nil;
        }
        self.hostOverlayRoot = nil;
    }
    [self updateJoinAvailability];
    [self updateSummary];
}

- (void)closeTransferServerAfterDelivery {
    if (self.service) {
        [self.service stop];
        [self.service removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        self.service = nil;
    }
    if (self.server) {
        unsigned saved = rt_guest_suspend();
        rt_lan_server_stop(self.server);
        rt_guest_resume(saved);
        self.server = NULL;
    }
    if (self.hosting && self.pendingMapDisplay.length) {
        self.statusLabel.stringValue = [NSString stringWithFormat:
            @"Client is ready — HTTP server closed. Starting %@ (LAN UDP %d).\nStop hosting to end the session.%@",
            self.pendingMapDisplay, RT_LAN_UDP_PORT_DEFAULT,
            self.lastQueueError.length ? [@"\n" stringByAppendingString:self.lastQueueError] : @""];
    } else {
        self.statusLabel.stringValue = [NSString stringWithFormat:
            @"Map delivered — HTTP server closed. Game still hosted on LAN UDP %d.\nStop hosting to end the session.", RT_LAN_UDP_PORT_DEFAULT];
    }
}

- (void)tick {
    if (![NSThread isMainThread]) return;
    if (self.joinConnectPending) {
        if (rt_lan_connection_state() == 1 ||
            NSDate.date.timeIntervalSinceReferenceDate > self.joinConnectDeadline)
            self.joinConnectPending = NO;
    }
    // The server rotates the pairing code after too many failed attempts;
    // keep the displayed code in sync so the host can read it to joiners.
    if (self.hosting && self.server) {
        char code[32];
        if (rt_lan_server_pairing_code(self.server, code, sizeof(code)) == 0 &&
            ![self.pairingCode isEqualToString:[NSString stringWithUTF8String:code]]) {
            self.pairingCode = [NSString stringWithUTF8String:code];
            [self updateSummary];
        }
    }
    if (self.hostSessionActive && self.hostedMapStarted) {
        int connection = rt_lan_connection_state();
        if (connection > 0) self.hostConnectedOnce = YES;
        // Wait for the overlay session's disconnect grace before stopping: it
        // keeps the received map readable while the engine tears down.
        else if (connection == 0 && self.hostConnectedOnce && !rt_lan_overlay_session_active()) {
            self.hostDisconnectEnded = YES;
            [self stopHosting];
            return;
        }
    }
    [self drainMainWork];
    if (atomic_exchange(&toggle_requested, 0)) [self togglePanel];
    [self ensureWindowAndButton];
    if (self.panel.isVisible && !self.panelFromF8 && !rt_mac_game_ui_visible()) {
        [self hidePanel];
    }
    [self ensureWindowAndButton];
    if (self.panel.isVisible && self.tabs.selectedTabViewItem == self.joinTab && !self.hosting) {
        if (!self.selectedJoinEntry && self.joinEntries.count) {
            self.selectedJoinEntry = self.joinEntries.firstObject;
            [self rebuildJoinEntries];
            [self focusJoinPairingField];
        } else {
            [self updateJoinDetail];
        }
        // Recover from the local-network permission prompt (or any transient
        // Bonjour failure): searches that failed/stalled are restarted, and
        // failed manifest fetches retry themselves.
        if (!atomic_load(&_joinActive)) {
            NSTimeInterval now = NSDate.date.timeIntervalSinceReferenceDate;
            if (!self.browsing && !self.browser && now >= self.nextBrowseAttempt) {
                [self startBrowsing];
            } else if (self.browsing && self.joinEntries.count == 0 &&
                       self.joinServices.count == 0 && now - self.browseStartedAt > 3.0) {
                [self stopBrowsing];
                [self startBrowsing];
            }
        }
    }
    if (self.hosting && self.server && rt_lan_server_done(self.server)) {
        if (self.waitingForClient) {
            self.waitingForClient = NO;
            [self startHostedMap];
            [self updateSummary];
            if (!self.hosting && self.panel.isVisible) [self hidePanel];
        } else {
            [self closeTransferServerAfterDelivery];
        }
    }
}

// NSNetService delegate
- (void)netServiceDidPublish:(NSNetService *)sender {
    fprintf(stderr, "[lan] Bonjour published: %s (%s:%d)\n", sender.name.UTF8String, self.localIP.UTF8String, self.httpPort);
}
- (void)netService:(NSNetService *)sender didNotPublish:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)sender;
    fprintf(stderr, "[lan] Bonjour publish failed: %s\n", errorDict.description.UTF8String);
}

// Window/tab delegates
- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self endAbandonedOverlaySession];
    if (self.hosting) [self stopHosting];
    [self stopBrowsing];
    [self focusGameWindow];
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    if (notification.object == self.panel) [self refreshForActivation];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    [self refreshForActivation];
}
- (void)tabView:(NSTabView *)tabView didSelectTabViewItem:(NSTabViewItem *)tabViewItem {
    (void)tabView;
    if (!self.joinTable) return;
    if (tabViewItem == self.joinTab) {
        if (self.hosting) [self updateJoinAvailability];
        else {
            [self startBrowsing];
        }
    } else {
        [self stopBrowsing];
    }
}

// Disable joining while this device is hosting: stop discovery, clear the
// list (including any stale self-advertisement) and show a clear message in
// the Join tab until hosting stops.
- (void)updateJoinAvailability {
    if (!self.joinTable) return;
    if (self.hosting) {
        [self stopBrowsing];
        [self.joinEntries removeAllObjects];
        [self.joinServices removeAllObjects];
        self.selectedJoinEntry = nil;
        self.joinTable.enabled = NO;
        self.joinBrowseButton.enabled = NO;
        self.joinButton.enabled = NO;
        self.cancelJoinButton.hidden = YES;
        self.joinProgress.hidden = YES;
        self.joinStatusLabel.stringValue = @"Stop hosting before joining another host.";
        self.joinDetailLabel.stringValue = @"Hosting is active.";
        [self.joinTable reloadData];
        [self.joinTable deselectAll:nil];
        self.joinButton.enabled = NO;
    } else {
        self.joinTable.enabled = YES;
        self.joinBrowseButton.enabled = YES;
        [self updateJoinDetail];
        if (self.panel.isVisible && self.tabs.selectedTabViewItem == self.joinTab &&
            !self.browsing && !atomic_load(&_joinActive))
            [self startBrowsing];
    }
}

// Join tab: Bonjour discovery
- (void)startBrowsing {
    if (self.hosting) return;
    if (atomic_load(&_joinActive) || self.browsing) return;
    [self.joinEntries removeAllObjects];
    [self.joinServices removeAllObjects];
    self.selectedJoinEntry = nil;
    [self.joinTable reloadData];
    [self updateJoinDetail];
    self.joinProgress.hidden = YES;
    self.joinProgress.doubleValue = 0;
    self.cancelJoinButton.hidden = YES;
    self.joinStatusLabel.stringValue = @"Looking for nearby hosts…";
    self.browsing = YES;
    self.browseStartedAt = NSDate.date.timeIntervalSinceReferenceDate;
    self.nextBrowseAttempt = 0;
    self.browser = [[NSNetServiceBrowser alloc] init];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_p2coop._tcp." inDomain:@"local."];
}
- (void)stopBrowsing {
    if (self.browser) {
        [self.browser stop];
        self.browser.delegate = nil;
        self.browser = nil;
    }
    for (NSNetService *s in self.joinServices.allValues) {
        s.delegate = nil;
        [s stop];
    }
    [self.joinServices removeAllObjects];
    self.browsing = NO;
}
- (void)joinRefreshClicked:(id)sender {
    (void)sender;
    if (self.hosting || atomic_load(&_joinActive)) return;
    [self stopBrowsing];
    [self startBrowsing];
}

// NSNetServiceBrowserDelegate
- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    if ((self.service && [service.name isEqualToString:self.service.name]) ||
        (self.publishedHostName && [service.name isEqualToString:self.publishedHostName])) return; // our own host
    service.delegate = self;
    self.joinServices[service.name] = service;
    [service resolveWithTimeout:4.0];
}
- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didRemoveService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    service.delegate = nil;
    [service stop];
    [self.joinServices removeObjectForKey:service.name];
    for (P2MacJoinEntry *e in [self.joinEntries copy]) {
        if ([e.name isEqualToString:service.name]) {
            if (self.selectedJoinEntry == e) self.selectedJoinEntry = nil;
            [self.joinEntries removeObject:e];
        }
    }
    [self rebuildJoinEntries];
    [self updateJoinDetail];
}
- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didNotSearch:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)browser;
    fprintf(stderr, "[lan] Bonjour search failed: %s (will retry)\n", errorDict.description.UTF8String);
    [self stopBrowsing];
    self.nextBrowseAttempt = NSDate.date.timeIntervalSinceReferenceDate + 1.0;
    if (!atomic_load(&_joinActive))
        self.joinStatusLabel.stringValue = @"Bonjour unavailable. Retrying…";
}
- (void)netService:(NSNetService *)sender didNotResolve:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)sender; (void)errorDict;
}
// Choose the best IPv4 address for a resolved service. Prefer the explicit
// TXT "ip" record (the host knows which interface it is serving on), but use
// resolved sockaddr addresses as a fallback; private LAN beats link-local.
- (NSString *)bestAddressForService:(NSNetService *)sender {
    NSString *address = nil;
    int bestScore = -1;
    NSDictionary<NSString *, NSData *> *txt = [NSNetService dictionaryFromTXTRecordData:sender.TXTRecordData];
    NSString *advertised = txt_value(txt, @"ip");
    if (advertised.length) {
        struct in_addr in;
        if (inet_pton(AF_INET, advertised.UTF8String, &in) == 1) {
            int score = address_score(ntohl(in.s_addr));
            if (score >= 0) {
                address = advertised;
                bestScore = score;
            }
        }
    }
    for (NSData *data in sender.addresses) {
        if (data.length < sizeof(struct sockaddr)) continue;
        const struct sockaddr *sa = data.bytes;
        if (sa->sa_family != AF_INET) continue;
        const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
        uint32_t ip = ntohl(sin->sin_addr.s_addr);
        int score = address_score(ip);
        if (score <= bestScore) continue;
        char buf[INET_ADDRSTRLEN] = "";
        if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
            address = [NSString stringWithUTF8String:buf];
            bestScore = score;
        }
    }
    return address;
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    NSString *address = [self bestAddressForService:sender];
    if (!address.length) return;
    NSDictionary<NSString *, NSData *> *txt = [NSNetService dictionaryFromTXTRecordData:sender.TXTRecordData];
    NSString *game = txt_value(txt, @"game");
    NSString *mod = txt_value(txt, @"mod");
    NSString *state = txt_value(txt, @"state");
    NSString *map = txt_value(txt, @"map");
    NSString *udp = txt_value(txt, @"udp");
    NSString *builtin = txt_value(txt, @"builtin");
    NSString *size = txt_value(txt, @"size");
    NSString *files = txt_value(txt, @"files");
    BOOL isBuiltin = (builtin.length && [builtin hasPrefix:@"1"]) ||
                     (!builtin.length && sender.port == RT_LAN_UDP_PORT_DEFAULT);
    const rt_game_profile *profile = rt_game_profile_current();
    NSString *myGame = [NSString stringWithUTF8String:profile->name];
    NSString *myMod = [NSString stringWithUTF8String:profile->mod];
    if (game.length && ![game isEqualToString:myGame]) return;
    if (mod.length && ![mod isEqualToString:myMod]) return;

    P2MacJoinEntry *entry = nil;
    for (P2MacJoinEntry *e in self.joinEntries)
        if ([e.name isEqualToString:sender.name]) { entry = e; break; }
    BOOL autoSelected = NO;
    if (!entry) {
        entry = [P2MacJoinEntry new];
        entry.name = sender.name;
        [self.joinEntries addObject:entry];
        // Select the first server, but never replace an existing selection
        // when more servers show up.
        if (!self.selectedJoinEntry) { self.selectedJoinEntry = entry; autoSelected = YES; }
    }
    entry.address = address;
    entry.port = (int)sender.port;
    entry.mapName = map.length ? map : entry.mapName;
    entry.state = state.length ? state : @"hosting";
    entry.udpPort = udp.length ? udp.intValue : RT_LAN_UDP_PORT_DEFAULT;
    if (size.length) entry.totalBytes = strtoull(size.UTF8String, NULL, 10);
    if (files.length) entry.fileCount = (size_t)strtoull(files.UTF8String, NULL, 10);
    entry.remoteGame = game;
    entry.remoteMod = mod;
    entry.builtinHost = isBuiltin;
    entry.error = nil;
    if (autoSelected) [self focusJoinPairingField];
    if (isBuiltin) {
        // Built-in co-op hosts advertise everything in the Bonjour TXT record
        // and run no HTTP server: both games already have the level data.
        entry.infoLoaded = YES;
        entry.infoValid = YES;
        entry.totalBytes = 0;
        entry.fileCount = 0;
        [self rebuildJoinEntries];
        if (self.selectedJoinEntry == entry) [self updateJoinDetail];
        return;
    }
    [self rebuildJoinEntries];
    [self fetchJoinInfo:entry];
    __weak P2MacLanManager *weakSelf = self;
    __weak NSNetService *weakSender = sender;
    [self scheduleAfter:0.35 block:^{
        P2MacLanManager *strong = weakSelf;
        NSNetService *svc = weakSender;
        if (strong && svc && [strong.joinEntries containsObject:entry]) {
            [strong netService:svc didUpdateTXTRecordData:svc.TXTRecordData];
        }
    }];
}
- (void)netServiceDidStop:(NSNetService *)sender {
    (void)sender;
}

// TXT data can arrive after address resolution. Re-apply it to an existing
// row so a built-in host is recognized even when the first resolution had no
// TXT record (otherwise we would try HTTP against its UDP port and leave the
// Download & Join button disabled).
- (void)netService:(NSNetService *)sender didUpdateTXTRecordData:(NSData *)data {
    (void)data;
    P2MacJoinEntry *entry = nil;
    for (P2MacJoinEntry *e in self.joinEntries)
        if ([e.name isEqualToString:sender.name]) { entry = e; break; }
    if (!entry) return;
    NSDictionary<NSString *, NSData *> *txt = [NSNetService dictionaryFromTXTRecordData:sender.TXTRecordData];
    NSString *map = txt_value(txt, @"map");
    NSString *state = txt_value(txt, @"state");
    NSString *udp = txt_value(txt, @"udp");
    NSString *builtin = txt_value(txt, @"builtin");
    NSString *size = txt_value(txt, @"size");
    NSString *files = txt_value(txt, @"files");
    BOOL isBuiltin = (builtin.length && [builtin hasPrefix:@"1"]) ||
                     (!builtin.length && sender.port == RT_LAN_UDP_PORT_DEFAULT);
    if (map.length) entry.mapName = map;
    if (state.length) entry.state = state;
    if (udp.length) entry.udpPort = udp.intValue;
    if (size.length) entry.totalBytes = strtoull(size.UTF8String, NULL, 10);
    if (files.length) entry.fileCount = (size_t)strtoull(files.UTF8String, NULL, 10);
    NSString *address = [self bestAddressForService:sender];
    BOOL addressChanged = address.length && ![entry.address isEqualToString:address];
    if (address.length) entry.address = address;
    if (sender.port > 0) entry.port = (int)sender.port;
    BOOL wasBuiltin = entry.builtinHost;
    entry.builtinHost = isBuiltin;
    if (isBuiltin) {
        entry.infoLoaded = YES;
        entry.infoValid = YES;
        entry.totalBytes = 0;
        entry.fileCount = 0;
        entry.error = nil;
        [self rebuildJoinEntries];
        if (self.selectedJoinEntry == entry) [self updateJoinDetail];
    } else if (wasBuiltin || (addressChanged && (!entry.infoValid || entry.error.length))) {
        [self fetchJoinInfo:entry];
    }
}

- (void)fetchJoinInfo:(P2MacJoinEntry *)entry {
    if (entry.builtinHost || entry.infoFetching) return;
    entry.infoFetching = YES;
    entry.error = nil;
    NSString *address = [entry.address copy];
    int port = entry.port;
    const rt_game_profile *profile = rt_game_profile_current();
    NSString *expectGame = [NSString stringWithUTF8String:profile->name];
    NSString *expectMod = [NSString stringWithUTF8String:profile->mod];
    NSString *pairing = [self trimmedPairingCode];
    __weak P2MacLanManager *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        rt_lan_limits limits;
        rt_lan_default_limits(&limits);
        rt_lan_manifest info;
        rt_lan_manifest_init(&info);
        rt_lan_client_options opt;
        rt_lan_client_options_default(&opt);
        opt.timeout_ms = 4000;
        if (pairing.length) snprintf(opt.pairing_code, sizeof(opt.pairing_code), "%s", pairing.UTF8String);
        char err[256] = "";
        int rc = rt_lan_client_fetch_info(address.UTF8String, port, &limits, expectGame.UTF8String,
                                          expectMod.UTF8String, &info, &opt, err, sizeof(err));
        uint64_t total = info.total_bytes;
        size_t files = info.file_count;
        int mapBuiltin = info.map_builtin;
        NSString *map = info.map[0] ? [NSString stringWithUTF8String:info.map] : nil;
        NSString *state = info.state[0] ? [NSString stringWithUTF8String:info.state] : nil;
        NSString *remoteError = rc < 0 ? [NSString stringWithUTF8String:err] : nil;
        rt_lan_manifest_free(&info);
        P2MacLanManager *strong = weakSelf;
        if (!strong) return;
        [strong enqueueMain:^{
            entry.infoFetching = NO;
            if (![strong.joinEntries containsObject:entry]) return;
            entry.infoLoaded = YES;
            BOOL needsCode = rc < 0 && remoteError && [remoteError rangeOfString:@"HTTP 401"].location != NSNotFound;
            entry.needsPairingCode = needsCode;
            entry.infoValid = (rc == 0 || needsCode);
            if (map.length) entry.mapName = map;
            if (state.length) entry.state = state;
            if (rc == 0) {
                entry.totalBytes = total;
                entry.fileCount = files;
                if (mapBuiltin) entry.builtinHost = YES;
            }
            if (needsCode) {
                entry.error = nil;
                entry.infoAttempts = 0;
            } else if (rc < 0) {
                entry.error = remoteError.length ? remoteError : @"Host did not answer";
            } else {
                entry.error = nil;
                entry.infoAttempts = 0;
            }
            [strong rebuildJoinEntries];
            if (strong.selectedJoinEntry == entry) [strong updateJoinDetail];
            if (rc < 0 && entry.infoAttempts < 30) {
                entry.infoAttempts += 1;
                __weak P2MacLanManager *weakRetry = strong;
                [strong scheduleAfter:1.0 block:^{
                    P2MacLanManager *m = weakRetry;
                    if (!m || !m.panel.isVisible || m.tabs.selectedTabViewItem != m.joinTab ||
                        m.hosting || atomic_load(&m->_joinActive)) return;
                    if (![m.joinEntries containsObject:entry] || entry.builtinHost ||
                        entry.needsPairingCode || entry.infoValid || entry.infoFetching) return;
                    [m fetchJoinInfo:entry];
                }];
            }
        }];
    });
}

- (void)rebuildJoinEntries {
    [self.joinTable reloadData];
    NSInteger idx = self.selectedJoinEntry ? (NSInteger)[self.joinEntries indexOfObject:self.selectedJoinEntry] : NSNotFound;
    if (idx != NSNotFound) {
        if (self.joinTable.selectedRow != idx) {
            BOOL oldSuppress = self.suppressJoinSelectionFocus;
            self.suppressJoinSelectionFocus = YES;
            [self.joinTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)idx] byExtendingSelection:NO];
            self.suppressJoinSelectionFocus = oldSuppress;
        }
    } else if (self.joinTable.selectedRow >= 0) {
        [self.joinTable deselectAll:nil];
    }
    [self updateJoinDetail];
}

- (NSString *)trimmedPairingCode {
    return pairing_digits(self.joinPairingField.stringValue);
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object != self.joinPairingField) return;
    NSString *digits = pairing_digits(self.joinPairingField.stringValue);
    if (![digits isEqualToString:self.joinPairingField.stringValue])
        self.joinPairingField.stringValue = digits;
    [self updateJoinDetail];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    (void)textView;
    if (control != self.joinPairingField) return NO;
    if (commandSelector == @selector(insertNewline:) ||
        commandSelector == @selector(insertNewlineIgnoringFieldEditor:) ||
        commandSelector == @selector(insertLineBreak:)) {
        if (self.joinButton.enabled) [self joinClicked:nil];
        else [self updateJoinDetail];
        return YES;
    }
    return NO;
}

- (void)controlTextDidEndEditing:(NSNotification *)notification {
    if (notification.object != self.joinPairingField) return;
    P2MacJoinEntry *e = self.selectedJoinEntry;
    if (e && !e.builtinHost && e.infoValid && !e.infoFetching && !atomic_load(&_joinActive) &&
        self.trimmedPairingCode.length == LAN_PAIRING_LENGTH)
        [self fetchJoinInfo:e];
}

- (void)updateJoinDetail {
    if (self.hosting) {
        self.joinButton.enabled = NO;
        self.joinDetailLabel.stringValue = @"Hosting is active.";
        return;
    }
    if (atomic_load(&_joinActive)) {
        self.joinButton.enabled = NO;
        return;
    }
    P2MacJoinEntry *e = self.selectedJoinEntry;
    if (!e) {
        self.joinDetailLabel.stringValue = @"Select a nearby game.";
        self.joinButton.enabled = NO;
        return;
    }
    if (e.infoValid) {
        if (e.builtinHost) {
            self.joinDetailLabel.stringValue = [NSString stringWithFormat:
                @"Selected: %@ — %@\nBuilt-in co-op level: no download needed, host %@ (UDP %d)",
                e.name.length ? e.name : e.address, e.mapName.length ? e.mapName : @"?",
                e.address, e.udpPort];
        } else if (e.needsPairingCode) {
            self.joinDetailLabel.stringValue = [NSString stringWithFormat:
                @"Selected: %@ — %@\nPairing code required — enter the code shown on the host.",
                e.name.length ? e.name : e.address, e.mapName.length ? e.mapName : @"?"];
        } else {
            self.joinDetailLabel.stringValue = [NSString stringWithFormat:@"Selected: %@ — %@\n%@, %zu files, host %@:%d",
                                                e.name.length ? e.name : e.address,
                                                e.mapName.length ? e.mapName : @"?",
                                                format_size(e.totalBytes), e.fileCount, e.address, e.port];
        }
        BOOL haveCode = self.trimmedPairingCode.length == LAN_PAIRING_LENGTH;
        if (!haveCode)
            self.joinDetailLabel.stringValue = [NSString stringWithFormat:@"%@\nEnter the 4-digit pairing code shown on the host.", self.joinDetailLabel.stringValue];
        self.joinButton.enabled = haveCode;
    } else if (e.error.length) {
        self.joinDetailLabel.stringValue = [NSString stringWithFormat:@"Selected: %@ — %@",
                                            e.name.length ? e.name : e.address, e.error];
        self.joinButton.enabled = NO;
    } else {
        self.joinDetailLabel.stringValue = [NSString stringWithFormat:@"Selected: %@ — checking host…", e.address];
        self.joinButton.enabled = NO;
    }
}

- (void)joinClicked:(id)sender {
    (void)sender;
    if (self.hosting) return;
    P2MacJoinEntry *e = self.selectedJoinEntry;
    if (!e || !e.infoValid || atomic_load(&_joinActive)) return;
    NSString *missingClient = client_dll_missing_message();
    if (missingClient) {
        [self showError:@"Windows client.dll missing" message:missingClient];
        return;
    }
    if (self.trimmedPairingCode.length != LAN_PAIRING_LENGTH) {
        self.joinDetailLabel.stringValue = @"Enter the 4-digit pairing code shown on the host.";
        self.joinButton.enabled = NO;
        return;
    }
    if (!rt_mac_game_ui_visible() || self.hosting || self.hostSessionActive) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = (self.hosting || self.hostSessionActive) ? @"Stop hosting and join?" : @"Leave current game?";
        alert.informativeText = (self.hosting || self.hostSessionActive)
            ? @"This will stop hosting your maps and join the selected host."
            : (e.builtinHost
                ? @"This will disconnect you from the current game and join the built-in co-op host."
                : @"Downloading this map will disconnect you from the current game and join the host.");
        [alert addButtonWithTitle:@"Download & Join"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
    }
    [self beginJoin:e];
}

- (void)cancelJoinClicked:(id)sender {
    (void)sender;
    if (atomic_load(&_joinActive)) {
        atomic_store(&_joinCancel, 1);
        ++self.joinGeneration;
        rt_console_cancel_command("connect");
        rt_console_cancel_command("disconnect");
        self.joinConnectPending = NO;
        rt_lan_overlay_session_end();
        self.joinStatusLabel.stringValue = @"Cancelling…";
    }
}

static void join_progress_cb(void *ctx, const char *path, uint64_t file_done, uint64_t file_size,
                             uint64_t total_done, uint64_t total_size, size_t file_index, size_t file_count) {
    (void)file_done; (void)file_size;
    P2MacLanManager *mgr = (__bridge P2MacLanManager *)ctx;
    NSString *p = path ? [NSString stringWithUTF8String:path] : @"";
    NSString *base = p.lastPathComponent;
    double frac = total_size ? (double)total_done / (double)total_size : 0;
    NSString *status = [NSString stringWithFormat:@"Downloading %@ (%zu/%zu) — %@ / %@",
                        base, file_index, file_count, format_size(total_done), format_size(total_size)];
    [mgr enqueueMain:^{
        if (!atomic_load(&mgr->_joinActive)) return;
        mgr.joinProgress.doubleValue = frac;
        mgr.joinStatusLabel.stringValue = status;
    }];
}
static int join_cancel_cb(void *ctx) {
    P2MacLanManager *mgr = (__bridge P2MacLanManager *)ctx;
    return atomic_load(&mgr->_joinCancel);
}

- (void)beginJoin:(P2MacJoinEntry *)entry {
    if (!entry || !entry.infoValid || atomic_load(&_joinActive)) return;
    if (self.trimmedPairingCode.length != LAN_PAIRING_LENGTH) return;
    BOOL needDisconnect = !rt_mac_game_ui_visible();
    if (self.hosting || self.hostSessionActive) [self stopHosting];
    self.joinConnectPending = NO;
    rt_lan_overlay_session_end();
    atomic_store(&_joinCancel, 0);
    atomic_store(&_joinActive, 1);
    NSUInteger generation = ++self.joinGeneration;
    [self stopBrowsing];
    self.joinButton.enabled = NO;
    self.cancelJoinButton.hidden = NO;
    self.joinProgress.hidden = NO;
    self.joinProgress.doubleValue = 0;
    self.joinStatusLabel.stringValue = @"Checking host manifest…";

    const rt_game_profile *profile = rt_game_profile_current();
    NSString *expectGame = [NSString stringWithUTF8String:profile->name];
    NSString *expectMod = [NSString stringWithUTF8String:profile->mod];
    NSString *modRoot = [self computeModRoot];
    NSString *host = [entry.address copy];
    int port = entry.port;
    BOOL builtinHost = entry.builtinHost;
    int udpHint = entry.udpPort;
    NSString *pairing = [self trimmedPairingCode];
    __weak P2MacLanManager *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        P2MacLanManager *strong = weakSelf;
        if (!strong) return;
        rt_lan_limits limits;
        rt_lan_default_limits(&limits);
        rt_lan_client_options opt;
        rt_lan_client_options_default(&opt);
        snprintf(opt.pairing_code, sizeof(opt.pairing_code), "%s", pairing.UTF8String);
        opt.progress = join_progress_cb;
        opt.cancelled = join_cancel_cb;
        opt.ctx = (__bridge void *)strong;
        char err[256] = "";
        rt_lan_manifest fresh;
        rt_lan_manifest_init(&fresh);
        int rc = 0;
        int udpPort = udpHint > 0 ? udpHint : RT_LAN_UDP_PORT_DEFAULT;
        NSString *packRoot = nil;
        if (builtinHost) {
            // Built-in host: no files to transfer, but the host still needs
            // /v1/done before it starts the map.
            rc = rt_lan_client_confirm_done(host.UTF8String, port, pairing.UTF8String, 5000, err, sizeof(err));
            if (rc == 0) {
                [strong enqueueMain:^{
                    if (atomic_load(&strong->_joinActive)) strong.joinStatusLabel.stringValue = @"Built-in co-op level — waiting for host server…";
                }];
            }
        } else {
            rc = rt_lan_client_fetch_info(host.UTF8String, port, &limits, expectGame.UTF8String,
                                          expectMod.UTF8String, &fresh, &opt, err, sizeof(err));
            if (fresh.udp_port > 0) udpPort = fresh.udp_port;
            if (rc == 0) {
                char pack[PATH_MAX] = "";
                if (modRoot.length && rt_lan_received_pack_root(modRoot.UTF8String, &fresh, pack, sizeof(pack)) == 0)
                    packRoot = [NSString stringWithUTF8String:pack];
                char reuse_err[256] = "";
                if (packRoot.length) {
                    rt_lan_library_reuse_existing_map_into(modRoot.UTF8String, packRoot.UTF8String,
                                                           &fresh, reuse_err, sizeof(reuse_err));
                }
                [strong enqueueMain:^{
                    if (atomic_load(&strong->_joinActive)) strong.joinStatusLabel.stringValue = @"Comparing files…";
                }];
                rc = packRoot.length
                    ? rt_lan_client_sync(host.UTF8String, port, packRoot.UTF8String, &fresh, &limits,
                                         &opt, err, sizeof(err))
                    : -1;
                if (!packRoot.length) snprintf(err, sizeof(err), "user data folder unavailable");
            }
            rt_lan_manifest_free(&fresh);
        }
        if (rc == 0) {
            [strong enqueueMain:^{
                if (atomic_load(&strong->_joinActive)) strong.joinStatusLabel.stringValue = @"Waiting for the host to start the map…";
            }];
            int tries = 0;
            BOOL ready = NO;
            while (!atomic_load(&strong->_joinCancel) && tries < 120) {
                if (host_udp_ready(host.UTF8String, udpPort)) { ready = YES; break; }
                if (tries == 4) {
                    [strong enqueueMain:^{
                        if (atomic_load(&strong->_joinActive))
                            strong.joinStatusLabel.stringValue = [NSString stringWithFormat:
                                @"Waiting for the host's server (UDP %d)… Allow local network access if macOS asks.", udpPort];
                    }];
                }
                if (tries == 20) {
                    [strong enqueueMain:^{
                        if (atomic_load(&strong->_joinActive))
                            strong.joinStatusLabel.stringValue = [NSString stringWithFormat:
                                @"Still waiting for the host (UDP %d). Check macOS local network permission or the host's firewall.", udpPort];
                    }];
                }
                usleep(500000);
                ++tries;
            }
            if (atomic_load(&strong->_joinCancel)) rc = -2;
            else if (!ready) {
                rc = -3;
                snprintf(err, sizeof(err), "host did not answer on UDP port %d (local network permission?)", udpPort);
            }
        }
        NSString *errorText = rc < 0 && err[0] ? [NSString stringWithUTF8String:err] : @"Could not reach the host";
        P2MacLanManager *v = weakSelf;
        if (!v) return;
        [v enqueueMain:^{
            if (v.joinGeneration != generation) {
                atomic_store(&v->_joinActive, 0);
                v.cancelJoinButton.hidden = YES;
                return;
            }
            atomic_store(&v->_joinActive, 0);
            v.cancelJoinButton.hidden = YES;
            if (rc == 0) {
                v.joinProgress.doubleValue = 1;
                v.joinStatusLabel.stringValue = @"Download complete — joining…";
                if (!builtinHost && v.mapTabs) {
                    v.mapTabs.selectedSegment = 1;
                    [v refreshLibrary];
                }
                [v finishJoinToHost:host port:udpPort pairing:pairing generation:generation
                      needDisconnect:needDisconnect overlayRoot:builtinHost ? nil : packRoot];
            } else {
                v.joinProgress.hidden = YES;
                NSString *shownError = [errorText rangeOfString:@"HTTP 401"].location != NSNotFound
                    ? @"pairing code rejected (HTTP 401)" : errorText;
                v.joinStatusLabel.stringValue = rc == -2 ? @"Download cancelled."
                    : [NSString stringWithFormat:@"Download failed: %@", shownError];
                [v updateJoinDetail];
            }
        }];
    });
}

- (BOOL)activateJoinOverlay:(NSString *)overlayRoot {
    if (!overlayRoot.length || rt_lan_overlay_session_begin(overlayRoot.UTF8String) < 0) {
        self.joinStatusLabel.stringValue = @"Could not activate the LAN map folder.";
        return NO;
    }
    return YES;
}

- (void)finishJoinToHost:(NSString *)host port:(int)port pairing:(NSString *)pairing generation:(NSUInteger)generation needDisconnect:(BOOL)needDisconnect overlayRoot:(NSString *)overlayRoot {
    BOOL needsOverlay = overlayRoot.length > 0;
    NSString *connectAddress = port > 0 ? [NSString stringWithFormat:@"%@:%d", host, port] : [host copy];
    self.lastQueueError = nil;
    // Queue engine commands; sdl_input.c drains them on the game thread. Only
    // disconnect when actually in a game: running disconnect in the main menu
    // can leave the UI without menu items.
    if (needDisconnect) {
        if (![self queueConsoleCommand:"disconnect" arg:NULL]) {
            self.joinStatusLabel.stringValue = self.lastQueueError;
            return;
        }
        NSString *connectHost = [connectAddress copy];
        [self scheduleAfter:0.5 block:^{
            if (self.joinGeneration != generation) return;
            if (needsOverlay && ![self activateJoinOverlay:overlayRoot]) return;
            if (![self queueConsoleCommand:"connect" arg:connectHost.UTF8String]) {
                if (needsOverlay) rt_lan_overlay_session_end();
                self.joinStatusLabel.stringValue = self.lastQueueError;
                return;
            }
        }];
    } else {
        if (needsOverlay && ![self activateJoinOverlay:overlayRoot]) return;
        BOOL ok = YES;
        ok &= [self queueConsoleCommand:"connect" arg:connectAddress.UTF8String];
        if (!ok) {
            if (needsOverlay) rt_lan_overlay_session_end();
            self.joinStatusLabel.stringValue = self.lastQueueError;
            return;
        }
    }
    self.joinPairingField.stringValue = @"";
    [self updateJoinDetail];
    if (needsOverlay) {
        // The panel now hides while the engine connects; window close must not
        // drop the overlay session before the connection is established.
        self.joinConnectPending = YES;
        self.joinConnectDeadline = NSDate.date.timeIntervalSinceReferenceDate + 70.0;
    }
    [self hidePanel];
}

// Table data source/delegate
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    if (tableView == self.joinTable) return (NSInteger)self.joinEntries.count;
    return (NSInteger)self.library.count;
}
- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    NSString *ident = tableColumn.identifier;
    if (tableView == self.joinTable) {
        if (row < 0 || (NSUInteger)row >= self.joinEntries.count) return nil;
        P2MacJoinEntry *e = self.joinEntries[row];
        NSTextField *t = [NSTextField labelWithString:@""];
        t.font = [NSFont systemFontOfSize:11];
        t.lineBreakMode = NSLineBreakByTruncatingMiddle;
        if ([ident isEqualToString:@"host"]) t.stringValue = e.name.length ? e.name : e.address;
        else if ([ident isEqualToString:@"map"]) t.stringValue = e.mapName.length ? e.mapName : @"…";
        else if ([ident isEqualToString:@"state"]) t.stringValue = e.state.length ? e.state : @"hosting";
        else if ([ident isEqualToString:@"size"]) t.stringValue = e.infoLoaded ? (e.infoValid ? format_size(e.totalBytes) : @"—") : @"…";
        else if ([ident isEqualToString:@"address"]) t.stringValue = [NSString stringWithFormat:@"%@:%d", e.address, e.port];
        NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        t.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:t];
        cell.textField = t;
        [NSLayoutConstraint activateConstraints:@[
            [t.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
            [t.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor constant:-4],
            [t.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
        return cell;
    }
    if (row < 0 || (NSUInteger)row >= self.library.count) return nil;
    const rt_lan_map *m = &self.library.maps[row];
    if ([ident isEqualToString:@"use"]) {
        NSButton *b = [[P2ClickThroughButton alloc] initWithFrame:NSMakeRect(0, 0, 28, 20)];
        [b setButtonType:NSButtonTypeSwitch];
        b.title = @"";
        b.tag = row;
        b.state = [self.checked[row] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        return b;
    }
    NSTextField *t = [NSTextField labelWithString:@""];
    t.font = [NSFont systemFontOfSize:11];
    t.lineBreakMode = NSLineBreakByTruncatingMiddle;
    if ([ident isEqualToString:@"map"]) {
        NSString *pack = [NSString stringWithUTF8String:m->pack];
        NSString *workshopId = [NSString stringWithUTF8String:m->workshop_id];
        NSString *mapName = [NSString stringWithUTF8String:m->name];
        // Prefer the actual Steam Workshop title (live or cached) over the
        // map's worldspawn message, which for numeric Workshop maps is often
        // just the id or another opaque string.
        NSString *display = nil;
        if (workshopId.length) display = self.workshopTitles[workshopId];
        if (!display.length && is_workshop_pack_id(pack)) display = self.workshopTitles[pack];
        if (!display.length && m->title[0]) display = [NSString stringWithUTF8String:m->title];
        if (!display.length) display = mapName;
        t.stringValue = [NSString stringWithFormat:@"%@%@", display, m->co_op ? @"" : @" (not a co-op map)"];
        NSString *tipId = workshopId.length ? workshopId : (is_workshop_pack_id(pack) ? pack : nil);
        if (m->source == RT_LAN_MAP_BUILTIN)
            t.toolTip = [NSString stringWithFormat:@"Built-in Portal 2 co-op level\nMap name: %s\nCourse: %s", m->name, m->pack];
        else t.toolTip = tipId.length
            ? [NSString stringWithFormat:@"Workshop item: %@\nMap name: %s\nPack: %s", tipId, m->name, m->pack]
            : [NSString stringWithFormat:@"Map name: %s\nPack: %s", m->name, m->pack];
        t.textColor = m->co_op ? NSColor.labelColor : NSColor.systemOrangeColor;
    } else if ([ident isEqualToString:@"source"]) {
        const char *s = m->source == RT_LAN_MAP_LOCAL ? "local" :
                        m->source == RT_LAN_MAP_RECEIVED ? "LAN received" :
                        m->source == RT_LAN_MAP_WORKSHOP_CACHE ? "Workshop cache" :
                        m->source == RT_LAN_MAP_BUILTIN ? "built-in" : "Workshop";
        if (m->source == RT_LAN_MAP_LOCAL &&
            ((m->pack[0] && strcmp(m->pack, "local")) || m->workshop_id[0]))
            s = "Workshop";
        t.stringValue = [NSString stringWithUTF8String:s];
    } else if ([ident isEqualToString:@"size"]) {
        t.stringValue = m->source == RT_LAN_MAP_BUILTIN ? @"—" : format_size(m->size);
    }
    // The host table's text cells are pinned to the row's vertical center;
    // returning a bare NSTextField aligns the label at the top of the cell.
    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    t.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:t];
    cell.textField = t;
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
        [t.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor constant:-4],
        [t.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}
- (void)focusJoinPairingField {
    if (!self.panel.isVisible || self.tabs.selectedTabViewItem != self.joinTab) return;
    if (self.hosting || atomic_load(&_joinActive) || !self.joinTable.enabled) return;
    NSWindow *w = self.panel ?: self.gameWindow;
    if (w) [w makeFirstResponder:self.joinPairingField];
}

- (void)joinTableClicked:(id)sender {
    (void)sender;
    if (self.joinTable.selectedRow >= 0) [self focusJoinPairingField];
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (notification.object != self.joinTable) return;
    NSInteger row = self.joinTable.selectedRow;
    if (row < 0 || (NSUInteger)row >= self.joinEntries.count) {
        self.selectedJoinEntry = nil;
        [self updateJoinDetail];
        return;
    }
    P2MacJoinEntry *e = self.joinEntries[row];
    BOOL changed = self.selectedJoinEntry != e;
    if (changed) {
        self.selectedJoinEntry = e;
        if (!e.infoLoaded) [self fetchJoinInfo:e];
    }
    [self updateJoinDetail];
    if (changed && !self.suppressJoinSelectionFocus) [self focusJoinPairingField];
}
@end

static int mac_lan_ui_supported(void) {
    const rt_game_profile *profile = rt_game_profile_current();
    // LAN co-op is Portal 2's co-op feature; Portal 1 and Half-Life games have
    // no equivalent mode and should not expose the panel or F8 shortcut.
    return profile && profile->name && !strcmp(profile->name, "portal2");
}

void rt_mac_lan_ui_poll(void) {
    if (!mac_lan_ui_supported()) return;
    @autoreleasepool {
        [[P2MacLanManager shared] tick];
    }
}

void rt_mac_lan_ui_toggle(void) {
    if (!mac_lan_ui_supported()) return;
    atomic_store(&toggle_requested, 1);
}
