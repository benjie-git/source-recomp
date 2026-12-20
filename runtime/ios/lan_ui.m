// iPad LAN co-op UI: Host tab starts built-in co-op levels or serves saved
// Workshop maps over HTTP with Bonjour (_p2coop._tcp); Join tab discovers
// nearby hosts, downloads missing/changed files into the user overlay, saves
// them as reusable Workshop maps and queues `connect <host>`.
#import <UIKit/UIKit.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <SDL.h>
#include <SDL_syswm.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "console.h"
#include "env_ios.h"
#include "game_ios.h"
#include "lan_coop.h"
#include "lan_library.h"
#include "lan_session.h"
#include "lan_ui.h"

extern const char *rt_user_root(void);
extern int rt_client_dll_present(void);
extern unsigned rt_guest_suspend(void);
extern void rt_guest_resume(unsigned saved);
int rt_ios_game_ui_visible(void);
int rt_ios_app_state(void);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static _Atomic int lan_panel_open;
int rt_ios_lan_panel_open(void) { return atomic_load(&lan_panel_open); }

static NSString *client_dll_missing_message(void) {
    if (rt_client_dll_present()) return nil;
    const char *user = rt_user_root();
    NSString *target = (user && *user)
        ? [NSString stringWithFormat:@"%s/portal2/bin/client.dll", user]
        : @"Documents/portal2-userdata/portal2/bin/client.dll";
    return [NSString stringWithFormat:
        @"LAN co-op needs Portal 2's Windows client.dll (portal2/bin/client.dll) for the signon CRC check. "
        @"Single-player still works without it.\n"
        @"On the Mac, type download_depot 620 624 in the Steam console (steam://open/console), "
        @"rebuild the app, then rerun tools/ios_device.sh data.\n"
        @"Target file: %@", target];
}

// Settings toggle read live so switching it in the Settings app takes effect
// when returning to the game, without relaunching. P2_LAN_UI remains the
// fallback for device tests and simctl launches.
static int lan_ui_enabled(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:@"P2LanCoop"];
    if (value) return [value boolValue] ? 1 : 0;
    return rt_ios_env_flag("P2_LAN_UI", 0);
}

static NSString *txt_value(NSDictionary<NSString *, NSData *> *txt, NSString *key) {
    NSData *d = txt[key];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}

static const NSUInteger LAN_PAIRING_LENGTH = 4;

static NSString *pairing_digits(NSString *text) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length && out.length < LAN_PAIRING_LENGTH; ++i) {
        unichar c = [text characterAtIndex:i];
        if (c >= '0' && c <= '9') [out appendFormat:@"%C", c];
    }
    return out;
}

static NSString *size_text(uint64_t bytes) {
    if (bytes >= 1024ull * 1024ull * 1024ull)
        return [NSString stringWithFormat:@"%.2f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0)];
    if (bytes >= 1024ull * 1024ull)
        return [NSString stringWithFormat:@"%.1f MB", (double)bytes / (1024.0 * 1024.0)];
    if (bytes >= 1024ull)
        return [NSString stringWithFormat:@"%.1f KB", (double)bytes / 1024.0];
    return [NSString stringWithFormat:@"%llu B", (unsigned long long)bytes];
}

@interface P2LanEntry : NSObject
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
@property (nonatomic) BOOL builtinHost;   // hosted from TXT record, no HTTP server
@property (nonatomic) BOOL needsPairingCode;  // /v1/info answered HTTP 401 without a valid code
@end
@implementation P2LanEntry
- (NSString *)title {
    if (self.error.length) return [NSString stringWithFormat:@"%@ — %@", self.name.length ? self.name : self.address, self.error];
    NSString *map = self.mapName.length ? self.mapName : @"…";
    NSString *detail = self.builtinHost ? @"built-in · no download" : (self.infoLoaded ? size_text(self.totalBytes) : @"checking…");
    NSString *state = self.state.length ? self.state : @"hosting";
    return [NSString stringWithFormat:@"%@ — %@\n%@ · %@", self.name.length ? self.name : self.address, map, state, detail];
}
@end

@interface P2LanOverlayView : UIView <UITextFieldDelegate, NSNetServiceBrowserDelegate, NSNetServiceDelegate> {
@public
    _Atomic int _cancelFlag;
    _Atomic int _joining;
    int _generation;
    rt_lan_library _library;
}
@property (nonatomic, strong) UIButton *overlayButton;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UIStackView *hostStack;
@property (nonatomic, strong) UISegmentedControl *hostMapTabs;
@property (nonatomic, strong) UIScrollView *hostListScroll;
@property (nonatomic, strong) UIStackView *hostEntriesStack;
@property (nonatomic, strong) NSLayoutConstraint *hostListHeight;
@property (nonatomic, strong) UILabel *hostSummaryLabel;
@property (nonatomic, strong) UIStackView *hostTopRow;
@property (nonatomic, strong) UIView *hostCodeContainer;
@property (nonatomic, strong) UILabel *hostCodeLabel;
@property (nonatomic, strong) UILabel *hostStatusLabel;
@property (nonatomic, strong) UIButton *hostButton;
@property (nonatomic, strong) UIButton *stopHostButton;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *hostChecked;
@property (nonatomic, strong) NSMutableArray<UIView *> *joinViews;
@property (nonatomic, strong) UIScrollView *entriesScroll;
@property (nonatomic, strong) UIStackView *joinActions;
@property (nonatomic, strong) NSNetService *hostService;
@property (nonatomic, copy) NSString *publishedHostName;
@property (nonatomic, copy) NSString *pairingCode;
@property (nonatomic, copy) NSString *hostLocalIP;
@property (nonatomic, copy) NSString *hostOverlayRoot;
@property (nonatomic, copy) NSString *hostStageDir;
@property (nonatomic) BOOL hostedMapStarted;
@property (nonatomic) BOOL hostSessionActive;
@property (nonatomic) BOOL hostConnectedOnce;
@property (nonatomic) BOOL hostDisconnectEnded;
// A join's connect command is queued right before the panel hides; keep the
// overlay session alive while the engine connects (panel close must not end
// it), and drop the guard once connected or after the pending timeout.
@property (nonatomic) BOOL joinConnectPending;
@property (nonatomic) double joinConnectDeadline;
@property (nonatomic) NSUInteger joinGeneration;
@property (nonatomic) rt_lan_server *server;
@property (nonatomic) rt_lan_manifest manifest;
@property (nonatomic) BOOL manifestValid;
@property (nonatomic) BOOL waitingForClient;
@property (nonatomic, copy) NSString *pendingMapName;
@property (nonatomic, copy) NSString *pendingMapDisplay;
@property (nonatomic) BOOL pendingMapIsBuiltin;
@property (nonatomic) int httpPort;
@property (nonatomic) BOOL hosting;
@property (nonatomic) BOOL panelShowsHost;
@property (nonatomic, strong) UIStackView *entriesStack;
@property (nonatomic, strong) UILabel *clientDllWarning;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UITextField *pairingField;
@property (nonatomic, strong) UIButton *keyboardDoneButton;
@property (nonatomic, strong) NSLayoutConstraint *panelCenterY;
@property (nonatomic, strong) UIStackView *pairingRow;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UIButton *joinButton;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) NSNetServiceBrowser *browser;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNetService *> *services;
@property (nonatomic, strong) NSMutableArray<P2LanEntry *> *entries;
@property (nonatomic, strong) P2LanEntry *selectedEntry;
@property (nonatomic) BOOL panelOpen;
@property (nonatomic) BOOL browsing;
@end

@implementation P2LanOverlayView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        memset(&_library, 0, sizeof(_library));
        rt_lan_manifest_init(&_manifest);
        self.entries = [NSMutableArray array];
        self.services = [NSMutableDictionary dictionary];
        self.hostChecked = [NSMutableArray array];
        self.joinViews = [NSMutableArray array];
        self.overlayButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [self.overlayButton setTitle:@"LAN Co-op" forState:UIControlStateNormal];
        [self.overlayButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        self.overlayButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        self.overlayButton.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.72];
        self.overlayButton.layer.cornerRadius = 8;
        self.overlayButton.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor;
        self.overlayButton.layer.borderWidth = 1;
        self.overlayButton.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
        [self.overlayButton addTarget:self action:@selector(openPanel:) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:self.overlayButton];
        [self buildPanel];
        // Its own button above the keyboard, shown only while an on-screen
        // keyboard is actually up. An inputAccessoryView would also appear with
        // a hardware keyboard, and attaching it with reloadInputViews while the
        // keyboard hides makes the keyboard pop back up.
        UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
        done.translatesAutoresizingMaskIntoConstraints = NO;
        UIImageSymbolConfiguration *symbol = [UIImageSymbolConfiguration configurationWithPointSize:20
                                                                                             weight:UIImageSymbolWeightSemibold];
        [done setImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:symbol] forState:UIControlStateNormal];
        done.tintColor = UIColor.systemBlueColor;
        done.backgroundColor = [UIColor colorWithWhite:1 alpha:0.92];
        done.layer.cornerRadius = 22;
        done.layer.shadowColor = UIColor.blackColor.CGColor;
        done.layer.shadowOpacity = 0.25;
        done.layer.shadowRadius = 6;
        done.layer.shadowOffset = CGSizeMake(0, 2);
        done.accessibilityLabel = @"Done";
        done.hidden = YES;
        [done addTarget:self action:@selector(dismissKeyboard:) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:done];
        [done.widthAnchor constraintEqualToConstant:44].active = YES;
        [done.heightAnchor constraintEqualToConstant:44].active = YES;
        [done.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16].active = YES;
        [done.bottomAnchor constraintEqualToAnchor:self.keyboardLayoutGuide.topAnchor constant:-12].active = YES;
        self.keyboardDoneButton = done;
        for (NSString *name in @[UIKeyboardWillChangeFrameNotification, UIKeyboardWillShowNotification])
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(keyboardFrameChanged:)
                                                         name:name
                                                       object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(keyboardWillHide:)
                                                     name:UIKeyboardWillHideNotification
                                                   object:nil];
        [self startTimer];
        self.hidden = YES;
    }
    return self;
}

