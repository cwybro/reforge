import SwiftUI
import AppKit

/// Quit when the window closes so the app uses nothing while you're not looking at it.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if E2E.isActive { E2E.stayOutOfTheWay() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        PerfProbe.startIfRequested()
    }
}

/// The LaunchAgent runs this executable with `--background-check` (see BackgroundCheck.swift):
/// check once and exit without starting the UI. Anything else opens the app.
@main
enum Entry {
    @MainActor static func main() {
        if CommandLine.arguments.contains(BackgroundCheck.argument) { BackgroundCheck.runFromLaunchAgent() }
        ReforgeApp.main()
    }
}

struct ReforgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Production dependencies, unless REFORGE_E2E_FIXTURE selects the E2E stubs (see E2EStubs.swift).
    @State private var model = E2E.makeModel() ?? Model()
    @State private var updater = E2E.makeUpdater() ?? AppUpdater()

    var body: some Scene {
        Window("Reforge", id: "main") {
            RootView(model: model, updater: updater)
                .frame(minWidth: 680, minHeight: 480)
        }
        .defaultSize(width: 760, height: 540)
        // No system title bar or toolbar: both screens draw their own header, so
        // the window controls stay in exactly the same place when switching.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                if updater.isSupported {
                    Button("Check for Reforge Updates…") {
                        Task {
                            await updater.check(manual: true)
                            switch updater.state {
                            case .upToDate: model.message = "Reforge \(updater.currentVersion) is up to date."
                            case .failed(let why, nil): model.message = why
                            default: break
                            }
                        }
                    }
                }
                Button("Show Welcome Screen") { withAnimation(.easeInOut(duration: 0.5)) { model.showOnboardingAgain() } }
            }
            CommandGroup(after: .newItem) {
                Button("Check for Updates") { Task { await model.refresh() } }
                    .keyboardShortcut("r")
            }
        }
        Settings {
            SettingsView(model: model, updater: updater)
                .opensLinksWithOpener()
                .preferredColorScheme(.dark)
                .tint(Theme.magenta)
        }
    }
}

/// Shows the welcome flow until it's been completed, then the addon list.
struct RootView: View {
    @Bindable var model: Model
    var updater: AppUpdater = .inert

    var body: some View {
        ZStack {
            if model.needsOnboarding {
                OnboardingView(model: model).transition(.opacity)
            } else {
                ContentView(model: model, updater: updater).transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.97)),
                    removal: .opacity))
            }
        }
        // Both screens draw edge to edge, under the transparent title bar.
        .ignoresSafeArea()
        .background(Theme.navy.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(Theme.magenta)
        .background(WindowConfigurator())
        .opensLinksWithOpener()
        .task { model.syncBackgroundChecks() }
    }
}

/// Gives the window an empty, transparent toolbar so macOS centres the close/minimise/zoom
/// buttons in a 52pt bar that lines up with our own header, on every screen.
private struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { Self.configure(window) } }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func configure(_ window: NSWindow) {
        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: "reforge.titlebar")
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
        }
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // The (empty) toolbar sits on top of our header and would swallow its clicks.
        if let container = window.standardWindowButton(.closeButton)?.superview?.superview {
            TitlebarPassThrough.apply(to: container)
        }
    }
}

/// Lets clicks in the title bar fall through to the SwiftUI header underneath, except on
/// real controls (the close/minimise/zoom buttons). Done by giving the title bar container
/// a tiny runtime subclass whose hitTest drops anything that isn't an NSControl.
private enum TitlebarPassThrough {
    static func apply(to view: NSView) {
        guard let cls = object_getClass(view) else { return }
        let base = NSStringFromClass(cls)
        guard !base.hasPrefix("Reforge_") else { return }
        let name = "Reforge_" + base
        var sub: AnyClass? = NSClassFromString(name)
        if sub == nil, let made = objc_allocateClassPair(cls, name, 0),
           let method = class_getInstanceMethod(cls, #selector(NSView.hitTest(_:))) {
            typealias HitTest = @convention(c) (NSView, Selector, NSPoint) -> NSView?
            let sel = #selector(NSView.hitTest(_:))
            let original = unsafeBitCast(method_getImplementation(method), to: HitTest.self)
            let block: @convention(block) (NSView, NSPoint) -> NSView? = { view, point in
                let hit = original(view, sel, point)
                return hit is NSControl ? hit : nil
            }
            class_addMethod(made, sel, imp_implementationWithBlock(block), method_getTypeEncoding(method))
            objc_registerClassPair(made)
            sub = made
        }
        if let sub { object_setClass(view, sub) }
    }
}

// MARK: - Main window

