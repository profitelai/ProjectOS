// ProjectOS for macOS - the list of folders a search found. It lies over the left panel; a click opens the folder on the right.
import AppKit

final class ResultsTable: NSTableView {
    weak var owner: SearchResults?

    override func keyDown(with event: NSEvent) {
        guard let owner = owner else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 36, 76: owner.jumpIntoSelected()                   // Return, Enter: go and work in that folder
        case 48: owner.app.window.makeFirstResponder(owner.app.panes[1].table)      // Tab
        default: super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard let owner = owner, index >= 0 else { return nil }
        return owner.menu(forRow: index)
    }

    /// Cmd+C on a found folder copies it, as in a panel
    @objc func copy(_ sender: Any?) {
        guard let owner = owner, let hit = owner.selected else { return }
        owner.app.copyToClipboard([hit.path])
    }
}

/// One found folder: its name, and under it where it is
final class HitCell: NSTableCellView {
    let title = NSTextField(labelWithString: "")
    let place = NSTextField(labelWithString: "")
    let badge = NSTextField(labelWithString: "")
    let picture = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingMiddle
        place.font = .systemFont(ofSize: 11)
        place.lineBreakMode = .byTruncatingHead
        badge.font = .systemFont(ofSize: 10, weight: .medium)
        badge.alignment = .right
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        place.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picture.imageScaling = .scaleProportionallyUpOrDown
        for view in [picture, title, place, badge] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            picture.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), picture.centerYAnchor.constraint(equalTo: centerYAnchor),
            picture.widthAnchor.constraint(equalToConstant: 24), picture.heightAnchor.constraint(equalToConstant: 24),
            title.leadingAnchor.constraint(equalTo: picture.trailingAnchor, constant: 8), title.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            badge.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 8),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), badge.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            place.leadingAnchor.constraint(equalTo: title.leadingAnchor), place.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            place.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
        ])
        colour()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // On the highlighted row the text turns white, as in Finder
    override var backgroundStyle: NSView.BackgroundStyle { didSet { colour() } }

    private func colour() {
        let lit = backgroundStyle == .emphasized
        title.textColor = lit ? .alternateSelectedControlTextColor : .labelColor
        place.textColor = lit ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        badge.textColor = lit ? .alternateSelectedControlTextColor : .controlAccentColor
    }
}

