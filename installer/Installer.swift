// Natif installer: a window around ./setup.sh for people who do not use
// Terminal. It carries a snapshot of the repository (Resources/source.tar.gz,
// made by tools/build_installer.sh), unpacks it in Application Support, finds
// the games the way setup.sh does, then runs setup.sh once per
// game the user ticked and shows its steps. It never downloads a game: the
// Steam console does, by the user's hand.
//
// This file: detection, the build and its progress. Interface.swift: the
// window. Demo.swift: the window with made-up games and a stand-in setup.sh.
//
//   installer --detect                     prints what it finds, then exits
//   installer --demo <screen> [...]        development only, see Demo.swift
import AppKit
import SwiftUI

// $HOME first (the same folder for a Finder app), so tests can point elsewhere.
let home = ProcessInfo.processInfo.environment["HOME"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser
// Source and build of the games (~5 GB each), apart from their saves.
// The folder name is the first release's (Portal 2 only), kept so that an
// update rebuilds incrementally; uninstall.sh trashes it on its own yes.
let sourceDir = home.appendingPathComponent("Library/Application Support/Portal 2 Natif Build")
let steamSupport = home.appendingPathComponent("Library/Application Support/Steam")
let logFile = home.appendingPathComponent("Library/Logs/NatifInstaller.log")

// MARK: - Games (tools/games.py, setup.sh)

struct Game: Identifiable, Equatable {
    let id: String              // setup.sh --game
    let title: String
    let appID: Int
    let dataDepot: Int          // depot with the game data, separate from the Linux binaries
    let linuxDepot: Int
    let linuxSize: String
    let marker: String          // folder inside the game folder
    let markerFile: String      // file that only a complete install has (Steam can leave an empty marker folder)
    let installFolder: String   // under steamapps/common
    let linuxFiles: [String]    // files of the Linux depot (setup.sh's checks)
    let minutes: Int
    let iconFile: String        // the game's own icon, inside the game folder (tools/games.py)
    var mapCompiler: String? = nil   // Linux depot file of the Puzzle Maker's map compilers (setup.sh --puzzle-maker)
    var linuxManifest: String? = nil // supported release of the Linux depot (config/game-depot.json), nil: the current one
    var windowsDepot: Int? = nil    // optional depot of the Windows client.dll (Portal 2: 624, setup.sh)
    var windowsFile: String? = nil  // client.dll in that depot, the game folder, or the user data folder

    var appName: String { "\(title) Natif" }
    var installedApp: URL { home.appendingPathComponent("Applications/\(appName).app") }
    var depotCommand: String { "download_depot \(appID) \(linuxDepot)" + (linuxManifest.map { " \($0)" } ?? "") }
    var dataCommand: String { "download_depot \(appID) \(dataDepot)" }
    var windowsCommand: String { "download_depot \(appID) \(windowsDepot ?? 0)" }

    func isGameFolder(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(markerFile).path)
    }
    func dataIssue(_ url: URL) -> String? {
        guard id == "portal2" else { return nil }
        let relative = "portal2_dlc2/scripts/editoritems.txt"
        let file = url.appendingPathComponent(relative)
        let info = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info?.isRegularFile == true, (info?.fileSize ?? 0) > 0,
              FileManager.default.isReadableFile(atPath: file.path), isDir(url.appendingPathComponent("platform")) else {
            return "Incomplete game data: check \(relative) (missing, unreadable or empty) and the platform folder. An empty placeholder does not help. In Steam, verify the integrity of Portal 2's files (Properties > Installed Files), choose a complete game folder, or download the game data below:"
        }
        return nil
    }
    func isLinuxDepot(_ url: URL) -> Bool {
        linuxFiles.allSatisfy { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
    }
    func hasMapCompiler(_ linux: URL?) -> Bool {
        guard let mapCompiler, let linux else { return false }
        return FileManager.default.fileExists(atPath: linux.appendingPathComponent(mapCompiler).path)
    }
    func findGame() -> URL? {
        let installed = steamSupport.appendingPathComponent("steamapps/common/\(installFolder)")
        let candidates = [installed, findDepot(appID, dataDepot)].compactMap { $0 }.filter(isGameFolder)
        return candidates.first(where: { dataIssue($0) == nil }) ?? candidates.first
    }
    func findLinux() -> URL? {
        if let depot = findDepot(appID, linuxDepot), isLinuxDepot(depot) { return depot }
        return nil
    }
    private func isRealClientFile(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), !dir.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 0 else { return false }
        return true
    }
    func hasWindowsClient(in gameDir: URL?) -> Bool {
        guard let windowsFile else { return false }
        let overlay = home.appendingPathComponent("Library/Application Support/\(appName)/userdata/\(windowsFile)")
        return [gameDir?.appendingPathComponent(windowsFile), overlay].compactMap { $0 }.contains(where: isRealClientFile)
    }
    func isWindowsDepot(_ url: URL) -> Bool {
        guard let windowsFile else { return false }
        var dir: ObjCBool = false
        let path = url.appendingPathComponent(windowsFile).path
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && !dir.boolValue
    }
    func findWindows() -> URL? {
        guard let windowsDepot, let depot = findDepot(appID, windowsDepot), isWindowsDepot(depot) else { return nil }
        return depot
    }
}