struct ContentView: View {
    @Bindable var model: Model
    var updater: AppUpdater = .inert
    @State private var showingAdd = false

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                Header(model: model, showingAdd: $showingAdd)
                    .zIndex(1)
                if updater.showsBanner {
                    UpdateBanner(updater: updater).padding(.horizontal, 20).padding(.bottom, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if !model.hasKey {
                    KeyBanner(model: model).padding(.horizontal, 20).padding(.bottom, 12)
                }
                if model.config.addons.isEmpty && model.found.isEmpty {
                    EmptyState().frame(maxHeight: .infinity)
                        .accessibilityIdentifier("main.empty")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.config.addons) { addon in
                                // Status and latest file go in as values, so a change to one
                                // addon only re-renders its own row.
                                AddonRow(addon: addon, status: model.status[addon.id] ?? .unknown,
                                         latest: model.latest[addon.id], model: model)
                            }
                            if !model.found.isEmpty {
                                FoundHeader(model: model)
                                ForEach(model.found) { addon in
                                    FoundRow(addon: addon, model: model)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 4)
                        .padding(.bottom, 12)
                    }
                    .accessibilityIdentifier("main.list")
                    .onAppear { PerfProbe.mark("main.list") }
                }
                StatusBar(model: model)
            }
        }
        .ignoresSafeArea()
        .sheet(isPresented: $showingAdd) { AddSheet(model: model) }
        .task { await model.refresh() }
        // While automatic updates are on, check again every few hours (restarts when they change).
        .task(id: model.autoCheckHours) { await model.keepUpToDateWhileOpen() }
        .task { if model.config.checkAppUpdates != false { await updater.check() } }
        .animation(.easeOut(duration: 0.25), value: updater.showsBanner)
    }
}

/// "Reforge 1.0.12 is available" with Install & Relaunch.
struct UpdateBanner: View {
    let updater: AppUpdater

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(Theme.cyan)
                .shadow(color: Theme.cyan.opacity(0.5), radius: 6)
            VStack(alignment: .leading, spacing: 3) {
                if let release = updater.offered {
                    Text("Reforge \(release.version) is available")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("update.title")
                    HStack(spacing: 6) {
                        Text("You have \(updater.currentVersion).")
                        Link("What's new", destination: release.pageURL)
                            .accessibilityIdentifier("update.whatsNew")
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.55))
                }
                if case .failed(let why, _) = updater.state {
                    Text(why).font(.system(size: 11.5)).foregroundStyle(.orange)
                        .accessibilityIdentifier("update.error")
                }
            }
            Spacer()
            if case .installing = updater.state {
                ProgressView().controlSize(.small)
                Text("Installing…").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
            } else {
                Button("Later") { updater.dismissed = true }
                    .buttonStyle(QuietButtonStyle())
                    .accessibilityIdentifier("update.later")
                Button(isFailed ? "Try Again" : "Install & Relaunch") {
                    Task { await updater.install() }
                }
                .buttonStyle(GlowButtonStyle(compact: true))
                .accessibilityIdentifier("update.install")
            }
        }
        .padding(14)
        .background(Card())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.banner")
    }

    private var isFailed: Bool { if case .failed = updater.state { return true }; return false }
}

/// Static version of the welcome screen's backdrop: same colours, no animation.
private struct AppBackground: View {
    var body: some View {
        ZStack {
            Theme.navy
            RadialGradient(colors: [Theme.purple.opacity(0.9), Theme.navy], center: UnitPoint(x: 0.5, y: -0.15),
                           startRadius: 0, endRadius: 700)
            RadialGradient(colors: [Color.orange.opacity(0.08), .clear], center: UnitPoint(x: 0.5, y: 1.2),
                           startRadius: 0, endRadius: 420)
        }
        .ignoresSafeArea()
    }
}

