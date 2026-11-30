import Foundation
import Testing
@testable import Reforge

/// `updatesEnv`: Bravo (2) has an update (200 -> 250); Delta (4) too with `withDelta` (400 -> 450).
@Suite("Automatic updates") @MainActor
struct AutoUpdateTests {
    func env(on: Bool = true, withDelta: Bool = false) throws -> TestEnv {
        let env = try updatesEnv(withDelta: withDelta)
        env.store.config?.autoUpdate = on ? true : nil
        return env
    }

    @Test func offByDefaultChecksOnly() async throws {
        let env = try env(on: false)
        let model = env.makeModel()
        #expect(!model.autoUpdates)
        await model.checkForUpdates()
        #expect(env.installer.installs.isEmpty)
        #expect(model.updatable.map(\.id) == [2])
        #expect(model.message == "1 update available.")
    }

    @Test func checkInstallsWhatItFinds() async throws {
        let env = try env(withDelta: true)
        let model = env.makeModel()
        await model.checkForUpdates()
        #expect(env.installer.installs.map(\.fileId) == [250, 450])
        #expect(model.status[2] == .upToDate && model.status[4] == .upToDate)
        #expect(model.updatable.isEmpty)
        #expect(model.message == "Updated 2 addons automatically.")
        #expect(model.lastAutoUpdated.map(\.id) == [2, 4])
        let saved = try #require(env.store.config)
        #expect(saved.addons.map(\.fileId) == [100, 250, 300, 450])
        #expect(saved.addons.map(\.autoUpdatedAt) == [nil, fixedNow, nil, fixedNow])
        #expect(!model.checking)
    }

    @Test func nothingNewInstallsNothing() async throws {
        let env = try env()
        env.store.config?.addons[1].fileId = 250
        let model = env.makeModel()
        await model.checkForUpdates()
        #expect(env.installer.installs.isEmpty)
        #expect(model.message == "Everything is up to date.")
        #expect(model.lastAutoUpdated.isEmpty)
    }

    @Test func aFailedUpdateIsReportedAndNotMarked() async throws {
        let env = try env(withDelta: true)
        env.installer.failing = [450]
        let model = env.makeModel()
        await model.checkForUpdates()
        #expect(model.status[4] == .failed("disk on fire"))
        #expect(model.message == "Updated 1 addon automatically. 1 update failed.")
        #expect(model.config.addons.first { $0.id == 4 }?.autoUpdatedAt == nil)
        #expect(model.lastAutoUpdated.map(\.id) == [2])

        let all = try self.env(withDelta: true)
        all.installer.failing = [250, 450]
        let m2 = all.makeModel()
        await m2.checkForUpdates()
        #expect(m2.message == "2 updates failed.")
    }

