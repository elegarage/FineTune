// FineTune/Audio/Monitors/HeadsetPauseMonitor.swift
import Foundation
import os

/// Reports which Bluetooth device sent a pause command.
@MainActor
protocol HeadsetPauseMonitoring: AnyObject {
    /// Called with the CoreAudio output UID of the device that sent the command.
    var onPauseCommand: ((_ deviceUID: String) -> Void)? { get set }
    func start()
    func stop()
}

/// Reads pause commands live from the system log: no public API tells which device sent one.
/// Needs an admin account. Without it, or if Apple changes the message, nothing is reported
/// and playback resumes only once the headphones have disconnected.
@MainActor
final class HeadsetPauseMonitor: HeadsetPauseMonitoring {
    var onPauseCommand: ((_ deviceUID: String) -> Void)?

    private let predicate: String
    private var process: Process?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "HeadsetPauseMonitor")

    nonisolated static let bluetoothPredicate = """
        process == "bluetoothd" AND category == "Server.Remote" AND eventMessage BEGINSWITH "Received AVRCP Pause command"
        """

    /// - Parameter predicate: Log filter, replaceable to check the live reading without a headset.
    init(predicate: String = HeadsetPauseMonitor.bluetoothPredicate) {
        self.predicate = predicate
    }

    func start() {
        guard process == nil else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "compact", "--predicate", predicate]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let uids = Self.deviceUIDs(in: String(decoding: data, as: UTF8.self))
            guard !uids.isEmpty else { return }
            Task { @MainActor in
                uids.forEach { self?.onPauseCommand?($0) }
            }
        }
        process.terminationHandler = { [weak self] ended in
            let pid = ended.processIdentifier
            Task { @MainActor in
                guard let self, self.process?.processIdentifier == pid else { return }
                self.process = nil
                self.logger.warning("Log stream ended unexpectedly")
            }
        }
        do {
            try process.run()
            self.process = process
            logger.notice("Listening for headset pause commands")
        } catch {
            logger.error("Failed to start log stream: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        guard let process else { return }
        self.process = nil
        process.terminate()
        logger.notice("Stopped listening for headset pause commands")
    }

    /// "... from device BC:87:FA:45:FE:29" → "BC-87-FA-45-FE-29:output"
    nonisolated static func deviceUIDs(in text: String) -> [String] {
        text.matches(of: /AVRCP Pause command from device ((?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2})/).map {
            $0.1.uppercased().replacingOccurrences(of: ":", with: "-") + ":output"
        }
    }
}
