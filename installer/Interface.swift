// The window: the steps on the left, one screen at a time on the right, and
// one main button, always at the bottom right. System controls, text styles
// and colors only, so light and dark mode, the accent color, keyboard
// navigation and VoiceOver follow the user's settings.
import AppKit
import SwiftUI

let projectURL = URL(string: "https://github.com/kanapitsas/source-recomp")!

func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

func names(_ games: [Game]) -> String { ListFormatter.localizedString(byJoining: games.map(\.title)) }

func megabytes(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

// MARK: - Pieces

/// The game's own icon, from the user's copy or the app already built.
struct GameIcon: View {
    let game: Game
    let folder: URL?
    var size: CGFloat = 32

    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor private var image: NSImage? {
        if let image = GameIcon.cache[game.id] { return image }
        let files = [folder?.appendingPathComponent(game.iconFile),
                     game.installedApp.appendingPathComponent("Contents/Resources/portal2.icns")]
        let image = files.compactMap { $0 }.lazy.compactMap { NSImage(contentsOf: $0) }.first
        if let image { GameIcon.cache[game.id] = image }
        return image
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).fill(.quaternary)
                    .overlay(Image(systemName: "gamecontroller").font(.system(size: size * 0.42)).foregroundStyle(.secondary))
                    .padding(size * 0.06)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Title and one sentence, at the same place on every screen.
struct Heading: View {
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28).padding(.top, 8).padding(.bottom, 4)
    }
}

extension View {
    /// Rows grouped as in System Settings.
    func grouped() -> some View { formStyle(.grouped).scrollContentBackground(.hidden).padding(.horizontal, 8) }
}

/// A command for the Steam console, with its Copy button.
struct CommandLineRow: View {
    @ObservedObject var model: Installer
    let command: String
    let what: String     // for VoiceOver
    var body: some View {
        let copied = model.copied == command
        HStack(spacing: 8) {
            Text(command).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary.opacity(0.6)))
                .help(command)
            Button { model.copyCommand(command) } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .frame(width: 74)
            }
            .accessibilityLabel(copied ? "Copied the command for \(what)" : "Copy the command for \(what)")
        }
    }
}

struct Sidebar: View {
    @ObservedObject var model: Installer

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Step.allCases) { step in
                let done = model.isDone(step), current = model.current == step
                Button { model.current = step } label: {
                    HStack(spacing: 8) {
                        Image(systemName: done ? "checkmark.circle.fill" : "\(step.rawValue + 1).circle")
                            .foregroundStyle(.secondary).font(.title3)
                        Text(step.title).fontWeight(current ? .semibold : .regular)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(current ? 0.1 : 0)))
                }
                .buttonStyle(.plain)
                .disabled(model.phase == .installing && !current)
                .accessibilityLabel("Step \(step.rawValue + 1), \(step.title)\(done ? ", done" : "")")
                .accessibilityAddTraits(current ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 12)
        .frame(width: 184)
        .background(SidebarMaterial().ignoresSafeArea())
    }
}

struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The bottom bar of a screen: what is missing on the left, buttons on the right.
struct Footer<Buttons: View>: View {
    var note = ""
    @ViewBuilder let buttons: Buttons
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 12)
                buttons.fixedSize()
            }
            .controlSize(.large)
            .padding(.horizontal, 20).frame(height: 60)
        }
    }
}

struct PrimaryButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }
    var body: some View { Button(title, action: action).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) }
}

struct BackButton: View {
    @ObservedObject var model: Installer
    var body: some View {
        Button("Back") { model.current = Step(rawValue: model.current.rawValue - 1) ?? .games }
            .keyboardShortcut("[", modifiers: .command)
    }
}

// MARK: - 1. Games

struct GamesScreen: View {
    @ObservedObject var model: Installer

