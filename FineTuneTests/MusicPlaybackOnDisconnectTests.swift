// FineTuneTests/MusicPlaybackOnDisconnectTests.swift
//
// Verifies Music keeps playing while a Bluetooth output remains, and pauses
// when it loses the last one.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@MainActor
private final class MockPlaybackController: MediaPlaybackControlling {
    enum Command: Equatable { case pause, resume }

    let bundleID = "com.apple.Music"
    var lastPauseDate: Date?
    var onPause: (() -> Void)?
    private(set) var commands: [Command] = []

    func pause() { commands.append(.pause) }
    func resume() { commands.append(.resume) }
}

@MainActor
private final class MockHeadsetPauseMonitor: HeadsetPauseMonitoring {
    var onPauseCommand: ((_ deviceUID: String) -> Void)?
    private(set) var isRunning = false
    func start() { isRunning = true }
    func stop() { isRunning = false }
}

@MainActor
private struct Fixture {
    static let home = AudioDevice(id: 9001, uid: "home", name: "Home", icon: nil, supportsAutoEQ: false)
    static let bose = AudioDevice(id: 9002, uid: "bose", name: "Bose", icon: nil, supportsAutoEQ: false)
    static let mac = AudioDevice(id: 9003, uid: "mac", name: "MacBook", icon: nil, supportsAutoEQ: false)

    let playback = MockPlaybackController()
    let headset = MockHeadsetPauseMonitor()
    let devices = MockAudioDeviceMonitor()
    let volume: MockDeviceVolumeProviding
    let engine: AudioEngine

    /// Music follows the system default (`defaultDevice`) unless `multi` lists explicit outputs.
    init(connected: [AudioDevice], defaultDevice: AudioDevice, multi: [AudioDevice] = [], hasTap: Bool = true) {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        settings.appSettings.showDeviceDisconnectAlerts = false
        settings.setDevicePriorityOrder(["home", "bose", "mac"])
        connected.forEach(devices.addOutputDevice)
        volume = MockDeviceVolumeProviding(deviceMonitor: devices)
        volume.defaultDeviceUID = defaultDevice.uid
        volume.defaultDeviceID = defaultDevice.id

        let app = AudioApp(id: 54321, processObjectIDs: [], name: "Music", icon: NSImage(), bundleID: "com.apple.Music")
        if !multi.isEmpty {
            settings.setDeviceSelectionMode(for: app.persistenceIdentifier, to: .multi)
            settings.setSelectedDeviceUIDs(for: app.persistenceIdentifier, to: Set(multi.map(\.uid)))
        }
        let processes = StubProcessMonitor()
        processes.activeApps = hasTap ? [app] : []
        let permission = AudioRecordingPermission()
        permission.status = .authorized

        engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: devices,
            processMonitor: processes,
            deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in RecordingProcessTapController(app: app, deviceUIDs: uids) },
            isAlive: { _ in true },
            isBluetooth: { $0 == Self.home.id || $0 == Self.bose.id },
            playbackController: playback,
            headsetPauseMonitor: headset,
            startMonitorsAutomatically: false
        )
        engine.applyPersistedSettings()
        volume.onDefaultDeviceChanged?(defaultDevice.uid)
    }

    /// macOS picks another default before the device list reports the disconnect.
    func changeDefault(to device: AudioDevice) {
        volume.defaultDeviceUID = device.uid
        volume.onDefaultDeviceChanged?(device.uid)
    }

    func disconnect(_ device: AudioDevice) {
        devices.outputDevices.removeAll { $0.uid == device.uid }
        engine.handleDeviceDisconnected(device.uid, name: device.name)
    }

    /// The tap switches in a Task: wait for it before the next step.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

@Suite("Music playback when an output disconnects")
@MainActor
struct MusicPlaybackOnDisconnectTests {
    @Test("Home alone disconnects: pause")
    func homeAlone() {
        let fix = Fixture(connected: [Fixture.home, Fixture.mac], defaultDevice: Fixture.home)
        fix.disconnect(Fixture.home)
        #expect(fix.playback.commands == [.pause])
    }

