import Foundation
import Observation

enum RowStatus: Equatable {
    case unknown, upToDate, updateAvailable, working, failed(String)
}

@MainActor @Observable
final class Model {
    var config: Config
    var latest: [Int: CFFile] = [:]          // project id -> newest matching file
    var status: [Int: RowStatus] = [:]
    var checking = false
    var message: String?
    var lastChecked: Date?
    /// Lives in the Keychain, never in config.json.
    var apiKey: String = ""
    /// Addons in the AddOns folder that Reforge doesn't track (see scanAddonsFolder).
    var found: [FoundAddon] = []
    private var scanning = false
    /// Shown under the background-check setting when turning it on didn't work.
    var backgroundCheckProblem: String?
    /// The addons the last automatic update installed (for the background check's notification).
    private(set) var lastAutoUpdated: [TrackedAddon] = []

    // Production dependencies by default; tests inject fakes.
    private let makeAPI: (String) -> CurseForgeClient
    private let keyStore: KeyStore
    private let configStore: ConfigStore
    private let installer: AddonInstaller
    private let curseForgeImportFile: URL
    private let now: () -> Date
    /// Asks the user for a folder, starting at the given one; nil if they cancel.
    let chooseFolder: @MainActor (URL) -> URL?
    private let scheduler: BackgroundScheduler
    private let notifier: UpdateNotifier
    /// Waits between automatic checks while the app is open; tests pass one that returns at once.
    private let sleep: (Duration) async throws -> Void

    init(makeAPI: @escaping (String) -> CurseForgeClient = { CurseForgeAPI(apiKey: $0) },
         keyStore: KeyStore = SystemKeyStore(),
         configStore: ConfigStore = FileConfigStore(),
         installer: AddonInstaller = Installer(),
         curseForgeImportFile: URL = CurseForgeImport.file,
         now: @escaping () -> Date = Date.init,
         chooseFolder: @escaping @MainActor (URL) -> URL? = FolderPicker.openPanel,
         scheduler: BackgroundScheduler = LaunchAgentScheduler(),
         notifier: UpdateNotifier = SystemNotifier(),
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.makeAPI = makeAPI
        self.sleep = sleep
        self.scheduler = scheduler
        self.notifier = notifier
        self.chooseFolder = chooseFolder
        self.keyStore = keyStore
        self.configStore = configStore
        self.installer = installer
        self.curseForgeImportFile = curseForgeImportFile
        self.now = now
        if let saved = configStore.load() {
            config = saved
        } else {
            // Fresh install: the welcome flow picks the folder and imports addons.
            config = Config()
        }
        apiKey = keyStore.read()
        // One-time move of a key saved by older versions into the Keychain.
        if let legacy = config.legacyApiKey {
            if apiKey.isEmpty, !legacy.isEmpty, keyStore.write(legacy) { apiKey = legacy }
            if !apiKey.isEmpty || legacy.isEmpty { config.legacyApiKey = nil; configStore.save(config) }
        }
    }

    var api: CurseForgeClient { makeAPI(apiKey.trimmingCharacters(in: .whitespacesAndNewlines)) }
    var addonsDir: URL { URL(fileURLWithPath: config.addonsPath, isDirectory: true) }
    var hasKey: Bool { !apiKey.trimmingCharacters(in: .whitespaces).isEmpty }

    func saveAPIKey() {
        apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyStore.write(apiKey) { message = "Couldn't save the API key to the Keychain." }
    }
    // MARK: Onboarding

    var needsOnboarding: Bool { config.onboarded != true }

    func finishOnboarding() { config.onboarded = true; save() }

    func showOnboardingAgain() { config.onboarded = false; save() }

    static func defaultAddonsPath(gameVersionTypeId: Int) -> String {
        let flavor = [517: "_retail_", 67408: "_classic_era_", 79434: "_classic_", 73246: "_anniversary_"][gameVersionTypeId] ?? "_retail_"
        return "/Applications/World of Warcraft/\(flavor)/Interface/AddOns"
    }

    /// CurseForge-managed addons in the chosen folder that we don't track yet.
    func importCandidates() -> [TrackedAddon] {
        let known = Set(config.addons.map(\.id))
        return CurseForgeImport.importAddons(addonsPath: config.addonsPath, from: curseForgeImportFile).filter { !known.contains($0.id) }
    }

