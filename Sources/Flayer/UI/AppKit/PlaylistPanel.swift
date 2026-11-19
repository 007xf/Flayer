import AppKit
import Combine

/// Playlist sidebar backed by PlaylistStore: search, drag-free editing, double-click play.
@MainActor
final class PlaylistPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private weak var app: AppState?
    private var cancellables = Set<AnyCancellable>()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let searchField = NSSearchField()
    private let titleLabel = NSTextField(labelWithString: "Playlist")
    private let countLabel = NSTextField(labelWithString: "")
    private var filteredIndices: [Int] = []

    init(app: AppState) {
        self.app = app
        super.init(frame: .zero)
        wantsLayer = true
        build()
        bind()
        reload()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func build() {
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        countLabel.font = .systemFont(ofSize: 11)
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "Search"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        column.title = "Items"
        column.width = 240
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(playSelected)
        tableView.style = .plain

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let addFiles = NSButton(title: "+ Files", target: self, action: #selector(addFiles))
        let addFolder = NSButton(title: "+ Folder", target: self, action: #selector(addFolder))
        let remove = NSButton(title: "-", target: self, action: #selector(removeSelected))
        let clear = NSButton(title: "Clear", target: self, action: #selector(clearAll))
        let sort = NSButton(title: "Sort", target: self, action: #selector(sortItems))
        for button in [addFiles, addFolder, remove, clear, sort] {
            button.bezelStyle = .texturedRounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
        }
        let toolbar = NSStackView(views: [addFiles, addFolder, remove, clear, sort])
        toolbar.orientation = .horizontal
        toolbar.spacing = 5
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(countLabel)
        addSubview(searchField)
        addSubview(scrollView)
        addSubview(toolbar)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            countLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            searchField.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scrollView.bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -6),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            toolbar.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            toolbar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }

    private func bind() {
        guard let app else { return }
        app.playlist.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
        app.playlist.$currentIndex
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateSelection() }
            .store(in: &cancellables)
        app.themes.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyTheme() }
            .store(in: &cancellables)
        applyTheme()
    }

    private func applyTheme() {
        guard let app else { return }
        let theme = app.themes.current
        layer?.backgroundColor = theme.playlistBackgroundColor.cgColor
        titleLabel.textColor = theme.foregroundColor
        tableView.backgroundColor = theme.playlistBackgroundColor
        searchField.textColor = theme.foregroundColor
    }

    private func reload() {
        guard let app else { return }
        let query = searchField.stringValue.lowercased()
        let items = app.playlist.items
        if query.isEmpty {
            filteredIndices = Array(items.indices)
        } else {
            filteredIndices = items.indices.filter { items[$0].displayTitle.lowercased().contains(query) }
        }
        tableView.reloadData()
        countLabel.stringValue = "\(items.count) items"
        updateSelection()
    }

    private func updateSelection() {
        guard let app else { return }
        if let row = filteredIndices.firstIndex(of: app.playlist.currentIndex), row >= 0 {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
        }
    }

    // MARK: NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int { filteredIndices.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("cell")
        var cell = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView
        if cell == nil {
            cell = NSTableCellView()
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            text.lineBreakMode = .byTruncatingMiddle
            text.font = .systemFont(ofSize: 12)
            cell?.addSubview(text)
            cell?.textField = text
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell!.leadingAnchor, constant: 6),
                text.trailingAnchor.constraint(equalTo: cell!.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: cell!.centerYAnchor)
            ])
            cell?.identifier = identifier
        }
        guard let app, row < filteredIndices.count else { return cell }
        let item = app.playlist.items[filteredIndices[row]]
        if let duration = app.playlist.duration(for: item), duration > 0 {
            cell?.textField?.stringValue = item.displayTitle + "   (" + PlayerTime.string(from: duration) + ")"
        } else {
            cell?.textField?.stringValue = item.displayTitle
        }
        return cell
    }

    // MARK: NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        reload()
    }

    // MARK: Actions

    @objc private func playSelected() {
        let row = tableView.clickedRow
        guard row >= 0, row < filteredIndices.count, let app else { return }
        app.playlist.play(at: filteredIndices[row])
    }

    @objc private func addFiles() { app?.openFilePanel(addToPlaylist: true) }
    @objc private func addFolder() { app?.openFolderPanel() }
    @objc private func removeSelected() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard row >= 0, row < filteredIndices.count else { return }
        app?.playlist.remove(at: filteredIndices[row])
    }
    @objc private func clearAll() { app?.playlist.clear() }
    @objc private func sortItems() { app?.playlist.sortByName() }
}