    @Test("Home alone, macOS changed the default first: pause")
    func homeAloneAfterDefaultChange() async throws {
        let fix = Fixture(connected: [Fixture.home, Fixture.mac], defaultDevice: Fixture.home)
        fix.changeDefault(to: Fixture.mac)
        try await fix.settle()
        fix.disconnect(Fixture.home)
        #expect(fix.playback.commands == [.pause])
    }

    @Test("Bose alone disconnects after its own pause: never resumes on the Mac")
    func boseAlone() {
        let fix = Fixture(connected: [Fixture.bose, Fixture.mac], defaultDevice: Fixture.bose)
        fix.playback.lastPauseDate = Date().addingTimeInterval(-3)
        fix.disconnect(Fixture.bose)
        #expect(!fix.playback.commands.contains(.resume))
    }

    @Test("Music on Home, Bose sends pause then disconnects: resume")
    func boseLeavesWhileHomePlays() {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        fix.playback.lastPauseDate = Date().addingTimeInterval(-3)
        fix.disconnect(Fixture.bose)
        #expect(fix.playback.commands == [.resume])
    }

    @Test("Music paused by the user well before Bose disconnects: stays paused")
    func olderPauseIsRespected() {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        fix.playback.lastPauseDate = Date().addingTimeInterval(-10)
        fix.disconnect(Fixture.bose)
        #expect(fix.playback.commands.isEmpty)
    }

    @Test("Home disconnects while Bose remains: keeps playing", arguments: [false, true])
    func homeLeavesWhileBoseRemains(defaultChangedFirst: Bool) async throws {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        if defaultChangedFirst {
            fix.changeDefault(to: Fixture.mac)
        }
        fix.disconnect(Fixture.home)
        try await fix.settle()
        #expect(fix.playback.commands.isEmpty)

        // Music must really be on Bose now: losing it is losing the last output.
        fix.volume.defaultDeviceUID = "bose"
        fix.disconnect(Fixture.bose)
        #expect(fix.playback.commands == [.pause])
    }

    @Test("Music on both: pauses only when the second one disconnects")
    func multiOutput() async throws {
        let fix = Fixture(
            connected: [Fixture.home, Fixture.bose, Fixture.mac],
            defaultDevice: Fixture.mac,
            multi: [Fixture.home, Fixture.bose]
        )
        fix.playback.lastPauseDate = Date().addingTimeInterval(-3)
        fix.disconnect(Fixture.bose)
        #expect(fix.playback.commands == [.resume])
        fix.playback.lastPauseDate = nil
        try await fix.settle()
        fix.disconnect(Fixture.home)
        #expect(fix.playback.commands == [.resume, .pause])
    }

    @Test("Music on the Mac speakers is left alone when Bose disconnects")
    func musicOnMac() {
        let fix = Fixture(connected: [Fixture.bose, Fixture.mac], defaultDevice: Fixture.mac)
        fix.playback.lastPauseDate = Date().addingTimeInterval(-3)
        fix.disconnect(Fixture.bose)
        #expect(fix.playback.commands.isEmpty)
    }

