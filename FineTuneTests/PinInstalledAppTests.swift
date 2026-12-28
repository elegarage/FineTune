// FineTuneTests/PinInstalledAppTests.swift
// Pinning apps that aren't running: disk scan, persistence, and hand-over to the
// live app once it plays audio. Uses temp directories — no real settings affected.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

// MARK: - Catalog

@Suite("InstalledAppCatalog — finding apps on disk")
@MainActor
struct InstalledAppCatalogTests {

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func makeApp(_ path: String, bundleID: String?, in directory: URL) throws -> URL {
        let app = directory.appendingPathComponent(path)
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundlePackageType": "APPL"]
        info["CFBundleIdentifier"] = bundleID
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    @Test("Finds apps at the top level and one folder down, sorted by name")
    func scansSubfolders() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeApp("Zeta.app", bundleID: "com.test.zeta", in: dir)
        try makeApp("Tools/alpha.app", bundleID: "com.test.alpha", in: dir)

        let apps = InstalledAppCatalog.scan(directories: [dir], excluding: nil)

        #expect(apps.map(\.bundleID) == ["com.test.alpha", "com.test.zeta"])
        #expect(apps.map(\.name) == ["alpha", "Zeta"])
    }

    @Test("Skips FineTune itself, duplicates, missing folders and apps without an identifier")
    func filtersUnusableEntries() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeApp("Self.app", bundleID: "com.test.self", in: dir)
        try makeApp("Kept.app", bundleID: "com.test.kept", in: dir)
        try makeApp("Old/Kept copy.app", bundleID: "com.test.kept", in: dir)
        try makeApp("Broken.app", bundleID: nil, in: dir)

        let apps = InstalledAppCatalog.scan(
            directories: [dir, dir.appendingPathComponent("missing")],
            excluding: "com.test.self"
        )

        #expect(apps.map(\.bundleID) == ["com.test.kept"])
    }

    @Test("Only .app bundles are accepted")
    func rejectsNonApps() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let other = try makeApp("Thing.bundle", bundleID: "com.test.thing", in: dir)
        #expect(InstalledApp(url: other) == nil)
    }

    @Test("Search ignores case, accents and surrounding spaces")
    func search() {
        let url = URL(fileURLWithPath: "/")
        let apps = [
            InstalledApp(bundleID: "a", name: "Échecs", url: url),
            InstalledApp(bundleID: "b", name: "Spotify", url: url),
        ]
        #expect(InstalledAppCatalog.matching(" echecs ", in: apps).map(\.bundleID) == ["a"])
        #expect(InstalledAppCatalog.matching("SPOT", in: apps).map(\.bundleID) == ["b"])
        #expect(InstalledAppCatalog.matching("  ", in: apps) == apps)
        #expect(InstalledAppCatalog.matching("vlc", in: apps).isEmpty)
    }
}

// MARK: - Pinning

@Suite("AudioEngine — pinning an app that isn't running")
@MainActor
struct PinInstalledAppTests {

    private let installed = InstalledApp(
        bundleID: "com.test.pinned",
        name: "Pinned",
        url: URL(fileURLWithPath: "/Applications/Pinned.app")
    )
    private let running = AudioApp(
        id: 4242,
        processObjectIDs: [],
        name: "Pinned",
        icon: NSImage(),
        bundleID: "com.test.pinned"
    )

    @MainActor
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings: SettingsManager
        let processMonitor = StubProcessMonitor()
        private(set) var engine: AudioEngine!
        private(set) var taps: [RecordingProcessTapController] = []