@MainActor final class SearchResults: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let view = NSView()
    private let table = ResultsTable()
    private let scroll = NSScrollView()
    private let heading = NSTextField(labelWithString: "")
    private let tally = NSTextField(labelWithString: "")
    private let empty = NSTextField(wrappingLabelWithString: "")
    private let tip = NSTextField(labelWithString: "Click a folder to open it on the right. Return goes into it. Esc closes the search.")

    unowned let app: AppController
    private(set) var hits: [FolderHit] = []
    private(set) var shown = ""
    private var quiet = false       // true while the list is being filled, so nothing opens by itself
    private let folderIcon = NSImage(named: NSImage.folderName)

    var selected: FolderHit? {
        let row = table.selectedRow
        return row >= 0 && row < hits.count ? hits[row] : nil
    }
    var hasFocus: Bool { view.window?.firstResponder === table }

    init(app: AppController) {
        self.app = app
        super.init()

        let glass = NSImageView()
        glass.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")
        glass.contentTintColor = .controlAccentColor
        heading.font = .boldSystemFont(ofSize: 13)
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tally.font = .systemFont(ofSize: 11)
        tally.textColor = .secondaryLabelColor
        // The count takes the spare room, so Close sits at the right edge
        tally.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        tally.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        heading.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        tally.lineBreakMode = .byTruncatingTail
        let close = ClosureButton("Close") { [unowned self] in self.app.closeSearch() }
        close.bezelStyle = .recessed
        close.controlSize = .small
        close.font = .systemFont(ofSize: 11)
        close.toolTip = "Close the search and show the folder again (Esc)"
        let top = NSStackView(views: [glass, heading, tally, close])
        top.orientation = .horizontal
        top.spacing = 6
        top.distribution = .fill

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("hit"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 40
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.owner = self
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.doubleAction = #selector(doubleClicked)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        empty.alignment = .center
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 12)
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.isHidden = true
        tip.font = .systemFont(ofSize: 11)
        tip.textColor = .secondaryLabelColor
        tip.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [top, scroll, tip])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        view.addSubview(empty)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor), stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor), scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            tip.widthAnchor.constraint(equalTo: stack.widthAnchor), top.heightAnchor.constraint(equalToConstant: 22),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -40),
        ])
    }

    /// Fills the list. The highlighted folder stays highlighted when it is still there.
    func show(query: String, hits found: [FolderHit], reading: Bool, known: Int) {
        let keep = selected?.path
        quiet = true
        shown = query
        hits = found
        table.reloadData()
        if let keep = keep, let row = hits.firstIndex(where: { $0.path == keep }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
            if !hits.isEmpty { table.scrollRowToVisible(0) }
        }
        quiet = false

        heading.stringValue = "Folders for \"\(query)\""
        var count = hits.isEmpty ? "none found" : (hits.count == 1 ? "1 folder" : "\(hits.count) folders")
        if hits.count >= 300 { count = "first 300, type more to narrow it" }
        if reading { count += known == 0 ? ", reading your folder names..." : ", still reading folder names..." }
        tally.stringValue = count
        empty.isHidden = !hits.isEmpty
        if hits.isEmpty {
            if reading && known == 0 { empty.stringValue = "Reading your folder names for the first time.\nThis takes a few seconds. macOS may ask to let ProjectOS look in Desktop, Documents and Downloads." }
            else if query.count < 2 { empty.stringValue = "Type two letters or more." }
            else { empty.stringValue = "No folder has \"\(query)\" in its name.\nTry a shorter word, or the name without its ending." }
        }
    }

    func focus() { view.window?.makeFirstResponder(table) }

    /// Highlights the best match, which opens it on the right
    func selectFirst() {
        guard !hits.isEmpty else { return }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.scrollRowToVisible(0)
    }

    func jumpIntoSelected() {
        if let hit = selected { app.openFound(hit.path, jump: true, remember: true) }
    }

    @objc private func clicked() {
        guard table.clickedRow >= 0, let hit = selected else { return }
        app.openFound(hit.path, jump: false, remember: true)
    }

    @objc private func doubleClicked() {
        if table.clickedRow >= 0 { jumpIntoSelected() }
    }

    func menu(forRow row: Int) -> NSMenu {
        if table.selectedRow != row {
            quiet = true
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            quiet = false
        }
        let hit = hits[row]
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem("Open on the right") { [unowned self] in self.app.openFound(hit.path, jump: true, remember: true) })
        menu.addItem(ClosureMenuItem("Open here, on the left") { [unowned self] in self.app.openFoundHere(hit.path) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Copy", key: "c", modifiers: [.command]) { [unowned self] in self.app.copyToClipboard([hit.path]) })
        menu.addItem(ClosureMenuItem("Copy path") { [unowned self] in self.app.copyPaths([hit.path]) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Get size") { [unowned self] in self.app.measure([hit.path], in: nil) })
        menu.addItem(ClosureMenuItem("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: hit.path)]) })
        menu.addItem(ClosureMenuItem("Send to Claude") { [unowned self] in self.app.sendToClaude([hit.path]) })
        if hit.saved == nil {
            menu.addItem(ClosureMenuItem("Add to Projects...") { [unowned self] in self.app.addProject(folder: hit.path) })
        }
        return menu
    }

    // ----- table -----

    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !quiet, let hit = selected else { return }
        app.openFound(hit.path, jump: false, remember: false)
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        row < hits.count ? hits[row].name : nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < hits.count else { return nil }
        let id = NSUserInterfaceItemIdentifier("hit")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? HitCell) ?? {
            let made = HitCell(frame: .zero)
            made.identifier = id
            return made
        }()
        let hit = hits[row]
        cell.picture.image = folderIcon
        // The part of the name that was typed stands out
        let name = NSMutableAttributedString(string: hit.name, attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let whole = hit.name as NSString
        for word in ([shown] + shown.split(separator: " ").map(String.init)) where word.count >= 2 {
            let found = whole.range(of: word, options: [.caseInsensitive, .diacriticInsensitive])
            if found.location != NSNotFound {
                name.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 13), range: found)
                if word == shown { break }
            }
        }
        cell.title.attributedStringValue = name
        let home = NSHomeDirectory()
        var parent = (hit.path as NSString).deletingLastPathComponent
        if parent == home { parent = "~" } else if parent.hasPrefix(home + "/") { parent = "~" + parent.dropFirst(home.count) }
        parent = parent.replacingOccurrences(of: "~/Library/CloudStorage/", with: "Cloud: ")
        cell.place.stringValue = parent
        cell.badge.stringValue = hit.saved.map { "PROJECT  " + $0 } ?? ""
        cell.toolTip = hit.path
        return cell
    }
}