- (void)startTimer {
    if (self.timer) return;
    self.timer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)stopTimer {
    [self.timer invalidate];
    self.timer = nil;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self startTimer];
    else [self stopTimer];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.timer invalidate];
    self.timer = nil;
    if (self.hostService) {
        [self.hostService stop];
        [self.hostService removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        self.hostService.delegate = nil;
    }
    if (self.server) {
        unsigned saved = rt_guest_suspend();
        rt_lan_server_stop(self.server);
        rt_guest_resume(saved);
        self.server = NULL;
    }
    rt_lan_manifest_free(&_manifest);
    rt_lan_library_free(&_library);
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size bold:(BOOL)bold color:(UIColor *)color {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:bold ? UIFontWeightSemibold : UIFontWeightRegular];
    l.textColor = color ?: UIColor.whiteColor;
    l.numberOfLines = 0;
    return l;
}

- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    b.layer.cornerRadius = 8;
    b.contentEdgeInsets = UIEdgeInsetsMake(8, 12, 8, 12);
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildPanel {
    UIView *p = [UIView new];
    p.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.96];
    p.layer.cornerRadius = 14;
    p.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    p.layer.borderWidth = 1;
    p.translatesAutoresizingMaskIntoConstraints = NO;
    p.hidden = YES;
    [self addSubview:p];
    self.panel = p;

    self.scroll = [UIScrollView new];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [p addSubview:self.scroll];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:stack];
    self.contentStack = stack;

    UIStackView *header = [UIStackView new];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    UILabel *title = [self label:@"LAN Co-op" size:18 bold:YES color:nil];
    self.closeButton = [self button:@"Close" action:@selector(closePanel:)];
    self.closeButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [header addArrangedSubview:title];
    [header addArrangedSubview:[UIView new]];
    [header addArrangedSubview:self.closeButton];
    [stack addArrangedSubview:header];
    [header.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    self.modeControl = [[UISegmentedControl alloc] initWithItems:@[@"Host", @"Join"]];
    self.modeControl.selectedSegmentIndex = 0;
    [self.modeControl addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.modeControl];
    [self.modeControl.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    self.clientDllWarning = [self label:@"" size:12 bold:NO color:[UIColor systemOrangeColor]];
    self.clientDllWarning.numberOfLines = 0;
    self.clientDllWarning.hidden = YES;
    [stack addArrangedSubview:self.clientDllWarning];
    [self.clientDllWarning.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    [self buildHostViewsInStack:stack];

    self.statusLabel = [self label:@"Looking for nearby hosts…" size:12 bold:NO color:[UIColor colorWithWhite:0.8 alpha:1]];
    [stack addArrangedSubview:self.statusLabel];

    self.entriesStack = [UIStackView new];
    self.entriesStack.axis = UILayoutConstraintAxisVertical;
    self.entriesStack.spacing = 4;
    UIScrollView *listScroll = [UIScrollView new];
    self.entriesScroll = listScroll;
    listScroll.layer.cornerRadius = 8;
    listScroll.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
    [listScroll addSubview:self.entriesStack];
    self.entriesStack.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.entriesStack.leadingAnchor constraintEqualToAnchor:listScroll.leadingAnchor constant:4],
        [self.entriesStack.trailingAnchor constraintEqualToAnchor:listScroll.trailingAnchor constant:-4],
        [self.entriesStack.topAnchor constraintEqualToAnchor:listScroll.topAnchor constant:4],
        [self.entriesStack.bottomAnchor constraintEqualToAnchor:listScroll.bottomAnchor constant:-4],
        [self.entriesStack.widthAnchor constraintEqualToAnchor:listScroll.widthAnchor constant:-8],
        [listScroll.heightAnchor constraintEqualToConstant:128],
    ]];
    [stack addArrangedSubview:listScroll];
    [listScroll.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    self.pairingRow = [UIStackView new];
    self.pairingRow.axis = UILayoutConstraintAxisHorizontal;
    self.pairingRow.spacing = 8;
    UILabel *codeLabel = [self label:@"Pairing code" size:13 bold:NO color:nil];
    self.pairingField = [[UITextField alloc] init];
    self.pairingField.placeholder = @"Code shown on host";
    self.pairingField.borderStyle = UITextBorderStyleRoundedRect;
    self.pairingField.keyboardType = UIKeyboardTypeNumberPad;
    self.pairingField.delegate = self;
    [self.pairingField addTarget:self action:@selector(pairingChanged:) forControlEvents:UIControlEventEditingChanged];
    [self.pairingField.heightAnchor constraintEqualToConstant:34].active = YES;
    [self.pairingRow addArrangedSubview:codeLabel];
    [self.pairingRow addArrangedSubview:self.pairingField];
    [stack addArrangedSubview:self.pairingRow];
    [self.pairingRow.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    self.detailLabel = [self label:@"Select a nearby game." size:13 bold:NO color:nil];
    [stack addArrangedSubview:self.detailLabel];

    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressView.progress = 0;
    self.progressView.hidden = YES;
    [stack addArrangedSubview:self.progressView];
    [self.progressView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    UIStackView *actions = [UIStackView new];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.spacing = 8;
    self.joinButton = [self button:@"Download & Join" action:@selector(joinTapped:)];
    self.joinButton.enabled = NO;
    self.cancelButton = [self button:@"Cancel" action:@selector(cancelTapped:)];
    self.cancelButton.hidden = YES;
    [actions addArrangedSubview:self.joinButton];
    [actions addArrangedSubview:self.cancelButton];
    [stack addArrangedSubview:actions];
    [actions.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    self.joinActions = actions;
    self.joinViews = [NSMutableArray arrayWithObjects:self.statusLabel, self.entriesScroll,
                      self.pairingRow, self.detailLabel, self.progressView, self.joinActions, nil];
    [self showHostPanel:YES];

    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:14],
        [self.scroll.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-14],
        [self.scroll.topAnchor constraintEqualToAnchor:p.topAnchor constant:12],
        [self.scroll.bottomAnchor constraintEqualToAnchor:p.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor],
        [stack.widthAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.widthAnchor],
        [p.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [p.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor constant:12],
        [p.bottomAnchor constraintLessThanOrEqualToAnchor:self.keyboardLayoutGuide.topAnchor constant:-12],
    ]];
    self.panelCenterY = [p.centerYAnchor constraintEqualToAnchor:self.centerYAnchor];
    self.panelCenterY.priority = UILayoutPriorityDefaultHigh - 50;
    self.panelCenterY.active = YES;
    NSLayoutConstraint *prefW = [p.widthAnchor constraintEqualToConstant:540];
    prefW.priority = UILayoutPriorityDefaultHigh;
    prefW.active = YES;
    NSLayoutConstraint *prefH = [p.heightAnchor constraintEqualToConstant:500];
    prefH.priority = UILayoutPriorityDefaultHigh;
    prefH.active = YES;
    [p.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor constant:-24].active = YES;
    [p.heightAnchor constraintLessThanOrEqualToAnchor:self.heightAnchor constant:-24].active = YES;
}

- (void)buildHostViewsInStack:(UIStackView *)stack {
    UIStackView *host = [UIStackView new];
    host.axis = UILayoutConstraintAxisVertical;
    host.spacing = 8;
    self.hostStack = host;
    [stack addArrangedSubview:host];
    [host.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    UIStackView *top = [UIStackView new];
    top.axis = UILayoutConstraintAxisHorizontal;
    top.alignment = UIStackViewAlignmentCenter;
    top.spacing = 8;
    self.hostMapTabs = [[UISegmentedControl alloc] initWithItems:@[@"Built-in maps", @"Workshop maps"]];
    self.hostMapTabs.selectedSegmentIndex = 0;
    [self.hostMapTabs addTarget:self action:@selector(hostMapTabChanged:) forControlEvents:UIControlEventValueChanged];
    UIButton *refresh = [self button:@"Refresh" action:@selector(hostRefreshTapped:)];
    refresh.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [top addArrangedSubview:self.hostMapTabs];
    [top addArrangedSubview:[UIView new]];
    [top addArrangedSubview:refresh];
    [host addArrangedSubview:top];
    [top.widthAnchor constraintEqualToAnchor:host.widthAnchor].active = YES;
    self.hostTopRow = top;

    self.hostListScroll = [UIScrollView new];
    self.hostListScroll.layer.cornerRadius = 8;
    self.hostListScroll.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
    self.hostEntriesStack = [UIStackView new];
    self.hostEntriesStack.axis = UILayoutConstraintAxisVertical;
    self.hostEntriesStack.spacing = 4;
    self.hostEntriesStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.hostListScroll addSubview:self.hostEntriesStack];
    [NSLayoutConstraint activateConstraints:@[
        [self.hostEntriesStack.leadingAnchor constraintEqualToAnchor:self.hostListScroll.leadingAnchor constant:4],
        [self.hostEntriesStack.trailingAnchor constraintEqualToAnchor:self.hostListScroll.trailingAnchor constant:-4],
        [self.hostEntriesStack.topAnchor constraintEqualToAnchor:self.hostListScroll.topAnchor constant:4],
        [self.hostEntriesStack.bottomAnchor constraintEqualToAnchor:self.hostListScroll.bottomAnchor constant:-4],
        [self.hostEntriesStack.widthAnchor constraintEqualToAnchor:self.hostListScroll.widthAnchor constant:-8],
    ]];
    self.hostListHeight = [self.hostListScroll.heightAnchor constraintEqualToConstant:140];
    self.hostListHeight.active = YES;
    [host addArrangedSubview:self.hostListScroll];
    [self.hostListScroll.widthAnchor constraintEqualToAnchor:host.widthAnchor].active = YES;

    // While hosting, the map chooser is replaced by a large centered pairing
    // code that the joining device types in.
    UIView *codeBox = [UIView new];
    codeBox.hidden = YES;
    UILabel *codeCaption = [self label:@"Pairing code" size:14 bold:NO color:[UIColor colorWithWhite:0.8 alpha:1]];
    codeCaption.textAlignment = NSTextAlignmentCenter;
    codeCaption.translatesAutoresizingMaskIntoConstraints = NO;
    self.hostCodeLabel = [UILabel new];
    self.hostCodeLabel.font = [UIFont monospacedDigitSystemFontOfSize:48 weight:UIFontWeightBold];
    self.hostCodeLabel.textColor = UIColor.whiteColor;
    self.hostCodeLabel.textAlignment = NSTextAlignmentCenter;
    self.hostCodeLabel.adjustsFontSizeToFitWidth = YES;
    self.hostCodeLabel.minimumScaleFactor = 0.6;
    self.hostCodeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [codeBox addSubview:codeCaption];
    [codeBox addSubview:self.hostCodeLabel];
    [host addArrangedSubview:codeBox];
    self.hostCodeContainer = codeBox;
    [NSLayoutConstraint activateConstraints:@[
        [codeBox.heightAnchor constraintEqualToConstant:190],
        [codeBox.widthAnchor constraintEqualToAnchor:host.widthAnchor],
        [codeCaption.topAnchor constraintEqualToAnchor:codeBox.topAnchor constant:8],
        [codeCaption.centerXAnchor constraintEqualToAnchor:codeBox.centerXAnchor],
        [self.hostCodeLabel.leadingAnchor constraintEqualToAnchor:codeBox.leadingAnchor constant:8],
        [self.hostCodeLabel.trailingAnchor constraintEqualToAnchor:codeBox.trailingAnchor constant:-8],
        [self.hostCodeLabel.centerYAnchor constraintEqualToAnchor:codeBox.centerYAnchor constant:8],
    ]];

    self.hostSummaryLabel = [self label:@"Offered: 0 maps, 0.0 MB" size:12 bold:NO color:[UIColor colorWithWhite:0.8 alpha:1]];
    [host addArrangedSubview:self.hostSummaryLabel];

    UIStackView *buttons = [UIStackView new];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.spacing = 8;
    self.hostButton = [self button:@"Host selected" action:@selector(hostTapped:)];
    self.hostButton.enabled = NO;
    self.stopHostButton = [self button:@"Stop hosting" action:@selector(stopHostTapped:)];
    self.stopHostButton.hidden = YES;
    [buttons addArrangedSubview:self.hostButton];
    [buttons addArrangedSubview:self.stopHostButton];
    [host addArrangedSubview:buttons];
    [buttons.widthAnchor constraintEqualToAnchor:host.widthAnchor].active = YES;

    self.hostStatusLabel = [self label:@"Not hosting." size:12 bold:NO color:[UIColor colorWithWhite:0.8 alpha:1]];
    [host addArrangedSubview:self.hostStatusLabel];
    [self.hostStatusLabel.widthAnchor constraintEqualToAnchor:host.widthAnchor].active = YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize s = self.bounds.size;
    CGSize bs = self.overlayButton.intrinsicContentSize;
    CGFloat w = bs.width + 8, h = 32;
    self.overlayButton.frame = CGRectMake(s.width - w - 12, 10, w, h);
    // Keep the map list compact enough that the Host button and status stay
    // on screen below the header/tabs without scrolling the panel.
    CGFloat available = s.height - 340.0;
    CGFloat listHeight = MIN(s.height * 0.24, available);
    listHeight = MAX(140.0, MIN(listHeight, 220.0));
    if (fabs(self.hostListHeight.constant - listHeight) > 0.5) {
        self.hostListHeight.constant = listHeight;
    }
}

- (void)dismissKeyboard:(id)sender {
    (void)sender;
    [self endEditing:YES];
}

- (void)ensureJoinFieldVisible:(BOOL)animated {
    if (!self.panelOpen || self.panelShowsHost) return;
    [self layoutIfNeeded];
    CGRect pairRect = [self.pairingRow convertRect:self.pairingRow.bounds toView:self.scroll];
    CGRect actionsRect = [self.joinActions convertRect:self.joinActions.bounds toView:self.scroll];
    CGRect target = CGRectInset(CGRectUnion(pairRect, actionsRect), 0, -6);
    [self.scroll scrollRectToVisible:target animated:animated];
}

- (void)syncKeyboardDoneButtonWithInfo:(NSDictionary *)info {
    CGRect frame = info[UIKeyboardFrameEndUserInfoKey] ? [info[UIKeyboardFrameEndUserInfoKey] CGRectValue] : CGRectZero;
    CGRect local = [self convertRect:frame fromView:nil];
    BOOL onScreen = self.panelOpen && self.pairingField.isFirstResponder && !CGRectIsEmpty(local)
        && local.size.height > 100 && CGRectGetMinY(local) < CGRectGetMaxY(self.bounds);
    self.keyboardDoneButton.hidden = !onScreen;
}

- (void)keyboardWillHide:(NSNotification *)notification {
    (void)notification;
    self.keyboardDoneButton.hidden = YES;
}

- (void)keyboardFrameChanged:(NSNotification *)notification {
    NSDictionary *info = notification.userInfo;
    [self syncKeyboardDoneButtonWithInfo:info];
    NSTimeInterval duration = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve = [info[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    UIViewAnimationOptions opts = (UIViewAnimationOptions)(curve << 16) | UIViewAnimationOptionAllowUserInteraction;
    [UIView animateWithDuration:duration delay:0 options:opts animations:^{
        [self layoutIfNeeded];
    } completion:^(BOOL finished) {
        (void)finished;
        [self ensureJoinFieldVisible:YES];
    }];
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden) return nil;
    if (self.panelOpen) return [super hitTest:point withEvent:event];
    if (!self.overlayButton.hidden) {
        CGPoint p = [self convertPoint:point toView:self.overlayButton];
        if ([self.overlayButton pointInside:p withEvent:event])
            return [self.overlayButton hitTest:p withEvent:event] ?: self.overlayButton;
    }
    return nil;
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
            [self updateHostSummary];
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
    if (self.hosting && self.server && rt_lan_server_done(self.server)) {
        if (self.waitingForClient) {
            self.waitingForClient = NO;
            [self startHostedMap];
        } else {
            [self closeTransferServerAfterDelivery];
        }
        [self updateHostSummary];
        if (!self.hosting && self.panelOpen && !atomic_load(&_joining)) [self hidePanel];
    }
    self.frame = self.superview ? self.superview.bounds : self.frame;
    BOOL enabled = lan_ui_enabled() != 0;
    // Keep the panel reachable while hosting even if the Settings switch is
    // turned off so Stop hosting is never lost.
    if (!enabled && !self.hosting && self.panelOpen && !atomic_load(&_joining)) [self hidePanel];
    BOOL ui = enabled && rt_ios_game_ui_visible() != 0 && !rt_ios_app_state() &&
              rt_lan_connection_state() != 1 && !rt_lan_overlay_session_active() &&
              !self.hostedMapStarted;
    self.overlayButton.hidden = (!ui && !self.hosting) || self.panelOpen;
    self.hidden = !self.panelOpen && self.overlayButton.hidden;
}

- (void)openPanel:(id)sender {
    (void)sender;
    if (self.panelOpen) return;
    // Drop hosts discovered in a previous session so a stale host cannot be
    // selected (and immediately fail) when the window is reopened.
    [self stopBrowsing];
    [self.entries removeAllObjects];
    [self.services removeAllObjects];
    self.selectedEntry = nil;
    [self rebuildEntries];
    [self updateDetail];
    self.panelOpen = YES;
    atomic_store(&lan_panel_open, 1);
    self.panel.hidden = NO;
    self.overlayButton.hidden = YES;
    self.hidden = NO;
    self.progressView.progress = 0;
    self.progressView.hidden = YES;
    self.cancelButton.hidden = YES;
    self.closeButton.enabled = YES;
    self.statusLabel.text = @"Looking for nearby hosts…";
    [self.modeControl setSelectedSegmentIndex:0];
    NSString *missingClient = client_dll_missing_message();
    self.clientDllWarning.text = missingClient ?: @"";
    self.clientDllWarning.hidden = missingClient == nil;
    [self showHostPanel:YES];
    [self updateJoinAvailability];
    [self hostRefreshTapped:nil];
}

- (void)closePanel:(id)sender {
    (void)sender;
    if (atomic_load(&_joining)) return;
    [self hidePanel];
}

- (void)handleEnterKey {
    if (!self.panelOpen) return;
    if (self.panelShowsHost) {
        if (self.hostButton.enabled) [self hostTapped:self.hostButton];
    } else if (self.joinButton.enabled) {
        [self joinTapped:self.joinButton];
    }
}

- (void)handleEscapeKey {
    if (!self.panelOpen) return;
    [self closePanel:nil];
}

- (void)hidePanel {
    if (!self.panelOpen) return;
    [self endAbandonedOverlaySession];
    if (self.hosting) [self stopHosting];
    self.panelOpen = NO;
    atomic_store(&lan_panel_open, 0);
    [self endEditing:YES];
    self.panel.hidden = YES;
    self.overlayButton.hidden = NO;
    self.progressView.progress = 0;
    self.progressView.hidden = YES;
    [self stopBrowsing];
}

// Closing or hiding the LAN panel ends a leftover overlay (a failed or
// abandoned attempt), but never one still connecting or in a live session:
// the join flow itself hides the panel while the engine connects.
- (void)endAbandonedOverlaySession {
    if (self.hosting || self.hostSessionActive || self.joinConnectPending) return;
    if (rt_lan_connection_state() == 1) return;
    rt_lan_overlay_session_end();
}

- (void)showHostPanel:(BOOL)showHost {
    self.panelShowsHost = showHost;
    self.hostStack.hidden = !showHost;
    for (UIView *v in self.joinViews) v.hidden = showHost;
    if (self.panelOpen) {
        if (showHost) {
            [self stopBrowsing];
        } else if (self.hosting) {
            [self updateJoinAvailability];
        } else {
            [self rebuildEntries];
            [self startBrowsing];
        }
    }
}

// While this device is hosting, the Join tab cannot be used: discovery is
// stopped, controls are disabled and the list is cleared (hiding our own
// Bonjour advertisement too) until hosting stops.
- (void)updateJoinAvailability {
    self.entriesScroll.userInteractionEnabled = !self.hosting;
    self.entriesStack.userInteractionEnabled = !self.hosting;
    self.entriesScroll.alpha = self.hosting ? 0.45 : 1.0;
    if (self.hosting) {
        [self stopBrowsing];
        [self.entries removeAllObjects];
        self.selectedEntry = nil;
        self.joinButton.enabled = NO;
        self.cancelButton.hidden = YES;
        self.progressView.hidden = YES;
        self.statusLabel.text = @"Stop hosting before joining another host.";
        self.detailLabel.text = @"Hosting is active.";
        [self rebuildEntries];
        self.joinButton.enabled = NO;
    } else {
        [self updateDetail];
    }
}

- (void)modeChanged:(id)sender {
    (void)sender;
    [self showHostPanel:self.modeControl.selectedSegmentIndex == 0];
}

- (NSString *)hostModRoot {
    const rt_ios_game *game = rt_ios_current_game();
    const char *user = rt_user_root();
    if (!game || !game->profile || !user || !*user) return @"";
    return [NSString stringWithFormat:@"%s/%s", user, game->profile->mod];
}

- (BOOL)hostBuiltinTab {
    return self.hostMapTabs.selectedSegmentIndex == 0;
}

- (void)hostMapTabChanged:(id)sender {
    (void)sender;
    [self hostRefreshTapped:nil];
}

- (void)hostRefreshTapped:(id)sender {
    (void)sender;
    self.hostChecked = [NSMutableArray array];
    // Ensure the user overlay exists: rt_lan_library_scan requires a real
    // mod_root path even for built-in VPK maps.
    NSString *modRoot = [self hostModRoot];
    if (modRoot.length)
        [[NSFileManager defaultManager] createDirectoryAtPath:modRoot withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL builtinTab = [self hostBuiltinTab];
    rt_lan_scan_options opt = {
        .mod_root = modRoot.UTF8String,
        .workshop_root = NULL,
        .show_all = 0,
        .include_builtin = builtinTab ? 1 : 0,
        .builtin_only = builtinTab ? 1 : 0,
    };
    rt_lan_library next;
    memset(&next, 0, sizeof(next));
    char err[256] = "";
    unsigned saved = rt_guest_suspend();
    int rc = modRoot.length ? rt_lan_library_scan(&next, &opt, err, sizeof(err)) : -1;
    rt_guest_resume(saved);
    if (rc < 0) {
        if (!err[0]) snprintf(err, sizeof(err), "user storage unavailable");
        fprintf(stderr, "[lan] map scan failed: %s\n", err);
        self.hostStatusLabel.text = [NSString stringWithFormat:@"Map scan failed: %s", err];
        [self rebuildHostEntries];
        [self updateHostSummary];
        return;
    }
    rt_lan_library_free(&_library);
    _library = next;
    for (size_t i = 0; i < _library.count; ++i) [self.hostChecked addObject:@(0)];
    if (!self.hosting) self.hostStatusLabel.text = @"Not hosting.";
    [self rebuildHostEntries];
    [self updateHostSummary];
}

- (void)rebuildHostEntries {
    for (UIView *v in [self.hostEntriesStack.arrangedSubviews copy]) {
        [self.hostEntriesStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    if (!_library.count) {
        NSString *msg = [self hostBuiltinTab] ? @"No built-in co-op maps found."
            : @"No Workshop maps found.\nJoin a LAN host once to save a map here.";
        UILabel *l = [self label:msg size:13 bold:NO color:[UIColor colorWithWhite:0.7 alpha:1]];
        l.textAlignment = NSTextAlignmentCenter;
        [self.hostEntriesStack addArrangedSubview:l];
        return;
    }
    for (size_t i = 0; i < _library.count; ++i) {
        const rt_lan_map *m = &_library.maps[i];
        BOOL on = i < self.hostChecked.count && self.hostChecked[i].boolValue;
        NSString *display = m->title[0] ? [NSString stringWithUTF8String:m->title] : [NSString stringWithUTF8String:m->name];
        const char *src = m->source == RT_LAN_MAP_BUILTIN ? "built-in" :
                          m->source == RT_LAN_MAP_RECEIVED ? "LAN received" :
                          m->source == RT_LAN_MAP_WORKSHOP_CACHE ? "Workshop cache" :
                          m->source == RT_LAN_MAP_STEAM_WORKSHOP ? "Workshop" : "local";
        if ((m->source == RT_LAN_MAP_LOCAL || m->source == RT_LAN_MAP_RECEIVED) &&
            ((m->pack[0] && strcmp(m->pack, "local")) || m->workshop_id[0]))
            src = "Workshop";
        NSString *detail = m->source == RT_LAN_MAP_BUILTIN
            ? [NSString stringWithFormat:@"%s", src]
            : [NSString stringWithFormat:@"%s · %@", src, size_text(m->size)];
        NSString *title = [NSString stringWithFormat:@"%@\n    %@", display, detail];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        [b setTitle:title forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:13];
        b.titleLabel.numberOfLines = 2;
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.contentEdgeInsets = UIEdgeInsetsMake(5, 8, 5, 8);
        b.backgroundColor = on ? [UIColor colorWithRed:0.05 green:0.38 blue:0.85 alpha:1.0]
                              : [UIColor colorWithWhite:1 alpha:0.05];
        b.layer.cornerRadius = 6;
        b.accessibilityTraits = UIAccessibilityTraitButton | (on ? UIAccessibilityTraitSelected : 0);
        b.tag = (NSInteger)i;
        [b addTarget:self action:@selector(hostRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.hostEntriesStack addArrangedSubview:b];
        [b.widthAnchor constraintEqualToAnchor:self.hostEntriesStack.widthAnchor].active = YES;
    }
}

- (void)hostRowTapped:(UIButton *)sender {
    NSInteger i = sender.tag;
    if (i < 0 || (NSUInteger)i >= self.hostChecked.count) return;
    self.hostChecked[i] = @(self.hostChecked[i].boolValue ? 0 : 1);
    [self rebuildHostEntries];
    [self updateHostSummary];
}

- (void)updateHostSummary {
    size_t selected = 0;
    uint64_t bytes = 0;
    for (size_t i = 0; i < _library.count && i < self.hostChecked.count; ++i) {
        if (self.hostChecked[i].boolValue) {
            ++selected;
            bytes += _library.maps[i].size;
        }
    }
    self.hostSummaryLabel.text = [NSString stringWithFormat:@"Offered: %zu maps, %@",
                                   selected, size_text(bytes)];
    BOOL canHost = selected > 0 && !self.hosting && !self.hostSessionActive;
    self.hostButton.enabled = canHost;
    self.hostButton.hidden = self.hosting;
    self.stopHostButton.hidden = !(self.hosting || self.hostSessionActive);
    BOOL hosting = self.hosting != NO;
    self.hostTopRow.hidden = hosting;
    self.hostListScroll.hidden = hosting;
    self.hostSummaryLabel.hidden = hosting;
    self.hostCodeContainer.hidden = !hosting;
    self.hostCodeLabel.text = hosting ? (self.pairingCode ?: @"") : @"";
    self.hostMapTabs.enabled = !hosting;
}

- (void)showMissingClientDllAlert {
    NSString *message = client_dll_missing_message();
    if (!message) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Windows client.dll missing"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    UIViewController *vc = self.window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (vc) [vc presentViewController:alert animated:YES completion:nil];
}

- (void)hostTapped:(id)sender {
    (void)sender;
    if (self.hosting) return;
    NSInteger idx = -1;
    for (NSUInteger i = 0; i < self.hostChecked.count; ++i) {
        if (self.hostChecked[i].boolValue) { idx = (NSInteger)i; break; }
    }
    if (idx < 0 || (size_t)idx >= _library.count) {
        self.hostStatusLabel.text = [self hostBuiltinTab]
            ? @"Tick at least one built-in co-op level first."
            : @"Tick at least one Workshop map first.";
        return;
    }
    if (!rt_client_dll_present()) {
        [self showMissingClientDllAlert];
        return;
    }
    if (!rt_ios_game_ui_visible()) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Start hosting?"
            message:@"This will leave your current game and start the selected co-op level."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        __weak P2LanOverlayView *weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"Start hosting" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { (void)a; [weakSelf beginHostingSelected]; }]];
        UIViewController *vc = self.window.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        [vc presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self beginHostingSelected];
}

- (void)beginHostingSelected {
    if (self.hosting) return;
    NSUInteger first = NSNotFound;
    size_t count = 0;
    for (NSUInteger i = 0; i < self.hostChecked.count && i < _library.count; ++i) {
        if (self.hostChecked[i].boolValue) {
            if (first == NSNotFound) first = i;
            ++count;
        }
    }
    if (first == NSNotFound) return;
    [self beginHostingMapsWithCount:count];
}

- (BOOL)queueConsoleCommand:(const char *)name arg:(const char *)arg {
    if (rt_console_queue_command(name, arg)) return YES;
    NSLog(@"[lan] console queue failed: %s", name);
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

- (BOOL)queueHostMapCommands:(NSString *)mapName {
    // Portal 2 chooses co-op from the mp_coop_ prefix; force *mp as well and
    // keep the listen server waiting for the second player.
    BOOL ok = YES;
    ok &= [self queueConsoleCommand:"sv_allowdownload" arg:"0"];
    ok &= [self queueConsoleCommand:"sv_lan" arg:"1"];
    // Do not use sv_password: Source clients stop at "requiring pw yes"
    // waiting for its password dialog unless SetConnectionPassword() ran.
    ok &= [self queueConsoleCommand:"sv_cheats" arg:"1"];
    ok &= [self queueConsoleCommand:"mp_wait_for_other_player_notconnecting_timeout" arg:"600"];
    ok &= [self queueConsoleCommand:"mp_wait_for_other_player_timeout" arg:"600"];
    char mapArg[512];
    snprintf(mapArg, sizeof(mapArg), "%s *mp", mapName.UTF8String);
    ok &= [self queueConsoleCommand:"map" arg:mapArg];
    if (ok) {
        self.hostedMapStarted = YES;
        self.hostSessionActive = YES;
        self.hostConnectedOnce = NO;
    }
    return ok;
}

- (void)beginHostingMapsWithCount:(size_t)count {
    if (self.hosting || !count) return;
    rt_lan_map *selected = calloc(count, sizeof(*selected));
    if (!selected) return;
    size_t at = 0;
    for (size_t i = 0; i < _library.count && i < self.hostChecked.count; ++i)
        if (self.hostChecked[i].boolValue && at < count) selected[at++] = _library.maps[i];
    count = at;
    if (!count) { free(selected); return; }
    char host_map_name[128];
    rt_lan_library_host_map_name(&selected[0], host_map_name, sizeof(host_map_name));
    NSString *mapName = [NSString stringWithUTF8String:selected[0].name];
    NSString *hostMapName = [NSString stringWithUTF8String:host_map_name];
    NSString *mapDisplay = selected[0].title[0] ? [NSString stringWithUTF8String:selected[0].title] : mapName;
    rt_lan_map_source primarySource = selected[0].source;
    BOOL builtin = primarySource == RT_LAN_MAP_BUILTIN;
    rt_lan_host_mode hostMode = rt_lan_host_mode_for(selected, count);
    NSString *receivedPackRoot = nil;
    char pack_buf[RT_LAN_PATH_MAX];
    if (hostMode == RT_LAN_HOST_PACK &&
        rt_lan_received_pack_root_of_source(selected[0].source_path, pack_buf, sizeof(pack_buf)) == 0)
        receivedPackRoot = [NSString stringWithUTF8String:pack_buf];
    NSString *modRoot = [self hostModRoot];
    if (!modRoot.length) {
        free(selected);
        self.hostStatusLabel.text = @"Cannot host: user data folder unavailable.";
        [self updateHostSummary];
        return;
    }
    NSString *hostName = UIDevice.currentDevice.name.length ? UIDevice.currentDevice.name : @"iPad";
    rt_lan_limits limits;
    rt_lan_default_limits(&limits);
    rt_lan_manifest manifest;
    rt_lan_manifest_init(&manifest);
    char err[256] = "";
    char mapArg[128];
    snprintf(mapArg, sizeof(mapArg), "%s", mapDisplay.UTF8String);

    // Hash/build manifest, stage external maps into an isolated session dir
    // and start the HTTP server off the guest lock.
    unsigned saved = rt_guest_suspend();
    int rc = rt_lan_library_build_manifest(&_library, selected, count, hostName.UTF8String,
                                           "hosting", mapArg, RT_LAN_UDP_PORT_DEFAULT,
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
                rc = -1;
            } else {
                rt_lan_remove_tree(stage);
                rc = rt_lan_library_stage_manifest(stage, &manifest, err, sizeof(err));
                if (rc < 0) {
                    rt_lan_remove_tree(stage);
                } else {
                    stageDir = [NSString stringWithUTF8String:stage];
                    overlayRoot = stageDir;
                    serverRoot = stageDir;
                }
            }
        }
    }
    char ip[64] = "0.0.0.0";
    if (rt_lan_local_ip(ip, sizeof(ip)) < 0 || !strcmp(ip, "0.0.0.0")) {
        if (stageDir.length) rt_lan_remove_tree(stageDir.UTF8String);
        rt_guest_resume(saved);
        rt_lan_manifest_free(&manifest);
        free(selected);
        self.hostStatusLabel.text = @"Cannot host: no LAN IPv4 address found.";
        [self updateHostSummary];
        return;
    }
    self.hostLocalIP = [NSString stringWithUTF8String:ip];
    char codebuf[16] = "";
    rt_lan_generate_pairing_code(codebuf, sizeof(codebuf));
    self.pairingCode = [NSString stringWithUTF8String:codebuf];
    rt_lan_server *server = NULL;
    if (rc == 0) {
        if (rt_lan_server_start(&server, self.hostLocalIP.UTF8String, RT_LAN_HTTP_PORT_DEFAULT, serverRoot.UTF8String,
                                &limits, err, sizeof(err)) < 0) {
            server = NULL;
            if (rt_lan_server_start(&server, self.hostLocalIP.UTF8String, 0, serverRoot.UTF8String,
                                    &limits, err, sizeof(err)) < 0)
                server = NULL;
        }
    }
    if (server && rt_lan_server_set_pairing_code(server, codebuf, err, sizeof(err)) < 0) {
        rt_lan_server_stop(server);
        server = NULL;
    }
    if (server && rt_lan_server_set_manifest(server, &manifest, err, sizeof(err)) < 0) {
        rt_lan_server_stop(server);
        server = NULL;
    }
    rt_guest_resume(saved);
    free(selected);
    if (rc < 0 || !server) {
        if (stageDir.length) rt_lan_remove_tree(stageDir.UTF8String);
        rt_lan_manifest_free(&manifest);
        NSLog(@"[lan] cannot host Workshop map: %s", err);
        self.hostStatusLabel.text = [NSString stringWithFormat:@"Cannot host map: %s", err];
        [self updateHostSummary];
        return;
    }
    self.hostOverlayRoot = overlayRoot;
    self.hostStageDir = stageDir;
    self.server = server;
    self.httpPort = rt_lan_server_port(server);
    rt_lan_manifest_free(&_manifest);
    self.manifest = manifest;
    self.manifestValid = YES;

    const rt_ios_game *game = rt_ios_current_game();
    const rt_game_profile *profile = game->profile;
    NSString *serviceName = [NSString stringWithFormat:@"Portal 2 — %@", hostName];
    self.publishedHostName = serviceName;
    NSNetService *service = [[NSNetService alloc] initWithDomain:@"local." type:@"_p2coop._tcp." name:serviceName port:self.httpPort];
    NSDictionary *txt = @{
        @"v": [@"1" dataUsingEncoding:NSUTF8StringEncoding],
        @"game": [[NSString stringWithUTF8String:profile->name] dataUsingEncoding:NSUTF8StringEncoding],
        @"mod": [[NSString stringWithUTF8String:profile->mod] dataUsingEncoding:NSUTF8StringEncoding],
        @"state": [@"waiting" dataUsingEncoding:NSUTF8StringEncoding],
        @"map": [mapDisplay dataUsingEncoding:NSUTF8StringEncoding],
        @"udp": [[NSString stringWithFormat:@"%d", RT_LAN_UDP_PORT_DEFAULT] dataUsingEncoding:NSUTF8StringEncoding],
        @"ip": [self.hostLocalIP dataUsingEncoding:NSUTF8StringEncoding],
        @"size": [[NSString stringWithFormat:@"%llu", (unsigned long long)self.manifest.total_bytes] dataUsingEncoding:NSUTF8StringEncoding],
        @"files": [[NSString stringWithFormat:@"%zu", self.manifest.file_count] dataUsingEncoding:NSUTF8StringEncoding],
        @"builtin": [self.manifest.map_builtin ? @"1" : @"0" dataUsingEncoding:NSUTF8StringEncoding],
    };
    NSData *txtData = [NSNetService dataFromTXTRecordDictionary:txt];
    if (txtData) [service setTXTRecordData:txtData];
    service.delegate = self;
    [service scheduleInRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [service publish];
    self.hostService = service;
    self.hosting = YES;
    [self updateJoinAvailability];
    self.waitingForClient = YES;
    self.pendingMapName = hostMapName;
    self.pendingMapDisplay = mapDisplay;
    self.pendingMapIsBuiltin = builtin;
    fprintf(stderr, "[lan] hosting %s map %s as %s (%s:%d, HTTP %d)\n",
            builtin ? "built-in" : "Workshop",
            hostMapName.UTF8String, mapDisplay.UTF8String, self.hostLocalIP.UTF8String,
            RT_LAN_UDP_PORT_DEFAULT, self.httpPort);
    if (builtin) {
        self.hostStatusLabel.text = [NSString stringWithFormat:
            @"Waiting for a client to join %@ on %@:%d.\nBuilt-in co-op level: both devices already have the game data, so no files are sent. Tap Download & Join on the other device and enter the pairing code; the level then starts.",
            mapDisplay, self.hostLocalIP, self.httpPort];
    } else {
        self.hostStatusLabel.text = [NSString stringWithFormat:
            @"Waiting for a client to download %@ on %@:%d.\nAvailable: %zu files, %@. Tap Download & Join on the other device and enter the pairing code; the level then starts and the HTTP server closes.",
            mapDisplay, self.hostLocalIP, self.httpPort, self.manifest.file_count,
            size_text(self.manifest.total_bytes)];
    }
    [self updateHostSummary];
    // Keep the Host panel open while waiting for the joining device to
    // download the map; tick hides it once the map starts.
}

- (void)startHostedMap {
    if (!self.hosting || !self.pendingMapName.length) return;
    BOOL needsOverlay = self.hostOverlayRoot.length > 0;
    if (needsOverlay) {
        if (rt_lan_overlay_session_begin(self.hostOverlayRoot.UTF8String) < 0) {
            self.hostStatusLabel.text = @"Cannot activate the LAN map folder.";
            return;
        }
    } else {
        rt_lan_overlay_session_end();
    }
    if (![self queueHostMapCommands:self.pendingMapName]) {
        // Some host cvars may already be queued; restore them right away. If
        // even the restore cannot be queued, keep the session flags so Stop
        // retries the restore.
        if (![self restoreHostCvars]) {
            self.hostSessionActive = YES;
            self.hostConnectedOnce = NO;
        }
        if (needsOverlay) rt_lan_overlay_session_end();
        self.hostStatusLabel.text = @"Could not queue host console commands (queue full).";
        return;
    }
    self.pairingField.text = @"";
    [self updateDetail];
    NSString *display = self.pendingMapDisplay.length ? self.pendingMapDisplay : self.pendingMapName;
    [self endHostingAfterMapStartWithDisplay:display];
}

// The pre-game hosting offer (Bonjour + HTTP transfer server) is only needed
// until the map starts. Keep the LAN cvars for the listen server, but end the
// dialog's hosting state so the Host controls and Join tab are usable again
// once the match is over.
- (void)endHostingAfterMapStartWithDisplay:(NSString *)display {
    if (self.hostService) {
        [self.hostService stop];
        [self.hostService removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        self.hostService.delegate = nil;
        self.hostService = nil;
    }
    if (self.server) {
        unsigned saved = rt_guest_suspend();
        rt_lan_server_stop(self.server);
        rt_guest_resume(saved);
        self.server = NULL;
    }
    if (self.manifestValid) {
        rt_lan_manifest_free(&_manifest);
        self.manifestValid = NO;
    }
    self.hosting = NO;
    self.waitingForClient = NO;
    self.pendingMapName = nil;
    self.pendingMapDisplay = nil;
    self.pendingMapIsBuiltin = NO;
    self.publishedHostName = nil;
    self.pairingCode = nil;
    self.httpPort = 0;
    self.hostStatusLabel.text = [NSString stringWithFormat:
        @"Starting %@ (LAN UDP %d). Hosting session ended.",
        display.length ? display : @"map", RT_LAN_UDP_PORT_DEFAULT];
    [self updateJoinAvailability];
    [self updateHostSummary];
}

- (void)stopHostTapped:(id)sender {
    (void)sender;
    [self stopHosting];
}

- (void)closeTransferServerAfterDelivery {
    if (self.hostService) {
        [self.hostService stop];
        [self.hostService removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        self.hostService.delegate = nil;
        self.hostService = nil;
    }
    if (self.server) {
        unsigned saved = rt_guest_suspend();
        rt_lan_server_stop(self.server);
        rt_guest_resume(saved);
        self.server = NULL;
    }
    if (self.hosting && self.pendingMapDisplay.length)
        self.hostStatusLabel.text = [NSString stringWithFormat:
            @"Client is ready — HTTP server closed. Starting %@ (LAN UDP %d).\nStop hosting to end the session.",
            self.pendingMapDisplay, RT_LAN_UDP_PORT_DEFAULT];
    else
        self.hostStatusLabel.text = @"Map delivered — HTTP server closed. Game still hosted on LAN.";
}

- (void)stopHosting {
    if (self.hostService) {
        [self.hostService stop];
        [self.hostService removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        self.hostService.delegate = nil;
        self.hostService = nil;
    }
    if (self.server) {
        unsigned saved = rt_guest_suspend();
        rt_lan_server_stop(self.server);
        rt_guest_resume(saved);
        self.server = NULL;
    }
    if (self.manifestValid) {
        rt_lan_manifest_free(&_manifest);
        self.manifestValid = NO;
    }
    rt_console_cancel_command("map");
    BOOL hadSession = self.hostSessionActive || self.hostedMapStarted;
    BOOL hadStarted = self.hostedMapStarted;
    BOOL restore_ok = YES;
    if (hadSession) {
        restore_ok = [self restoreHostCvars];
        if (hadStarted && !self.hostDisconnectEnded)
            restore_ok &= [self queueConsoleCommand:"disconnect" arg:NULL];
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
    if (restore_ok) {
        self.hostSessionActive = NO;
        self.hostedMapStarted = NO;
        self.hostConnectedOnce = NO;
    }
    // Keep the overlay while the restore could not be queued: Stop retries it.
    if (restore_ok || !hadSession) {
        rt_lan_overlay_session_end();
        if (self.hostStageDir.length) {
            rt_lan_remove_tree(self.hostStageDir.UTF8String);
            self.hostStageDir = nil;
        }
        self.hostOverlayRoot = nil;
    }
    self.hostStatusLabel.text = restore_ok
        ? @"Not hosting."
        : @"Not hosting. Could not queue the console restore (queue full); stop again to retry.";
    [self updateHostSummary];
    [self updateJoinAvailability];
}

- (void)startBrowsing {
    if (self.hosting) return;
    [self stopBrowsing];
    self.statusLabel.text = @"Looking for nearby hosts…";
    [self.entries removeAllObjects];
    [self.services removeAllObjects];
    self.selectedEntry = nil;
    [self rebuildEntries];
    [self updateDetail];
    self.browsing = YES;
    self.browser = [[NSNetServiceBrowser alloc] init];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_p2coop._tcp." inDomain:@"local."];
    [self updateDetail];
}

- (void)stopBrowsing {
    if (self.browser) {
        [self.browser stop];
        self.browser.delegate = nil;
        self.browser = nil;
    }
    for (NSNetService *s in self.services.allValues) {
        s.delegate = nil;
        [s stop];
    }
    [self.services removeAllObjects];
    self.browsing = NO;
}

// NSNetServiceBrowserDelegate
- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    if ((self.hostService && [service.name isEqualToString:self.hostService.name]) ||
        (self.publishedHostName && [service.name isEqualToString:self.publishedHostName]))
        return; // our own hosted game
    service.delegate = self;
    self.services[service.name] = service;
    [service resolveWithTimeout:4.0];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didRemoveService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    self.services[service.name] = nil;
    for (P2LanEntry *e in [self.entries copy]) {
        if ([e.name isEqualToString:service.name]) {
            if (self.selectedEntry == e) self.selectedEntry = nil;
            [self.entries removeObject:e];
        }
    }
    [self rebuildEntries];
    [self updateDetail];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didNotSearch:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)browser;
    fprintf(stderr, "[lan] Bonjour search failed: %s\n", errorDict.description.UTF8String);
    self.browsing = NO;
    self.statusLabel.text = @"Bonjour unavailable.";
}

- (void)netService:(NSNetService *)sender didNotResolve:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)sender; (void)errorDict;
}

static int address_score(uint32_t ip) {
    if ((ip >> 24) == 127 || ip == 0 || (ip >> 24) == 0) return -1; // loopback / unspecified
    if ((ip >> 16) == 0xa9fe) return 0;                              // 169.254 link-local
    if ((ip >> 16) == 0xc0a8 || (ip >> 24) == 10 ||
        (ip >> 20) == 0xac1) return 3;                               // private LAN
    return 2;
}

- (void)netServiceDidPublish:(NSNetService *)sender {
    if (sender == self.hostService)
        fprintf(stderr, "[lan] Bonjour published host: %s (%s, HTTP %d, UDP %d)\n",
                sender.name.UTF8String, self.hostLocalIP.UTF8String, self.httpPort, RT_LAN_UDP_PORT_DEFAULT);
}
- (void)netService:(NSNetService *)sender didNotPublish:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    fprintf(stderr, "[lan] Bonjour publish failed: %s\n", errorDict.description.UTF8String);
    if (sender == self.hostService) {
        NSString *msg = [NSString stringWithFormat:@"Bonjour publish failed: %@", errorDict.description];
        dispatch_async(dispatch_get_main_queue(), ^{
            P2LanOverlayView *v = self;
            if (v && v.hosting) v.hostStatusLabel.text = msg;
        });
    }
}
- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    NSString *address = nil;
    int bestScore = -1;
    NSDictionary<NSString *, NSData *> *txt = [NSNetService dictionaryFromTXTRecordData:sender.TXTRecordData];
    // Prefer the host's explicit TXT address: mDNS hostname resolution on
    // macOS can return a 169.254 link-local address even when a private LAN
    // address exists, and sv_lan rejects LAN clients in that case.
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
    if (!address.length) return;
    NSString *version = txt_value(txt, @"v");
    NSString *game = txt_value(txt, @"game");
    NSString *mod = txt_value(txt, @"mod");
    NSString *state = txt_value(txt, @"state");
    NSString *map = txt_value(txt, @"map");
    NSString *udp = txt_value(txt, @"udp");
    NSString *builtin = txt_value(txt, @"builtin");
    NSString *size = txt_value(txt, @"size");
    NSString *files = txt_value(txt, @"files");
    BOOL isBuiltin = builtin.length && [builtin hasPrefix:@"1"];
    const rt_game_profile *profile = rt_ios_current_game()->profile;
    NSString *myGame = [NSString stringWithUTF8String:profile->name];
    NSString *myMod = [NSString stringWithUTF8String:profile->mod];
    (void)version;
    if (game.length && ![game isEqualToString:myGame]) return;
    if (mod.length && ![mod isEqualToString:myMod]) return;

    P2LanEntry *entry = nil;
    for (P2LanEntry *e in self.entries) if ([e.name isEqualToString:sender.name]) { entry = e; break; }
    BOOL autoSelected = NO;
    if (!entry) {
        entry = [P2LanEntry new];
        entry.name = sender.name;
        [self.entries addObject:entry];
        // Select the first server, but never replace an existing selection
        // when more servers show up.
        if (!self.selectedEntry) { self.selectedEntry = entry; autoSelected = YES; }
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
    if (autoSelected && self.panelOpen && !self.panelShowsHost &&
        !self.hosting && !atomic_load(&_joining))
        [self.pairingField becomeFirstResponder];
    if (isBuiltin) {
        // Built-in co-op hosts advertise the level in TXT and run no HTTP
        // server; both games already have the map data.
        entry.infoLoaded = YES;
        entry.infoValid = YES;
        entry.totalBytes = 0;
        entry.fileCount = 0;
        [self rebuildEntries];
        [self updateDetail];
        return;
    }
    [self rebuildEntries];
    [self updateDetail];
    [self fetchInfoForEntry:entry];
}

- (void)netServiceDidStop:(NSNetService *)sender {
    (void)sender;
}

- (void)fetchInfoForEntry:(P2LanEntry *)entry {
    if (entry.builtinHost || entry.infoFetching) return;
    entry.infoFetching = YES;
    entry.error = nil;
    NSString *address = [entry.address copy];
    int port = entry.port;
    const rt_game_profile *profile = rt_ios_current_game()->profile;
    NSString *expectGame = [NSString stringWithUTF8String:profile->name];
    NSString *expectMod = [NSString stringWithUTF8String:profile->mod];
    NSString *pairing = [self trimmedPairingCode];
    __weak P2LanOverlayView *weakSelf = self;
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
        int rc = rt_lan_client_fetch_info(address.UTF8String, port, &limits, expectGame.UTF8String, expectMod.UTF8String,
                                          &info, &opt, err, sizeof(err));
        uint64_t total = info.total_bytes;
        size_t files = info.file_count;
        int mapBuiltin = info.map_builtin;
        NSString *map = info.map[0] ? [NSString stringWithUTF8String:info.map] : nil;
        NSString *state = info.state[0] ? [NSString stringWithUTF8String:info.state] : nil;
        NSString *remoteError = rc < 0 ? [NSString stringWithUTF8String:err] : nil;
        rt_lan_manifest_free(&info);
        dispatch_async(dispatch_get_main_queue(), ^{
            P2LanOverlayView *strong = weakSelf;
            if (!strong) return;
            // Entry may have been removed (host went away) while we fetched.
            if (![strong.entries containsObject:entry]) return;
            entry.infoFetching = NO;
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
            if (needsCode) entry.error = nil;
            else if (rc < 0) entry.error = remoteError.length ? remoteError : @"Host did not answer";
            else entry.error = nil;
            [strong rebuildEntries];
            if (strong.selectedEntry == entry) [strong updateDetail];
        });
    });
}

- (void)rebuildEntries {
    for (UIView *v in [self.entriesStack.arrangedSubviews copy]) {
        [self.entriesStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    if (!self.entries.count) {
        UILabel *l = [self label:self.browsing ? @"Looking for nearby hosts…" : @"No nearby hosts."
                           size:13 bold:NO color:[UIColor colorWithWhite:0.7 alpha:1]];
        l.textAlignment = NSTextAlignmentCenter;
        [self.entriesStack addArrangedSubview:l];
        return;
    }
    for (NSUInteger i = 0; i < self.entries.count; ++i) {
        P2LanEntry *e = self.entries[i];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        [b setTitle:e.title forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:13];
        b.titleLabel.numberOfLines = 2;
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.contentEdgeInsets = UIEdgeInsetsMake(6, 8, 6, 8);
        b.backgroundColor = (e == self.selectedEntry) ? [UIColor colorWithWhite:1 alpha:0.22] : [UIColor colorWithWhite:1 alpha:0.06];
        b.layer.cornerRadius = 6;
        b.tag = (NSInteger)i;
        [b addTarget:self action:@selector(entryTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.entriesStack addArrangedSubview:b];
        [b.widthAnchor constraintEqualToAnchor:self.entriesStack.widthAnchor].active = YES;
    }
}

- (void)entryTapped:(UIButton *)sender {
    NSInteger i = sender.tag;
    if (i < 0 || (NSUInteger)i >= self.entries.count) return;
    self.selectedEntry = self.entries[i];
    if (!self.selectedEntry.infoLoaded) [self fetchInfoForEntry:self.selectedEntry];
    [self rebuildEntries];
    [self updateDetail];
    if (!self.hosting && !atomic_load(&_joining)) [self.pairingField becomeFirstResponder];
}

- (NSString *)trimmedPairingCode {
    return pairing_digits(self.pairingField.text);
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string {
    if (textField != self.pairingField) return YES;
    for (NSUInteger i = 0; i < string.length; ++i) {
        unichar c = [string characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    NSString *updated = [textField.text stringByReplacingCharactersInRange:range withString:string];
    return updated.length <= LAN_PAIRING_LENGTH;
}

- (void)pairingChanged:(id)sender {
    (void)sender;
    NSString *digits = pairing_digits(self.pairingField.text);
    if (![digits isEqualToString:self.pairingField.text])
        self.pairingField.text = digits;
    [self updateDetail];
    if (digits.length == LAN_PAIRING_LENGTH) [self ensureJoinFieldVisible:YES];
}

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    if (textField != self.pairingField) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureJoinFieldVisible:YES];
    });
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (textField != self.pairingField) return;
    P2LanEntry *e = self.selectedEntry;
    if (e && !e.builtinHost && e.infoValid && !e.infoFetching && !atomic_load(&_joining) &&
        self.trimmedPairingCode.length == LAN_PAIRING_LENGTH)
        [self fetchInfoForEntry:e];
}

- (void)updateDetail {
    if (self.hosting) {
        self.detailLabel.text = @"Hosting is active.";
        self.joinButton.enabled = NO;
        return;
    }
    P2LanEntry *e = self.selectedEntry;
    if (!e) {
        self.detailLabel.text = @"Select a nearby game.";
        self.joinButton.enabled = NO;
        return;
    }
    if (e.infoValid) {
        if (e.builtinHost) {
            self.detailLabel.text = [NSString stringWithFormat:
                @"Selected: %@ — %@\nBuilt-in co-op level: no download needed, host %@ (UDP %d)",
                e.name.length ? e.name : e.address, e.mapName.length ? e.mapName : @"?",
                e.address, e.udpPort];
        } else if (e.needsPairingCode) {
            self.detailLabel.text = [NSString stringWithFormat:
                @"Selected: %@ — %@\nPairing code required — enter the code shown on the host.",
                e.name.length ? e.name : e.address, e.mapName.length ? e.mapName : @"?"];
        } else {
            self.detailLabel.text = [NSString stringWithFormat:@"Selected: %@ — %@\n%@, %zu files, host %@:%d",
                                     e.name.length ? e.name : e.address, e.mapName.length ? e.mapName : @"?",
                                     size_text(e.totalBytes), e.fileCount, e.address, e.port];
        }
        BOOL haveCode = self.trimmedPairingCode.length == LAN_PAIRING_LENGTH;
        if (!haveCode)
            self.detailLabel.text = [self.detailLabel.text stringByAppendingString:@"\nEnter the 4-digit pairing code shown on the host."];
        self.joinButton.enabled = haveCode && !atomic_load(&_joining);
    } else if (e.error.length) {
        self.detailLabel.text = [NSString stringWithFormat:@"Selected: %@ — %@", e.name.length ? e.name : e.address, e.error];
        self.joinButton.enabled = NO;
    } else {
        self.detailLabel.text = [NSString stringWithFormat:@"Selected: %@ — checking host…", e.address];
        self.joinButton.enabled = NO;
    }
}

- (void)joinTapped:(id)sender {
    (void)sender;
    if (self.hosting) return;
    P2LanEntry *e = self.selectedEntry;
    if (!e || !e.infoValid) return;
    if (!rt_client_dll_present()) {
        [self showMissingClientDllAlert];
        return;
    }
    if (self.trimmedPairingCode.length != LAN_PAIRING_LENGTH) {
        self.detailLabel.text = @"Enter the 4-digit pairing code shown on the host.";
        self.joinButton.enabled = NO;
        return;
    }
    if (!rt_ios_game_ui_visible()) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Leave current game?"
            message:@"Downloading this map will disconnect you from the current game and join the Mac host."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        __weak P2LanOverlayView *weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"Download & Join" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { (void)a; [weakSelf beginJoin:e]; }]];
        UIViewController *vc = self.window.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        [vc presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self beginJoin:e];
}

- (void)cancelTapped:(id)sender {
    (void)sender;
    if (atomic_load(&_joining)) {
        atomic_store(&_cancelFlag, 1);
        ++_generation;
        ++self.joinGeneration;
        rt_console_cancel_command("connect");
        rt_console_cancel_command("disconnect");
        self.joinConnectPending = NO;
        rt_lan_overlay_session_end();
        self.statusLabel.text = @"Cancelling…";
    }
}

static void progress_cb(void *ctx, const char *path, uint64_t file_done, uint64_t file_size,
                        uint64_t total_done, uint64_t total_size, size_t file_index, size_t file_count) {
    (void)file_done; (void)file_size;
    P2LanOverlayView *view = (__bridge P2LanOverlayView *)ctx;
    NSString *p = path ? [NSString stringWithUTF8String:path] : @"";
    NSString *base = p.lastPathComponent;
    double frac = total_size ? (double)total_done / (double)total_size : 0;
    NSString *status = [NSString stringWithFormat:@"Downloading %@ (%zu/%zu) — %@ / %@",
                        base, file_index, file_count, size_text(total_done), size_text(total_size)];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!atomic_load(&view->_joining)) return;
        view.progressView.progress = (float)frac;
        view.statusLabel.text = status;
    });
}

