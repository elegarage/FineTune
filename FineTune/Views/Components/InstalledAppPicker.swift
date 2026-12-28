// FineTune/Views/Components/InstalledAppPicker.swift
import SwiftUI
import AppKit

/// Popover content for pinning any installed app, running or not. Clicking a row
/// toggles its pin and the popover stays open so several apps can be added in a row.
struct InstalledAppPicker: View {
    let isPinned: (InstalledApp) -> Bool
    let onTogglePin: (InstalledApp) -> Void
    let onChooseFromFinder: () -> Void

    /// Nil while the scan is running.
    @State private var apps: [InstalledApp]?
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            searchField

            ScrollView {
                results
            }
            .frame(height: 280)
            .scrollIndicators(.never)

            Button("Choose from Finder…", action: onChooseFromFinder)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
        }
        .padding(DesignTokens.Spacing.md)
        .frame(width: 260)
        .task {
            // Reading ~100 bundles from disk would stall the popover animation.
            apps = await Task.detached(priority: .userInitiated) {
                InstalledAppCatalog.scan()
            }.value
        }
    }

    @ViewBuilder
    private var results: some View {
        if let apps {
            let hits = InstalledAppCatalog.matching(query, in: apps)
            if hits.isEmpty {
                Text("No matching apps")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, DesignTokens.Spacing.md)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(hits) { app in
                        InstalledAppCell(
                            app: app,
                            isPinned: isPinned(app),
                            onToggle: { onTogglePin(app) }
                        )
                    }
                }
            }
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, DesignTokens.Spacing.md)
        }
    }

    private var searchField: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            TextField("Search apps", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(DesignTokens.Colors.recessedBackground)
        )
    }
}

// MARK: - App Cell

private struct InstalledAppCell: View {
    let app: InstalledApp
    let isPinned: Bool
    let onToggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 20, height: 20)
                Text(app.name)
                    .font(DesignTokens.Typography.rowName)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.Colors.accentPrimary)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isHovered ? DesignTokens.Colors.hoverSurface : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isPinned ? "Unpin \(app.name)" : "Pin \(app.name)")
        .accessibilityLabel(app.name)
        .accessibilityAddTraits(isPinned ? .isSelected : [])
    }
}

// MARK: - Previews

#Preview("InstalledAppPicker") {
    ComponentPreviewContainer {
        InstalledAppPicker(
            isPinned: { $0.bundleID == "com.apple.Music" },
            onTogglePin: { _ in },
            onChooseFromFinder: {}
        )
    }
}