let mapCompilerMinutes = 10

let allGames = [
    Game(id: "portal2", title: "Portal 2", appID: 620, dataDepot: 621, linuxDepot: 661, linuxSize: "about 90 MB",
         marker: "portal2", markerFile: "portal2/pak01_dir.vpk", installFolder: "Portal 2",
         linuxFiles: ["bin/linux32/engine.so", "portal2/bin/linux32/server.so"], minutes: 10, iconFile: "portal2/resource/game.icns",
         mapCompiler: "bin/linux32/vbsp_linux", linuxManifest: "6767451192724244061",
         windowsDepot: 624, windowsFile: "portal2/bin/client.dll"),
    Game(id: "hl2", title: "Half-Life 2", appID: 220, dataDepot: 221, linuxDepot: 224, linuxSize: "about 320 MB",
         marker: "hl2_complete", markerFile: "hl2_complete/gameinfo.txt", installFolder: "Half-Life 2",
         linuxFiles: ["hl2_linux", "bin/engine.so", "hl2_complete/bin/server.so"], minutes: 20, iconFile: "hl2/resource/game.icns"),
    Game(id: "portal1", title: "Portal", appID: 400, dataDepot: 401, linuxDepot: 404, linuxSize: "about 150 MB",
         marker: "portal", markerFile: "portal/gameinfo.txt", installFolder: "Portal",
         linuxFiles: ["hl2_linux", "bin/engine.so", "portal/bin/server.so", "bin/shaderapivk.so"], minutes: 10, iconFile: "portal/resource/game.icns"),
    Game(id: "mel", title: "Portal Stories Mel", appID: 317400, dataDepot: 317401, linuxDepot: 317404, linuxSize: "about 90 MB",
         marker: "portal_stories", markerFile: "portal_stories/bin/server.so", installFolder: "Portal Stories Mel",
         linuxFiles: ["portal2_linux", "bin/engine.so", "bin/shaderapivk.so"], minutes: 15, iconFile: "portal2.ico"),
]

// MARK: - Detection (same rules as setup.sh)

func isDir(_ url: URL) -> Bool {
    var dir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
}

/// Folder written by the Steam console's download_depot (setup.sh's find_depot).
func findDepot(_ app: Int, _ id: Int) -> URL? {
    guard isDir(steamSupport) else { return nil }
    let out = run("/usr/bin/find", [steamSupport.path, "-maxdepth", "9", "-type", "d",
                                    "-path", "*/content/app_\(app)/depot_\(id)"]).output
    return out.split(separator: "\n").first.map { URL(fileURLWithPath: String($0)) }
}

/// Command line tools or Xcode selected, with a clang. Never calls a /usr/bin
/// shim such as clang or python3: without the tools, they open Apple's prompt.
func hasCommandLineTools() -> Bool {
    let r = run("/usr/bin/xcode-select", ["-p"])
    let dir = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard r.status == 0, !dir.isEmpty else { return false }
    return ["usr/bin/clang", "Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"].contains {
        FileManager.default.isExecutableFile(atPath: "\(dir)/\($0)")
    }
}