static int cancel_cb(void *ctx) {
    P2LanOverlayView *view = (__bridge P2LanOverlayView *)ctx;
    return atomic_load(&view->_cancelFlag);
}

// Source A2S_INFO probe: confirms the Mac's listen server is up on UDP before
// issuing `connect`, instead of connecting while the map is still loading.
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
        // A2S_INFO challenge: resend the query with the 4-byte challenge.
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

- (void)beginJoin:(P2LanEntry *)entry {
    if (!entry || !entry.infoValid || atomic_load(&_joining)) return;
    if (self.trimmedPairingCode.length != LAN_PAIRING_LENGTH) return;
    if (self.hosting || self.hostSessionActive) [self stopHosting];
    BOOL needDisconnect = !rt_ios_game_ui_visible();
    self.joinConnectPending = NO;
    rt_lan_overlay_session_end();
    atomic_store(&_cancelFlag, 0);
    atomic_store(&_joining, 1);
    NSUInteger generation = ++self.joinGeneration;
    int gen = ++_generation;
    (void)gen;
    // Stop Bonjour discovery during the join: the Mac closes its service once
    // the transfer completes, and removing the entry would replace the progress
    // UI with "Looking for nearby hosts".
    [self stopBrowsing];
    self.joinButton.enabled = NO;
    self.closeButton.enabled = NO;
    self.cancelButton.hidden = NO;
    self.progressView.hidden = NO;
    self.progressView.progress = 0;
    self.statusLabel.text = @"Checking host manifest…";

    const rt_game_profile *profile = rt_ios_current_game()->profile;
    char modRoot[PATH_MAX] = "";
    const char *user = rt_user_root();
    if (user && *user) snprintf(modRoot, sizeof(modRoot), "%s/%s", user, profile->mod);
    NSString *host = [entry.address copy];
    int port = entry.port;
    BOOL builtinHost = entry.builtinHost;
    int udpHint = entry.udpPort;
    NSString *pairing = [self trimmedPairingCode];
    NSString *expectGame = [NSString stringWithUTF8String:profile->name];
    NSString *expectMod = [NSString stringWithUTF8String:profile->mod];
    NSString *modRootString = [NSString stringWithUTF8String:modRoot];
    __weak P2LanOverlayView *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        P2LanOverlayView *strong = weakSelf;
        if (!strong) return;
        rt_lan_limits limits;
        rt_lan_default_limits(&limits);
        rt_lan_client_options opt;
        rt_lan_client_options_default(&opt);
        snprintf(opt.pairing_code, sizeof(opt.pairing_code), "%s", pairing.UTF8String);
        opt.progress = progress_cb;
        opt.cancelled = cancel_cb;
        opt.ctx = (__bridge void *)strong;
        char err[256] = "";
        int rc = 0;
        int udpPort = udpHint > 0 ? udpHint : RT_LAN_UDP_PORT_DEFAULT;
        NSString *packRoot = nil;
        if (builtinHost) {
            // Built-in host: no files to transfer, but the host still needs
            // /v1/done before it starts the map.
            rc = rt_lan_client_confirm_done(host.UTF8String, port, pairing.UTF8String, 5000, err, sizeof(err));
            if (rc == 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (atomic_load(&strong->_joining))
                        strong.statusLabel.text = @"Built-in co-op level — waiting for host server…";
                });
            }
        } else {
            rt_lan_manifest fresh;
            rt_lan_manifest_init(&fresh);
            rc = rt_lan_client_fetch_info(host.UTF8String, port, &limits, expectGame.UTF8String, expectMod.UTF8String,
                                          &fresh, &opt, err, sizeof(err));
            if (fresh.udp_port > 0) udpPort = fresh.udp_port;
            if (rc == 0) {
                char pack[PATH_MAX] = "";
                if (modRootString.length && rt_lan_received_pack_root(modRootString.UTF8String, &fresh, pack, sizeof(pack)) == 0)
                    packRoot = [NSString stringWithUTF8String:pack];
                char reuse_err[256] = "";
                if (packRoot.length) {
                    rt_lan_library_reuse_existing_map_into(modRootString.UTF8String,
                                                           packRoot.UTF8String,
                                                           &fresh, reuse_err, sizeof(reuse_err));
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (atomic_load(&strong->_joining)) strong.statusLabel.text = @"Comparing files…";
                });
                if (packRoot.length) {
                    rc = rt_lan_client_sync(host.UTF8String, port, packRoot.UTF8String, &fresh, &limits,
                                            &opt, err, sizeof(err));
                } else {
                    snprintf(err, sizeof(err), "user data folder unavailable");
                    rc = -1;
                }
            }
            rt_lan_manifest_free(&fresh);
        }
        if (rc == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (atomic_load(&strong->_joining)) strong.statusLabel.text = @"Waiting for the Mac to start the map…";
            });
            // The Mac starts loading the map in parallel with our download;
            // wait until its UDP server answers before connecting.
            int tries = 0;
            while (!atomic_load(&strong->_cancelFlag) && tries < 30) {
                if (host_udp_ready(host.UTF8String, udpPort)) break;
                if (tries == 4) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (atomic_load(&strong->_joining))
                            strong.statusLabel.text = [NSString stringWithFormat:@"Waiting for the Mac's server (UDP %d)…", udpPort];
                    });
                }
                usleep(500000);
                ++tries;
            }
            if (atomic_load(&strong->_cancelFlag)) rc = -2;
            // If the A2S probe never answers, still issue connect: the game
            // retries while the host finishes loading its map.
        }
        NSString *errorText = rc < 0 && err[0] ? [NSString stringWithUTF8String:err] : @"Could not reach the host";
        dispatch_async(dispatch_get_main_queue(), ^{
            P2LanOverlayView *v = weakSelf;
            if (!v) return;
            if (v->_generation != gen) {
                atomic_store(&v->_joining, 0);
                v.closeButton.enabled = YES;
                v.cancelButton.hidden = YES;
                return;
            }
            atomic_store(&v->_joining, 0);
            v.closeButton.enabled = YES;
            v.cancelButton.hidden = YES;
            if (rc == 0) {
                v.progressView.progress = 1;
                v.statusLabel.text = builtinHost ? @"Joining…" : @"Download complete — joining…";
                if (!builtinHost) {
                    v.hostMapTabs.selectedSegmentIndex = 1;
                    [v hostRefreshTapped:nil];
                }
                [v finishJoinToHost:host port:udpPort pairing:pairing generation:generation
                      needDisconnect:needDisconnect overlayRoot:builtinHost ? nil : packRoot];
            } else {
                v.progressView.hidden = YES;
                NSString *failedPrefix = builtinHost ? @"Join failed" : @"Download failed";
                NSString *shownError = [errorText rangeOfString:@"HTTP 401"].location != NSNotFound
                    ? @"pairing code rejected (HTTP 401)" : errorText;
                v.statusLabel.text = rc == -2 ? (builtinHost ? @"Join cancelled." : @"Download cancelled.")
                                              : [NSString stringWithFormat:@"%@: %@", failedPrefix, shownError];
                [v updateDetail];
            }
        });
    });
}