        init() {
            settings = SettingsManager(directory: directory)
            let devices = MockAudioDeviceMonitor()
            for (id, uid) in [(AudioDeviceID(1), "uid-default"), (AudioDeviceID(2), "uid-other")] {
                devices.addOutputDevice(AudioDevice(id: id, uid: uid, name: uid, icon: nil, supportsAutoEQ: false))
            }
            let permission = AudioRecordingPermission()
            permission.status = .authorized
            engine = AudioEngine(
                permission: permission,
                settingsManager: settings,
                autoEQProfileManager: AutoEQProfileManager(),
                deviceProvider: devices,
                processMonitor: processMonitor,
                deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: devices),
                tapFactory: { [weak self] app, uids, _ in
                    let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
                    self?.taps.append(tap)
                    return tap
                },
                startMonitorsAutomatically: false
            )
        }

        func startPlaying(_ app: AudioApp) {
            processMonitor.activeApps = [app]
            engine.applyPersistedSettings()
        }
    }

    @Test("Pinned app is listed as inactive, then unpinning removes it")
    func pinAndUnpin() {
        let fix = Fixture()
        fix.engine.pinApp(installed)

        #expect(fix.engine.displayableApps.map(\.id) == ["com.test.pinned"])
        #expect(fix.engine.displayableApps.first?.isPinnedInactive == true)
        #expect(fix.engine.displayableApps.first?.displayName == "Pinned")

        fix.engine.unpinApp(installed.persistenceIdentifier)
        #expect(fix.engine.displayableApps.isEmpty)
    }

    @Test("Becoming active replaces the inactive row instead of duplicating it")
    func noDuplicateWhenActive() {
        let fix = Fixture()
        fix.engine.pinApp(installed)
        fix.startPlaying(running)

        #expect(fix.engine.displayableApps.map(\.id) == ["com.test.pinned"])
        #expect(fix.engine.displayableApps.first?.isActive == true)
        #expect(fix.engine.isPinned(running))

        fix.processMonitor.activeApps = []
        #expect(fix.engine.displayableApps.map(\.isPinnedInactive) == [true])
    }

    @Test("Volume, mute and output set beforehand apply when the app plays")
    func settingsApplyOnFirstPlay() throws {
        let fix = Fixture()
        fix.engine.pinApp(installed)
        let id = installed.persistenceIdentifier
        fix.engine.setVolumeForInactive(identifier: id, to: 0.3)
        fix.engine.setMuteForInactive(identifier: id, to: true)
        fix.engine.setDeviceRoutingForInactive(identifier: id, deviceUID: "uid-other")

        fix.startPlaying(running)

        let tap = try #require(fix.taps.first)
        #expect(tap.currentDeviceUIDs == ["uid-other"])
        #expect(tap.volume == 0.3)
        #expect(tap.isMuted)
        #expect(fix.engine.getVolume(for: running) == 0.3)
    }

    @Test("Untouched volume shows the new-app default the app will start at")
    func untouchedVolumeMatchesStartVolume() {
        let fix = Fixture()
        var appSettings = fix.settings.appSettings
        appSettings.defaultNewAppVolume = 0.5
        fix.settings.updateAppSettings(appSettings)
        fix.engine.pinApp(installed)

        #expect(fix.engine.getVolumeForInactive(identifier: installed.persistenceIdentifier) == 0.5)
        fix.startPlaying(running)
        #expect(fix.engine.getVolume(for: running) == 0.5)
    }

    @Test("Pinning an ignored app stops ignoring it")
    func pinningClearsIgnore() {
        let fix = Fixture()
        fix.engine.ignoreApp(running)
        fix.engine.pinApp(installed)

        #expect(!fix.engine.isIgnored(identifier: installed.persistenceIdentifier))
        #expect(fix.engine.isPinned(identifier: installed.persistenceIdentifier))
    }

    @Test("Pin and its settings survive a relaunch")
    func survivesRelaunch() {
        let fix = Fixture()
        fix.engine.pinApp(installed)
        fix.engine.setVolumeForInactive(identifier: installed.persistenceIdentifier, to: 0.4)
        fix.settings.flushSync()

        let reloaded = SettingsManager(directory: fix.directory)
        #expect(reloaded.getPinnedAppInfo().map(\.displayName) == ["Pinned"])
        #expect(reloaded.getVolume(for: installed.persistenceIdentifier) == 0.4)
    }
}
