// ProjectOS for macOS - two-pane file copy and move window
import AppKit
import UniformTypeIdentifiers

/// Set by --ui-test: questions answer themselves so the window can be driven by a script
var uiTest = false

// ---------------- Small pieces ----------------

@MainActor func showMessage(_ text: String) {
    if uiTest { print("MESSAGE: " + text.replacingOccurrences(of: "\n", with: " | ")); return }
    let alert = NSAlert()
    alert.messageText = "ProjectOS"
    alert.informativeText = text
    alert.runModal()
}

@MainActor func confirmAction(_ text: String) -> Bool {
    if uiTest { print("CONFIRM: " + text.replacingOccurrences(of: "\n", with: " | ")); return true }
    let alert = NSAlert()
    alert.messageText = "ProjectOS"
    alert.informativeText = text
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
}

@MainActor func askText(_ title: String, _ prompt: String, _ initial: String = "") -> String? {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = prompt
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
    field.stringValue = initial
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    return field.stringValue.trimmingCharacters(in: .whitespaces)
}

final class ClosureButton: NSButton {
    private var handler: (() -> Void)?
    convenience init(_ title: String, _ handler: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.handler = handler
        target = self
        action = #selector(fire)
    }
    @objc private func fire() { handler?() }
}

final class ClosureMenuItem: NSMenuItem {
    private var handler: (() -> Void)?
    convenience init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [], _ handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: key)
        keyEquivalentModifierMask = modifiers
        target = self
        self.handler = handler
    }
    @objc private func fire() { handler?() }
}

private func functionKey(_ code: Int) -> String { String(Character(UnicodeScalar(code)!)) }

private func grouped(_ value: Int64) -> String {
    let digits = String(value)
    var out = ""
    for (i, ch) in digits.enumerated() {
        if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
        out.append(ch)
    }
    return out
}

// ---------------- Folder listing ----------------

final class Entry {
    let name: String
    let path: String
    let isDir: Bool      // can be opened as a folder (a link to a folder counts)
    let isLink: Bool
    let size: Int64
    let modified: Date?
    let flags: String
    let isUp: Bool
    var marked = false

    init(name: String, path: String, isDir: Bool, isLink: Bool, size: Int64, modified: Date?, flags: String, isUp: Bool = false) {
        self.name = name; self.path = path; self.isDir = isDir; self.isLink = isLink
        self.size = size; self.modified = modified; self.flags = flags; self.isUp = isUp
    }

    var item: Item { Item(name: name, path: path, isDir: isDir && !isLink) }
}

struct FolderError: Error { let code: Int32 }

func listFolder(_ path: String) throws -> [Entry] {
    guard let dir = opendir(path) else { throw FolderError(code: errno) }
    defer { closedir(dir) }
    var entries: [Entry] = []
    while let next = readdir(dir) {
        var record = next.pointee
        let name = withUnsafePointer(to: &record.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(record.d_namlen) + 1) { String(cString: $0) }
        }
        if name == "." || name == ".." { continue }
        let full = joinPath(path, name)
        var st = stat()
        guard lstat(full, &st) == 0 else { continue }
        let isLink = (st.st_mode & S_IFMT) == S_IFLNK
        var isDir = (st.st_mode & S_IFMT) == S_IFDIR
        if isLink { isDir = isFolder(full) }
        // r read-only, h hidden, l link
        let flags = ((st.st_mode & S_IWUSR) == 0 ? "r" : "-") +
            ((name.hasPrefix(".") || (st.st_flags & UInt32(UF_HIDDEN)) != 0) ? "h" : "-") + (isLink ? "l" : "-")
        let when = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
        entries.append(Entry(name: name, path: full, isDir: isDir, isLink: isLink, size: Int64(st.st_size), modified: when, flags: flags))
    }
    return entries
}

struct Volume {
    let name: String
    let path: String
}

func mountedVolumes() -> [Volume] {
    let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: [.skipHiddenVolumes]) ?? []
    return urls.map { url in
        let name = (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? url.lastPathComponent
        return Volume(name: name, path: url.path)
    }
}

// ---------------- Pane ----------------

final class PaneTable: NSTableView {
    weak var pane: Pane?

    override func keyDown(with event: NSEvent) {
        guard let pane = pane else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 36, 76: pane.openFocused()                 // Return, Enter
        case 51:                                        // Delete (Backspace): up; with Cmd: to the Trash, as in Finder
            if event.modifierFlags.contains(.command) { pane.app.deleteChosen() } else { pane.openParent() }
        case 48: pane.app.focusOtherPane()              // Tab
        case 49, 114: pane.markFocusedAndMoveOn()       // Space, Insert
        default: super.keyDown(with: event)
        }
    }

    // Right-click opens a menu for the item under the pointer: copy, paste, copy path, size and more
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let pane = pane else { return nil }
        window?.makeFirstResponder(self)
        return pane.app.fileMenu(for: pane, row: row(at: convert(event.locationInWindow, from: nil)))
    }

    // Cmd+C and Cmd+V, from the Edit menu: files go to and come from the clipboard, as in Finder
    @objc func copy(_ sender: Any?) {
        guard let pane = pane else { return }
        pane.app.copyToClipboard(pane.chosen().map { $0.path })
    }

    @objc func paste(_ sender: Any?) {
        if let pane = pane { pane.app.pasteFiles(into: pane) }
    }

    override func becomeFirstResponder() -> Bool {
        if let pane = pane { pane.app.setActive(pane) }
        return super.becomeFirstResponder()
    }
}