- (BOOL)activateJoinOverlay:(NSString *)overlayRoot {
    if (!overlayRoot.length || rt_lan_overlay_session_begin(overlayRoot.UTF8String) < 0) {
        self.statusLabel.text = @"Could not activate the LAN map folder.";
        return NO;
    }
    return YES;
}

- (void)finishJoinToHost:(NSString *)host port:(int)port pairing:(NSString *)pairing generation:(NSUInteger)generation needDisconnect:(BOOL)needDisconnect overlayRoot:(NSString *)overlayRoot {
    BOOL needsOverlay = overlayRoot.length > 0;
    NSString *connectAddress = port > 0 ? [NSString stringWithFormat:@"%@:%d", host, port] : [host copy];
    // Queue engine commands; game_state.c drains them with the guest lock on
    // the main thread. Only disconnect when actually in a game: running
    // disconnect in the main menu can leave the UI without menu items.
    if (needDisconnect) {
        if (![self queueConsoleCommand:"disconnect" arg:NULL]) {
            self.statusLabel.text = @"Could not queue disconnect (console queue full).";
            return;
        }
        __weak P2LanOverlayView *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            P2LanOverlayView *strong = weakSelf;
            if (!strong || strong.joinGeneration != generation) return;
            if (needsOverlay && ![strong activateJoinOverlay:overlayRoot]) return;
            if (![strong queueConsoleCommand:"connect" arg:connectAddress.UTF8String]) {
                if (needsOverlay) rt_lan_overlay_session_end();
                strong.statusLabel.text = @"Could not queue connect (console queue full).";
            }
        });
    } else {
        if (needsOverlay && ![self activateJoinOverlay:overlayRoot]) return;
        BOOL ok = YES;
        ok &= [self queueConsoleCommand:"connect" arg:connectAddress.UTF8String];
        if (!ok) {
            if (needsOverlay) rt_lan_overlay_session_end();
            self.statusLabel.text = @"Could not queue join command (console queue full).";
            return;
        }
    }
    self.pairingField.text = @"";
    [self updateDetail];
    if (needsOverlay) {
        // The panel now hides while the engine connects; panel close must not
        // drop the overlay session before the connection is established.
        self.joinConnectPending = YES;
        self.joinConnectDeadline = NSDate.date.timeIntervalSinceReferenceDate + 70.0;
    }
    [self hidePanel];
}