    var body: some View {
        Heading(title: "Choose your games",
                text: "This app turns the games you own on Steam into native Mac apps. Everything is built on this Mac, from your own copies.")
        Form {
            Section {
                ForEach(allGames) { game in
                    let on = Binding(get: { model.state(game).selected }, set: { model.setSelected(game, $0) })
                    HStack(spacing: 12) {
                        Toggle(game.title, isOn: on).toggleStyle(.checkbox).labelsHidden()
                            .accessibilityHint(status(game))
                        GameIcon(game: game, folder: model.state(game).game)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(game.title)
                            Text(status(game)).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("about \(game.minutes) min").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { on.wrappedValue.toggle() }
                }
            } footer: {
                Text("Portal 2 is the most tested. The other games are experimental: they play on Mac, with fewer hours of testing.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .grouped()
        Footer(note: model.selected.isEmpty ? "Choose at least one game." : "") {
            PrimaryButton("Continue") { model.advance() }.disabled(model.selected.isEmpty)
        }
    }

    private func status(_ game: Game) -> String {
        let s = model.state(game)
        if model.lastChecked == nil { return "Looking for the game…" }
        if s.ready {
            return FileManager.default.fileExists(atPath: game.installedApp.path)
                ? "Already installed. Build again to update it." : "Ready to build"
        }
        if s.game == nil { return "Not found in Steam yet" }
        return s.dataIssue != nil ? "Some game files are missing" : "Needs a small download from Steam (\(game.linuxSize))"
    }
}

// MARK: - 2. Developer tools

struct ToolsScreen: View {
    @ObservedObject var model: Installer

    var body: some View {
        Heading(title: model.tools ? "Developer tools are installed" : "Install Apple’s developer tools",
                text: "The Xcode command line tools contain the compiler that builds the games. They are free and come from Apple.")
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "hammer").font(.title2).foregroundStyle(.secondary).frame(width: 32)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Xcode command line tools")
                        Text(model.tools ? "Installed" : model.toolsRequested ? "Waiting for Apple’s installer" : "About 1 GB")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.tools {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                    } else if model.toolsRequested {
                        Button("Open Again…") { model.installTools() }
                        if !model.toolsProblem { ProgressView().controlSize(.small) }
                    }
                }
            } footer: {
                if !model.tools && model.toolsRequested {
                    Text(model.toolsProblem
                         ? "Apple’s installer did not open. Look for the command line tools in System Settings > General > Software Update."
                         : "Follow Apple’s installer in its own window. You can continue here while it downloads.")
                        .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .grouped()
        Footer {
            BackButton(model: model)
            if model.tools || model.toolsRequested { PrimaryButton("Continue") { model.advance() } }
            else { PrimaryButton("Install Tools…") { model.installTools() } }
        }
    }
}

// MARK: - 3. Game files

/// One file set that Steam still has to deliver.
struct Download: Identifiable {
    enum Kind { case data, linux }
    let game: Game
    let kind: Kind
    let command: String
    let arriving: Int64?
    var id: String { command }
}

struct FilesScreen: View {
    @ObservedObject var model: Installer

    private var downloads: [Download] {
        model.selected.flatMap { game -> [Download] in
            let s = model.state(game)
            var list: [Download] = []
            if s.game == nil || s.dataIssue != nil {
                list.append(Download(game: game, kind: .data, command: game.dataCommand, arriving: s.gameArriving))
            }
            if s.linux == nil {
                list.append(Download(game: game, kind: .linux, command: game.depotCommand, arriving: s.linuxArriving))
            }
            return list
        }
    }

    var body: some View {
        let downloads = downloads
        Heading(title: model.selected.isEmpty ? "No game chosen" : downloads.isEmpty ? "All game files are here" : "Get the missing files from Steam",
                text: model.selected.isEmpty ? "Go back and choose at least one game."
                    : downloads.isEmpty ? "Nothing to download. You can still point to other folders."
                    : "Steam does not show the Linux files the build needs, but its console downloads them with your account.")
        Form {
            if !downloads.isEmpty {
                Section {
                    LabeledContent {
                        // The main button here is this one: Continue has nothing to do yet.
                        if model.chosen.isEmpty { Button("Open Steam Console") { model.openSteamConsole() }.buttonStyle(.borderedProminent) }
                        else { Button("Open Steam Console") { model.openSteamConsole() } }
                    } label: { numbered(1, "Open the Steam console") }
                    VStack(alignment: .leading, spacing: 12) {
                        numbered(2, "Paste \(downloads.count == 1 ? "this command" : "these commands, one at a time,") and press Return")
                        ForEach(downloads) { download($0) }
                    }
                    LabeledContent {
                        Button(model.checking ? "Checking…" : "Check Now") { model.refresh() }.disabled(model.checking)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            numbered(3, "Wait for “Depot download complete” in the console")
                            Text("New files show up here within a few seconds." + lastLook)
                                .font(.callout).foregroundStyle(.secondary).padding(.leading, 28)
                        }
                    }
                }
            }
            ForEach(model.selected.filter { model.state($0).linux != nil || model.state($0).game != nil }) { game in
                Section(game.title) { found(game) }
            }
        }
        .grouped()
        Footer(note: note) {
            BackButton(model: model)
            if !model.chosen.isEmpty && !model.waiting.isEmpty {
                Button("Continue Without \(model.waiting.count == 1 ? model.waiting[0].title : plural(model.waiting.count, "Game"))") {
                    model.current = .build
                }
            } else {
                PrimaryButton("Continue") { model.advance() }.disabled(model.chosen.isEmpty)
            }
        }
    }

    private var note: String {
        model.waiting.isEmpty ? "" : "Waiting for the files of \(names(model.waiting))."
    }
    private var lastLook: String {
        model.lastChecked.map { " Last look at \($0.formatted(date: .omitted, time: .standard))." } ?? ""
    }

    private func numbered(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n).").foregroundStyle(.secondary).monospacedDigit().frame(width: 20, alignment: .trailing)
            Text(text)
        }
    }