    func importAddons(_ list: [TrackedAddon]) {
        config.addons += list
        sort(); save()
    }

    /// Checks the key against CurseForge and saves it to the Keychain. Returns an error message on failure.
    func verifyAndSaveKey(_ key: String) async -> String? {
        do {
            try await makeAPI(key).validateKey()
        } catch CFError.http(403, _) {
            return "CurseForge didn't accept that key. It should start with $2a$10$."
        } catch {
            return error.localizedDescription
        }
        apiKey = key
        saveAPIKey()
        return nil
    }

    // MARK: Background checks

    /// Turns checking while the app is closed on (every `hours` hours) or off (nil).
    func setBackgroundChecks(hours: Int?) async {
        backgroundCheckProblem = nil
        if hours != nil, !(await notifier.requestPermission()) {
            backgroundCheckProblem = "Reforge isn't allowed to send notifications. Turn them on in System Settings › Notifications."
            return
        }
        do {
            try scheduler.set(hours: hours)
            config.backgroundCheckHours = hours
            if let hours { config.checkHours = hours }
            save()
        } catch {
            backgroundCheckProblem = "Couldn't schedule background checks: \(error.localizedDescription)"
        }
    }

    /// Re-applies the saved schedule at launch, e.g. after the app was moved or reinstalled.
    func syncBackgroundChecks() {
        do { try scheduler.set(hours: config.backgroundCheckHours) }
        catch { NSLog("Reforge: couldn't sync background checks: \(error.localizedDescription)") }
    }

    var updatable: [TrackedAddon] { config.addons.filter { status[$0.id] == .updateAvailable } }

    // MARK: Automatic updates

    var autoUpdates: Bool { config.autoUpdate == true }

    /// Turns automatic updates on or off. Turning them on installs anything already waiting.
    func setAutoUpdate(_ on: Bool) async {
        config.autoUpdate = on ? true : nil
        save()
        if on, !updatable.isEmpty { await updateAll(automatic: true) }
    }

    /// The "How often" interval in Settings, used by background checks and, while automatic
    /// updates are on, by the open app.
    var checkInterval: Int { config.backgroundCheckHours ?? config.checkHours ?? BackgroundCheck.defaultHours }

    /// Sets the "How often" interval, rescheduling background checks if they're on.
    func setCheckInterval(_ hours: Int) async {
        if config.backgroundCheckHours != nil {
            await setBackgroundChecks(hours: hours)
        } else {
            config.checkHours = hours
            save()
        }
    }

    /// How often the open app checks again while automatic updates are on; nil while they're off.
    var autoCheckHours: Int? { autoUpdates ? checkInterval : nil }

    /// Keeps checking (and so updating) every `autoCheckHours` while the app is open. The view runs
    /// this as a task that restarts whenever the setting changes; returns once they're turned off.
    func keepUpToDateWhileOpen() async {
        while let hours = autoCheckHours {
            do { try await sleep(.seconds(hours * 3600)) } catch { return }
            guard autoCheckHours != nil else { return }
            await refresh()
        }
    }

    func save() { configStore.save(config) }

    func reimportFromCurseForge() {
        let imported = CurseForgeImport.importAddons(addonsPath: config.addonsPath, from: curseForgeImportFile)
        let known = Set(config.addons.map(\.id))
        let new = imported.filter { !known.contains($0.id) }
        config.addons += new
        sort(); save()
        message = new.isEmpty ? "Nothing new to import." : "Imported \(new.count) addons."
    }

    /// Asks CurseForge for the newest files. With automatic updates on, installs what it finds.
    func checkForUpdates() async {
        guard await findUpdates(), autoUpdates, !updatable.isEmpty else { return }
        await updateAll(automatic: true)
    }