private struct Header: View {
    @Bindable var model: Model
    @Binding var showingAdd: Bool
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
                .shadow(color: Theme.magenta.opacity(0.5), radius: 8)
            Text("Reforge")
                .font(.system(size: 20, weight: .heavy, design: .rounded))
                .foregroundStyle(LinearGradient(colors: [.white, Theme.gold], startPoint: .top, endPoint: .bottom))
            if model.autoUpdates {
                Button { openSettings() } label: {
                    Label("Auto-update on", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .foregroundStyle(Theme.cyan)
                        .background(Capsule().fill(Theme.cyan.opacity(0.12)))
                        .overlay(Capsule().strokeBorder(Theme.cyan.opacity(0.35)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Reforge installs addon updates as soon as it finds them. Click to change this in Settings.")
                .accessibilityIdentifier("header.autoUpdate")
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
            Spacer()
            Button { showingAdd = true } label: { Image(systemName: "plus") }
                .buttonStyle(CircleIconButtonStyle())
                .help("Add an addon")
                .disabled(!model.hasKey)
                .accessibilityIdentifier("header.add")
            Button { Task { await model.refresh() } } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(model.checking ? 360 : 0))
                    .animation(model.checking ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default,
                               value: model.checking)
            }
            .buttonStyle(CircleIconButtonStyle())
            .help("Check for updates (⌘R)")
            .disabled(!model.hasKey || model.checking)
            .accessibilityIdentifier("header.refresh")
            Button { Task { await model.updateAll() } } label: {
                Label(model.updatable.isEmpty ? "Update All" : "Update All (\(model.updatable.count))",
                      systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(GlowButtonStyle(compact: true))
            .disabled(model.updatable.isEmpty)
            .accessibilityIdentifier("header.updateAll")
        }
        .animation(.easeOut(duration: 0.2), value: model.autoUpdates)
        // Leave room for the window's close/minimise/zoom buttons on the left.
        .padding(.leading, 86)
        .padding(.trailing, 14)
        .frame(height: 52)
        .padding(.bottom, 8)
    }
}

private struct AddonRow: View {
    let addon: TrackedAddon
    let status: RowStatus
    let latest: CFFile?
    let model: Model
    @State private var hovering = false

    private var hasUpdate: Bool { status == .updateAvailable }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(addon.name)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("addonRow.\(addon.id).name")
                Text(addon.folders.joined(separator: ", "))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.42))
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            versions
                .frame(maxWidth: 280, alignment: .trailing)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addonRow.\(addon.id).version")
            StatusCell(addon: addon, status: status, model: model)
                .frame(width: 104, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.white.opacity(hovering ? 0.09 : 0.05))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(hasUpdate ? Theme.gold.opacity(0.5) : .white.opacity(0.08)))
                .shadow(color: hasUpdate ? Theme.gold.opacity(0.25) : .clear, radius: 10)
        )
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .animation(.easeInOut(duration: 0.3), value: status)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("addonRow.\(addon.id)")
        .contextMenu {
            if let s = addon.websiteURL, let u = URL(string: s) {
                Button("Open on CurseForge") { Opener.open(u) }
            }
            Button("Show in Finder") {
                Opener.reveal(addon.folders.map { model.addonsDir.appendingPathComponent($0) })
            }
            Divider()
            Button("Stop Tracking") { Task { await model.stopTracking(addon) } }
            Button("Uninstall (Move to Trash)") { model.remove(addon, deleteFiles: true) }
        }
        // The same commands for VoiceOver and other assistive tools (and the E2E tests), which
        // can't rely on a context menu opening.
        .accessibilityAction(named: "Open on CurseForge") { addon.websiteURL.flatMap(URL.init(string:)).map(Opener.open) }
        .accessibilityAction(named: "Show in Finder") { Opener.reveal(addon.folders.map { model.addonsDir.appendingPathComponent($0) }) }
        .accessibilityAction(named: "Stop Tracking") { Task { await model.stopTracking(addon) } }
        .accessibilityAction(named: "Uninstall (Move to Trash)") { model.remove(addon, deleteFiles: true) }
    }

    private var versions: some View {
        VStack(alignment: .trailing, spacing: 3) {
            versionText
            if let at = addon.autoUpdatedAt {
                // Re-renders once a minute so "x minutes ago" stays current.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Label(AutoUpdateLabel.text(since: at, now: context.date), systemImage: "arrow.triangle.2.circlepath")
                        // Icon on the right edge so it lines up from row to row whatever the
                        // length of the text.
                        .labelStyle(TrailingIconLabelStyle())
                }
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(Theme.cyan.opacity(0.6))
                .lineLimit(1)
                .help("Updated automatically \(at.formatted(date: .abbreviated, time: .shortened))")
                .accessibilityIdentifier("addonRow.\(addon.id).autoUpdated")
            }
        }
    }

    @ViewBuilder private var versionText: some View {
        let font = Font.system(size: 12, design: .rounded)
        if hasUpdate, let latest {
            HStack(spacing: 6) {
                Text(addon.version).foregroundStyle(.white.opacity(0.4)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "arrow.right").foregroundStyle(Theme.gold.opacity(0.8))
                Text(latest.displayName).foregroundStyle(Theme.gold).lineLimit(1).truncationMode(.middle)
            }
            .font(font)
            .help("\(addon.version) → \(latest.displayName)")
        } else {
            Text(addon.version)
                .font(font)
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(addon.version)
        }
    }
}

struct StatusCell: View {
    let addon: TrackedAddon
    let status: RowStatus
    let model: Model