@MainActor final class Pane: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let view = NSView()
    let table = PaneTable()
    let pathField = NSTextField()
    private let volumeBar = NSStackView()
    private let info = NSTextField(labelWithString: "")
    private let footer = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let searchHolder = NSView()
    private(set) var showsSearch = false
    private var refreshing = false
    private var folderSizes: [String: Int64] = [:]      // sizes worked out with "Get size", shown in the Size column
    private var iconCache: [String: NSImage] = [:]
    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    unowned let app: AppController
    private(set) var path = ""
    private(set) var entries: [Entry] = []
    private var files = 0, folders = 0
    private var bytes: Int64 = 0

    init(app: AppController) {
        self.app = app
        super.init()

        volumeBar.orientation = .horizontal
        volumeBar.spacing = 2
        info.font = .systemFont(ofSize: 11)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingTail
        info.alignment = .right
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        info.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [volumeBar, info])
        top.orientation = .horizontal
        top.spacing = 8

        pathField.font = .systemFont(ofSize: 12)
        pathField.target = self
        pathField.action = #selector(pathEntered)
        pathField.isBezeled = false
        pathField.drawsBackground = true
        pathField.focusRingType = .none
        pathField.lineBreakMode = .byTruncatingHead
        pathField.wantsLayer = true
        pathField.layer?.cornerRadius = 3

        table.pane = self
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.rowHeight = 19
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.style = .fullWidth
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        for (id, title, width, flexible) in [("mark", "", 20.0, false), ("name", "Name", 250.0, true), ("ext", "Ext", 50.0, false),
                                             ("size", "Size", 90.0, false), ("date", "Date", 115.0, false), ("flags", "Attr", 38.0, false)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = id == "name" ? 120 : width
            column.resizingMask = flexible ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            if id == "size" { column.headerCell.alignment = .right }
            // A click on the header sorts by that column; a second click turns the order round.
            // Size and Date start with the biggest and the newest on top.
            if ["name", "ext", "size", "date"].contains(id) {
                column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "ext")
            }
            table.addTableColumn(column)
        }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        footer.font = .systemFont(ofSize: 11)
        footer.lineBreakMode = .byTruncatingTail
        searchHolder.isHidden = true

        let stack = NSStackView(views: [top, pathField, scroll, footer, searchHolder])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor), stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor), pathField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor), footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            searchHolder.widthAnchor.constraint(equalTo: stack.widthAnchor),
            top.heightAnchor.constraint(equalToConstant: 22),
        ])
        setVolumes()
        table.sortDescriptors = [NSSortDescriptor(key: sortKey, ascending: sortAscending)]
    }

    // ----- search results over this panel -----

    /// Lays the list of found folders over this panel. The folder underneath stays as it was.
    func showSearch(_ content: NSView) {
        if content.superview !== searchHolder {
            content.removeFromSuperview()
            content.translatesAutoresizingMaskIntoConstraints = false
            searchHolder.addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: searchHolder.leadingAnchor), content.trailingAnchor.constraint(equalTo: searchHolder.trailingAnchor),
                content.topAnchor.constraint(equalTo: searchHolder.topAnchor), content.bottomAnchor.constraint(equalTo: searchHolder.bottomAnchor),
            ])
        }
        showsSearch = true
        for covered in [pathField, scroll, footer] as [NSView] { covered.isHidden = true }
        searchHolder.isHidden = false
    }

    func hideSearch() {
        guard showsSearch else { return }
        showsSearch = false
        searchHolder.isHidden = true
        for covered in [pathField, scroll, footer] as [NSView] { covered.isHidden = false }
    }

    // ----- folder sizes -----

    func setFolderSize(_ path: String, _ bytes: Int64) {
        if folderSizes.count > 4000 { folderSizes.removeAll() }
        folderSizes[path] = bytes
        if let row = entries.firstIndex(where: { $0.path == path }) {
            table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        }
    }

    /// What a right-click on a row acts on: the ticked items when the row is ticked, the highlighted ones when it is
    /// highlighted, and otherwise just that row
    func targets(forRow row: Int) -> [Entry] {
        guard row >= 0, row < entries.count, !entries[row].isUp else { return [] }
        let entry = entries[row]
        if entry.marked { return entries.filter { $0.marked && !$0.isUp } }
        if table.selectedRowIndexes.contains(row) {
            return table.selectedRowIndexes.filter { $0 < entries.count }.map { entries[$0] }.filter { !$0.isUp }
        }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        return [entry]
    }

    // ----- sorting -----

    private(set) var sortKey = "name"
    private(set) var sortAscending = true

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = tableView.sortDescriptors.first, let key = first.key else { return }
        setSort(key, ascending: first.ascending)
    }

    /// Sorts the list and keeps the ticks and the highlight. Folders always stay above files.
    func setSort(_ key: String, ascending: Bool) {
        guard ["name", "ext", "size", "date"].contains(key) else { return }
        sortKey = key
        sortAscending = ascending
        let highlighted = Set(table.selectedRowIndexes.filter { $0 < entries.count }.map { entries[$0].path })
        sortEntries()
        table.reloadData()
        let rows = IndexSet(entries.indices.filter { highlighted.contains(entries[$0].path) })
        if !rows.isEmpty { table.selectRowIndexes(rows, byExtendingSelection: false) }
        // Keep the arrow in the header right when the order was set from the chat
        if table.sortDescriptors.first?.key != key || table.sortDescriptors.first?.ascending != ascending {
            table.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        }
    }

    private func sortEntries() {
        let up = entries.filter { $0.isUp }
        var rest = entries.filter { !$0.isUp }
        let key = sortKey, ascending = sortAscending
        func ending(_ entry: Entry) -> String { (entry.name as NSString).pathExtension }
        rest.sort { a, b in
            if a.isDir != b.isDir { return a.isDir }
            var order = ComparisonResult.orderedSame
            switch key {
            case "size":
                if !a.isDir && a.size != b.size { order = a.size < b.size ? .orderedAscending : .orderedDescending }
            case "date":
                let x = a.modified ?? .distantPast, y = b.modified ?? .distantPast
                if x != y { order = x < y ? .orderedAscending : .orderedDescending }
            case "ext":
                if !a.isDir { order = ending(a).localizedStandardCompare(ending(b)) }
            default:
                order = a.name.localizedStandardCompare(b.name)
            }
            // Equal size, date or ending: by name, so the order is always the same
            if order == .orderedSame { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
        entries = up + rest
    }

    // ----- opening folders -----

    @discardableResult func open(_ raw: String, focus: String? = nil) -> Bool {
        var wanted = (raw as NSString).expandingTildeInPath
        if wanted.isEmpty { wanted = "/" }
        wanted = (wanted as NSString).standardizingPath
        let listing: [Entry]
        do { listing = try listFolder(wanted) } catch {
            let code = (error as? FolderError)?.code ?? 0
            var problem = "Cannot open folder:\n\(wanted)\n\n\(errnoText(code))"
            if code == EPERM || code == EACCES {
                problem += "\n\nIf macOS is protecting this folder, allow ProjectOS under System Settings > Privacy & Security > Files and Folders, or give it Full Disk Access."
            }
            showMessage(problem)
            pathField.stringValue = path
            return false
        }
        path = wanted
        pathField.stringValue = wanted
        entries = listing
        if wanted != "/" {
            entries.insert(Entry(name: "..", path: (wanted as NSString).deletingLastPathComponent, isDir: true, isLink: false,
                                 size: 0, modified: nil, flags: "", isUp: true), at: 0)
        }
        sortEntries()
        files = 0; folders = 0; bytes = 0
        for entry in listing {
            if entry.isDir { folders += 1 } else { files += 1; bytes += entry.size }
        }
        table.reloadData()
        var row = entries.isEmpty ? -1 : 0
        if let focus = focus, let found = entries.firstIndex(where: { !$0.isUp && $0.name == focus }) { row = found }
        if row >= 0 {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        showVolume()
        updateFooter()
        if showsSearch && !refreshing { app.hideSearchResults() }
        return true
    }

    func openParent() {
        guard path != "/" else { return }
        open((path as NSString).deletingLastPathComponent, focus: (path as NSString).lastPathComponent)
    }

    func openFocused() {
        let row = table.selectedRow
        guard row >= 0 && row < entries.count else { return }
        let entry = entries[row]
        if entry.isUp { openParent() }
        else if entry.isDir { open(entry.path) }
        else if !NSWorkspace.shared.open(URL(fileURLWithPath: entry.path)) { showMessage("Cannot open file:\n\(entry.path)") }
    }

    /// Reloads the folder and keeps the ticks, the highlight and the scroll position
    func refresh() {
        setVolumes()
        let ticked = Set(entries.filter { $0.marked }.map { $0.name })
        let highlighted = Set(table.selectedRowIndexes.filter { $0 < entries.count && !entries[$0].isUp }.map { entries[$0].name })
        let focus = table.selectedRow >= 0 && table.selectedRow < entries.count ? entries[table.selectedRow].name : nil
        let visible = table.visibleRect

        let before = path
        var wanted = before
        while wanted != "/" && !isFolder(wanted) { wanted = (wanted as NSString).deletingLastPathComponent }
        refreshing = true
        defer { refreshing = false }
        guard open(wanted, focus: focus), path == before else { return }

        var rows = IndexSet()
        for (index, entry) in entries.enumerated() where !entry.isUp {
            if ticked.contains(entry.name) { entry.marked = true }
            if highlighted.contains(entry.name) { rows.insert(index) }
        }
        table.reloadData()
        if !rows.isEmpty { table.selectRowIndexes(rows, byExtendingSelection: false) }
        table.scrollToVisible(visible)
        updateFooter()
    }

    @objc private func pathEntered() {
        let text = pathField.stringValue.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        app.setActive(self)
        open(text)
        view.window?.makeFirstResponder(table)
    }

    @objc private func doubleClicked() {
        if table.clickedRow >= 0 && table.clickedColumn != 0 { openFocused() }
    }

    // ----- marks -----

    func toggleMark(_ row: Int) {
        guard row >= 0 && row < entries.count, !entries[row].isUp else { return }
        entries[row].marked.toggle()
        table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        updateFooter()
    }

    func markFocusedAndMoveOn() {
        let row = table.selectedRow
        guard row >= 0 else { return }
        toggleMark(row)
        if row + 1 < entries.count {
            table.selectRowIndexes(IndexSet(integer: row + 1), byExtendingSelection: false)
            table.scrollRowToVisible(row + 1)
        }
    }

    func setMarks(_ on: Bool) {
        for entry in entries where !entry.isUp { entry.marked = on }
        table.reloadData()
        updateFooter()
    }

    /// Ticks or unticks by exact name, by pattern, or both. With neither, an untick clears everything.
    func setMarks(names: [String], pattern: String?, on: Bool) -> Int {
        func plain(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
        let wanted = Set(names.map(plain))
        let glob = (pattern ?? "").precomposedStringWithCanonicalMapping
        var changed = 0
        for entry in entries where !entry.isUp {
            var hit = wanted.contains(plain(entry.name))
            if !hit && !glob.isEmpty { hit = fnmatch(glob, entry.name.precomposedStringWithCanonicalMapping, FNM_CASEFOLD) == 0 }
            if !on && wanted.isEmpty && glob.isEmpty { hit = true }
            if hit && entry.marked != on { entry.marked = on; changed += 1 }
        }
        table.reloadData()
        updateFooter()
        return changed
    }

    /// The folder as text for the chat: names, sizes, dates and ticks. Never file contents.
    func describe(limit: Int) -> String {
        let real = entries.filter { !$0.isUp }
        var out = "folder: \(path)\n\(files) file(s), \(folders) folder(s), \(info.stringValue)\nsorted by \(sortKey), \(sortAscending ? "ascending" : "descending")\n"
        for entry in real.prefix(limit) {
            let tick = entry.marked ? "[x]" : "[ ]"
            if entry.isDir { out += "\(tick) \(entry.name) | folder\n" }
            else { out += "\(tick) \(entry.name) | \(entry.size) bytes | \(entry.modified.map { Pane.dateFormat.string(from: $0) } ?? "")\n" }
        }
        if real.count > limit { out += "... and \(real.count - limit) more items not listed. Use a pattern to reach them.\n" }
        return out
    }

    func clearSelection() {
        for entry in entries { entry.marked = false }
        table.reloadData()
        table.deselectAll(nil)
        updateFooter()
    }

    /// Ticked items win; with nothing ticked, the highlighted items are used
    func chosen() -> [Entry] {
        let ticked = entries.filter { $0.marked && !$0.isUp }
        if !ticked.isEmpty { return ticked }
        return table.selectedRowIndexes.filter { $0 < entries.count }.map { entries[$0] }.filter { !$0.isUp }
    }

    var focused: Entry? {
        let row = table.selectedRow
        return row >= 0 && row < entries.count && !entries[row].isUp ? entries[row] : nil
    }

    @objc private func markClicked(_ sender: NSButton) { toggleMark(table.row(for: sender)) }

    /// The line under each list: how much is ticked out of what is there
    private func updateFooter() {
        var size: Int64 = 0
        var tickedFiles = 0, tickedFolders = 0
        for entry in entries where entry.marked {
            if entry.isDir { tickedFolders += 1 } else { tickedFiles += 1; size += entry.size }
        }
        footer.stringValue = "\(grouped(size / 1024)) k / \(grouped(bytes / 1024)) k in \(tickedFiles) / \(files) file(s), \(tickedFolders) / \(folders) dir(s)"
    }

    var projectsButton: NSView? { volumeBar.arrangedSubviews.first { $0.identifier?.rawValue == "projectos.projects" } }

    func setActiveLook(_ on: Bool) {
        pathField.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.35) : NSColor.quaternaryLabelColor
        pathField.font = on ? .boldSystemFont(ofSize: 12) : .systemFont(ofSize: 12)
    }

    // ----- volumes -----

    func setVolumes() {
        for old in volumeBar.arrangedSubviews { volumeBar.removeArrangedSubview(old); old.removeFromSuperview() }
        let projects = ClosureButton("Projects") { [unowned self] in
            self.app.setActive(self)
            self.app.showProjects(for: self)
        }
        projects.toolTip = "Your project shortcuts. Claude can build this tree for you."
        projects.identifier = NSUserInterfaceItemIdentifier("projectos.projects")
        decorate(projects)
        projects.font = .boldSystemFont(ofSize: 11)
        volumeBar.addArrangedSubview(projects)
        var places = [Volume(name: "~", path: NSHomeDirectory())]
        places.append(contentsOf: mountedVolumes())
        for place in places {
            let button = ClosureButton(place.name.count > 16 ? String(place.name.prefix(15)) + "..." : place.name) { [unowned self] in
                self.app.setActive(self)
                self.open(place.path)
                self.view.window?.makeFirstResponder(self.table)
            }
            button.toolTip = place.path
            decorate(button)
            button.setButtonType(.pushOnPushOff)
            button.identifier = NSUserInterfaceItemIdentifier(place.path)
            volumeBar.addArrangedSubview(button)
        }
        if !path.isEmpty { showVolume() }
    }

    private func decorate(_ button: NSButton) {
        button.bezelStyle = .recessed
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
    }

    /// Marks the current volume button and shows its free space
    private func showVolume() {
        let volumes = mountedVolumes()
        let current = volumes.filter { path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }
            .max { $0.path.count < $1.path.count }
        for case let button as NSButton in volumeBar.arrangedSubviews {
            guard let id = button.identifier?.rawValue, id != "projectos.projects" else { continue }
            button.state = id == current?.path ? .on : .off
        }
        var text = current?.name ?? ""
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]
        if let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys), let totalSize = values.volumeTotalCapacity {
            var free = values.volumeAvailableCapacityForImportantUsage ?? 0
            if free == 0 { free = Int64(values.volumeAvailableCapacity ?? 0) }
            text = "\(formatSize(free)) of \(formatSize(Int64(totalSize))) free"
        }
        info.stringValue = text
    }

    // ----- table -----

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        row < entries.count && !entries[row].isUp ? entries[row].name : nil
    }

    private func icon(for entry: Entry) -> NSImage? {
        let key = entry.isUp ? "/up" : (entry.isDir ? "/folder" : (entry.name as NSString).pathExtension.lowercased())
        if let cached = iconCache[key] { return cached }
        let image: NSImage?
        if entry.isUp { image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Up") }
        else if entry.isDir { image = NSImage(named: NSImage.folderName) }
        else { image = NSWorkspace.shared.icon(for: UTType(filenameExtension: key) ?? .data) }
        iconCache[key] = image
        return image
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, row < entries.count else { return nil }
        let entry = entries[row]
        let id = column.identifier

        if id.rawValue == "mark" {
            let box = (tableView.makeView(withIdentifier: id, owner: nil) as? NSButton) ?? {
                let made = NSButton(checkboxWithTitle: "", target: self, action: #selector(markClicked(_:)))
                made.identifier = id
                made.controlSize = .small
                return made
            }()
            box.state = entry.marked ? .on : .off
            box.isHidden = entry.isUp
            return box
        }

        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id)
        let text: String
        switch id.rawValue {
        case "name":
            if entry.isUp { text = "[..]" }
            else if entry.isDir { text = "[\(entry.name)]" }
            else {
                let base = (entry.name as NSString).deletingPathExtension
                text = base.isEmpty ? entry.name : base
            }
            cell.imageView?.image = icon(for: entry)
        case "ext":
            let base = (entry.name as NSString).deletingPathExtension
            text = entry.isDir || entry.isUp || base.isEmpty ? "" : (entry.name as NSString).pathExtension
        case "size":
            if entry.isUp { text = "" }
            else if entry.isDir { text = folderSizes[entry.path].map { grouped($0) } ?? (entry.isLink ? "<LNK>" : "<DIR>") }
            else { text = grouped(entry.size) }
        case "date":
            text = entry.modified.map { Pane.dateFormat.string(from: $0) } ?? ""
        default:
            text = entry.flags
        }
        cell.textField?.stringValue = text
        // Ticked files show in red
        cell.textField?.textColor = entry.marked ? .systemRed : .labelColor
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        if id.rawValue == "size" { label.alignment = .right }
        cell.addSubview(label)
        cell.textField = label
        var leading = cell.leadingAnchor
        if id.rawValue == "name" {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            image.imageScaling = .scaleProportionallyDown
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor), image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
            ])
            leading = image.trailingAnchor
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leading, constant: id.rawValue == "name" ? 4 : 0),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