    private func download(_ item: Download) -> some View {
        let game = item.game
        let what = "\(game.title), \(item.kind == .data ? "game data" : "Linux files")"
        return HStack(alignment: .top, spacing: 10) {
            GameIcon(game: game, folder: model.state(game).game, size: 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(what + (item.kind == .linux ? " (\(game.linuxSize))" : ""))
                if item.kind == .data {
                    Text(model.state(game).dataIssue != nil
                         ? "Some of \(game.title)’s files are missing or empty. In Steam, open its Properties > Installed Files and verify them, or download the data again:"
                         : "Install \(game.title) in Steam, the simplest way, or download its data here:")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                CommandLineRow(model: model, command: item.command, what: what)
                if let bytes = item.arriving {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Steam is downloading: \(megabytes(bytes)) so far").monospacedDigit()
                    }
                    .font(.callout).foregroundStyle(.secondary).accessibilityElement(children: .combine)
                } else {
                    Button("I already have \(item.kind == .data ? "the game" : "these files")…") {
                        item.kind == .data ? model.chooseGame(game) : model.chooseLinux(game)
                    }
                    .buttonStyle(.link).font(.callout)
                }
            }
        }
        .padding(.leading, 28)
    }

    @ViewBuilder private func found(_ game: Game) -> some View {
        let s = model.state(game)
        if let url = s.game { folder("Game data", url, ok: s.dataIssue == nil, command: game.dataCommand) { model.chooseGame(game) } }
        if let url = s.linux { folder("Linux files", url, ok: true, command: game.depotCommand) { model.chooseLinux(game) } }
        if game.windowsFile != nil, s.needsWindows {
            if let url = s.windows { folder("LAN co-op file", url, ok: true, change: nil) } else {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Optional: LAN co-op")
                    Text("Single-player works without it. LAN co-op and Steam-hosted servers need this file from the Windows version, now or later. Paste this in the Steam console:")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    CommandLineRow(model: model, command: game.windowsCommand, what: "\(game.title), LAN co-op")
                }
            }
        }
    }

    private func folder(_ title: String, _ url: URL, ok: Bool, command: String? = nil, change: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange).accessibilityLabel(ok ? "Found" : "Incomplete")
            Text(title).fixedSize()
            Spacer(minLength: 12)
            Text((url.path as NSString).abbreviatingWithTildeInPath).font(.callout).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(url.path)
            Menu {
                if let change { Button("Choose Another Folder…", action: change) }
                Button("Show in Finder") { model.reveal(url) }
                if let command { Button("Copy Steam Command") { model.copyCommand(command) } }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Options for \(title)")
        }
    }
}