    @Test func aManualUpdateClearsTheAutoUpdatedMark() async throws {
        let env = try env(on: false)
        env.store.config?.addons[1].autoUpdatedAt = fixedNow.addingTimeInterval(-3600)
        let model = env.makeModel()
        await model.checkForUpdates()
        await model.update(try #require(model.updatable.first))
        #expect(env.store.config?.addons[1].autoUpdatedAt == nil)
        #expect(model.message == "Updated Bravo to Bravo 2.5.")
    }

    @Test func turningItOnInstallsWhatsWaitingAndOffStops() async throws {
        let env = try env(on: false)
        let model = env.makeModel()
        await model.checkForUpdates()
        #expect(env.installer.installs.isEmpty)

        await model.setAutoUpdate(true)
        #expect(env.store.config?.autoUpdate == true)
        #expect(env.installer.installs.map(\.fileId) == [250])
        #expect(env.store.config?.addons[1].autoUpdatedAt == fixedNow)

        await model.setAutoUpdate(false)
        #expect(env.store.config?.autoUpdate == nil)
        #expect(!model.autoUpdates)
    }

    @Test func checkIntervalFollowsTheBackgroundSetting() async throws {
        let model = try env().makeModel()
        #expect(model.autoCheckHours == BackgroundCheck.defaultHours)
        model.config.backgroundCheckHours = 3
        #expect(model.autoCheckHours == 3)
        model.config.autoUpdate = nil
        #expect(model.autoCheckHours == nil)
    }

    @Test func howOftenIsKeptWhileBackgroundChecksAreOff() async throws {
        let env = try env()
        let model = env.makeModel()
        await model.setCheckInterval(12)
        #expect(model.autoCheckHours == 12)
        #expect(env.scheduler.calls.isEmpty, "background checks stay off")
        #expect(env.store.config?.checkHours == 12)
        #expect(env.store.config?.backgroundCheckHours == nil)

        // Turning background checks on (as the switch does) uses the interval already picked.
        await model.setBackgroundChecks(hours: model.checkInterval)
        #expect(env.scheduler.calls == [12])
        // With them on, changing it reschedules them, and the open app follows.
        await model.setCheckInterval(24)
        #expect(env.scheduler.calls == [12, 24])
        #expect(env.store.config?.backgroundCheckHours == 24)
        #expect(model.autoCheckHours == 24)
        // Turned off again, the interval is remembered.
        await model.setBackgroundChecks(hours: nil)
        #expect(model.checkInterval == 24)
        #expect(model.autoCheckHours == 24)
    }

    @Test func keepsCheckingWhileOpen() async throws {
        let env = try env()
        env.store.config?.backgroundCheckHours = 3
        var waits: [Duration] = []
        // Two waits go by, then the app closes (the task is cancelled).
        let model = env.makeModel(sleep: { d in
            waits.append(d)
            if waits.count > 2 { throw CancellationError() }
        })
        await model.keepUpToDateWhileOpen()
        #expect(waits == [.seconds(3 * 3600), .seconds(3 * 3600), .seconds(3 * 3600)])
        #expect(env.installer.installs.map(\.fileId) == [250], "the first check installed Bravo; the second found nothing new")
        #expect(env.api.calls.filter { $0.hasPrefix("mods") }.count == 2)
    }

    @Test func stopsWhenTurnedOffWhileWaiting() async throws {
        let env = try env()
        var model: Model!
        model = env.makeModel(sleep: { _ in model.config.autoUpdate = nil })
        await model.keepUpToDateWhileOpen()
        #expect(env.api.calls.isEmpty)
    }

    @Test func doesNothingWhenOff() async throws {
        let env = try env(on: false)
        var slept = false
        let model = env.makeModel(sleep: { _ in slept = true })
        await model.keepUpToDateWhileOpen()
        #expect(!slept)
    }

    @Test func rowLabel() {
        let en = Locale(identifier: "en_US")
        #expect(AutoUpdateLabel.text(since: fixedNow, now: fixedNow, locale: en) == "Auto-updated just now")
        #expect(AutoUpdateLabel.text(since: fixedNow, now: fixedNow.addingTimeInterval(59), locale: en) == "Auto-updated just now")
        #expect(AutoUpdateLabel.text(since: fixedNow, now: fixedNow.addingTimeInterval(5 * 60), locale: en) == "Auto-updated 5 minutes ago")
        #expect(AutoUpdateLabel.text(since: fixedNow, now: fixedNow.addingTimeInterval(3 * 3600), locale: en) == "Auto-updated 3 hours ago")
        #expect(AutoUpdateLabel.text(since: fixedNow, now: fixedNow.addingTimeInterval(2 * 86400), locale: en) == "Auto-updated 2 days ago")
    }

    @Test func oldConfigsDecodeWithItOff() throws {
        let json = #"{"addonsPath":"/x","gameVersionTypeId":517,"allowPrerelease":false,"addons":[{"id":1,"name":"A","fileId":1,"version":"1","folders":["A"]}]}"#
        let config = try Store.decoder.decode(Config.self, from: Data(json.utf8))
        #expect(config.autoUpdate == nil)
        #expect(config.addons[0].autoUpdatedAt == nil)
    }
}

@Suite("Automatic updates in background checks") @MainActor
struct AutoUpdateBackgroundTests {
    func run(_ env: TestEnv) async -> BackgroundCheck.Outcome {
        await BackgroundCheck.run(model: env.makeModel(), stateFile: env.dir.appendingPathComponent("state.json"),
                                  notifier: env.notifier, appIsOpen: false)
    }

    func env() throws -> TestEnv {
        let env = try BackgroundCheckTests.env()
        env.store.config?.autoUpdate = true
        return env
    }

    @Test func installsAndSaysWhatItUpdated() async throws {
        let env = try env()
        #expect(await run(env) == .autoUpdated("Reforge updated Alpha."))
        #expect(env.installer.installs.map(\.fileId) == [1001])
        #expect(env.notifier.posts.map(\.title) == ["Addons updated"])
        #expect(env.store.config?.addons[0].autoUpdatedAt == fixedNow)
        // Nothing left to do on the next run.
        #expect(await run(env) == .nothingNew)
        #expect(env.notifier.posts.count == 1)
    }

    @Test func aFailureIsReportedOnce() async throws {
        let env = try env()
        env.installer.failing = [1001]
        #expect(await run(env) == .autoUpdated("Alpha couldn't be updated."))
        #expect(env.notifier.posts.map(\.title) == ["Addon updates failed"])
        // It's retried next time, but the same failure isn't announced again.
        #expect(await run(env) == .nothingNew)
        #expect(env.installer.installs.map(\.fileId) == [1001, 1001])
        #expect(env.notifier.posts.count == 1)
    }

    @Test func updatedAndFailedTogether() async throws {
        let env = try env()
        env.api.add(cfMod(102, "Bravo", files: [(2001, 1, retail)]), cfFile(2001, mod: 102, "Bravo 2.1"))
        env.installer.failing = [2001]
        #expect(await run(env) == .autoUpdated("Reforge updated Alpha. Bravo couldn't be updated."))
    }

    @Test func updatedMessages() {
        #expect(BackgroundCheck.updatedMessage(for: ["A", "B", "C", "D"]) == "Reforge updated A, B and 2 more.")
        #expect(BackgroundCheck.updatedMessage(for: ["A", "B"]) == "Reforge updated A and B.")
    }
}