    var body: some View {
        switch status {
        case .unknown:
            EmptyView()
        case .upToDate:
            Label("Up to date", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.cyan.opacity(0.75))
                .accessibilityIdentifier("addonRow.\(addon.id).upToDate")
        case .working:
            ProgressView().controlSize(.small)
                .accessibilityIdentifier("addonRow.\(addon.id).working")
        case .updateAvailable:
            Button("Update") { Task { await model.update(addon) } }
                .buttonStyle(GlowButtonStyle(compact: true))
                .accessibilityIdentifier("addonRow.\(addon.id).update")
        case .failed(let err):
            Button { Task { await model.update(addon) } } label: {
                Label("Retry", systemImage: "exclamationmark.triangle.fill")
            }
            .buttonStyle(QuietButtonStyle(tint: Theme.magenta))
            .help(err)
            .accessibilityIdentifier("addonRow.\(addon.id).retry")
        }
    }
}

private struct StatusBar: View {
    let model: Model

    var body: some View {
        HStack {
            Text(model.message ?? (model.lastChecked.map { "Checked at \($0.formatted(date: .omitted, time: .shortened))" } ?? " "))
                .lineLimit(1)
                .accessibilityIdentifier("status.message")
            Spacer()
            Text("\(model.config.addons.count) addon\(model.config.addons.count == 1 ? "" : "s")"
                 + (model.found.isEmpty ? "" : " · \(model.found.count) not tracked"))
                .accessibilityIdentifier("status.count")
        }
        .font(.system(size: 12, design: .rounded))
        .foregroundStyle(.white.opacity(0.55))
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(.black.opacity(0.22))
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.06)).frame(height: 1) }
    }
}

/// "Not tracked" divider above addons found in the AddOns folder, with Track All.
private struct FoundHeader: View {
    let model: Model

    var body: some View {
        let known = model.found.filter { !$0.isLocal }.count
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Not tracked")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                Text(known > 0 ? "Found in your AddOns folder. Track the CurseForge ones to keep them updated."
                               : "Found in your AddOns folder. These aren't on CurseForge, so Reforge can't update them.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
            Spacer()
            if known > 1 {
                Button("Track All (\(known))") { Task { await model.trackAllFound() } }
                    .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                    .accessibilityIdentifier("found.trackAll")
            }
        }
        .padding(.top, 14)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("found.header")
    }
}

/// An untracked addon: CurseForge ones can be tracked; local ones are just listed.
private struct FoundRow: View {
    let addon: FoundAddon
    let model: Model

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(addon.title)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                    if let author = addon.author, addon.isLocal {
                        Text("by \(author)").font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
                    }
                }
                Text(addon.folders.joined(separator: ", "))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.42))
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            if let version = addon.version {
                Text(version)
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 280, alignment: .trailing)
            }
            Group {
                if addon.isLocal {
                    Text("Local")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().strokeBorder(.white.opacity(0.2)))
                        .help("Not from CurseForge, so Reforge can't update it.")
                        .accessibilityIdentifier("found.\(addon.id).local")
                } else {
                    Button("Track") { Task { await model.track(addon) } }
                        .buttonStyle(GlowButtonStyle(compact: true))
                        .help(addon.file == nil ? "Track this CurseForge addon. Its installed version isn't known, so it will be offered as an update."
                                                : "Track this CurseForge addon (\(addon.file!.displayName) is installed).")
                        .accessibilityIdentifier("found.\(addon.id).track")
                }
            }
            .frame(width: 104, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.1), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("found.\(addon.id)")
        .contextMenu {
            if let s = addon.websiteURL, let u = URL(string: s) {
                Button("Open on CurseForge") { Opener.open(u) }
            }
            Button("Show in Finder") {
                Opener.reveal(addon.folders.map { model.addonsDir.appendingPathComponent($0) })
            }
            Divider()
            Button("Move to Trash") { model.trash(addon) }
        }
        // The same command for assistive tools (and the E2E tests); must follow the element above.
        .accessibilityAction(named: "Open on CurseForge") { addon.websiteURL.flatMap(URL.init(string:)).map(Opener.open) }
        .accessibilityAction(named: "Show in Finder") { Opener.reveal(addon.folders.map { model.addonsDir.appendingPathComponent($0) }) }
        .accessibilityAction(named: "Move to Trash") { model.trash(addon) }
    }
}

private struct EmptyState: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 34))
                .foregroundStyle(LinearGradient(colors: [Theme.cyan, Theme.magenta], startPoint: .top, endPoint: .bottom))
                .shadow(color: Theme.magenta.opacity(0.5), radius: 12)
            Text("No addons yet").font(.system(size: 18, weight: .bold, design: .rounded)).foregroundStyle(.white)
            Text("Add one with the + button.").font(.callout).foregroundStyle(.white.opacity(0.6))
        }
    }
}

