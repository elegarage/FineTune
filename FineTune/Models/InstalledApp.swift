// FineTune/Models/InstalledApp.swift
import Foundation

/// An application bundle found on disk, whether or not it is running.
nonisolated struct InstalledApp: Identifiable, Hashable, Sendable {
    let bundleID: String
    let name: String
    let url: URL

    var id: String { bundleID }

    /// Same key an `AudioApp` with this bundle ID uses, so settings saved before the
    /// first launch are picked up once the app plays audio.
    var persistenceIdentifier: String { bundleID }

    init(bundleID: String, name: String, url: URL) {
        self.bundleID = bundleID
        self.name = name
        self.url = url
    }

    /// Reads an `.app` bundle. Returns nil when it has no bundle identifier.
    init?(url: URL) {
        guard url.pathExtension == "app" else { return nil }
        // iPhone/iPad apps keep their real bundle behind a "WrappedBundle" link.
        let wrapped = url.appendingPathComponent("WrappedBundle").resolvingSymlinksInPath()
        guard let bundleID = Bundle(url: url)?.bundleIdentifier ?? Bundle(url: wrapped)?.bundleIdentifier,
              !bundleID.isEmpty else { return nil }

        // displayName keeps the extension when Finder is set to show all extensions.
        var name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name.removeLast(4) }
        self.init(bundleID: bundleID, name: name, url: url)
    }
}

/// Finds and filters the applications installed on this Mac.
nonisolated enum InstalledAppCatalog {
    /// Safari lives in a system cryptex; `/Applications/Safari.app` is only a hidden link to it.
    static let defaultDirectories: [URL] = [
        URL(fileURLWithPath: "/Applications"),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        URL(fileURLWithPath: "/System/Applications"),
        URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications"),
    ]

    /// Lists apps in `directories` and their direct subfolders (e.g. Utilities), sorted by name.
    /// When several copies share a bundle ID, the first one found wins.
    static func scan(
        directories: [URL] = defaultDirectories,
        excluding excludedBundleID: String? = Bundle.main.bundleIdentifier
    ) -> [InstalledApp] {
        var seen: Set<String> = []
        if let excludedBundleID { seen.insert(excludedBundleID) }

        return directories
            .flatMap { appURLs(in: $0, depth: 1) }
            .compactMap(InstalledApp.init(url:))
            .filter { seen.insert($0.bundleID).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Apps whose name contains `query`, ignoring case and accents. An empty query matches all.
    static func matching(_ query: String, in apps: [InstalledApp]) -> [InstalledApp] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return apps }
        return apps.filter { $0.name.localizedStandardContains(trimmed) }
    }

    private static func appURLs(in directory: URL, depth: Int) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        return contents.flatMap { url -> [URL] in
            if url.pathExtension == "app" { return [url] }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            return isDirectory && depth > 0 ? appURLs(in: url, depth: depth - 1) : []
        }
    }
}