@discardableResult
func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return (-1, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

// MARK: - Build progress

/// Where one setup.sh run is, read from its output. Counts are only the ones
/// the tools print ("lifted a/b jobs", "compiled a/b files"); a phase without
/// a count has none, and the window then shows an indeterminate bar.
struct BuildProgress: Equatable {
    enum Phase: Int, CaseIterable { case prepare, translate, compile, puzzleMaker, package }
    var phase = Phase.prepare
    var detail = "Unpacking the build tools"
    var done = 0, total = 0
    var secondsLeft: Double?     // measured on this phase's own pace, at `measured`
    var measured = Date.distantPast

    var fraction: Double? { total > 0 ? min(Double(done) / Double(total), 1) : nil }

    private mutating func enter(_ phase: Phase, _ detail: String) {
        self.phase = phase
        self.detail = detail
        done = 0; total = 0; secondsLeft = nil
    }

    /// "  compiled 33/330 files, 12 s" -> (33, 330, 12)
    private static func count(_ line: String, _ prefix: String) -> (Int, Int, Double?)? {
        guard line.hasPrefix(prefix) else { return nil }
        let parts = line.dropFirst(prefix.count).prefix { $0 != " " }.split(separator: "/")
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), b > 0 else { return nil }
        let words = line.split(separator: " ")
        let seconds = words.last == "s" && words.count > 1 ? Double(words[words.count - 2]) : nil
        return (a, b, seconds)
    }

    mutating func read(_ line: String, now: Date = Date()) {
        if line.hasPrefix("==> ") {
            let step = String(line.dropFirst(4))
            if step.hasPrefix("Recompiling") { enter(.translate, "Reading the game’s code") }
            else if step.hasPrefix("Building the Puzzle Maker") { enter(.puzzleMaker, "Reading the map tools’ code") }
            else if step.hasPrefix("Creating") { enter(.package, "Putting the app together") }
            else { enter(.prepare, BuildProgress.plain(step)) }
        } else if let (a, b, _) = BuildProgress.count(line, "  lifted ") {
            if phase != .puzzleMaker { phase = .translate }
            (done, total, secondsLeft) = (a, b, nil)
            detail = "Translating code"
        } else if line.hasPrefix("generated C up to date") || line.contains(" named roots, ") {
            // Translation is over (or was not needed); the compiler starts.
            let next = phase == .puzzleMaker ? Phase.puzzleMaker : .compile
            enter(next, "Starting the compiler")
        } else if let (a, b, seconds) = BuildProgress.count(line, "  compiled ") {
            if phase != .puzzleMaker { phase = .compile }
            if a >= b { enter(phase, "Linking"); return }
            (done, total) = (a, b)
            detail = "Compiling files"
            // Below a fifth of the files, the pace says little.
            if let seconds, a * 5 >= b { secondsLeft = seconds / Double(a) * Double(b - a); measured = now }
        }
    }

    /// setup.sh's step titles in plain words; an unknown one is shown as it is.
    private static func plain(_ step: String) -> String {
        let names = [("Checking tools", "Checking the developer tools"), ("Finding the games", "Checking the game files"),
                     ("Downloading", "Downloading support libraries"), ("Host libraries", "Getting the support libraries"),
                     ("Building libd3d9", "Building the Metal renderer, a few minutes the first time"),
                     ("Writing config", "Saving the settings"), ("Preparing the Linux modules", "Reading the game’s Linux version")]
        return names.first { step.hasPrefix($0.0) }?.1 ?? step
    }

    func timeLeft(at now: Date) -> String? {
        guard let secondsLeft else { return nil }
        let left = secondsLeft - now.timeIntervalSince(measured)
        if left < 60 { return "Less than a minute left in this step" }
        let minutes = Int((left / 60).rounded(.up))
        return "About \(minutes) minute\(minutes == 1 ? "" : "s") left in this step"
    }
}

/// A build that failed, in plain words, with the step where it can be fixed.
struct Failure: Equatable {
    enum Fix: Equatable { case retry, files, tools }
    let title: String
    let advice: String
    let fix: Fix
    let detail: String      // the tool's own message
    var command: String? = nil   // to paste in the Steam console before trying again

    init(title: String, advice: String, fix: Fix = .retry, detail: String) {
        self.title = title; self.advice = advice; self.fix = fix; self.detail = detail
    }