    /// The check itself. False if it couldn't run or failed.
    private func findUpdates() async -> Bool {
        guard hasKey, !config.addons.isEmpty, !checking else { return false }
        checking = true; message = nil
        defer { checking = false }
        do {
            let mods = try await api.mods(config.addons.map(\.id))
            var wanted: [Int: Int] = [:]
            for m in mods {
                if let f = m.latestFileId(gameVersionTypeId: config.gameVersionTypeId,
                                          allowPrerelease: config.allowPrerelease) { wanted[m.id] = f }
            }
            let files = wanted.isEmpty ? [] : try await api.files(Array(wanted.values))
            let byId = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for a in config.addons {
                guard let fid = wanted[a.id], let f = byId[fid] else { status[a.id] = .unknown; continue }
                latest[a.id] = f
                if status[a.id] != .working {
                    status[a.id] = f.id > a.fileId ? .updateAvailable : .upToDate
                }
            }
            lastChecked = now()
            let n = updatable.count
            message = n == 0 ? "Everything is up to date." : "\(n) update\(n == 1 ? "" : "s") available."
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    /// Checks for updates, then looks for untracked addons in the AddOns folder.
    func refresh() async {
        await checkForUpdates()
        await scanAddonsFolder()
    }

    // MARK: Untracked addons

    /// Finds addon folders Reforge doesn't track and asks CurseForge which ones it knows, by
    /// folder fingerprint and by the `.toc`'s X-Curse-Project-ID. Without a key, or if CurseForge
    /// can't be reached, they're all listed as local.
    func scanAddonsFolder() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let dir = addonsDir
        let skip = Set(config.addons.flatMap(\.folders))
        let folders = await Task.detached(priority: .utility) { LocalScanner.scan(addonsDir: dir, skipping: skip) }.value
        var matches: [CFFingerprintMatch] = []
        var mods: [Int: CFMod] = [:]
        if hasKey, !folders.isEmpty {
            do {
                matches = try await api.fingerprintMatches(folders.map(\.fingerprint))
                let ids = Set(matches.map(\.id)).union(folders.compactMap(\.toc.curseProjectId))
                if !ids.isEmpty { for m in try await api.mods(ids.sorted()) { mods[m.id] = m } }
            } catch {
                matches = []; mods = [:]
            }
        }
        // Something may have been tracked while this ran.
        let tracked = Set(config.addons.flatMap(\.folders).map { $0.lowercased() })
        found = Discovery.group(folders.filter { !tracked.contains($0.name.lowercased()) }, matches: matches, mods: mods)
    }

    /// Starts tracking an addon found on CurseForge. Nothing is downloaded: when the exact file
    /// is known it's recorded as installed, otherwise the update check offers the latest file.
    func track(_ addon: FoundAddon) async {
        guard addon.projectId != nil else { return }
        startTracking(addon)
        await checkForUpdates()
        message = "Now tracking \(addon.title)."
    }

    func trackAllFound() async {
        let list = found.filter { !$0.isLocal }
        guard !list.isEmpty else { return }
        list.forEach(startTracking)
        await checkForUpdates()
        message = "Now tracking \(list.count) addon\(list.count == 1 ? "" : "s")."
    }

    private func startTracking(_ addon: FoundAddon) {
        guard let pid = addon.projectId else { return }
        let moduleFolders = addon.file?.modules?.map(\.name) ?? []
        let folders = moduleFolders.isEmpty ? addon.folders : moduleFolders
        if let i = config.addons.firstIndex(where: { $0.id == pid }) {
            // Already tracked: these are extra folders of the same addon.
            config.addons[i].folders += folders.filter { !config.addons[i].folders.contains($0) }
        } else {
            config.addons.append(TrackedAddon(id: pid, name: addon.title, fileId: addon.file?.id ?? 0,
                                              version: addon.file?.displayName ?? addon.version ?? "Unknown version",
                                              fileDate: addon.file?.fileDate, folders: folders,
                                              websiteURL: addon.websiteURL))
        }
        sort(); save()
        found.removeAll { $0.id == addon.id }
    }

    /// Moves a found addon's folders to the Trash.
    func trash(_ addon: FoundAddon) {
        do {
            try installer.uninstall(folders: addon.folders, addonsDir: addonsDir)
            found.removeAll { $0.id == addon.id }
            message = "Moved \(addon.title) to the Trash."
        } catch {
            message = error.localizedDescription
        }
    }

    /// Installs the latest file of `addon`. Update All passes `saving: false` and saves once at
    /// the end, rather than rewriting the whole config after every addon.
    /// `automatic`: installed by auto-update, which the row then mentions; a manual update clears that.
    func update(_ addon: TrackedAddon, saving: Bool = true, automatic: Bool = false) async {
        guard let file = latest[addon.id] else { return }
        status[addon.id] = .working
        do {
            let folders = try await installer.install(file, replacing: addon.folders, addonsDir: addonsDir)
            if let i = config.addons.firstIndex(where: { $0.id == addon.id }) {
                // One change to the list instead of four, so the rows only re-render once.
                var updated = config.addons[i]
                updated.fileId = file.id
                updated.version = file.displayName
                updated.fileDate = file.fileDate
                updated.folders = folders
                updated.autoUpdatedAt = automatic ? now() : nil
                config.addons[i] = updated
            }
            if saving { save() }
            status[addon.id] = .upToDate
            message = "Updated \(addon.name) to \(file.displayName)."
        } catch {
            status[addon.id] = .failed(error.localizedDescription)
            message = "\(addon.name): \(error.localizedDescription)"
        }
    }

    func updateAll(automatic: Bool = false) async {
        let list = updatable
        for a in list { await update(a, saving: false, automatic: automatic) }
        save()
        let failed = config.addons.filter { if case .failed = status[$0.id] { return true }; return false }
        if automatic {
            let done = Set(list.map(\.id)).subtracting(failed.map(\.id))
            lastAutoUpdated = config.addons.filter { done.contains($0.id) }
            let n = lastAutoUpdated.count
            let updated = "Updated \(n) addon\(n == 1 ? "" : "s") automatically."
            let failures = "\(failed.count) update\(failed.count == 1 ? "" : "s") failed."
            message = failed.isEmpty ? updated : n == 0 ? failures : "\(updated) \(failures)"
        } else {
            message = failed.isEmpty ? "All updates installed." : "\(failed.count) update(s) failed."
        }
        PerfProbe.mark("updateAll.done")
    }

    /// Accepts a CurseForge project ID or a curseforge.com/wow/addons/<slug> URL or bare slug.
    func add(_ input: String) async {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        message = "Looking up \(s)…"
        let mod: CFMod
        do {
            if let id = Int(s) {
                mod = try await api.mod(id)
            } else {
                var slug = s
                if let r = s.range(of: "/addons/") { slug = String(s[r.upperBound...]) }
                slug = String(slug.split(whereSeparator: { "/?#".contains($0) }).first ?? "")
                guard let m = try await api.mod(slug: slug) else { throw CFError.notFound(s) }
                mod = m
            }
        } catch {
            message = error.localizedDescription
            return
        }
        await install(mod)
    }

    /// Installs the newest file of `mod` for the current game version and starts tracking it.
    func install(_ mod: CFMod) async {
        do {
            if config.addons.contains(where: { $0.id == mod.id }) { message = "\(mod.name) is already tracked."; return }
            guard let fid = mod.latestFileId(gameVersionTypeId: config.gameVersionTypeId,
                                             allowPrerelease: config.allowPrerelease),
                  let file = try await api.files([fid]).first else {
                message = "\(mod.name) has no file for this game version."; return
            }
            message = "Installing \(mod.name)…"
            let folders = try await installer.install(file, replacing: [], addonsDir: addonsDir)
            config.addons.append(TrackedAddon(id: mod.id, name: mod.name, fileId: file.id, version: file.displayName,
                                              fileDate: file.fileDate, folders: folders,
                                              websiteURL: mod.links?.websiteUrl))
            sort(); save()
            latest[mod.id] = file
            status[mod.id] = .upToDate
            message = "Installed \(mod.name)."
        } catch {
            message = error.localizedDescription
        }
    }

    /// Stops tracking without touching its files, then rescans so it shows up under Not tracked.
    func stopTracking(_ addon: TrackedAddon) async {
        remove(addon, deleteFiles: false)
        await scanAddonsFolder()
    }

    func remove(_ addon: TrackedAddon, deleteFiles: Bool) {
        if deleteFiles {
            do { try installer.uninstall(folders: addon.folders, addonsDir: addonsDir) }
            catch { message = error.localizedDescription; return }
        }
        config.addons.removeAll { $0.id == addon.id }
        save()
        message = deleteFiles ? "Moved \(addon.name) to the Trash." : "Stopped tracking \(addon.name)."
    }

    private func sort() {
        config.addons.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