    @Test("Music without a tap (after a long pause) follows the same rules", arguments: [false, true])
    func withoutTap(defaultChangedFirst: Bool) {
        let alone = Fixture(connected: [Fixture.home, Fixture.mac], defaultDevice: Fixture.home, hasTap: false)
        if defaultChangedFirst { alone.changeDefault(to: Fixture.mac) }
        alone.disconnect(Fixture.home)
        #expect(alone.playback.commands == [.pause])

        let both = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home, hasTap: false)
        both.playback.lastPauseDate = Date().addingTimeInterval(-3)
        both.disconnect(Fixture.bose)
        #expect(both.playback.commands == [.resume])
    }

    @Test("Music pauses by itself after Home disconnects while Bose remains: resume")
    func selfPauseIsUndone() {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        fix.disconnect(Fixture.home)
        #expect(fix.playback.commands.isEmpty)
        fix.playback.onPause?()
        #expect(fix.playback.commands == [.resume])
    }

    @Test("Losing both outputs in a row stays paused")
    func bothLostInARow() async throws {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        fix.disconnect(Fixture.home)
        try await fix.settle()
        fix.changeDefault(to: Fixture.bose)
        fix.disconnect(Fixture.bose)
        fix.playback.onPause?()
        #expect(fix.playback.commands == [.pause])
    }

    @Test("A pause without any disconnect is respected")
    func plainPause() {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        fix.playback.onPause?()
        #expect(fix.playback.commands.isEmpty)
    }

    @Test("Bose sends pause while Music plays on Home: resumes at once, once", arguments: [false, true])
    func headsetPauseElsewhere(musicPausedFirst: Bool) {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        if musicPausedFirst {
            fix.playback.lastPauseDate = Date()
            fix.playback.onPause?()
            fix.headset.onPauseCommand?("bose")
        } else {
            fix.headset.onPauseCommand?("bose")
            fix.playback.lastPauseDate = Date()
            fix.playback.onPause?()
        }
        #expect(fix.playback.commands == [.resume])

        // Music plays again: the disconnect 3 s later has nothing left to do.
        fix.playback.lastPauseDate = nil
        fix.disconnect(Fixture.bose)
        #expect(fix.playback.commands == [.resume])
    }

    @Test("Bose sends pause while Music plays on it: respected")
    func headsetPauseOnItself() {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.bose)
        fix.headset.onPauseCommand?("bose")
        fix.playback.lastPauseDate = Date()
        fix.playback.onPause?()
        #expect(fix.playback.commands.isEmpty)
    }

    @Test("Music already paused by the user: Bose switching off does not restart it")
    func headsetPauseWhenAlreadyPaused() {
        let fix = Fixture(connected: [Fixture.home, Fixture.bose, Fixture.mac], defaultDevice: Fixture.home)
        fix.playback.lastPauseDate = Date().addingTimeInterval(-10)
        fix.headset.onPauseCommand?("bose")
        #expect(fix.playback.commands.isEmpty)
    }

    @Test("Listens to headsets only while two Bluetooth outputs are connected")
    func headsetMonitoringLifecycle() {
        let fix = Fixture(connected: [Fixture.home, Fixture.mac], defaultDevice: Fixture.home)
        #expect(!fix.headset.isRunning)
        fix.devices.addOutputDevice(Fixture.bose)
        fix.engine.handleDeviceConnected("bose", name: "Bose")
        #expect(fix.headset.isRunning)
        fix.disconnect(Fixture.bose)
        #expect(!fix.headset.isRunning)
    }

    @Test("Device UID is read from the system log message")
    func logParsing() {
        let line = "2026-12-30 17:17:30.060 Df bluetoothd[408:170b] [com.apple.bluetooth:Server.Remote] Received AVRCP Pause command from device BC:87:FA:45:FE:29\n"
        #expect(HeadsetPauseMonitor.deviceUIDs(in: line) == ["BC-87-FA-45-FE-29:output"])
        #expect(HeadsetPauseMonitor.deviceUIDs(in: "Filtering the log data using ...").isEmpty)
    }

    @Test("Repeated Paused notifications keep the first date, Playing clears it")
    func pauseDateTracking() {
        let controller = MusicPlaybackController()
        let first = Date(timeIntervalSince1970: 100)
        controller.handlePlayerState("Playing", at: first)
        controller.handlePlayerState("Paused", at: first)
        controller.handlePlayerState("Paused", at: first.addingTimeInterval(8))
        #expect(controller.lastPauseDate == first)
        controller.handlePlayerState("Playing", at: first.addingTimeInterval(9))
        #expect(controller.lastPauseDate == nil)
    }
}