    init(game: Game, detail: String, log: [String]) {
        self.title = "\(game.title) could not be built"
        self.detail = detail
        let tail = log.suffix(60).joined(separator: "\n")
        func says(_ words: String...) -> Bool { words.contains { detail.localizedCaseInsensitiveContains($0) } }
        if tail.localizedCaseInsensitiveContains("No space left on device") {
            (advice, fix) = ("The disk is full. Make room, about 5 GB per game, then try again.", .retry)
        } else if says("command line tools") {
            (advice, fix) = ("Apple’s developer tools are missing or incomplete.", .tools)
        } else if says("SHA-256") {
            (advice, fix) = ("A downloaded file is damaged. Delete the file named below, then try again.", .retry)
        } else if says("not the release") {
            (advice, fix) = ("These Linux files are from another version of the game. Download the right one in the Steam console, wait for “Depot download complete”, then try again.", .retry)
            command = game.depotCommand
        } else if says("does not look like", "data not found", "data was not found", "binaries not found", "data is incomplete", "old Portal Linux build", "(data depot") {
            (advice, fix) = ("Some game files are missing or incomplete.", .files)
        } else if says("could not download", "could not get the prebuilt") || tail.contains("curl: (") {
            (advice, fix) = ("A download failed. Check the internet connection, then try again.", .retry)
        } else {
            (advice, fix) = ("The build stopped before the end. Try again: finished work is kept. If it stops at the same place, report the problem and attach the log.", .retry)
        }
    }
}

// MARK: - Model

enum Phase: Equatable { case ready, installing, done, failed(Failure) }

/// The screens, in order.
enum Step: Int, CaseIterable, Identifiable {
    case games, tools, files, build
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .games: return "Games"
        case .tools: return "Developer Tools"
        case .files: return "Game Files"
        case .build: return "Build"
        }
    }
}

/// What the installer knows about one game.
struct GameState: Equatable {
    var game: URL?
    var linux: URL?
    var windows: URL?
    var needsWindows = false   // Portal 2 without portal2/bin/client.dll in its game/user folders (optional)
    var selected = false
    var userChose = false      // the user ticked or unticked it: detection no longer changes it
    var built = false
    var dataIssue: String?
    var gameArriving: Int64?   // bytes in a depot folder Steam is still writing
    var linuxArriving: Int64?
    var ready: Bool { game != nil && linux != nil && dataIssue == nil }
}

/// Size of a depot folder, to see whether Steam is still writing it.
func folderSize(_ url: URL) -> Int64 {
    let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
    var total: Int64 = 0
    while let file = files?.nextObject() as? URL {
        total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
    }
    return total
}

@MainActor
final class Installer: ObservableObject {
    static let shared = Installer()

    @Published var tools = false
    @Published var toolsRequested = false     // Apple's installer was opened from here
    @Published var toolsProblem = false       // ... and it refused
    @Published var states: [String: GameState] = Dictionary(uniqueKeysWithValues: allGames.map { ($0.id, GameState()) })
    @Published var current = Step.games
    @Published var phase = Phase.ready
    @Published var progress = BuildProgress()
    @Published var building: Game?
    @Published var log: [String] = []
    @Published var logLines = 0               // all lines so far, `log` keeps the last ones
    @Published var warnings: [String] = []
    @Published var puzzleMaker = false   // the user's wish; buildsMapCompilers says whether it applies
    @Published var checking = false
    @Published var lastChecked: Date?
    @Published var copied: String?            // last command copied
    @Published var stopping = false
    @Published var stopped = false            // the last build was stopped by the user
    @Published var started = Date()
    @Published var finished = Date()
    @Published private(set) var queue: [Game] = []   // games still to build in this run
    private(set) var runGames: [Game] = []           // games of this run
    private(set) var runHasMapCompilers = false      // the current setup.sh run also builds them
    var onStopped: (() -> Void)?                     // quitting waits for setup.sh to end
    private var process: Process?
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var settled: Set<String> = []      // depot folders that stopped growing
    private var sizes: [String: Int64] = [:]   // the others, at the last look

    func state(_ game: Game) -> GameState { states[game.id] ?? GameState() }
    var selected: [Game] { allGames.filter { state($0).selected } }
    var chosen: [Game] { selected.filter { state($0).ready } }
    var waiting: [Game] { selected.filter { !state($0).ready } }
    var canInstall: Bool { tools && !chosen.isEmpty && phase != .installing }
    var built: [Game] { allGames.filter { state($0).built } }
    func buildsMapCompilers(_ game: Game) -> Bool {
        puzzleMaker && state(game).selected && game.hasMapCompiler(state(game).linux)
    }
    func minutes(_ games: [Game]) -> Int {
        games.map { $0.minutes + (buildsMapCompilers($0) ? mapCompilerMinutes : 0) }.reduce(0, +)
    }

    func isDone(_ step: Step) -> Bool {
        switch step {
        case .games: return !selected.isEmpty
        case .tools: return tools
        case .files: return !selected.isEmpty && waiting.isEmpty
        case .build: return phase == .done
        }
    }

    /// Continue: the next screen where something is left to do.
    func advance() {
        let next = Step.allCases.first { $0.rawValue > current.rawValue && ($0 == .build || !isDone($0)) }
        current = next ?? .build
    }

