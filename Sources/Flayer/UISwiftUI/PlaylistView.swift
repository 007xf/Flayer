import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Playlist sidebar
//
// Mirrors the classic playlist window: current-item highlight, add files/folder,
// remove/clear, drag reorder, sort, shuffle, search filter, m3u/pls/asx/wpl
// import/export and Finder drag-and-drop. Backed by PlaylistStore.

struct PlaylistView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.playerTheme) private var theme
    @ObservedObject var playlist: PlaylistStore
    @ObservedObject var settingsStore: SettingsStore

    @State private var searchText = ""
    @State private var selection = Set<UUID>()
    @State private var dropTargeted = false
    @State private var sortAscending = true

    var body: some View {
        VStack(spacing: 0) {
            header
            searchBar
            list
            footer
        }
        .background(theme.colors.playlistBackgroundC)
        .overlay(alignment: .leading) {
            Rectangle().fill(theme.colors.playlistBorderC).frame(width: 1)
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTargeted) { providers in
            FileDropLoader.loadURLs(providers) { urls in
                Task { @MainActor in
                    if !playlist.handleDrop(urls) {
                        playlist.add(contentsOf: urls.map { MediaSource(url: $0) })
                    }
                }
            }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(theme.colors.accentC, lineWidth: 2)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text(L("playlist.title", "Playlist"))
                .font(PlayerFont.ui(theme.metrics.titleFontSize, weight: .semibold, theme: theme))
                .foregroundStyle(theme.colors.playlistTextC)
            Text(String(playlist.items.count))
                .font(PlayerFont.monospaced(theme.metrics.smallFontSize, theme: theme))
                .foregroundStyle(theme.colors.playlistSecondaryTextC)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(theme.colors.playlistHeaderC))
            Spacer()
            PlayerIconButton(icon: "plus", help: L("playlist.addFiles", "Add files")) { addFiles() }
            PlayerIconButton(icon: "folder.badge.plus", help: L("playlist.addFolder", "Add folder")) { addFolder() }
            PlayerIconButton(icon: "minus", help: L("playlist.remove", "Remove"),
                             enabled: !selection.isEmpty) { removeSelection() }
            PlayerIconButton(icon: "trash", help: L("playlist.clear", "Clear"), enabled: !playlist.items.isEmpty) {
                playlist.clear()
                selection.removeAll()
            }
            moreMenu
        }
        .padding(.horizontal, 10)
        .frame(height: CGFloat(theme.metrics.titleBarHeight))
        .background(theme.colors.playlistHeaderC)
    }

    private var moreMenu: some View {
        Menu {
            Section(L("playlist.sort", "Sort")) {
                Button(L("playlist.sortName", "Name") + (sortAscending ? " ↑" : " ↓")) {
                    playlist.sort(by: .name, ascending: sortAscending)
                    sortAscending.toggle()
                }
                Button(L("playlist.sortPath", "Path")) { playlist.sort(by: .path, ascending: sortAscending) }
                Button(L("playlist.sortDate", "Date modified")) { playlist.sort(by: .dateModified, ascending: sortAscending) }
                Button(L("playlist.sortDuration", "Duration")) { playlist.sort(by: .duration, ascending: sortAscending) }
            }
            Divider()
            Button(L("playlist.shuffle", "Shuffle")) { playlist.randomize() }
            Button(L("playlist.toggleMode", "Playlist mode")) {
                playlist.isPlaylistMode.toggle()
                app.osd(L("osd.playlistMode", "Playlist mode") + (playlist.isPlaylistMode ? ": on" : ": off"))
            }
            Divider()
            Button(L("playlist.import", "Import playlist…")) { importPlaylist() }
            Button(L("playlist.export", "Export playlist…")) { exportPlaylist() }
            Divider()
            Button(L("playlist.reveal", "Reveal current in Finder")) {
                if let current = playlist.currentItem, current.isLocalFile {
                    NSWorkspace.shared.activateFileViewerSelecting([current.url])
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: CGFloat(theme.metrics.iconSize), weight: .medium))
                .foregroundStyle(theme.colors.playlistTextC)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: CGFloat(theme.metrics.smallFontSize)))
                .foregroundStyle(theme.colors.playlistSecondaryTextC)
            TextField(L("playlist.search", "Search"), text: $searchText)
                .textFieldStyle(.plain)
                .font(PlayerFont.ui(theme.metrics.smallFontSize + 1, theme: theme))
                .foregroundStyle(theme.colors.playlistTextC)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(theme.colors.playlistSecondaryTextC)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(theme.colors.playlistHeaderC.opacity(0.6))
    }

    // MARK: List

    private var list: some View {
        ScrollViewReader { proxy in
            List(selection: $selection) {
                ForEach(entries, id: \.item.id) { entry in
                    row(entry)
                        .tag(entry.item.id)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                }
                .onMove { offsets, destination in
                    guard searchText.isEmpty else { return }
                    playlist.move(fromOffsets: offsets, toOffset: destination)
                }
                .onDelete { offsets in
                    guard searchText.isEmpty else { return }
                    playlist.remove(atOffsets: offsets)
                    selection.removeAll()
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(theme.colors.playlistBackgroundC)
            .onChange(of: playlist.currentIndex) { _, index in
                guard searchText.isEmpty, index >= 0, index < playlist.items.count else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(playlist.items[index].id, anchor: .center)
                }
            }
            .overlay {
                if entries.isEmpty {
                    emptyState
                }
            }
        }
    }

    private func row(_ entry: (index: Int, item: MediaSource)) -> some View {
        let isCurrent = entry.index == playlist.currentIndex
        return HStack(spacing: 8) {
            Image(systemName: iconName(for: entry.item))
                .font(.system(size: CGFloat(theme.metrics.smallFontSize) + 1))
                .foregroundStyle(isCurrent ? theme.colors.accentC : theme.colors.playlistSecondaryTextC)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.item.displayTitle)
                    .font(PlayerFont.ui(theme.metrics.fontSize, weight: isCurrent ? .semibold : .regular, theme: theme))
                    .foregroundStyle(isCurrent ? theme.colors.accentC : theme.colors.playlistTextC)
                    .lineLimit(1)
                if let subtitle = subtitle(for: entry.item) {
                    Text(subtitle)
                        .font(PlayerFont.ui(theme.metrics.smallFontSize - 1, theme: theme))
                        .foregroundStyle(theme.colors.playlistSecondaryTextC)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Text(durationText(for: entry.item))
                .font(PlayerFont.monospaced(theme.metrics.smallFontSize, theme: theme))
                .foregroundStyle(theme.colors.playlistSecondaryTextC)
            if isCurrent && playlist.state_isPlayingUnavailable {
                EmptyView()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: CGFloat(theme.metrics.playlistRowHeight))
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(selection.contains(entry.item.id) ? theme.colors.playlistSelectionC.opacity(0.55) : Color.clear)
        )
        .background(
            (isCurrent ? theme.colors.playlistSelectionC : Color.clear)
        )
        .onTapGesture(count: 2) {
            playlist.play(at: entry.index)
        }
        .onTapGesture {
            selection = [entry.item.id]
        }
        .contextMenu {
            Button(L("playlist.play", "Play")) { playlist.play(at: entry.index) }
            Button(L("playlist.remove", "Remove")) {
                playlist.remove(at: entry.index)
            }
            Divider()
            Button(L("playlist.reveal", "Reveal in Finder")) {
                if entry.item.isLocalFile {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.item.url])
                }
            }
            Button(L("playlist.copyPath", "Copy path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.item.url.isFileURL ? entry.item.url.path : entry.item.url.absoluteString,
                                               forType: .string)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "music.note.list")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(theme.colors.playlistSecondaryTextC)
            Text(searchText.isEmpty ? L("playlist.empty", "Playlist is empty") : L("playlist.noResults", "No matches"))
                .font(PlayerFont.ui(theme.metrics.fontSize, theme: theme))
                .foregroundStyle(theme.colors.playlistSecondaryTextC)
            if searchText.isEmpty {
                Button(L("playlist.addFiles", "Add files")) { addFiles() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.playlistBackgroundC)
        .allowsHitTesting(!searchText.isEmpty)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Text(String(playlist.items.count) + " " + L("playlist.itemsLabel", "item(s)"))
                .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                .foregroundStyle(theme.colors.playlistSecondaryTextC)
            Spacer()
            if playlist.shuffleEnabled {
                Label(L("playlist.shuffle", "Shuffle"), systemImage: "shuffle")
                    .labelStyle(.iconOnly)
                    .font(.system(size: CGFloat(theme.metrics.smallFontSize)))
                    .foregroundStyle(theme.colors.accentC)
            }
            Text(repeatLabel)
                .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                .foregroundStyle(theme.colors.playlistSecondaryTextC)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(theme.colors.playlistHeaderC)
    }

    // MARK: Data helpers

    private var entries: [(index: Int, item: MediaSource)] {
        let all = playlist.items.enumerated().map { (index: $0.offset, item: $0.element) }
        guard !searchText.isEmpty else { return all }
        return all.filter {
            $0.item.displayTitle.localizedCaseInsensitiveContains(searchText)
                || $0.item.url.path.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var repeatLabel: String {
        switch playlist.repeatMode {
        case .none: return L("playlist.repeatNone", "Repeat: off")
        case .all: return L("playlist.repeatAll", "Repeat: all")
        case .one: return L("playlist.repeatOne", "Repeat: one")
        }
    }

    private func subtitle(for item: MediaSource) -> String? {
        guard item.isLocalFile else { return RemoteDriveRegistry.live.sourceLabel(for: item.url) ?? item.url.scheme }
        return item.url.deletingLastPathComponent().lastPathComponent
    }

    private func durationText(for item: MediaSource) -> String {
        guard let duration = playlist.duration(for: item), duration > 0 else { return "--:--" }
        return PlayerTimeFormat.short(duration)
    }

    private func iconName(for item: MediaSource) -> String {
        switch item.kind {
        case .url: return "globe"
        case .device, .screen, .tv, .dvd, .cd: return "appletv"
        case .file:
            switch item.url.pathExtension.lowercased() {
            case "mp3", "flac", "wav", "m4a", "aac", "ogg", "opus", "wma": return "music.note"
            case "jpg", "jpeg", "png", "gif", "webp", "bmp": return "photo"
            default: return "film"
            }
        }
    }

    // MARK: Actions

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                app.openFiles(urls, addToPlaylist: true)
            }
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let added = playlist.addFolder(url: url)
        app.osd(String(added.count) + " " + L("playlist.filesAdded", "file(s) added"))
    }

    private func removeSelection() {
        let offsets = IndexSet(entries.enumerated().compactMap { selection.contains($0.element.item.id) ? $0.offset : nil })
        if searchText.isEmpty {
            playlist.remove(atOffsets: offsets)
        } else {
            for index in offsets.sorted(by: >) where index < entries.count {
                playlist.remove(at: entries[index].index)
            }
        }
        selection.removeAll()
    }

    private func importPlaylist() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedFileTypes = ["m3u", "m3u8", "pls", "asx", "wpl"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let imported = try playlist.importPlaylist(from: url)
            app.osd(String(imported.count) + " " + L("playlist.filesImported", "item(s) imported"))
        } catch {
            app.osd(L("error.playlistImport", "Playlist import failed") + ": " + error.localizedDescription)
        }
    }

    private func exportPlaylist() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Flayer.m3u8"
        panel.allowedFileTypes = ["m3u8", "m3u", "pls"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try playlist.exportPlaylist(to: url)
            app.osd(L("playlist.exported", "Playlist exported") + ": " + url.lastPathComponent)
        } catch {
            app.osd(L("error.playlistExport", "Playlist export failed") + ": " + error.localizedDescription)
        }
    }
}