// MARK: - 4. Build

struct ReadyScreen: View {
    @ObservedObject var model: Installer

    var body: some View {
        let games = model.chosen
        Heading(title: games.isEmpty ? "Nothing to build yet" : !model.tools ? "Developer tools are still missing" : model.stopped ? "Build stopped" : "Ready to build",
                text: games.isEmpty ? "The chosen games still need files from Steam."
                    : !model.tools ? "The build can start as soon as Apple’s tools are installed."
                    : model.stopped ? "Finished work is kept, so the next build starts further ahead."
                    : "You can use your Mac meanwhile. It stays awake until the build ends.")
        Form {
            if !games.isEmpty {
                Section {
                    ForEach(games) { game in
                        HStack(spacing: 12) {
                            GameIcon(game: game, folder: model.state(game).game)
                            Text(game.title)
                            Spacer()
                            Text("about \(model.minutes([game])) min").font(.callout).foregroundStyle(.secondary)
                        }
                        if game.mapCompiler != nil { puzzleMaker(game) }
                    }
                }
                Section {
                    LabeledContent("Time", value: "About \(model.minutes(games)) minutes the first time, much less for an update")
                    LabeledContent("Disk space") {
                        let needed = 5 * games.count, free = freeSpace
                        if let free, free < needed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        Text("Up to \(needed) GB" + (free.map { ", \($0) GB available" } ?? ""))
                    }
                }
            }
            if !model.tools {
                Section {
                    HStack {
                        Label("Apple’s developer tools are not installed yet", systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                        Spacer()
                        Button("Show Developer Tools") { model.current = .tools }
                    }
                }
            }
        }
        .grouped()
        Footer(note: model.waiting.isEmpty || games.isEmpty ? "" : "\(names(model.waiting)) will be skipped: files missing.") {
            BackButton(model: model)
            PrimaryButton(model.stopped ? "Resume Build" : "Build") { model.install() }.disabled(!model.canInstall)
        }
    }

    private var freeSpace: Int? {   // GB
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { Int($0 / 1_000_000_000) }
    }

    private func puzzleMaker(_ game: Game) -> some View {
        let available = game.hasMapCompiler(model.state(game).linux) || Demo.current != nil
        return Toggle(isOn: Binding(get: { model.puzzleMaker && available }, set: { model.puzzleMaker = $0 })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Include the Puzzle Maker tools")
                Text(available ? "Needed to play the chambers you create. Adds about \(mapCompilerMinutes) minutes and 220 MB."
                               : "Not available: these Linux files have no \((game.mapCompiler! as NSString).lastPathComponent).")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.switch).controlSize(.small).disabled(!available)
        .padding(.leading, 44)
    }
}

struct BuildingScreen: View {
    @ObservedObject var model: Installer
    @State private var showLog = false

    private var phases: [(BuildProgress.Phase, String)] {
        [(.prepare, "Prepare"), (.translate, "Translate the game’s code"), (.compile, "Compile for Apple silicon")]
            + (model.runHasMapCompilers ? [(.puzzleMaker, "Build the Puzzle Maker tools")] : []) + [(.package, "Create the app")]
    }

