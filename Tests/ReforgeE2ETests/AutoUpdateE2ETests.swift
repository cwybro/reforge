import ApplicationServices
import Foundation
import Testing

// Automatic updates: the Settings toggle, the header pill that shows it's on (and opens Settings),
// installs at launch, and the "Auto-updated … ago" note on rows it updated.
// In the `.tracking` fixture Alpha (1000 -> 1001) and Bravo (2000 -> 2001) have updates.

private func openSettings(_ app: AXApp) async throws {
    try await app.pressMenuItem(app.running.localizedName ?? "Reforge", titled: "Settings")
    try await app.element("settings.autoUpdate")
}

private let autoOn: (E2EFixture) throws -> Void = { fx in try fx.editConfig { $0["autoUpdate"] = true } }

@Suite("Automatic updates", .serialized, .enabled(if: ProcessInfo.processInfo.environment["REFORGE_E2E"] == "1"))
struct AutoUpdateE2ETests {
    /// "How often" is enabled when either switch is on, and is remembered when background checks
    /// are off so automatic updates can use it.
    @Test func howOftenWorksWithEitherSwitch() async throws {
        try await withReforge(.tracking) { app, fx in
            try await openSettings(app)
            let interval = try await app.element("settings.backgroundInterval")
            #expect(interval.bool(kAXEnabledAttribute) == false, "both switches off")

            try await app.press("settings.autoUpdate")
            try await app.waitFor("How often enabled") { interval.bool(kAXEnabledAttribute) == true }
            try await app.perform(kAXIncrementAction, on: "settings.backgroundInterval")
            try await app.waitFor("12 hours saved") { fx.config["checkHours"] as? Int == 12 }
            try await app.waitForText("settings.autoUpdateNote", containing: "every 12 hours while it's open")
            #expect(fx.scheduledHours == nil, "background checks stay off")
            #expect(fx.config["backgroundCheckHours"] == nil)

            try await app.press("settings.backgroundCheck")
            try await app.waitFor("background checks every 12 hours") {
                fx.scheduledHours == 12 && fx.config["backgroundCheckHours"] as? Int == 12
            }

            try await app.press("settings.autoUpdate")
            try await app.waitFor("auto-update off") { fx.config["autoUpdate"] == nil }
            #expect(interval.bool(kAXEnabledAttribute) == true, "background checks still on")
            try await app.press("settings.backgroundCheck")
            try await app.waitFor("How often disabled") { interval.bool(kAXEnabledAttribute) == false }
        }
    }

    @Test func turnOnInSettingsInstallsAndShowsItThenOff() async throws {
        try await withReforge(.tracking) { app, fx in
            try await app.element("addonRow.\(Mods.alpha).update")
            #expect(app.find("header.autoUpdate") == nil)
            try await openSettings(app)
            try await app.waitForText("settings.autoUpdateNote", containing: "every 6 hours while it's open")
            try await app.waitForText("settings.backgroundCheckNote", containing: "Nothing is downloaded")

            try await app.press("settings.autoUpdate")
            try await app.waitFor("auto-update saved") { fx.config["autoUpdate"] as? Bool == true }
            try await app.waitFor("both updates installed") { Set(fx.installs.map(\.fileId)) == [1001, 2001] }
            try await app.waitForText("settings.backgroundCheckNote", containing: "saying what it updated")
            try await app.element("header.autoUpdate")
            try await app.waitForText("header.autoUpdate", containing: "Auto-update on")
            try await app.waitForText("addonRow.\(Mods.alpha).autoUpdated", containing: "Auto-updated just now")
            try await app.element("addonRow.\(Mods.bravo).autoUpdated")
            try await app.waitForText("status.message", containing: "Updated 2 addons automatically.")
            #expect(fx.trackedFileIds == [Mods.alpha: 1001, Mods.bravo: 2001])
            let saved = (fx.config["addons"] as? [[String: Any]] ?? []).compactMap { $0["autoUpdatedAt"] as? String }
            #expect(saved.count == 2, "the auto-updated time is saved")

            // With background checks on, the note says they install too.
            try await app.press("settings.backgroundCheck")
            try await app.waitForText("settings.autoUpdateNote", containing: "including during background checks")

            try await app.press("settings.autoUpdate")
            try await app.waitFor("auto-update off") { fx.config["autoUpdate"] == nil }
            try await app.waitGone("header.autoUpdate")
            // Rows it already updated still say so.
            try await app.element("addonRow.\(Mods.alpha).autoUpdated")
        }
    }

    @Test func installsAtLaunchWhenOn() async throws {
        try await withReforge(.tracking, prepare: autoOn) { app, fx in
            try await app.waitForText("status.message", containing: "Updated 2 addons automatically.")
            #expect(Set(fx.installs.map(\.fileId)) == [1001, 2001])
            try await app.element("header.autoUpdate")
            try await app.element("addonRow.\(Mods.alpha).upToDate")
            try await app.waitForText("addonRow.\(Mods.bravo).autoUpdated", containing: "Auto-updated just now")
            #expect(app.find("addonRow.\(Mods.alpha).update") == nil)
            #expect(app.text("header.updateAll")?.contains("Update All (") == false)
        }
    }

    @Test func checkForUpdatesInstallsWhenOn() async throws {
        try await withReforge(.tracking, prepare: autoOn) { app, fx in
            try await app.waitForText("status.message", containing: "automatically")
            let before = fx.installs.count
            try await app.press("header.refresh")
            try await app.waitForText("status.message", containing: "Everything is up to date.")
            #expect(fx.installs.count == before, "nothing new, nothing installed")
        }
    }

    @Test func headerPillOpensSettings() async throws {
        try await withReforge(.tracking, prepare: autoOn) { app, _ in
            try await app.press("header.autoUpdate")
            try await app.element("settings.autoUpdate")
            try await app.waitFor("the Settings window") {
                app.windows.contains { $0.string(kAXTitleAttribute)?.contains("Settings") == true }
            }
        }
    }

    @Test func showsHowLongAgoAndAManualUpdateClearsIt() async throws {
        let threeHoursAgo = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3 * 3600 - 60))
        try await withReforge(.tracking, prepare: { fx in
            try fx.editAddon(Mods.alpha) { $0["autoUpdatedAt"] = threeHoursAgo }
        }) { app, fx in
            try await app.waitForText("addonRow.\(Mods.alpha).autoUpdated", containing: "Auto-updated 3 hours ago")
            #expect(app.find("addonRow.\(Mods.bravo).autoUpdated") == nil, "never auto-updated")
            #expect(app.find("header.autoUpdate") == nil, "auto-update itself is off")

            try await app.press("addonRow.\(Mods.alpha).update")
            try await app.element("addonRow.\(Mods.alpha).upToDate")
            try await app.waitGone("addonRow.\(Mods.alpha).autoUpdated")
            #expect(fx.trackedFileIds[Mods.alpha] == 1001)
        }
    }

    @Test func aFailedAutoUpdateCanBeRetried() async throws {
        try await withReforge(.tracking, edit: { $0["failInstallFileIds"] = [1001] }, prepare: autoOn) { app, fx in
            try await app.waitForText("status.message", containing: "Updated 1 addon automatically. 1 update failed.")
            try await app.element("addonRow.\(Mods.bravo).autoUpdated")
            #expect(app.find("addonRow.\(Mods.alpha).autoUpdated") == nil)
            try await app.press("addonRow.\(Mods.alpha).retry")
            try await app.waitFor("a second attempt") { fx.installs.filter { $0.fileId == 1001 }.count == 2 }
            #expect(fx.trackedFileIds[Mods.alpha] == 1000)
        }
    }
}