    func setSelected(_ game: Game, _ on: Bool) {
        states[game.id]?.selected = on
        states[game.id]?.userChose = true
        if phase != .installing { phase = .ready }
    }

    func setGame(_ game: Game, _ url: URL) { settled.insert(url.path); states[game.id]?.game = url; tickIfReady(game) }
    func setLinux(_ game: Game, _ url: URL) { settled.insert(url.path); states[game.id]?.linux = url; tickIfReady(game) }
    func setWindows(_ game: Game, _ url: URL) { states[game.id]?.windows = url; tickIfReady(game) }

    /// A game becomes ticked when it is found, unless the user unticked it.
    private func tickIfReady(_ game: Game) {
        guard var s = states[game.id] else { return }
        s.dataIssue = s.game.flatMap { game.dataIssue($0) }
        s.needsWindows = game.windowsFile != nil && !game.hasWindowsClient(in: s.game)
        if s.game != nil { s.gameArriving = nil }
        if s.linux != nil { s.linuxArriving = nil }
        if s.ready && !s.userChose { s.selected = true }
        states[game.id] = s
    }

    /// A depot folder that appeared while the window is open counts once its
    /// size is the same at two looks: its first files come long before the last.
    /// Returns the folder when it is complete, else the bytes it has so far.
    func settle(_ found: URL?, depot: (url: URL, size: Int64)?) -> (url: URL?, arriving: Int64?) {
        guard let depot, found == nil || found == depot.url else { return (found, nil) }
        let path = depot.url.path
        if found != nil, sizes[path] == depot.size || lastChecked == nil { settled.insert(path) }
        sizes[path] = depot.size
        return found != nil && settled.contains(path) ? (found, nil) : (nil, depot.size)
    }

    func refresh() {
        guard Demo.current == nil, !checking else { return }
        checking = true
        let settled = settled
        Task.detached {
            // The depot folder and its size, unless it is already known to be complete.
            func depot(_ game: Game, _ id: Int) -> (url: URL, size: Int64)? {
                guard let url = findDepot(game.appID, id), !settled.contains(url.path) else { return nil }
                return (url, folderSize(url))
            }
            let t = hasCommandLineTools()
            let found = allGames.map { ($0, $0.findGame(), $0.findLinux(), $0.findWindows(),
                                        depot($0, $0.dataDepot), depot($0, $0.linuxDepot)) }
            await MainActor.run {
                self.tools = t
                for (game, g, l, w, dataDepot, linuxDepot) in found {
                    let s = self.state(game)
                    if s.game == nil || !game.isGameFolder(s.game!) || game.dataIssue(s.game!) != nil {
                        let r = self.settle(g, depot: dataDepot)
                        self.states[game.id]?.game = r.url
                        self.states[game.id]?.gameArriving = r.arriving
                    }
                    if s.linux == nil || !game.isLinuxDepot(s.linux!) {
                        let r = self.settle(l, depot: linuxDepot)
                        self.states[game.id]?.linux = r.url
                        self.states[game.id]?.linuxArriving = r.arriving
                    }
                    if game.windowsFile != nil, s.windows == nil || !game.isWindowsDepot(s.windows!) {
                        self.states[game.id]?.windows = w
                    }
                    self.tickIfReady(game)
                }
                self.lastChecked = Date()
                self.checking = false
            }
        }
    }