    var body: some View {
        let p = model.progress, game = model.building ?? allGames[0]
        TimelineView(.periodic(from: model.started, by: 1)) { time in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 14) {
                    GameIcon(game: game, folder: model.state(game).game, size: 52)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Building \(game.title)").font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        Text(subtitle(time.date)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .padding(.bottom, 20)
                Group {
                    if let fraction = p.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
                }
                .accessibilityLabel(p.detail)
                HStack {
                    Text(p.total > 0 && p.phase != .translate ? "\(p.detail): \(p.done) of \(p.total)" : p.detail)
                    Spacer()
                    Text(p.timeLeft(at: time.date) ?? "")
                }
                .font(.callout).foregroundStyle(.secondary).monospacedDigit().padding(.top, 4)
            }
        }
        .padding(.horizontal, 28).padding(.top, 8)

        Form {
            Section {
                ForEach(phases, id: \.0) { phase, title in
                    row(title, done: phase.rawValue < p.phase.rawValue, active: phase == p.phase)
                }
            }
            if model.runGames.count > 1 {
                Section("Games") {
                    ForEach(model.runGames) { g in
                        HStack(spacing: 10) {
                            GameIcon(game: g, folder: model.state(g).game, size: 22)
                            Text(g.title)
                            Spacer()
                            Text(model.state(g).built ? "Installed" : g == game ? "Building" : "Waiting")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            LogSection(model: model, open: $showLog)
        }
        .grouped()
        Footer(note: model.stopping ? "" : "You can use other apps, or close this window. Quitting stops the build.") {
            Button(model.stopping ? "Stopping…" : "Stop") { model.cancel() }.disabled(model.stopping)
        }
    }

    private func subtitle(_ now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(model.started)))
        let elapsed = Duration.seconds(seconds).formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond)) + " elapsed"
        guard model.runGames.count > 1, let game = model.building, let i = model.runGames.firstIndex(of: game) else { return elapsed }
        return "Game \(i + 1) of \(model.runGames.count), " + elapsed
    }

    private func row(_ title: String, done: Bool, active: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if done { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                else if active { Image(systemName: "circle.dotted").foregroundStyle(Color.accentColor) }
                else { Image(systemName: "circle").foregroundStyle(.tertiary) }
            }
            .frame(width: 18)
            Text(title).fontWeight(active ? .semibold : .regular)
                .foregroundStyle(done || active ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(done ? "done" : active ? "in progress" : "to do")")
    }
}

/// The raw output of setup.sh, folded away, with the ways to share it.
struct LogSection: View {
    @ObservedObject var model: Installer
    @Binding var open: Bool

