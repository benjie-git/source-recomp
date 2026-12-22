// Development only: the real window with made-up games, and a stand-in for
// setup.sh, to look at every screen without building anything. Off unless the
// app is started with --demo; it then detects nothing, unpacks nothing, opens
// no other app and logs to a temporary folder.
//
//   "Natif Installer.app/Contents/MacOS/installer" --demo building --appearance dark
//
// It prints the window's number, for `screencapture -l <number> out.png`.
import AppKit

struct Demo {
    static var current: Demo?
    /// "play" waits for the Build button, then runs a whole build in half a minute.
    static let screens = ["games", "none", "tools", "installing-tools", "files", "arriving", "incomplete", "files-found",
                          "ready", "no-tools", "building", "preparing", "stopped", "done", "done-all", "failed", "failed-files", "play"]

    let screen: String
    let appearance: String?
    let front: Bool             // --front: active window colors, at the cost of taking the focus
    let folder: URL
    var script: URL { folder.appendingPathComponent("setup.sh") }
    var log: URL { folder.appendingPathComponent("NatifInstaller.log") }

    init?(args: [String]) {
        guard let screen = args.first, Demo.screens.contains(screen) else { return nil }
        self.screen = screen
        appearance = args.firstIndex(of: "--appearance").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        front = args.contains("--front")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("natif-installer-demo-\(getpid())")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try standIn.write(to: script, atomically: true, encoding: .utf8)
        } catch { return nil }
    }

    /// Prints what setup.sh and the build tools print, at the pace of the screen.
    private var standIn: String {
        let pace = screen == "play" ? "0.6" : "0.01"
        let failure: String
        switch screen {
        case "failed": failure = "echo 'compilation failed:'; echo \"$gen/part_214.c:\"; echo 'clang: error: unable to execute command: Killed: 9'; exit 1"
        case "failed-files": failure = "echo 'error: the Linux binaries in /Users/me/depot_224 are not the release this checkout supports (changed: bin/engine.so).' >&2; exit 1"
        default: failure = ":"
        }
        return """
        trap 'kill $! 2>/dev/null; exit 130' INT TERM
        case "$2" in hl2) t='Half-Life 2' ;; portal1) t='Portal' ;; mel) t='Portal Stories Mel' ;; *) t='Portal 2' ;; esac
        gen=build/game/gen/src
        say() { printf '%s\\n' "$*"; sleep \(pace); }
        step() { printf '\\n==> %s\\n' "$*"; sleep \(pace); }
        step 'Checking tools'; say 'ok: Python 3.9.6, Apple LLVM version 21.0.0'
        step 'Finding the games'; say "$t:"
        step 'Host libraries (SDL2, FreeType, Fontconfig)'; say 'host libraries: prebuilt'
        \(screen == "preparing" ? "sleep 600 & wait $!" : ":")
        step 'Writing config/local.json'
        step "Preparing the Linux modules of $t"; say '575 imports libc'
        step "Recompiling $t (about 10 minutes the first time, seconds afterwards)"
        for i in 10 20 30 40 50 60 70 80; do say "  lifted $i/80 jobs: $((i * 1586)) functions, $((i * 191000)) instructions, $i s"; done
        say '1891 named roots, 87404 roots (7335 from code pointers), 126869 native functions'
        for i in 33 66 99 132 165; do say "  compiled $i/330 files, $((i * 3 / 2)) s"; done
        \(screen == "building" || screen == "stopped" ? "sleep 600 & wait $!" : ":")
        if [ "$2" != portal2 ]; then \(failure); fi
        for i in 198 231 264 297 330; do say "  compiled $i/330 files, $((i * 3 / 2)) s"; done
        case "$*" in *--puzzle-maker*) step 'Building the Puzzle Maker map compilers'; say '  lifted 4/4 jobs: 1 functions, 9 instructions, 4 s'
            for i in 10 20 30 40; do say "  compiled $i/40 files, $i s"; done ;; esac
        \(screen == "done-all" ? "[ \"$2\" = portal2 ] && echo 'warning: Puzzle Maker map compilers did not build: continuing with the Portal 2 installation' >&2" : ":")
        step "Creating $HOME/Applications/$t Natif.app"
        exit 0
        """
    }

    @MainActor
    func fill(_ model: Installer) {
        if let appearance { NSApp.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua) }
        func put(_ id: String, linux: Bool = true, selected: Bool = true) {
            guard let game = allGames.first(where: { $0.id == id }) else { return }
            model.states[id] = GameState(game: steamSupport.appendingPathComponent("steamapps/common/\(game.installFolder)"),
                                         linux: linux ? steamSupport.appendingPathComponent("steamapps/content/app_\(game.appID)/depot_\(game.linuxDepot)") : nil,
                                         selected: selected)
        }
        model.tools = true
        model.lastChecked = Date()
        put("portal2"); put("hl2")
        put("portal1", linux: false, selected: false)
        switch screen {
        case "none":
            for game in allGames { model.states[game.id] = GameState() }
        case "tools", "installing-tools":
            model.tools = false; model.current = .tools; model.toolsRequested = screen != "tools"
        case "no-tools":
            model.tools = false; model.current = .build
        case "files":
            put("portal2", linux: false); model.states["portal2"]?.needsWindows = true
            put("hl2", linux: false); model.current = .files
            model.copied = allGames[0].depotCommand
        case "arriving":
            model.states["portal2"]?.needsWindows = true
            put("hl2", linux: false); model.states["hl2"]?.linuxArriving = 187_000_000; model.current = .files
        case "incomplete":
            model.states["portal2"]?.dataIssue = "Incomplete game data"
            model.states["hl2"] = GameState(selected: true); model.current = .files
        case "files-found": model.current = .files
        case "ready", "play": model.current = .build
        case "building", "stopped", "preparing", "done", "failed", "failed-files", "done-all":
            if screen == "done" { model.states["hl2"]?.selected = false }
            if screen == "done-all" { put("portal1"); put("mel") }
            model.install()
            if screen == "stopped" { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { model.cancel() } }
        default: break
        }
        if front { NSApp.activate(ignoringOtherApps: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            for window in NSApp.windows where window.isVisible { print("window", window.windowNumber) }
            fflush(stdout)
        }
    }
}