    /// Polls while something is missing: the tools installer and Steam downloads finish on their own.
    func startWatching() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase != .installing else { return }
                if !self.tools || allGames.contains(where: { !self.state($0).ready })
                    || allGames.contains(where: { $0.windowsFile != nil && self.state($0).selected && self.state($0).needsWindows }) {
                    self.refresh()
                }
            }
        }
    }

    func installTools() {
        toolsRequested = true
        guard Demo.current == nil else { return }
        toolsProblem = run("/usr/bin/xcode-select", ["--install"]).status != 0
    }

    func openSteamConsole() {
        guard Demo.current == nil else { return }
        NSWorkspace.shared.open(URL(string: "steam://open/console")!)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copyCommand(_ text: String) { copy(text); copied = text }

    func choose(_ title: String, expected: String, valid: @escaping (URL) -> Bool, set: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.message = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = steamSupport
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if valid(url) { set(url) } else {
            let alert = NSAlert()
            alert.messageText = "This is not the right folder"
            alert.informativeText = "Choose the folder that contains \(expected)."
            alert.runModal()
        }
    }

    func chooseGame(_ game: Game) {
        choose("Choose the \(game.title) folder (it contains \(game.marker))", expected: "the \(game.marker) folder",
               valid: game.isGameFolder) { self.setGame(game, $0) }
    }

    func chooseLinux(_ game: Game) {
        choose("Choose the depot_\(game.linuxDepot) folder of the Linux binaries",
               expected: game.linuxFiles[0], valid: game.isLinuxDepot) { self.setLinux(game, $0) }
    }

    func install() {
        let games = chosen
        guard !games.isEmpty else { return }
        current = .build
        phase = .installing
        log = []; logLines = 0; warnings = []; stopping = false; stopped = false
        progress = BuildProgress(); started = Date()
        for game in allGames { states[game.id]?.built = false }
        queue = games; runGames = games; building = games.first
        // The Mac must not fall asleep, nor nap this app, in the middle of a build.
        if activity == nil { activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Building games") }
        Task.detached {
            if Demo.current == nil {
                do { try unpackSource() } catch {
                    await MainActor.run {
                        self.finish(.failed(Failure(title: "The build could not start",
                                                    advice: "The installer could not unpack its build tools.", detail: error.localizedDescription)))
                    }
                    return
                }
            }
            await MainActor.run { self.runNext() }
        }
    }

    /// setup.sh once per ticked game, with its folders: the same build/ and
    /// config/local.json, each game in its own build tree.
    private func runNext() {
        if stopping { stopped = true; finish(.ready); return }
        guard !queue.isEmpty else { finish(.done); return }
        let game = queue.removeFirst()
        let s = state(game)
        guard let gameDir = s.game, let linux = s.linux else { runNext(); return }
        building = game
        runSetup(game: game, gameDir: gameDir, linux: linux)
    }

    private func finish(_ result: Phase) {
        queue = []; process = nil; finished = Date(); stopping = false
        phase = result
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        if let onStopped { onStopped(); return }
        let message: String
        switch result {
        case .done: message = "The build is finished"
        case .failed(let failure): message = failure.title
        default: message = "Build stopped"
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        if result != .ready { NSApp.requestUserAttention(.informationalRequest) }   // one bounce, only in the background
    }

    private func runSetup(game: Game, gameDir: URL, linux: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        runHasMapCompilers = buildsMapCompilers(game)
        progress = BuildProgress()
        p.arguments = [sourceDir.appendingPathComponent("setup.sh").path, "--game", game.id]
            + (runHasMapCompilers ? ["--puzzle-maker"] : []) + [gameDir.path, linux.path]
        p.currentDirectoryURL = sourceDir
        var env = ProcessInfo.processInfo.environment
        // A Finder app gets a bare PATH: add Rust's and Homebrew's, used when present.
        let extra = [home.appendingPathComponent(".cargo/bin").path, "/opt/homebrew/bin"]
        env["PATH"] = (extra + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
        // Into a pipe, Python keeps its lines for later: the counts must come when they are printed.
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        var logFile = logFile
        if let demo = Demo.current {   // never the real setup.sh, nor the real log
            p.arguments?[0] = demo.script.path
            p.currentDirectoryURL = demo.folder
            logFile = demo.log
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if game == runGames.first { FileManager.default.createFile(atPath: logFile.path, contents: nil) }
        let logHandle = try? FileHandle(forWritingTo: logFile)
        _ = try? logHandle?.seekToEnd()
        let buffer = LineBuffer()
        // Everything happens on the handler's serial queue: the last bytes are
        // read and logged before the exit status is looked at (end of file).
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                logHandle?.write(chunk)
                let lines = buffer.append(chunk)
                if !lines.isEmpty { DispatchQueue.main.async { self.consume(lines) } }
                return
            }
            handle.readabilityHandler = nil
            try? logHandle?.close()
            let rest = buffer.flush()
            p.waitUntilExit()
            let status = p.terminationStatus
            DispatchQueue.main.async {
                self.consume(rest)
                if status == 0 {
                    self.states[game.id]?.built = true
                    self.runNext()
                } else if self.stopping {
                    self.stopped = true
                    self.finish(.ready)
                } else {
                    let error = self.log.last { $0.hasPrefix("error:") }?.replacingOccurrences(of: "error: ", with: "")
                        ?? self.log.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                        ?? "setup.sh stopped (exit \(status))."
                    self.finish(.failed(Failure(game: game, detail: error, log: self.log)))
                }
            }
        }
        do { try p.run(); process = p } catch {
            finish(.failed(Failure(title: "The build could not start", advice: "macOS did not run the build script.",
                                   detail: error.localizedDescription)))
        }
    }

    private func consume(_ lines: [String]) {
        for line in lines {
            progress.read(line)
            if line.hasPrefix("warning: ") { warnings.append(String(line.dropFirst(9))) }
            log.append(line)
        }
        logLines += lines.count
        if log.count > 4000 { log.removeFirst(log.count - 4000) }
    }

    /// Stops setup.sh and its python/clang children: SIGINT to bash's process
    /// group when it leads one (Process gives it one on macOS), else to bash,
    /// whose trap (setup.sh) forwards the signal to its children.
    func cancel() {
        guard phase == .installing else { return }
        stopping = true
        guard let p = process, p.isRunning else { return }   // still unpacking: runNext looks at `stopping`
        if killpg(p.processIdentifier, SIGINT) != 0 { p.interrupt() }
    }

    func open(_ game: Game) {
        guard Demo.current == nil else { return }
        NSWorkspace.shared.open(game.installedApp)
    }
    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    var logURL: URL { Demo.current?.log ?? logFile }
}

/// What --self-test prints: tests/test_installer.py reads it.
@MainActor
func selfTest() {
    func play(_ title: String, _ lines: [String]) {
        print("# " + title)
        var p = BuildProgress()
        for line in lines {
            p.read(line)
            print("\(p.phase) \(p.done)/\(p.total) \(p.secondsLeft.map { String(Int($0.rounded())) } ?? "-") | \(p.detail)")
        }
    }
    play("game", ["==> Checking tools", "==> Something new", "==> Recompiling Portal 2 (about 10 minutes)",
                  "  lifted 40/80 jobs: 1 functions, 2 instructions, 9 s", "1891 named roots, 87404 roots",
                  "  compiled 33/330 files, 12 s", "  compiled 165/330 files, 60 s", "  compiled 330/330 files, 120 s",
                  "==> Creating ~/Applications/Portal 2 Natif.app"])
    play("rebuild", ["==> Recompiling Portal 2 (about 10 minutes)", "generated C up to date: 1 functions", "0/402 files compiled in 0 s"])
    play("puzzle maker", ["==> Building the Puzzle Maker map compilers", "  lifted 4/4 jobs: 1 functions, 2 instructions, 1 s",
                          "12 named roots, 40 roots", "  compiled 50/100 files, 60 s", "  compiled 100/100 files, 120 s"])
    print("# failures")
    let game = allGames[0]
    for (error, log) in [
        ("Portal 2's Linux binaries not found. Fetch them with your Steam account:", []),
        ("the Linux binaries in /x are not the release this checkout supports (changed: engine.so)", []),
        ("Xcode command line tools missing: xcode-select --install", []),
        ("could not get the prebuilt host libraries from https://example.invalid.", []),
        ("/x/a.deb: SHA-256 1, expected 2 (delete it and re-run)", []),
        ("compilation failed:", ["fatal error: No space left on device"]),
        ("compilation failed:", []),
    ] {
        let f = Failure(game: game, detail: error, log: log)
        print("\(f.fix) | \(f.advice) | \(f.command ?? "-")")
    }
    print("# depot folder")
    let model = Installer(), folder = URL(fileURLWithPath: "/depot_224")
    func look(_ when: String, complete: Bool, _ size: Int64) {
        let r = model.settle(complete ? folder : nil, depot: (folder, size))
        print("\(when): \(r.url == nil ? "waiting" : "found") \(r.arriving.map(String.init) ?? "-")")
        model.lastChecked = Date()
    }
    look("at launch", complete: false, 10)
    look("first files", complete: true, 20)
    look("growing", complete: true, 30)
    look("same size", complete: true, 30)
    model.lastChecked = nil
    look("already there at launch", complete: true, 50)
    print("# commands")
    for game in allGames {
        print("\(game.id): \(game.dataCommand) | \(game.depotCommand) | \(game.windowsDepot == nil ? "-" : game.windowsCommand)")
    }
}

/// Splits setup.sh's output into lines. FileHandle calls its readability
/// handler on one serial queue, so the buffer is never touched concurrently.
final class LineBuffer: @unchecked Sendable {
    private var pending = Data()
    func append(_ chunk: Data) -> [String] {
        pending.append(chunk)
        var lines: [String] = []
        while let nl = pending.firstIndex(of: 0x0a) {
            lines.append(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
            pending.removeSubrange(pending.startIndex...nl)
        }
        return lines
    }
    /// The unterminated last line, if any.
    func flush() -> [String] {
        defer { pending = Data() }
        return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
    }
}

/// Replaces the source in Application Support by the bundled snapshot. build/,
/// deps/ and config/local.json survive, so a new version rebuilds incrementally.
/// The snapshot is unpacked beside the folder, the old source is renamed
/// (.old) and only removed once the new one is in place with the kept items;
/// a failure puts the old source back. A folder without the installer's
/// marker is never touched.
let ownerMarker = ".portal2-installer"

func installerError(_ message: String) -> NSError {
    NSError(domain: "installer", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

nonisolated func unpackSource() throws {
    guard let archive = Bundle.main.url(forResource: "source", withExtension: "tar.gz") else {
        throw installerError("source.tar.gz is missing from the app")
    }
    let fm = FileManager.default
    let marker = sourceDir.appendingPathComponent(ownerMarker)
    if fm.fileExists(atPath: sourceDir.path), !fm.fileExists(atPath: marker.path),
       !(try fm.contentsOfDirectory(atPath: sourceDir.path)).isEmpty {
        throw installerError("\(sourceDir.path) exists and was not made by this installer: move it away and try again")
    }
    let staging = sourceDir.deletingLastPathComponent().appendingPathComponent(".\(sourceDir.lastPathComponent).staging")
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    let r = run("/usr/bin/tar", ["-xzf", archive.path, "-C", staging.path])
    guard r.status == 0 else {
        try? fm.removeItem(at: staging)
        throw installerError("could not unpack the source (tar exit \(r.status))")
    }
    // tar copies the downloaded app's quarantine onto every file it extracts.
    run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staging.path])
    fm.createFile(atPath: staging.appendingPathComponent(ownerMarker).path, contents: nil)
    // What survives: generated files and the local configuration (the
    // snapshot has none of them).
    let kept = ["build", "deps", "config/local.json"]
    func carry(_ items: [String], from: URL, to: URL) throws {
        for item in items where fm.fileExists(atPath: from.appendingPathComponent(item).path) {
            let dest = to.appendingPathComponent(item)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: from.appendingPathComponent(item), to: dest)
        }
    }
    let old = sourceDir.deletingLastPathComponent().appendingPathComponent(".\(sourceDir.lastPathComponent).old")
    try? fm.removeItem(at: old)
    let hadOld = fm.fileExists(atPath: sourceDir.path)
    if hadOld { try fm.moveItem(at: sourceDir, to: old) }
    do {
        try fm.moveItem(at: staging, to: sourceDir)
        if hadOld { try carry(kept, from: old, to: sourceDir) }
    } catch {
        // Put the old source back, with whatever had already been carried over.
        if hadOld {
            if fm.fileExists(atPath: sourceDir.path) {
                try? carry(kept, from: sourceDir, to: old)
                try? fm.removeItem(at: sourceDir)
            }
            try? fm.moveItem(at: old, to: sourceDir)
        }
        try? fm.removeItem(at: staging)
        throw error
    }
    try? fm.removeItem(at: old)
}

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--demo") {
            guard i + 1 < args.count, let demo = Demo(args: Array(args[(i + 1)...])) else {
                print("usage: installer --demo \(Demo.screens.joined(separator: "|")) [--appearance light|dark] [--front]")
                exit(2)
            }
            Demo.current = demo
        }
        if args.contains("--self-test") { MainActor.assumeIsolated { selfTest() }; return }
        if args.contains("--unpack") {   // tests: unpack into sourceDir and exit
            do { try unpackSource(); print("unpacked into", sourceDir.path) } catch { print("error:", error.localizedDescription); exit(1) }
            return
        }
        if args.contains("--detect") {
            print("command line tools:", hasCommandLineTools())
            for game in allGames {
                let g = game.findGame(), l = game.findLinux(), w = game.findWindows()
                let issue = g.flatMap { game.dataIssue($0) }
                let windows = game.windowsFile.map { _ in game.hasWindowsClient(in: g) ? "in-game" : (w?.path ?? "missing (optional)") } ?? "-"
                let ready = g != nil && l != nil && issue == nil
                print("\(game.id): game \(g?.path ?? "-"), linux \(l?.path ?? "-"), windows \(windows)\(ready ? " (ticked)" : "")")
                if let issue { print(issue) }
            }
            return
        }
        InstallerApp.main()
    }
}