/// Search or browse CurseForge's WoW addons and install them, or paste a link / project ID.
/// Stays open so several addons can be added in one go.
struct AddSheet: View {
    let model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var search: AddonSearch
    @FocusState private var fieldFocused: Bool

    init(model: Model) {
        self.model = model
        _search = State(initialValue: AddonSearch(model: model))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Add Addons")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("addSheet.cancel")
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
                TextField("Search addons, or paste a CurseForge link or project ID", text: $search.text)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .onSubmit(submit)
                    .accessibilityIdentifier("addSheet.field")
            }
            .padding(11)
            .background(Card())
            HStack(spacing: 10) {
                Picker("Sort", selection: $search.sort) {
                    ForEach(SearchSort.allCases) { Text($0.title).tag($0) }
                }
                .fixedSize()
                .adjustable($search.sort, through: SearchSort.allCases)
                .accessibilityIdentifier("search.sort")
                Picker("Category", selection: $search.categoryId) {
                    Text("All categories").tag(Int?.none)
                    ForEach(search.categories) { Text($0.name).tag(Int?.some($0.id)) }
                }
                .fixedSize()
                .adjustable($search.categoryId, through: [nil] + search.categories.map { Optional($0.id) })
                .accessibilityIdentifier("search.category")
                Spacer()
                if search.loading { ProgressView().controlSize(.small) }
                if search.total > 0 {
                    Text(search.total >= AddonSearch.maxResults ? "\(AddonSearch.maxResults.formatted())+ addons"
                                                                : "\(search.total.formatted()) addons")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                        .accessibilityIdentifier("search.total")
                }
            }
            .labelsHidden()
            .disabled(search.directInput != nil)
            results
        }
        .padding(24)
        .frame(width: 620, height: 580)
        .background(AppBackground())
        .preferredColorScheme(.dark)
        .onAppear { fieldFocused = true; PerfProbe.mark("addSheet") }
        .onChange(of: search.results.map(\.id)) { PerfProbe.mark("search.results") }
        .task { await search.loadCategories() }
        // Re-search whenever the text, sort or category changes; the pause lets typing settle
        // (a newer change cancels this task before it fires).
        .task(id: search.query) {
            if !search.results.isEmpty || !search.query.text.isEmpty {
                try? await Task.sleep(for: .milliseconds(300))
                if Task.isCancelled { return }
            }
            await search.run()
        }
    }

    @ViewBuilder private var results: some View {
        if let direct = search.directInput {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Install from link or ID").font(.system(size: 13, weight: .semibold, design: .rounded))
                    Text(direct).font(.caption).foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Install", action: submit)
                    .buttonStyle(GlowButtonStyle(compact: true))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("addSheet.install")
            }
            .padding(12)
            .background(Card())
            Spacer()
        } else if let error = search.error {
            VStack(spacing: 10) {
                Text(error).foregroundStyle(.orange).multilineTextAlignment(.center)
                Button("Try Again") { Task { await search.run() } }.buttonStyle(QuietButtonStyle())
                    .accessibilityIdentifier("search.retry")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("search.error")
        } else if search.results.isEmpty {
            Group {
                if search.loading {
                    ProgressView()
                } else {
                    Text(search.query.text.isEmpty ? "No addons found." : "No addons match “\(search.query.text)”.")
                        .foregroundStyle(.white.opacity(0.55))
                        .accessibilityIdentifier("search.empty")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(search.results, id: \.id) { mod in
                        SearchResultRow(mod: mod, search: search)
                            .onAppear {
                                // Infinite scroll: fetch the next page as the last row comes into view.
                                if mod.id == search.results.last?.id { Task { await search.loadMore() } }
                            }
                    }
                }
                .padding(.bottom, 4)
            }
            .accessibilityIdentifier("search.results")
        }
    }

    /// Return: install a pasted link / ID (closing the sheet), or the top result.
    private func submit() {
        if let input = search.directInput {
            dismiss()
            Task { await model.add(input) }
        } else if let first = search.results.first, !search.isInstalled(first.id) {
            Task { await search.install(first) }
        }
    }
}