    var body: some View {
        Section {
            DisclosureGroup("Build log", isExpanded: $open) {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(model.log.suffix(400).joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).id("end")
                    }
                    .frame(height: 170).padding(.top, 6)
                    .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                    .onChange(of: model.logLines) { _ in proxy.scrollTo("end", anchor: .bottom) }
                }
                HStack {
                    Button("Copy Log") { model.copy(model.log.joined(separator: "\n")) }
                    Button("Show in Finder") { model.reveal(model.logURL) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct DoneScreen: View {
    @ObservedObject var model: Installer

    var body: some View {
        let games = model.built
        Heading(title: games.count == 1 ? "\(games[0].title) is ready to play" : "\(games.count) games are ready to play",
                text: "Before you play, sign in to Steam with the account that owns \(games.count == 1 ? "the game" : "the games").")
        Form {
            Section {
                ForEach(games) { game in
                    HStack(spacing: 12) {
                        GameIcon(game: game, folder: model.state(game).game, size: 40)
                        Text(game.appName)
                        Spacer()
                        Button("Show in Finder") { model.reveal(game.installedApp) }
                        if games.count > 1 { Button("Open") { model.open(game) }.accessibilityLabel("Open \(game.title)") }
                    }
                }
            } footer: {
                Text("In the Applications folder of your home folder, built in \(duration). Keep the \(games.count == 1 ? "app" : "apps") for yourself: \(games.count == 1 ? "it contains" : "they contain") Valve’s work.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            if !model.warnings.isEmpty {
                Section("Worth knowing") {
                    ForEach(Array(model.warnings.enumerated()), id: \.offset) { _, warning in
                        Label { Text(warning).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .grouped()
        Footer {
            Button("Build Again") { model.phase = .ready }
            if games.count == 1 { PrimaryButton("Open \(games[0].title)") { model.open(games[0]) } }
            else { PrimaryButton("Done") { NSApp.terminate(nil) } }
        }
    }

    private var duration: String {
        let minutes = Int((model.finished.timeIntervalSince(model.started) / 60).rounded())
        return minutes < 1 ? "less than a minute" : plural(minutes, "minute")
    }
}

struct FailedScreen: View {
    @ObservedObject var model: Installer
    let failure: Failure
    @State private var showLog = true

    var body: some View {
        Heading(title: failure.title, text: failure.advice)
        Form {
            Section("Message") {
                Label { Text(failure.detail).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            if let command = failure.command {
                Section("Steam console") {
                    HStack {
                        CommandLineRow(model: model, command: command, what: "the right version")
                        Spacer()
                        Button("Open Steam Console") { model.openSteamConsole() }
                    }
                }
            }
            if !model.built.isEmpty {
                Section("Already installed") {
                    ForEach(model.built) { game in
                        HStack(spacing: 10) {
                            GameIcon(game: game, folder: model.state(game).game, size: 22)
                            Text(game.title)
                            Spacer()
                            Button("Open") { model.open(game) }.accessibilityLabel("Open \(game.title)")
                        }
                    }
                }
            }
            LogSection(model: model, open: $showLog)
        }
        .grouped()
        Footer {
            Link("Report a Problem", destination: projectURL.appendingPathComponent("issues")).padding(.trailing, 6)
            switch failure.fix {
            case .retry: PrimaryButton("Try Again") { model.install() }.disabled(!model.canInstall)
            case .files:
                Button("Try Again") { model.install() }.disabled(!model.canInstall)
                PrimaryButton("Show Game Files") { model.phase = .ready; model.current = .files }
            case .tools:
                Button("Try Again") { model.install() }.disabled(!model.canInstall)
                PrimaryButton("Show Developer Tools") { model.phase = .ready; model.current = .tools }
            }
        }
    }
}

// MARK: - Window

struct ContentView: View {
    @ObservedObject var model: Installer

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(model: model)
            Divider().ignoresSafeArea()
            VStack(spacing: 0) { screen }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 720, idealWidth: 780, minHeight: 500, idealHeight: 600)
    }

    @ViewBuilder private var screen: some View {
        switch model.current {
        case .games: GamesScreen(model: model)
        case .tools: ToolsScreen(model: model)
        case .files: FilesScreen(model: model)
        case .build:
            switch model.phase {
            case .ready: ReadyScreen(model: model)
            case .installing: BuildingScreen(model: model)
            case .done: DoneScreen(model: model)
            case .failed(let failure): FailedScreen(model: model, failure: failure)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Demo.current?.fill(Installer.shared)
        Installer.shared.startWatching()
    }

    /// Closing the window during a build leaves it running: the Dock icon brings the window back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Installer.shared.phase != .installing
    }

    /// Quitting never leaves setup.sh behind: it is stopped first, on a yes.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = Installer.shared
        guard model.phase == .installing else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop building and quit?"
        alert.informativeText = "Finished work is kept, so the next build starts further ahead."
        alert.addButton(withTitle: "Keep Building")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        guard model.phase == .installing else { return .terminateNow }   // it ended behind the alert
        model.onStopped = { sender.reply(toApplicationShouldTerminate: true) }
        model.cancel()
        return .terminateLater
    }
}

struct InstallerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("Natif Installer") { ContentView(model: Installer.shared) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 780, height: 600)
            .commands {
                CommandGroup(replacing: .newItem) {}
                CommandGroup(replacing: .help) {
                    Link("Natif Help", destination: projectURL.appendingPathComponent("blob/main/README.md"))
                    Link("Report a Problem", destination: projectURL.appendingPathComponent("issues"))
                }
            }
    }
}