// ---------------- Window and transfers ----------------

/// Everything inside a folder, added up
struct TreeSize {
    var bytes: Int64 = 0
    var files = 0, folders = 0, unreadable = 0
}

func measureTree(_ path: String) -> TreeSize {
    var size = TreeSize()
    var st = stat()
    guard lstat(path, &st) == 0 else { size.unreadable = 1; return size }
    if (st.st_mode & S_IFMT) != S_IFDIR { size.bytes = Int64(st.st_size); size.files = 1; return size }
    let start = strdup(path)
    defer { free(start) }
    var roots: [UnsafeMutablePointer<CChar>?] = [start, nil]
    guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { size.unreadable = 1; return size }
    defer { fts_close(tree) }
    while let node = fts_read(tree) {
        switch Int32(node.pointee.fts_info) {
        case FTS_D: if node.pointee.fts_level > 0 { size.folders += 1 }
        case FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
            size.files += 1
            if let info = node.pointee.fts_statp { size.bytes += Int64(info.pointee.st_size) }
        case FTS_DNR, FTS_ERR, FTS_NS: size.unreadable += 1
        default: break
        }
    }
    return size
}

@MainActor final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private(set) var window: NSWindow!
    private(set) var panes: [Pane] = []
    private(set) var active: Pane!

    private let newerBox = NSButton(checkboxWithTitle: "Copy only if newer", target: nil, action: nil)
    private let mirrorBox = NSButton(checkboxWithTitle: "Mirror folders on copy (deletes extras)", target: nil, action: nil)
    private let logBox = NSButton(checkboxWithTitle: "Write log file", target: nil, action: nil)
    private var cancelButton: ClosureButton!
    private let queueTable = NSTableView()
    private let queueScroll = NSScrollView()
    private let statusLabel = NSTextField(labelWithString: "Ready")
    private let progress = NSProgressIndicator()

    private var waiting: [TransferSpec] = []
    private(set) var current: TransferSpec?
    private var engine: Engine?
    private(set) var busy = false
    private var timer: Timer?
    private var networkPane: Pane?
    private(set) var chat: ChatPanel!
    private let searchField = NSSearchField()
    private var historyButton: ClosureButton!
    private(set) var results: SearchResults!
    private(set) var searchText = ""        // the search on show
    private(set) var lastSize = ""
    var testScript: UITest?

    var other: Pane { active === panes[0] ? panes[1] : panes[0] }

    // ----- panes -----

    func setActive(_ wanted: Pane) {
        // A panel that lies under the search results cannot be the one the keys act on
        let pane = wanted.showsSearch ? (panes.first { !$0.showsSearch } ?? wanted) : wanted
        active = pane
        for p in panes { p.setActiveLook(p === pane) }
    }

    func focusOtherPane() { window.makeFirstResponder(other.table) }

    // ----- chat -----

    func pane(named side: String) -> Pane? {
        switch side {
        case "left": return panes[0]
        case "right": return panes[1]
        case "active": return active
        case "other": return other
        default: return nil
        }
    }

    /// Names on screen, given to the mic so they are spelled the way they are written
    func spokenNames() -> [String] {
        var names = ProjectStore.shared.projects.map { $0.name }
        for pane in panes {
            names += pane.entries.filter { !$0.isUp }.prefix(70).map { ($0.name as NSString).deletingPathExtension }
        }
        var seen = Set<String>()
        return names.filter { $0.count > 2 && seen.insert($0.lowercased()).inserted }
    }

    func chatContext() -> String {
        "[ProjectOS now]\nThe user is working in the \(active === panes[0] ? "left" : "right") panel.\n\nLEFT panel\n"
            + panes[0].describe(limit: 250) + "\nRIGHT panel\n" + panes[1].describe(limit: 250)
    }

    // ----- folder search -----

    var isSearching: Bool { panes[0].showsSearch }
    var searchBoxText: String { searchField.stringValue }

    /// Cmd+F: the typing point goes to the search box on top
    func focusSearch() {
        FolderIndex.shared.refresh(olderThan: 300) { [weak self] _ in self?.searchRefreshed() }
        window.makeFirstResponder(searchField)
    }

    /// Lists the folders whose name fits, over the left panel. Nothing typed takes the list away.
    func runSearch(_ raw: String, remember: Bool = false) {
        let typed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty { hideSearchResults(); return }
        let index = FolderIndex.shared
        index.refresh(olderThan: 300) { [weak self] _ in self?.searchRefreshed() }
        let query = SearchQuery(typed)
        let hits = query.map { index.search($0) } ?? []
        searchText = query?.shown ?? typed
        if searchField.currentEditor() == nil && searchField.stringValue != searchText { searchField.stringValue = searchText }
        results.show(query: searchText, hits: hits, reading: index.isBuilding, known: index.count)
        panes[0].showSearch(results.view)
        if active.showsSearch { setActive(panes[1]) }
        if remember, let query = query { SearchHistory.remember(query: query.shown) }
        if !busy {
            statusLabel.stringValue = hits.isEmpty ? "No folder found for \"\(searchText)\"."
                : "\(hits.count) folder(s) for \"\(searchText)\". Click one to open it on the right."
        }
    }

    /// The folder names were read again: bring the list on show up to date
    private func searchRefreshed() {
        if isSearching && !searchText.isEmpty { runSearch(searchText) }
    }

    /// Return in a search box: remember the search and open the best match on the right
    func commitSearch(_ raw: String) {
        runSearch(raw, remember: true)
        guard isSearching, !results.hits.isEmpty else { return }
        results.focus()
        results.selectFirst()
    }

    /// Takes the list away; the left panel shows its folder again
    func hideSearchResults() {
        guard isSearching else { return }
        let hadFocus = results.hasFocus
        panes[0].hideSearch()
        searchText = ""
        if searchField.currentEditor() == nil { searchField.stringValue = "" }
        if hadFocus { window.makeFirstResponder(active.table) }
        if !busy && (statusLabel.stringValue.contains("folder(s) for") || statusLabel.stringValue.hasPrefix("No folder found")) { statusLabel.stringValue = "Ready" }
    }

    /// Esc, or the Close button
    func closeSearch() {
        let typing = searchField.currentEditor() != nil
        hideSearchResults()
        searchField.stringValue = ""
        if typing { window.makeFirstResponder(active.table) }
    }

    private func stillThere(_ path: String) -> Bool {
        if isFolder(path) { return true }
        FolderIndex.shared.markStale()
        showMessage("That folder is no longer there:\n\(path)")
        return false
    }

    /// Opens a found folder on the right. `jump` also moves the keys there; `remember` puts it in the history.
    func openFound(_ path: String, jump: Bool, remember: Bool) {
        guard stillThere(path) else { return }
        let right = panes[1]
        guard right.open(path) else { return }
        setActive(right)
        if remember {
            SearchHistory.remember(opened: path)
            if !searchText.isEmpty { SearchHistory.remember(query: searchText) }
        }
        if jump { window.makeFirstResponder(right.table) }
    }

    /// Opens a found folder in the left panel, which ends the search
    func openFoundHere(_ path: String) {
        guard stillThere(path) else { return }
        SearchHistory.remember(opened: path)
        if !searchText.isEmpty { SearchHistory.remember(query: searchText) }
        let left = panes[0]
        hideSearchResults()
        if left.open(path) { window.makeFirstResponder(left.table) }
    }

    /// What was searched and which folders were opened from a search. A click runs the search again or opens the folder.
    func historyMenu() -> NSMenu {
        let menu = NSMenu(title: "Search history")
        menu.autoenablesItems = false
        func heading(_ text: String) {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        let queries = SearchHistory.queries, opened = SearchHistory.opened
        if queries.isEmpty && opened.isEmpty {
            heading("Nothing searched yet. Type a project or domain name.")
            return menu
        }
        if !queries.isEmpty {
            heading("Recent searches")
            for query in queries {
                let item = ClosureMenuItem(query) { [unowned self] in
                    self.runSearch(query, remember: true)
                    if self.isSearching { self.results.focus() }
                }
                item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
                menu.addItem(item)
            }
        }
        if !opened.isEmpty {
            if !queries.isEmpty { menu.addItem(.separator()) }
            heading("Opened from a search")
            let home = NSHomeDirectory()
            for path in opened {
                var parent = (path as NSString).deletingLastPathComponent
                if parent.hasPrefix(home) { parent = "~" + parent.dropFirst(home.count) }
                let there = isFolder(path)
                let item = ClosureMenuItem((path as NSString).lastPathComponent + "    in " + parent + (there ? "" : "  (not found)")) { [unowned self] in
                    self.openFound(path, jump: true, remember: true)
                }
                item.image = NSImage(named: NSImage.folderName)
                item.image?.size = NSSize(width: 16, height: 16)
                item.toolTip = path
                item.isEnabled = there
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Clear the history") { SearchHistory.clear() })
        return menu
    }

    func showHistory() {
        historyMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: historyButton.bounds.height + 4), in: historyButton)
    }

    @objc private func searchFieldFired() { runSearch(searchField.stringValue) }

    func controlTextDidChange(_ note: Notification) {
        if (note.object as? NSSearchField) === searchField { runSearch(searchField.stringValue) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === searchField else { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) { commitSearch(searchField.stringValue); return true }
        if selector == #selector(NSResponder.moveDown(_:)) && isSearching { results.focus(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { closeSearch(); return true }
        return false
    }

    // ----- clipboard, paths and sizes -----

    /// The scripted test keeps its hands off the real clipboard
    private var clipboard: NSPasteboard { uiTest ? NSPasteboard(name: NSPasteboard.Name("projectos.test")) : .general }

    func filesOnClipboard() -> [String] {
        let urls = (clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.map { $0.path }.filter { lexists($0) }
    }
    var clipboardText: String { clipboard.string(forType: .string) ?? "" }

    /// Cmd+C: puts files and folders on the clipboard the way Finder does, so Cmd+V works here and in other apps
    func copyToClipboard(_ paths: [String]) {
        guard !paths.isEmpty else { showMessage("Tick or highlight the files or folders first."); return }
        let board = clipboard
        board.clearContents()
        board.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
        let what = paths.count == 1 ? "'\((paths[0] as NSString).lastPathComponent)'" : "\(paths.count) items"
        if !busy { statusLabel.stringValue = "Copied \(what). Press Cmd+V in the folder where it should go." }
    }

    /// Cmd+V: copies the files on the clipboard into this panel's folder, through the same engine as F5
    func pasteFiles(into pane: Pane) {
        guard !pane.showsSearch else { return }
        let paths = filesOnClipboard()
        guard !paths.isEmpty else {
            showMessage("There are no files or folders on the clipboard.\n\nCopy some first with Cmd+C, here or in Finder.")
            return
        }
        // Files copied from different folders go as one transfer per folder
        var order: [String] = []
        var groups: [String: [Item]] = [:]
        for path in paths {
            let parent = (path as NSString).deletingLastPathComponent
            var st = stat()
            let realFolder = lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            if groups[parent] == nil { order.append(parent) }
            groups[parent, default: []].append(Item(name: (path as NSString).lastPathComponent, path: path, isDir: realFolder))
        }
        for parent in order {
            if let from = fileID(parent), let to = fileID(pane.path), from == to {
                showMessage("These items are already in this folder:\n\(pane.path)\n\nOpen the folder where the copy should go, then press Cmd+V.")
                continue
            }
            var t = TransferSpec(kind: .copy, items: groups[parent] ?? [], source: parent, destination: pane.path)
            submit(&t, clearing: nil)
        }
    }

    /// Puts the full path on the clipboard as text
    func copyPaths(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        let board = clipboard
        board.clearContents()
        board.setString(paths.joined(separator: "\n"), forType: .string)
        if !busy { statusLabel.stringValue = paths.count == 1 ? "Copied the path: \(paths[0])" : "Copied \(paths.count) paths." }
    }

    /// Adds up everything inside, away from the main thread. The answer goes in the status line and, for a folder, in its Size column.
    func measure(_ paths: [String], in pane: Pane?) {
        guard !paths.isEmpty else { return }
        let label = paths.count == 1 ? "'\((paths[0] as NSString).lastPathComponent)'" : "\(paths.count) items"
        if !busy { statusLabel.stringValue = "Measuring \(label)..." }
        Thread.detachNewThread {
            var total = TreeSize()
            var each: [(String, Int64)] = []
            for path in paths {
                let one = measureTree(path)
                total.bytes += one.bytes; total.files += one.files; total.folders += one.folders; total.unreadable += one.unreadable
                each.append((path, one.bytes))
            }
            Task { @MainActor in
                for (path, bytes) in each where isFolder(path) { for pane in self.panes { pane.setFolderSize(path, bytes) } }
                var text = "Size of \(label): \(formatSize(total.bytes)) (\(grouped(total.bytes)) bytes) in \(grouped(Int64(total.files))) file(s) and \(grouped(Int64(total.folders))) folder(s)"
                if total.unreadable > 0 { text += ". \(total.unreadable) item(s) could not be read" }
                self.lastSize = text
                // The status line belongs to a running transfer, so then the answer comes as a message
                if self.busy { showMessage(text) } else { self.statusLabel.stringValue = text }
            }
        }
    }

    /// Shows the chat with the path in the box, ready for a question about it
    func sendToClaude(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        if chat.view.isHidden { toggleChat() }
        chat.offer(paths)
    }

    /// The right-click menu of a panel. On a row it acts on that item (or on all ticked or highlighted ones when the row
    /// is one of them); on empty space it acts on the folder itself.
    func fileMenu(for pane: Pane, row: Int) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let entries = pane.targets(forRow: row)
        let paths = entries.map { $0.path }
        let paste = ClosureMenuItem("Paste here", key: "v", modifiers: [.command]) { [unowned self, unowned pane] in self.pasteFiles(into: pane) }
        paste.isEnabled = !filesOnClipboard().isEmpty

        guard let first = entries.first else {
            menu.addItem(paste)
            menu.addItem(ClosureMenuItem("New folder") { [unowned self, unowned pane] in self.setActive(pane); self.newFolder() })
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Copy the path of this folder") { [unowned self, unowned pane] in self.copyPaths([pane.path]) })
            menu.addItem(ClosureMenuItem("Get the size of this folder") { [unowned self, unowned pane] in self.measure([pane.path], in: pane) })
            menu.addItem(ClosureMenuItem("Show this folder in Finder") { [unowned pane] in NSWorkspace.shared.open(URL(fileURLWithPath: pane.path)) })
            menu.addItem(ClosureMenuItem("Send to Claude") { [unowned self, unowned pane] in self.sendToClaude([pane.path]) })
            menu.addItem(ClosureMenuItem("Add this folder to Projects...") { [unowned self, unowned pane] in self.addProject(folder: pane.path) })
            return menu
        }
        let many = entries.count > 1
        let count = many ? " \(entries.count) items" : ""
        if !many {
            menu.addItem(ClosureMenuItem("Open") { [unowned pane] in
                if first.isDir { pane.open(first.path) }
                else if !NSWorkspace.shared.open(URL(fileURLWithPath: first.path)) { showMessage("Cannot open file:\n\(first.path)") }
            })
            if first.isDir {
                menu.addItem(ClosureMenuItem("Open on the other side") { [unowned self, unowned pane] in
                    let across = pane === self.panes[0] ? self.panes[1] : self.panes[0]
                    across.open(first.path)
                })
            }
            menu.addItem(ClosureMenuItem(first.marked ? "Untick" : "Tick") { [unowned pane] in pane.toggleMark(row) })
            menu.addItem(.separator())
        }
        menu.addItem(ClosureMenuItem("Copy" + count, key: "c", modifiers: [.command]) { [unowned self] in self.copyToClipboard(paths) })
        menu.addItem(paste)
        menu.addItem(ClosureMenuItem(many ? "Copy the paths" : "Copy path", key: "c", modifiers: [.command, .option]) { [unowned self] in self.copyPaths(paths) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(many ? "Get the size of" + count : "Get size") { [unowned self, unowned pane] in self.measure(paths, in: pane) })
        menu.addItem(ClosureMenuItem("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) }) })
        menu.addItem(ClosureMenuItem("Send to Claude") { [unowned self] in self.sendToClaude(paths) })
        if !many && first.isDir {
            menu.addItem(ClosureMenuItem("Add to Projects...") { [unowned self] in self.addProject(folder: first.path) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Move" + count + " to the Trash", key: functionKey(NSF8FunctionKey)) { [unowned self, unowned pane] in
            self.delete(entries.map { $0.item }, in: pane)
        })
        return menu
    }

    // ----- projects -----

    /// The project tree as a menu: groups become submenus, a click opens the folder in that panel
    func projectsMenu(for pane: Pane) -> NSMenu {
        let store = ProjectStore.shared
        store.load()
        let menu = NSMenu(title: "Projects")
        menu.autoenablesItems = false

        final class Node { var groups: [String: Node] = [:]; var projects: [Project] = [] }
        let root = Node()
        for project in store.projects {
            var node = root
            for part in project.group.split(separator: "/").map(String.init) {
                if node.groups[part] == nil { node.groups[part] = Node() }
                node = node.groups[part]!
            }
            node.projects.append(project)
        }
        func fill(_ menu: NSMenu, _ node: Node) {
            for name in node.groups.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                let sub = NSMenu(title: name)
                sub.autoenablesItems = false
                fill(sub, node.groups[name]!)
                item.submenu = sub
                item.image = NSImage(named: NSImage.folderName)
                item.image?.size = NSSize(width: 16, height: 16)
                menu.addItem(item)
            }
            for project in node.projects.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                let there = isFolder(project.path)
                let item = ClosureMenuItem(there ? project.name : project.name + "  (folder not found)") { [unowned self, unowned pane] in
                    self.setActive(pane)
                    pane.open(project.path)
                    self.window.makeFirstResponder(pane.table)
                }
                item.toolTip = project.path
                item.isEnabled = there
                menu.addItem(item)
            }
        }
        fill(menu, root)
        if store.projects.isEmpty {
            let empty = NSMenuItem(title: "No projects yet. Let Claude find them, or add this folder.", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Find my projects with Claude...") { [unowned self] in _ = self.findProjects(root: nil) })
        menu.addItem(ClosureMenuItem("Find projects inside this folder with Claude...") { [unowned self, unowned pane] in _ = self.findProjects(root: pane.path) })
        menu.addItem(ClosureMenuItem("Add this folder to Projects...") { [unowned self, unowned pane] in self.addProject(folder: pane.path) })
        if !store.projects.isEmpty {
            let remove = NSMenuItem(title: "Remove a shortcut", action: nil, keyEquivalent: "")
            let list = NSMenu(title: "Remove a shortcut")
            for project in store.projects.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                list.addItem(ClosureMenuItem(project.group.isEmpty ? project.name : "\(project.name)   (\(project.group))") {
                    _ = ProjectStore.shared.remove(paths: [project.path], names: [])
                })
            }
            list.addItem(.separator())
            list.addItem(ClosureMenuItem("Remove all shortcuts...") {
                if confirmAction("Remove all \(ProjectStore.shared.projects.count) project shortcuts?\n\nOnly the shortcuts go. Your folders and files are not touched.") {
                    ProjectStore.shared.removeAll()
                }
            })
            remove.submenu = list
            menu.addItem(remove)
            menu.addItem(ClosureMenuItem("Edit the list as a file") {
                NSWorkspace.shared.open([URL(fileURLWithPath: ProjectStore.shared.file)],
                                        withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                        configuration: NSWorkspace.OpenConfiguration())
            })
        }
        return menu
    }

    func showProjects(for pane: Pane) {
        guard let button = pane.projectsButton else { return }
        projectsMenu(for: pane).popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    func addProject(folder: String) {
        let alert = NSAlert()
        alert.messageText = "Add to Projects"
        alert.informativeText = "\(folder)\n\nGive the shortcut a name, and a group if you want one. A slash nests groups, like Clients/Acme."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let name = NSTextField(frame: NSRect(x: 0, y: 30, width: 340, height: 24))
        name.stringValue = (folder as NSString).lastPathComponent
        name.placeholderString = "Name"
        let group = NSComboBox(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        group.addItems(withObjectValues: ProjectStore.shared.groups)
        group.placeholderString = "Group (optional)"
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 56))
        holder.addSubview(name)
        holder.addSubview(group)
        alert.accessoryView = holder
        alert.window.initialFirstResponder = name
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let result = ProjectStore.shared.merge([Project(name: name.stringValue, path: folder, group: group.stringValue)])
        statusLabel.stringValue = result.added + result.updated > 0 ? "Saved in Projects: \(name.stringValue)" : "That folder could not be saved in Projects."
    }

    /// Reads folder names and asks Claude to turn them into the project tree. Returns false when it did not start.
    @discardableResult func findProjects(root: String?) -> Bool {
        guard !chat.isBusy else { showMessage("Claude is still answering. Try again in a moment."); return false }
        let everywhere = root == nil
        let place = everywhere ? "your home folder and your cloud drives" : root!
        guard confirmAction("Let Claude find your projects?\n\nProjectOS reads the folder names in \(place), a few levels deep, and sends that list to Claude through the Claude CLI on this Mac. Folder names only: no file names and nothing from inside your files.\n\nClaude then saves project shortcuts in ProjectOS. Nothing on your disk is moved or changed.\(everywhere ? "\n\nmacOS may ask to let ProjectOS look in Desktop, Documents, Downloads and your cloud drive." : "")") else { return false }
        if chat.view.isHidden { toggleChat() }
        statusLabel.stringValue = "Reading folder names..."
        let roots = everywhere ? homeScanRoots() : [(path: root!, depth: 4)]
        Thread.detachNewThread {
            let scan = scanFolders(roots: roots, maxLines: 1400)
            Task { @MainActor in
                self.statusLabel.stringValue = "Read \(scan.count) folder names. Claude is building the project tree..."
                let note = "[Folder scan of \(place). One folder per line: path | marker files found there | items inside | last changed. \(scan.count) folders\(scan.cutShort ? ", list cut short" : "").]\n"
                self.chat.ask(everywhere ? "Find my projects and build my project tree." : "Find the projects inside \(place) and add them to my project tree.",
                              attachment: note + scan.text)
            }
        }
        return true
    }

    /// Clears a "Claude is working" line from the status bar once the answer is in
    func chatFinished(_ text: String?) {
        if !busy && (statusLabel.stringValue.hasPrefix("Read ") || statusLabel.stringValue.hasPrefix("Reading ")) {
            statusLabel.stringValue = text ?? "Ready"
        }
    }

    func toggleChat() {
        chat.view.isHidden.toggle()
        UserDefaults.standard.set(chat.view.isHidden, forKey: "chatHidden")
        if !chat.view.isHidden { chat.focus() }
    }

    func askClaude() {
        if chat.view.isHidden { toggleChat() } else { chat.focus() }
    }

    func refreshPanes() { for pane in panes { pane.refresh() } }

    /// F2: the two folders are read again, and so are the folder names the search uses
    func refreshEverything() {
        refreshPanes()
        FolderIndex.shared.markStale()
        if isSearching { runSearch(searchText) }
    }

    // ----- copy and move -----

    /// Returns why a transfer cannot run, or nothing when it can
    private func problem(with t: TransferSpec) -> String? {
        guard isFolder(t.destination), let target = fileID(t.destination) else { return "The destination folder does not exist." }
        if t.kind != .zip, let source = fileID(t.source), source == target {
            return "Both panes show the same folder. Open a different folder in the other pane."
        }
        for item in t.items {
            guard lexists(item.path) else { return "'\(item.name)' is no longer in \(t.source)." }
            guard item.isDir, t.kind != .zip, let folder = fileID(item.path) else { continue }
            // Walk up from the destination: meeting the folder itself means it would go into itself
            var up = t.destination
            while true {
                if let id = fileID(up), id == folder { return "Cannot \(t.kind.verb.lowercased()) '\(item.name)' into itself." }
                if up == "/" { break }
                up = (up as NSString).deletingLastPathComponent
            }
        }
        return nil
    }

    /// Asks for confirmation, then runs the transfer now or adds it to the queue
    /// While the search results lie over the left panel its folder cannot be seen, so nothing is sent to or from it
    private func searchIsClear() -> Bool {
        guard isSearching else { return true }
        showMessage("The search results are lying over the left panel, so its folder is hidden.\n\nPress Esc to close the search, then try again.")
        return false
    }

    func startTransfer(move: Bool) {
        guard searchIsClear() else { return }
        let pane: Pane = active
        let items = pane.chosen().map { $0.item }
        guard !items.isEmpty else { showMessage("Tick or highlight the files or folders first."); return }

        var t = TransferSpec(kind: move ? .move : .copy, items: items, source: pane.path, destination: other.path)
        t.mirror = !move && mirrorBox.state == .on && items.contains { $0.isDir }
        submit(&t, clearing: pane)
    }

    /// Checks the transfer, asks when something could be lost, then runs it now or adds it to the queue
    private func submit(_ t: inout TransferSpec, clearing pane: Pane?) {
        let move = t.kind == .move
        let items = t.items
        t.newer = newerBox.state == .on
        t.log = logBox.state == .on
        if let problem = problem(with: t) { showMessage(problem); return }

        // A name also counts as existing when an earlier transfer is about to put it there
        var pending = Set<String>()
        for earlier in ([current].compactMap { $0 } + waiting) where earlier.destination == t.destination {
            for item in earlier.items { pending.insert(item.name) }
        }
        let existing = items.filter { pending.contains($0.name) || lexists(joinPath(t.destination, $0.name)) }.count
        var names = items.prefix(8).map { "  " + $0.name }.joined(separator: "\n")
        if items.count > 8 { names += "\n  ... and \(items.count - 8) more" }
        var question = "\(t.kind.verb) \(items.count) item(s):\n\(names)\n\nTo: \(t.destination)"
        if existing > 0 {
            let rule = t.newer ? "They are replaced only where the source is newer or the same age." : "Files with the same name will be overwritten."
            question += "\n\n\(existing) already exist there. \(rule)"
        }
        if t.mirror { question += "\n\nMIRROR IS ON: files inside the destination folders that are not in the source will be DELETED." }
        if busy { question += "\n\nAnother transfer is running, so this one will be added to the queue." }
        // A plain copy with "only if newer" cannot lose anything newer, so it does not ask
        let ask = move || t.mirror || !t.newer
        if ask && !confirmAction(question) { return }

        enqueue(&t, from: pane)
    }

    /// Zips the selection into the other pane's folder; an existing zip is never overwritten
    func startZip() {
        guard searchIsClear() else { return }
        let pane: Pane = active
        let items = pane.chosen().map { $0.item }
        guard !items.isEmpty else { showMessage("Tick or highlight the files or folders first."); return }
        var t = TransferSpec(kind: .zip, items: items, source: pane.path, destination: other.path)
        t.newer = false
        t.log = logBox.state == .on
        if let problem = problem(with: t) { showMessage(problem); return }
        enqueue(&t, from: pane)
    }

    private func enqueue(_ t: inout TransferSpec, from pane: Pane?) {
        let what = t.items.count == 1 ? t.items[0].name : "\(t.items.count) items"
        t.title = "\(t.kind.verb) \(what)  ->  \(t.destination)"
        waiting.append(t)
        // Clear the selection so the next one starts fresh
        pane?.clearSelection()
        if busy { updateQueue() } else { startNextTransfer() }
    }

    private func startNextTransfer() {
        while !waiting.isEmpty {
            let t = waiting.removeFirst()
            // Folders may have changed while this one waited
            if let problem = problem(with: t) { showMessage("Skipped: \(t.title)\n\n\(problem)"); continue }
            current = t
            let engine = Engine(t)
            self.engine = engine
            setBusy(true)
            engine.start()
            showProgress()
            return
        }
        current = nil
        engine = nil
        setBusy(false)
    }

    private func showProgress() {
        guard let t = current, let engine = engine else { return }
        let now = engine.snapshot
        let verb = t.kind.verb
        let queued = waiting.isEmpty ? "" : ", \(waiting.count) waiting"
        var text: String
        if now.phase == .scanning || now.total <= 0 {
            progress.isIndeterminate = true
            progress.startAnimation(nil)
            text = now.phase == .scanning ? "\(verb): measuring size..." : "\(verb): working..."
            window.title = "ProjectOS"
            NSApp.dockTile.badgeLabel = nil
        } else {
            // Hold at 99 until the job really ends
            let percent = min(99, Int(100 * now.done / now.total))
            let elapsed = Date().timeIntervalSince(now.workStart)
            var eta = "estimating time..."
            var speed = ""
            if now.done > 0 && elapsed >= 1 { speed = "\(formatSize(Int64(Double(now.done) / elapsed)))/s, " }
            if percent >= 99 { eta = "finishing..." }
            else if now.done > 0 && elapsed >= 3 {
                eta = "about " + formatTime(elapsed * Double(now.total - now.done) / Double(now.done)) + " left"
            }
            text = "\(verb): \(percent)% - \(formatSize(min(now.done, now.total))) of \(formatSize(now.total)), \(speed)\(eta)"
            progress.isIndeterminate = false
            progress.doubleValue = Double(percent)
            window.title = "\(percent)% - ProjectOS"
            NSApp.dockTile.badgeLabel = "\(percent)%"
        }
        statusLabel.stringValue = text + queued
    }

    @objc private func stepTransfer() {
        guard let engine = engine, let done = current else { return }
        if !engine.isDone { showProgress(); return }

        let result = engine.result
        let bytes = engine.snapshot.done
        let seconds = String(format: "%.1f", result.seconds)
        let left = done.kind == .move ? done.items.filter { lexists($0.path) }.count : 0
        var text = "\(done.kind.verb) done in \(seconds) s"
        if bytes > 0 && result.seconds > 0 { text += " at \(formatSize(Int64(Double(bytes) / result.seconds)))/s" }
        if result.older > 0 { text += ". \(result.older) newer file(s) in the destination were kept" }
        if result.purged > 0 { text += ". Mirror removed \(result.purged) extra item(s)" }
        var warning: String?
        if result.failures > 0 {
            text = "\(done.kind.verb) finished with errors."
            if let log = result.logPath { text += " Details: \(log)" } else { text += " Tick 'Write log file' and repeat to see details." }
            var details = result.errors.prefix(5).joined(separator: "\n")
            if result.failures > 5 { details += "\n... and \(result.failures - 5) more" }
            warning = "\(done.title)\n\n\(text)\n\n\(details)"
        } else if left > 0 {
            text = "Move done in \(seconds) s, but \(left) item(s) still have content in the source."
            warning = "\(done.title)\n\n\(text)"
        }

        // Start the next one before any message box, so the queue does not wait for a click
        self.engine = nil
        startNextTransfer()
        refreshPanes()
        if !busy {
            statusLabel.stringValue = text
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        if let warning = warning { showMessage(warning) }
    }

    // ----- queue -----

    private func updateQueue() {
        queueTable.reloadData()
        if current != nil { showProgress() }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { (current == nil ? 0 : 1) + waiting.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("queue")
        let label = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField) ?? {
            let made = NSTextField(labelWithString: "")
            made.identifier = id
            made.font = .systemFont(ofSize: 11)
            made.lineBreakMode = .byTruncatingMiddle
            return made
        }()
        let offset = current == nil ? 0 : 1
        if row == 0, let running = current { label.stringValue = "Running:  \(running.title)" }
        else if row - offset >= 0 && row - offset < waiting.count { label.stringValue = "Waiting:  \(waiting[row - offset].title)" }
        return label
    }

    @objc private func queueDoubleClicked() {
        // Row 0 is the running transfer; Cancel stops that one
        let index = queueTable.clickedRow - 1
        guard current != nil, index >= 0, index < waiting.count else { return }
        let title = waiting[index].title
        guard confirmAction("Remove from the queue?\n\n\(title)") else { return }
        // The queue can move on while the question is open
        if let still = waiting.firstIndex(where: { $0.title == title }) { waiting.remove(at: still); updateQueue() }
    }

    private func stopTransfer() {
        guard busy else { return }
        waiting.removeAll()
        if let engine = engine {
            engine.cancel()
            engine.wait()
        }
        engine = nil
        current = nil
        setBusy(false)
        refreshPanes()
        statusLabel.stringValue = "Cancelled. Files already copied stay where they are; run it again to finish."
    }

    func requestCancel() {
        guard busy else { return }
        var text = "Cancel the running transfer?"
        if !waiting.isEmpty { text = "Cancel the running transfer and the \(waiting.count) waiting in the queue?" }
        if confirmAction(text) { stopTransfer() }
    }

    private func setBusy(_ value: Bool) {
        busy = value
        progress.isHidden = !value
        cancelButton.isEnabled = value
        queueScroll.isHidden = !value
        if value {
            if timer == nil {
                let made = Timer(timeInterval: 0.2, target: self, selector: #selector(stepTransfer), userInfo: nil, repeats: true)
                RunLoop.main.add(made, forMode: .common)
                timer = made
            }
        } else {
            timer?.invalidate()
            timer = nil
            progress.stopAnimation(nil)
            window.title = "ProjectOS"
            NSApp.dockTile.badgeLabel = nil
        }
        updateQueue()
    }

    // ----- other actions -----

    func newFolder() {
        guard !active.showsSearch else { return }
        guard let name = askText("New folder", "Name of the new folder:"), !name.isEmpty else { return }
        if name.contains("/") || name == "." || name == ".." { showMessage("That name has characters macOS does not allow."); return }
        if mkdir(joinPath(active.path, name), 0o755) != 0 {
            showMessage("Cannot create folder:\n\(errnoText())")
            return
        }
        active.refresh()
        active.open(active.path, focus: name)
    }

    /// F8: asks first, then moves the ticked or highlighted items to the Trash, where they can be put back
    func deleteChosen() {
        let pane: Pane = active
        delete(pane.chosen().map { $0.item }, in: pane)
    }

    func delete(_ items: [Item], in pane: Pane) {
        guard !pane.showsSearch else { return }
        guard !items.isEmpty else { showMessage("Tick or highlight the files or folders first."); return }
        for t in ([current].compactMap { $0 } + waiting) where t.source == pane.path || t.destination == pane.path {
            showMessage("A transfer is using this folder. Wait for it to finish, or cancel it, before you delete here.")
            return
        }
        func list(_ some: [Item]) -> String {
            var names = some.prefix(8).map { "  " + $0.name }.joined(separator: "\n")
            if some.count > 8 { names += "\n  ... and \(some.count - 8) more" }
            return names
        }
        let folders = items.filter { $0.isDir }.count
        var question = "Move \(items.count) item(s) to the Trash?\n\(list(items))\n\nFrom: \(pane.path)"
        if folders > 0 { question += "\n\n\(folders) of them \(folders == 1 ? "is a folder" : "are folders"), with everything inside." }
        guard confirmAction(question) else { return }

        var trashed = 0, erased = 0
        var noTrash: [Item] = []
        var problems: [String] = []
        for item in items {
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                trashed += 1
            } catch {
                let problem = error as NSError
                if problem.domain == NSCocoaErrorDomain && problem.code == NSFeatureUnsupportedError { noTrash.append(item) }
                else { problems.append("\(item.name): \(error.localizedDescription)") }
            }
        }
        // Some network and external disks have no Trash, so deleting there is for good and gets its own question
        if !noTrash.isEmpty && confirmAction("This disk has no Trash.\n\nDelete \(noTrash.count) item(s) for good?\n\(list(noTrash))\n\nThis cannot be undone.") {
            for item in noTrash {
                do { try FileManager.default.removeItem(atPath: item.path); erased += 1 }
                catch { problems.append("\(item.name): \(error.localizedDescription)") }
            }
        }
        pane.clearSelection()
        refreshPanes()
        var text = trashed > 0 ? "Moved \(trashed) item(s) to the Trash." : ""
        if erased > 0 { text += (text.isEmpty ? "" : " ") + "Deleted \(erased) item(s) for good." }
        if text.isEmpty { text = "Nothing was deleted." }
        if !busy { statusLabel.stringValue = text }
        if !problems.isEmpty {
            var details = problems.prefix(5).joined(separator: "\n")
            if problems.count > 5 { details += "\n... and \(problems.count - 5) more" }
            showMessage("Some items could not be deleted:\n\n\(details)")
        }
    }

    func editFile() {
        guard let entry = active.focused, !entry.isDir else { return }
        let editor = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: entry.path)], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }

    func revealInFinder() {
        if let entry = active.focused { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)]) }
        else { NSWorkspace.shared.open(URL(fileURLWithPath: active.path)) }
    }

    /// macOS itself connects and asks for any password, so it never goes through ProjectOS
    func connectNetwork() {
        let side = active === panes[0] ? "left" : "right"
        let recent = UserDefaults.standard.stringArray(forKey: "recentServers") ?? []
        let alert = NSAlert()
        alert.messageText = "Connect to server"
        alert.informativeText = "Server address, as in Finder's Connect to Server (Cmd+K). For example smb://MYNAS/share or 192.168.1.20.\nIt opens in the \(side) panel. macOS asks for the name and password itself."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        let box = NSComboBox(frame: NSRect(x: 0, y: 0, width: 360, height: 26))
        box.addItems(withObjectValues: recent)
        box.stringValue = recent.first ?? "smb://"
        box.completes = true
        alert.accessoryView = box
        alert.window.initialFirstResponder = box
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        connect(to: box.stringValue)
    }

    /// Tidies what was typed: \\NAS\share and plain names become smb://NAS/share
    static func serverAddress(_ typed: String) -> String? {
        var address = typed.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        if address.isEmpty || address == "smb://" { return nil }
        if !address.contains("://") {
            while address.hasPrefix("/") { address.removeFirst() }
            address = "smb://" + address
        }
        return address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? address
    }

    func connect(to typed: String) {
        guard let address = AppController.serverAddress(typed), let url = URL(string: address), url.host != nil else {
            showMessage("That address is not valid:\n\(typed)")
            return
        }
        var recent = UserDefaults.standard.stringArray(forKey: "recentServers") ?? []
        recent.removeAll { $0.lowercased() == address.lowercased() }
        recent.insert(address, at: 0)
        UserDefaults.standard.set(Array(recent.prefix(10)), forKey: "recentServers")

        // A share that is connected already just opens in the panel
        func tidy(_ u: URL) -> String { ((u.host ?? "") + "/" + u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased() }
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeURLForRemountingKey], options: []) ?? []
        for volume in mounted {
            if let remount = try? volume.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting, tidy(remount) == tidy(url) {
                active.open(volume.path)
                window.makeFirstResponder(active.table)
                statusLabel.stringValue = "Connected: \(volume.path)"
                return
            }
        }
        networkPane = active
        statusLabel.stringValue = "Connecting to \(address) ... macOS may ask for a name and password."
        if !NSWorkspace.shared.open(url) { showMessage("macOS could not open:\n\(address)"); networkPane = nil }
    }

    @objc private func volumeMounted(_ note: Notification) {
        for pane in panes { pane.setVolumes() }
        guard let pane = networkPane, let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        networkPane = nil
        pane.open(url.path)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(pane.table)
        statusLabel.stringValue = "Connected: \(url.path)"
    }

    @objc private func volumeGone(_ note: Notification) { refreshPanes() }

    func showKeys() {
        showMessage("Return open, Delete up, Tab other side.\nSpace marks a file. Right-click opens a menu: copy, paste, copy path, size and more.\nCmd+F find folders by project or domain name, Shift+Cmd+F search history, Esc closes the search.\nCmd+C copy and Cmd+V paste files, Option+Cmd+C copy the path.\nF2 refresh, F3 view, F4 edit, F5 copy, F6 move, F7 new folder, F8 delete (to the Trash), F9 zip, Esc cancel.\nCmd+Delete also deletes, Cmd+Q quits.\nProjects above each panel: your project shortcuts, which Claude can build.\nCmd+K connect to a server or NAS, as in Finder.\nCmd+J ask Claude, Shift+Cmd+J show or hide the chat.\n\nOn a MacBook, hold fn while you press an F key, or click the buttons along the bottom.")
    }

    // ----- window -----

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildWindow()
        let home = NSHomeDirectory()
        panes[0].open(home)
        panes[1].open(home)
        setActive(panes[0])
        setBusy(false)

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(volumeMounted(_:)), name: NSWorkspace.didMountNotification, object: nil)
        center.addObserver(self, selector: #selector(volumeGone(_:)), name: NSWorkspace.didUnmountNotification, object: nil)

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [unowned self] event in
            if event.keyCode == 53 && self.chat.isListening && NSApp.modalWindow == nil {
                self.chat.stopListening()
                return nil
            }
            if event.keyCode == 53 && self.chat.isBusy && self.chat.inputHasFocus && NSApp.modalWindow == nil {
                self.chat.stop()
                return nil
            }
            // Esc closes the folder search
            if event.keyCode == 53 && self.isSearching && NSApp.modalWindow == nil && event.window === self.window {
                self.closeSearch()
                return nil
            }
            // Esc cancels the running transfer, unless a path is being typed or a question is open
            if event.keyCode == 53 && self.busy && NSApp.modalWindow == nil && event.window === self.window
                && !(self.window.firstResponder is NSTextView) {
                self.requestCancel()
                return nil
            }
            return event
        }

        if CommandLine.arguments.contains("--mic-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [unowned self] in
                if self.chat.view.isHidden { self.toggleChat() }
                self.chat.startListening()
            }
            // The self-check only listens for a few seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [unowned self] in self.chat.stopListening() }
        }
        if let script = testScript {
            script.begin(self)
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        window.makeFirstResponder(panes[0].table)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy {
            guard confirmAction("Transfers are still running or waiting. Cancel them and close?") else { return .terminateCancel }
            stopTransfer()
        }
        return .terminateNow
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if busy {
            guard confirmAction("Transfers are still running or waiting. Cancel them and close?") else { return false }
            stopTransfer()
        }
        return true
    }

    private func buildMenu() {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let top = NSMenuItem()
            let menu = NSMenu(title: title)
            for item in items { menu.addItem(item) }
            top.submenu = menu
            bar.addItem(top)
        }
        add("ProjectOS", [
            ClosureMenuItem("About ProjectOS") { NSApp.orderFrontStandardAboutPanel(nil) },
            .separator(),
            NSMenuItem(title: "Hide ProjectOS", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            NSMenuItem(title: "Quit ProjectOS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
        ])
        add("Files", [
            ClosureMenuItem("View", key: functionKey(NSF3FunctionKey)) { [unowned self] in self.active.openFocused() },
            ClosureMenuItem("Edit", key: functionKey(NSF4FunctionKey)) { [unowned self] in self.editFile() },
            ClosureMenuItem("Copy", key: functionKey(NSF5FunctionKey)) { [unowned self] in self.startTransfer(move: false) },
            ClosureMenuItem("Move", key: functionKey(NSF6FunctionKey)) { [unowned self] in self.startTransfer(move: true) },
            ClosureMenuItem("New folder", key: functionKey(NSF7FunctionKey)) { [unowned self] in self.newFolder() },
            ClosureMenuItem("Delete (move to Trash)", key: functionKey(NSF8FunctionKey)) { [unowned self] in self.deleteChosen() },
            ClosureMenuItem("Zip", key: functionKey(NSF9FunctionKey)) { [unowned self] in self.startZip() },
        ])
        add("Edit", [
            NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
            .separator(),
            ClosureMenuItem("Copy path", key: "c", modifiers: [.command, .option]) { [unowned self] in
                let chosen = self.active.chosen().map { $0.path }
                self.copyPaths(chosen.isEmpty ? [self.active.path] : chosen)
            },
            ClosureMenuItem("Get size") { [unowned self] in
                let chosen = self.active.chosen().map { $0.path }
                self.measure(chosen.isEmpty ? [self.active.path] : chosen, in: self.active)
            },
            ClosureMenuItem("Send to Claude") { [unowned self] in
                let chosen = self.active.chosen().map { $0.path }
                self.sendToClaude(chosen.isEmpty ? [self.active.path] : chosen)
            },
        ])
        add("Find", [
            ClosureMenuItem("Find folders...", key: "f", modifiers: [.command]) { [unowned self] in self.focusSearch() },
            ClosureMenuItem("Search history", key: "f", modifiers: [.command, .shift]) { [unowned self] in self.showHistory() },
            ClosureMenuItem("Close the search") { [unowned self] in self.closeSearch() },
        ])
        add("Net", [ClosureMenuItem("Connect to server...", key: "k", modifiers: [.command]) { [unowned self] in self.connectNetwork() }])
        add("Mark", [
            ClosureMenuItem("Mark all") { [unowned self] in self.active.setMarks(true) },
            ClosureMenuItem("Unmark all") { [unowned self] in self.active.setMarks(false) },
        ])
        add("Show", [
            ClosureMenuItem("Refresh", key: functionKey(NSF2FunctionKey)) { [unowned self] in self.refreshEverything() },
            ClosureMenuItem("Show in Finder", key: "r", modifiers: [.command, .shift]) { [unowned self] in self.revealInFinder() },
            .separator(),
            ClosureMenuItem("Ask Claude", key: "j", modifiers: [.command]) { [unowned self] in self.askClaude() },
            ClosureMenuItem("Show or hide the Claude chat", key: "j", modifiers: [.command, .shift]) { [unowned self] in self.toggleChat() },
        ])
        add("Help", [ClosureMenuItem("Keys") { [unowned self] in self.showKeys() }])
        NSApp.mainMenu = bar
    }

    private func row(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = spacing
        return stack
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "ProjectOS"
        window.minSize = NSSize(width: 900, height: 680)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("ProjectOSMain")

        panes = [Pane(app: self), Pane(app: self)]

        let toolbar = row([
            ClosureButton("Refresh") { [unowned self] in self.refreshEverything() },
            ClosureButton("Zip") { [unowned self] in self.startZip() },
            ClosureButton("Mark all") { [unowned self] in self.active.setMarks(true) },
            ClosureButton("Unmark all") { [unowned self] in self.active.setMarks(false) },
            ClosureButton("Connect to server") { [unowned self] in self.connectNetwork() },
            ClosureButton("Claude chat") { [unowned self] in self.toggleChat() },
        ])
        for case let button as NSButton in toolbar.arrangedSubviews { button.controlSize = .small; button.font = .systemFont(ofSize: 11) }

        // Folder search, on the right of the top bar. Plain name matching on this Mac: no AI.
        searchField.placeholderString = "Find a project or domain folder"
        searchField.font = .systemFont(ofSize: 12)
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchFieldFired)
        searchField.sendsSearchStringImmediately = true
        searchField.toolTip = "Find folders by project or domain name (Cmd+F). The folders show on the left; click one to open it on the right."
        searchField.setAccessibilityLabel("Find folders")
        historyButton = ClosureButton("") { [unowned self] in self.showHistory() }
        historyButton.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Search history")
        historyButton.imagePosition = .imageOnly
        historyButton.controlSize = .small
        historyButton.toolTip = "Search history: your recent searches and the folders you opened from them (Shift+Cmd+F)"
        historyButton.setAccessibilityLabel("Search history")
        let gap = NSView()
        gap.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        gap.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        for view in [gap, searchField, historyButton] as [NSView] { toolbar.addArrangedSubview(view) }
        results = SearchResults(app: self)

        let both = row([panes[0].view, panes[1].view], spacing: 8)
        both.distribution = .fillEqually

        newerBox.state = .on
        cancelButton = ClosureButton("Esc Cancel") { [unowned self] in self.requestCancel() }
        cancelButton.controlSize = .small
        let options = row([newerBox, mirrorBox, logBox, cancelButton], spacing: 16)
        for box in [newerBox, mirrorBox, logBox] { box.font = .systemFont(ofSize: 12) }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("queue"))
        queueTable.addTableColumn(column)
        queueTable.headerView = nil
        queueTable.rowHeight = 17
        queueTable.dataSource = self
        queueTable.delegate = self
        queueTable.target = self
        queueTable.doubleAction = #selector(queueDoubleClicked)
        queueTable.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        queueScroll.documentView = queueTable
        queueScroll.hasVerticalScroller = true
        queueScroll.borderType = .bezelBorder

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.style = .bar
        progress.minValue = 0
        progress.maxValue = 100
        progress.controlSize = .small
        let status = row([statusLabel, progress])

        let keys = row([
            ClosureButton("F3 View") { [unowned self] in self.active.openFocused() },
            ClosureButton("F4 Edit") { [unowned self] in self.editFile() },
            ClosureButton("F5 Copy") { [unowned self] in self.startTransfer(move: false) },
            ClosureButton("F6 Move") { [unowned self] in self.startTransfer(move: true) },
            ClosureButton("F7 NewFolder") { [unowned self] in self.newFolder() },
            ClosureButton("F8 Delete") { [unowned self] in self.deleteChosen() },
            ClosureButton("F9 Zip") { [unowned self] in self.startZip() },
        ], spacing: 4)
        keys.distribution = .fillEqually

        chat = ChatPanel(app: self)
        chat.view.isHidden = UserDefaults.standard.bool(forKey: "chatHidden")

        let main = NSStackView(views: [toolbar, both, chat.view, options, queueScroll, status, keys])
        main.orientation = .vertical
        main.alignment = .leading
        main.spacing = 6
        main.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        main.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(main)
        window.contentView = content
        NSLayoutConstraint.activate([
            main.leadingAnchor.constraint(equalTo: content.leadingAnchor), main.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            main.topAnchor.constraint(equalTo: content.topAnchor), main.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            toolbar.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -16),
            searchField.widthAnchor.constraint(equalToConstant: 290),
            both.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -16),
            chat.view.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -16),
            queueScroll.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -16),
            status.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -16),
            keys.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -16),
            queueScroll.heightAnchor.constraint(equalToConstant: 70),
            progress.widthAnchor.constraint(equalToConstant: 220),
        ])
        both.setContentHuggingPriority(.defaultLow, for: .vertical)
        both.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    // ----- hooks for the scripted test -----

    var statusText: String { statusLabel.stringValue }
    var queueRows: Int { numberOfRows(in: queueTable) }
    func pressFunctionKey(_ code: Int, keyCode: UInt16) -> Bool {
        let key = functionKey(code)
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: key,
                                           charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode) else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }
    func setOptions(newer: Bool, mirror: Bool, log: Bool) {
        newerBox.state = newer ? .on : .off
        mirrorBox.state = mirror ? .on : .off
        logBox.state = log ? .on : .off
    }
    func snapshot(to path: String) {
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