private struct SearchResultRow: View {
    let mod: CFMod
    let search: AddonSearch

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: mod.logo?.thumbnailUrl.flatMap(URL.init(string:))) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack {
                    Color.white.opacity(0.08)
                    Image(systemName: "puzzlepiece.extension").foregroundStyle(.white.opacity(0.35))
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(mod.name)
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let author = mod.authors?.first?.name {
                        Text("by \(author)").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                    }
                    if let site = mod.links?.websiteUrl.flatMap(URL.init(string:)) {
                        Link(destination: site) { Image(systemName: "arrow.up.right.square") }
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                            .help("Open on CurseForge")
                            .accessibilityIdentifier("search.result.\(mod.id).link")
                    }
                }
                if let summary = mod.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !details.isEmpty {
                    Text(details).font(.system(size: 11)).foregroundStyle(.white.opacity(0.42)).lineLimit(1)
                }
                if let failure = search.failures[mod.id] {
                    Text(failure).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2)
                        .accessibilityIdentifier("search.result.\(mod.id).failure")
                }
            }
            Spacer(minLength: 8)
            installControl.frame(minWidth: 84, alignment: .trailing)
        }
        .padding(10)
        .background(Card())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("search.result.\(mod.id)")
    }

    /// "12M downloads · Updated Mar 3, 2026 · Bags & Inventory"
    private var details: String {
        var parts: [String] = []
        if let d = mod.downloadCount { parts.append("\(Int(d).formatted(.number.notation(.compactName))) downloads") }
        if let date = mod.dateModified { parts.append("Updated \(date.formatted(date: .abbreviated, time: .omitted))") }
        if let category = mod.categories?.first?.name { parts.append(category) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var installControl: some View {
        if search.isInstalled(mod.id) {
            Label("Installed", systemImage: "checkmark")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.cyan)
                .accessibilityIdentifier("search.result.\(mod.id).installed")
        } else if search.installing.contains(mod.id) {
            ProgressView().controlSize(.small)
        } else {
            Button("Install") { Task { await search.install(mod) } }
                .buttonStyle(GlowButtonStyle(compact: true))
                .accessibilityIdentifier("search.result.\(mod.id).install")
        }
    }
}

struct KeyBanner: View {
    @Bindable var model: Model
    @State private var key = ""

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "key.fill")
                .font(.system(size: 18))
                .foregroundStyle(Theme.gold)
                .shadow(color: Theme.gold.opacity(0.5), radius: 6)
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect to CurseForge to check for updates")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                SecureField("Paste your API key", text: $key)
                    .textFieldStyle(.plain)
                    .padding(8)
                    .background(Card())
                    .accessibilityIdentifier("keyBanner.field")
            }
            Button("Save") {
                Task {
                    if let err = await model.verifyAndSaveKey(key.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        model.message = err
                    } else {
                        await model.refresh()
                    }
                }
            }
            .buttonStyle(GlowButtonStyle(compact: true))
            .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityIdentifier("keyBanner.save")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Theme.gold.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.gold.opacity(0.35))))
    }
}

struct CircleIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CircleIconButton(configuration: configuration)
    }

    private struct CircleIconButton: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(isEnabled ? 0.9 : 0.35))
                .frame(width: 32, height: 32)
                .background(Circle().fill(.white.opacity(configuration.isPressed ? 0.16 : (hovering ? 0.12 : 0.07))))
                .overlay(Circle().strokeBorder(.white.opacity(0.12)))
                .contentShape(Circle())
                .onHover { hovering = $0 && isEnabled }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

// MARK: - Settings