@end

static P2LanOverlayView *overlay;

void rt_ios_lan_ui_bring_to_front(void) {
    if (overlay && overlay.superview && overlay.superview.subviews.lastObject != overlay)
        [overlay.superview bringSubviewToFront:overlay];
}

void rt_ios_lan_ui_key_enter(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ rt_ios_lan_ui_key_enter(); });
        return;
    }
    if (overlay && rt_ios_lan_panel_open()) [overlay handleEnterKey];
}

void rt_ios_lan_ui_key_escape(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ rt_ios_lan_ui_key_escape(); });
        return;
    }
    if (overlay && rt_ios_lan_panel_open()) [overlay handleEscapeKey];
}

static int ios_lan_ui_supported(void) {
    const rt_ios_game *game = rt_ios_current_game();
    // Only Portal 2 has LAN co-op; hide the button/overlay in Portal 1 and
    // Half-Life builds.
    return game && game->profile && game->profile->name && !strcmp(game->profile->name, "portal2");
}

void rt_ios_lan_ui_attach(SDL_Window *window) {
    if (overlay || !window) return;
    if (!ios_lan_ui_supported()) return;
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT) {
        fprintf(stderr, "[lan] overlay not attached: UIKit window unavailable (%s)\n", SDL_GetError());
        return;
    }
    UIWindow *host = info.info.uikit.window;
    if (!host) return;
    // Always attach; the Settings switch is checked live in -tick so toggling
    // it in the Settings app does not need an app relaunch.
    overlay = [[P2LanOverlayView alloc] initWithFrame:host.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:overlay];
    fprintf(stderr, "[lan] LAN Co-op overlay attached\n");
}

#pragma clang diagnostic pop
#endif
