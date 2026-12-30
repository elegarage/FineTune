// FineTune/Audio/Engine/MusicPlaybackController.swift
import AppKit
import os

/// Controls playback of a media app when its output device disappears.
@MainActor
protocol MediaPlaybackControlling: AnyObject {
    /// Bundle identifier of the controlled app.
    var bundleID: String { get }
    /// When playback last went from playing to paused, or `nil` if it has resumed since.
    var lastPauseDate: Date? { get }
    /// Called when playback goes from playing to paused, whatever the cause.
    var onPause: (() -> Void)? { get set }
    func pause()
    func resume()
}

/// Controls Apple Music with Apple Events and follows its state through the notification it broadcasts.
@MainActor
final class MusicPlaybackController: MediaPlaybackControlling {
    let bundleID = "com.apple.Music"
    private(set) var lastPauseDate: Date?
    var onPause: (() -> Void)?

    private var isPaused = false
    private var observer: (any NSObjectProtocol)?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "MusicPlaybackController")
    /// The first event blocks its thread until the user answers the Automation prompt, so never send from main.
    private let eventQueue = DispatchQueue(label: "FineTune.MusicPlaybackController", qos: .userInitiated)

    /// Starts observing Music's playback state.
    func start() {
        guard observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let state = notification.userInfo?["Player State"] as? String
            MainActor.assumeIsolated {
                self?.handlePlayerState(state, at: Date())
            }
        }
    }

    /// Music repeats "Paused" when metadata changes: only the first one dates the pause.
    func handlePlayerState(_ state: String?, at date: Date) {
        switch state {
        case "Playing":
            isPaused = false
            lastPauseDate = nil
        case "Paused":
            guard !isPaused else { return }
            isPaused = true
            lastPauseDate = date
            onPause?()
        case "Stopped":
            isPaused = true
            lastPauseDate = nil
        default:
            break
        }
    }

    func pause() {
        send("Paus", name: "pause")
    }

    func resume() {
        send("Play", name: "play")
    }

    /// Sends a command of Music's 'hook' suite. Targets the running process, so it never launches Music.
    private func send(_ eventID: String, name: String) {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier else { return }
        let eventClass = Self.fourCharCode("hook")
        let eventCode = Self.fourCharCode(eventID)
        eventQueue.async { [logger] in
            let event = NSAppleEventDescriptor(
                eventClass: eventClass,
                eventID: eventCode,
                targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            do {
                _ = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 5)
                logger.notice("Sent \(name, privacy: .public) to Music")
            } catch {
                logger.error("Failed to send \(name, privacy: .public) to Music: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func fourCharCode(_ code: String) -> FourCharCode {
        code.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }
}