/// The system folder picker. Stub mode swaps in a fixed answer (see E2EStubs.swift).
enum FolderPicker {
    @MainActor static func openPanel(startingAt dir: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = dir
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct SettingsView: View {
    @Bindable var model: Model
    var updater: AppUpdater = .inert

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // In the title bar, beside the close/minimise/zoom buttons, like the main window's title.
            Text("Settings")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(LinearGradient(colors: [.white, Theme.gold], startPoint: .top, endPoint: .bottom))
                .shadow(color: Theme.gold.opacity(0.35), radius: 10)
                .frame(height: 52)
                .padding(.leading, 64)
                .padding(.bottom, -6)
            curseForge
            updates
            reforge
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
        // Starts at the top of the window rather than under the 52pt title bar (the window would
        // otherwise grow by the title bar's height).
        .padding(.top, -SettingsWindowStyle.titlebarHeight)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .background(AppBackground())
        .background(SettingsWindowStyle())
        .animation(.easeOut(duration: 0.2), value: checksOnASchedule)
        .onDisappear { model.saveAPIKey(); model.save() }
        // SwiftUI keeps the Settings window's view alive when it's closed, so onDisappear doesn't
        // fire then. Save a key typed without pressing Return when its window closes.
        .background(WindowCloseObserver { model.saveAPIKey(); model.save() })
        .onChange(of: model.config.addonsPath) { model.save() }
        .onChange(of: model.config.gameVersionTypeId) { model.save() }
        .onChange(of: model.config.allowPrerelease) { model.save() }
    }

    private var curseForge: some View {
        SettingsSection("CurseForge") {
            SettingsRow("API key", stacked: true) {
                SecureField("Paste your API key", text: $model.apiKey)
                    .settingsField()
                    .onSubmit { model.saveAPIKey() }
                    .accessibilityIdentifier("settings.key")
            }
            RowDivider()
            SettingsRow("AddOns folder", stacked: true) {
                HStack(spacing: 8) {
                    TextField("AddOns folder", text: $model.config.addonsPath)
                        .settingsField()
                        .accessibilityIdentifier("settings.folder")
                    Button("Choose…") {
                        if let u = model.chooseFolder(model.addonsDir) { model.config.addonsPath = u.path }
                    }
                    .buttonStyle(PillButtonStyle())
                    .accessibilityIdentifier("settings.chooseFolder")
                }
            }
            RowDivider()
            SettingsRow("Game version") {
                Picker("Game version", selection: $model.config.gameVersionTypeId) {
                    Text("Retail").tag(517)
                    Text("Classic Era").tag(67408)
                    Text("Mists Classic").tag(79434)
                    Text("Anniversary").tag(73246)
                }
                .labelsHidden()
                .fixedSize()
                .adjustable($model.config.gameVersionTypeId, through: [517, 67408, 79434, 73246])
                .accessibilityIdentifier("settings.gameVersion")
            }
            RowDivider()
            SettingsRow("Include beta and alpha releases") {
                Toggle("Include beta and alpha releases", isOn: $model.config.allowPrerelease)
                    .settingsSwitch()
                    .accessibilityIdentifier("settings.prerelease")
            }
        }
    }

    private var updates: some View {
        SettingsSection("Addon updates") {
            SettingsRow("Update addons automatically", note: {
                SettingsNote(model.config.backgroundCheckHours != nil
                             ? "Installs updates as soon as Reforge finds them, including during background checks."
                             : "Installs updates as soon as Reforge finds them: when it opens, and \(Self.interval(model.checkInterval)) while it's open.")
                    .accessibilityIdentifier("settings.autoUpdateNote")
            }) {
                Toggle("Update addons automatically", isOn: Binding(
                    get: { model.autoUpdates },
                    set: { on in Task { await model.setAutoUpdate(on) } }))
                    .settingsSwitch()
                    .accessibilityIdentifier("settings.autoUpdate")
            }
            RowDivider()
            SettingsRow("Check while Reforge is closed", note: {
                if let problem = model.backgroundCheckProblem {
                    SettingsNote(problem, color: .orange)
                        .accessibilityIdentifier("settings.backgroundCheckProblem")
                } else {
                    SettingsNote(model.autoUpdates
                                 ? "Installs the updates it finds and sends a notification saying what it updated."
                                 : "Sends a notification when updates are available. Nothing is downloaded until you open Reforge.")
                        .accessibilityIdentifier("settings.backgroundCheckNote")
                }
            }) {
                Toggle("Check for updates while Reforge is closed", isOn: Binding(
                    get: { model.config.backgroundCheckHours != nil },
                    set: { on in Task { await model.setBackgroundChecks(hours: on ? model.checkInterval : nil) } }))
                    .settingsSwitch()
                    .accessibilityIdentifier("settings.backgroundCheck")
            }
            RowDivider()
            SettingsRow("How often") {
                Picker("How often", selection: intervalBinding) {
                    ForEach(BackgroundCheck.intervals, id: \.self) { h in
                        Text(Self.interval(h).prefix(1).uppercased() + Self.interval(h).dropFirst()).tag(h)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!checksOnASchedule)
                .adjustable(intervalBinding, through: BackgroundCheck.intervals)
                .accessibilityIdentifier("settings.backgroundInterval")
            }
            .opacity(checksOnASchedule ? 1 : 0.45)
        }
    }

    /// Either switch makes Reforge check on the "How often" schedule.
    private var checksOnASchedule: Bool { model.config.backgroundCheckHours != nil || model.autoUpdates }

    private var intervalBinding: Binding<Int> {
        Binding(get: { model.checkInterval }, set: { hours in Task { await model.setCheckInterval(hours) } })
    }

    /// "every hour", "every 6 hours", "once a day".
    static func interval(_ hours: Int) -> String {
        hours == 24 ? "once a day" : hours == 1 ? "every hour" : "every \(hours) hours"
    }

    private var reforge: some View {
        SettingsSection("Reforge") {
            if updater.isSupported {
                SettingsRow("Check for Reforge updates", note: {
                    SettingsNote("Looks for a new release on GitHub when Reforge opens. You're on \(updater.currentVersion).")
                }) {
                    Toggle("Check for Reforge updates", isOn: Binding(
                        get: { model.config.checkAppUpdates != false },
                        set: { on in
                            model.config.checkAppUpdates = on
                            model.save()
                            if on { Task { await updater.check() } }
                        }))
                        .settingsSwitch()
                        .accessibilityIdentifier("settings.appUpdates")
                }
                RowDivider()
            }
            SettingsRow("Addons from the CurseForge app", note: {
                SettingsNote("Tracks the addons the CurseForge app installed, so Reforge can update them.")
            }) {
                Button("Import") { model.reimportFromCurseForge() }
                    .buttonStyle(PillButtonStyle())
                    .accessibilityLabel("Import Addons from CurseForge App")
                    .accessibilityIdentifier("settings.import")
            }
        }
    }
}

/// A titled card of settings rows.
private struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .tracking(1.1)
                .foregroundStyle(Theme.cyan.opacity(0.7))
                .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) { content }
                .padding(.horizontal, 14)
                .padding(.vertical, 2)
                .background(Card())
        }
    }
}

/// One setting: its name (and an optional note that wraps) on the left, the control on the right,
/// or under the name when `stacked` (for fields that need the full width).
private struct SettingsRow<Note: View, Control: View>: View {
    let title: String
    var stacked = false
    @ViewBuilder let note: Note
    @ViewBuilder let control: Control

    init(_ title: String, stacked: Bool = false, @ViewBuilder note: () -> Note = { EmptyView() },
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.stacked = stacked
        self.note = note()
        self.control = control()
    }

    var body: some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: 7) {
                    label
                    control
                }
            } else {
                HStack(alignment: .center, spacing: 16) {
                    label
                    Spacer(minLength: 0)
                    control
                }
            }
        }
        .padding(.vertical, 11)
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
            note
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsNote: View {
    let text: String
    var color: Color = .white.opacity(0.5)

    init(_ text: String, color: Color = .white.opacity(0.5)) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RowDivider: View {
    var body: some View { Rectangle().fill(.white.opacity(0.07)).frame(height: 1) }
}

/// Small capsule button for secondary actions (Choose…, Import).
struct PillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(Capsule().fill(Theme.magenta.opacity(configuration.isPressed ? 0.35 : 0.22)))
            .overlay(Capsule().strokeBorder(Theme.magenta.opacity(0.45)))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Capsule())
    }
}

private extension View {
    func settingsField() -> some View {
        textFieldStyle(.plain)
            .font(.system(size: 12.5, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.black.opacity(0.25)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }

    func settingsSwitch() -> some View {
        labelsHidden().toggleStyle(.switch).controlSize(.small)
    }
}

/// Settings draws its own title and backdrop, so the title bar is see-through and the content
/// runs under it, like the main window.
private struct SettingsWindowStyle: NSViewRepresentable {
    /// Height of the unified title bar the empty toolbar gives the window.
    static let titlebarHeight: CGFloat = 52

    func makeNSView(context: Context) -> NSView { Styler() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Styler)?.apply() }

    final class Styler: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            // SwiftUI sets up the Settings window's title bar after this; style it again after.
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard let window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.backgroundColor = NSColor(Theme.navy)
            // Like the main window: an empty toolbar is what makes the title bar see-through.
            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "reforge.settings.titlebar")
                toolbar.showsBaselineSeparator = false
                window.toolbar = toolbar
            }
            window.toolbarStyle = .unified
            // The content runs under the title bar, and SwiftUI's view is stacked above the
            // title bar's (AppKit keeps that order), hiding the close/minimise/zoom buttons. Raise
            // the title bar's layer instead.
            if let titlebar = window.standardWindowButton(.closeButton)?.superview?.superview {
                titlebar.wantsLayer = true
                titlebar.layer?.zPosition = 1
            }
        }
    }
}

/// Calls `onClose` when the window hosting this view is about to close.
struct WindowCloseObserver: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> NSView { Tracker(onClose: onClose) }
    func updateNSView(_ view: NSView, context: Context) { (view as? Tracker)?.onClose = onClose }

    final class Tracker: NSView {
        var onClose: () -> Void
        private var token: NSObjectProtocol?

        init(onClose: @escaping () -> Void) { self.onClose = onClose; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
            guard let window else { return }
            token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                           object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onClose() }
            }
        }

        deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    }
}

/// The row's note for an addon that auto-update installed, e.g. "Auto-updated 3 hours ago".
struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon
        }
    }
}

enum AutoUpdateLabel {
    static func text(since date: Date, now: Date, locale: Locale = .current) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return "Auto-updated just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        f.locale = locale
        return "Auto-updated " + f.localizedString(for: date, relativeTo: now)
    }
}
