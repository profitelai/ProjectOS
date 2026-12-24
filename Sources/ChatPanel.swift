// ProjectOS for macOS - the chat strip under the two panels
import AppKit

private enum ChatLine {
    case user(String)
    case claude(String)
    case note(String)
}

@MainActor final class ChatPanel: NSObject, NSTextFieldDelegate {
    static let system = """
    You are the assistant inside ProjectOS, a two-panel file copy tool on a Mac. There is a left panel and a right panel, each showing one folder. \
    The user ticks files in one panel and sends them to the folder shown in the other panel: F5 copies, F6 moves, F9 zips, F7 makes a new folder, F8 moves the ticked items to the Trash. \
    With each message you get the current state of both panels: the folder, and each item with its size, date and whether it is ticked ([x]). \
    You see names, sizes and dates only. You never see what is inside a file.

    Answer briefly, in plain text with no markdown. Use the same language as the user.

    You cannot copy, move, zip, rename or delete anything. The user does that with the keys above. Never claim that you did.

    You can do three things for the user by adding action lines at the very end of your reply, each on its own line:
    <projectos>{"action":"open","side":"left","path":"/absolute/path/of/a/folder"}</projectos>
    <projectos>{"action":"mark","side":"left","names":["exact name one","exact name two"]}</projectos>
    <projectos>{"action":"mark","side":"right","pattern":"*.pdf"}</projectos>
    <projectos>{"action":"unmark","side":"left"}</projectos>
    <projectos>{"action":"sort","side":"left","by":"size","order":"desc"}</projectos>

    "side" is "left" or "right". "mark" ticks items and "unmark" unticks them; give exact names from the list, or a pattern with * and ?, or both. \
    "unmark" with no names and no pattern unticks everything on that side. "open" shows a folder in that panel; ~ means the home folder. \
    "sort" orders a panel by "name", "ext", "size" or "date", with "order" "asc" or "desc"; the user can do the same by clicking a column header. \
    Add an action only when the user asks for it or clearly wants it. Say in one short sentence what the action does, and which key to press next when that helps. \
    When a list says more items are not listed, use a pattern to reach them.

    PROJECTS. ProjectOS keeps a tree of project shortcuts: a name, a group and a folder. The user reaches them with the Projects button above each panel, \
    so they do not get lost between many folders. You get the saved list with each message. To go to a project, use the open action with its folder. \
    A shortcut is only a bookmark inside ProjectOS: nothing on disk is created, moved or changed.
    <projectos>{"action":"add_projects","projects":[{"group":"Clients","name":"Acme site","path":"~/Work/acme"}]}</projectos>
    <projectos>{"action":"remove_projects","paths":["~/Work/old"],"names":["Old thing"]}</projectos>
    <projectos>{"action":"scan_projects"}</projectos>
    add_projects adds shortcuts, or updates the name and group of ones already saved (matched by folder). A group may nest with a slash, like "Clients/Acme". \
    Only add folders you have seen in a panel list, in the saved list or in a folder scan. Never invent a path.
    If the user wants you to find or organise their projects and this message has no [Folder scan], add the scan_projects action and nothing else: \
    ProjectOS then asks the user, reads the folder names and sends you the scan.
    When a message has a [Folder scan], build a tidy project tree from it. Pick the folders that are real working projects: clients, products, sites, tools, \
    code repositories, course or document sets. Folders with marker files such as .git, package.json, CLAUDE.md or README.md are usually projects. \
    Skip system, cache, backup, installer and loose download clutter. Give each a short clear name and sort them into 4 to 10 groups that fit how this person works. \
    Where a project holds a library of sub-projects (for example one folder per client), add those too, under a nested group. \
    Write two to four short sentences on how you grouped things, then put ALL shortcuts in ONE add_projects action.
    """

    let view = NSView()
    private let transcript = NSTextView()
    private let scroll = NSScrollView()
    private let input = NSTextField()
    private var sendButton: ClosureButton!
    private var micButton: ClosureButton!
    private let dictation = Dictation()
    private var liveText = ""      // the phrase still being spoken, shown at the end of the box
    private let askHint = "Ask Claude, for example: tick all the PDFs on the left"
    private let findHint = "Search folders: type or say a project or domain name, then press Return"
    private var hint: String { searchMode ? findHint : askHint }
    private let modeSwitch = NSSegmentedControl(labels: ["Claude", "Search"], trackingMode: .selectOne, target: nil, action: nil)
    /// When on, the box finds folders by name instead of asking Claude. No AI is used for that.
    private(set) var searchMode = false
    private let modelMenu = NSPopUpButton()
    private let shareBox = NSButton(checkboxWithTitle: "Let Claude see both file lists", target: nil, action: nil)
    private let models = [("Haiku (fastest)", "haiku"), ("Sonnet", "sonnet"), ("Opus (deepest)", "opus")]

    private unowned let app: AppController
    private var lines: [ChatLine] = []
    private var streaming: String?
    private var runner: ClaudeCLI?
    private var attachment: String?

    var isBusy: Bool { runner != nil }
    private(set) var lastReply = ""
    private(set) var lastNotes: [String] = []
    var inputHasFocus: Bool { input.currentEditor() != nil }
    var hasMic: Bool { micButton.image != nil && micButton.superview != nil }
    var isListening: Bool { dictation.isListening }
    func stopListening() { dictation.stop() }
    func startListening() { if !dictation.isListening { dictation.start() } }

    init(app: AppController) {
        self.app = app
        super.init()

        transcript.isEditable = false
        transcript.isSelectable = true
        transcript.drawsBackground = true
        transcript.backgroundColor = .textBackgroundColor
        transcript.textContainerInset = NSSize(width: 4, height: 4)
        transcript.isVerticallyResizable = true
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        scroll.documentView = transcript
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        input.placeholderString = hint
        input.font = .systemFont(ofSize: 13)
        // Two lines, so a spoken question can be read back before it is sent
        input.usesSingleLineMode = false
        input.cell?.wraps = true
        input.cell?.isScrollable = false
        input.lineBreakMode = .byWordWrapping
        input.maximumNumberOfLines = 2
        input.target = self
        input.action = #selector(inputEntered)
        input.delegate = self

        modeSwitch.selectedSegment = 0
        modeSwitch.controlSize = .small
        modeSwitch.font = .boldSystemFont(ofSize: 11)
        modeSwitch.target = self
        modeSwitch.action = #selector(modeChanged)
        modeSwitch.toolTip = "Claude: ask a question. Search: find folders by project or domain name, typed or spoken."
        modeSwitch.setContentHuggingPriority(.required, for: .horizontal)

        // The mic: click, speak, and the words are written into the box. Click again, or pause, to finish.
        micButton = ClosureButton("") { [unowned self] in self.dictation.toggle() }
        micButton.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Speak your question")
        micButton.imagePosition = .imageOnly
        micButton.controlSize = .small
        micButton.toolTip = "Speak your question. The mic stays on until you click it again. You can type while it is on. Press Return to send."
        micButton.setAccessibilityLabel("Speak your question")
        dictation.onState = { [unowned self] listening in
            self.liveText = ""
            self.micButton.image = NSImage(systemSymbolName: listening ? "mic.fill" : "mic", accessibilityDescription: "Speak your question")
            self.micButton.contentTintColor = listening ? .systemRed : nil
            self.input.placeholderString = listening ? "Listening... speak now. Click the mic again when you are done." : self.hint
        }
        dictation.onLive = { [unowned self] spoken in self.write(spoken, settled: false) }
        dictation.onFinal = { [unowned self] spoken in self.write(spoken, settled: true) }
        dictation.onStatus = { [unowned self] text in self.input.placeholderString = text }
        dictation.hints = { [unowned self] in self.app.spokenNames() }
        dictation.onProblem = { [unowned self] problem in
            self.lines.append(.note(problem))
            self.render()
        }

        sendButton = ClosureButton("Send") { [unowned self] in if self.isBusy && !self.searchMode { self.stop() } else { self.send() } }
        sendButton.controlSize = .small
        for (title, _) in models { modelMenu.addItem(withTitle: title) }
        modelMenu.controlSize = .small
        modelMenu.font = .systemFont(ofSize: 11)
        let saved = UserDefaults.standard.string(forKey: "chatModel") ?? "sonnet"
        modelMenu.selectItem(at: models.firstIndex { $0.1 == saved } ?? 1)
        modelMenu.target = self
        modelMenu.action = #selector(modelChanged)
        shareBox.font = .systemFont(ofSize: 11)
        shareBox.controlSize = .small
        shareBox.state = UserDefaults.standard.object(forKey: "chatShare") as? Bool == false ? .off : .on
        shareBox.target = self
        shareBox.action = #selector(shareChanged)
        shareBox.toolTip = "Names, sizes and dates of the items in the two panels are sent with your question. File contents are never sent."
        let clear = ClosureButton("Clear") { [unowned self] in self.clear() }
        clear.controlSize = .small

        let row = NSStackView(views: [modeSwitch, input, micButton, sendButton, modelMenu, shareBox, clear])
        row.orientation = .horizontal
        row.spacing = 6
        input.setContentHuggingPriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [scroll, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor), stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor), row.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 156),
            input.heightAnchor.constraint(equalToConstant: 40),
        ])
        render()
    }

    func focus() { view.window?.makeFirstResponder(input) }

    /// Puts spoken words at the end of whatever is in the box, typed or spoken.
    /// A phrase still being spoken replaces its own earlier version; a settled phrase stays.
    func write(_ spoken: String, settled: Bool) {
        var text = input.stringValue
        if !liveText.isEmpty && text.hasSuffix(liveText) { text.removeLast(liveText.count) }
        var piece = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty && !text.isEmpty && !text.hasSuffix(" ") { piece = " " + piece }
        input.stringValue = text + piece
        liveText = settled ? "" : piece
        // Keep the typing point at the end, so typing carries on after the spoken words
        if let editor = input.currentEditor() { editor.selectedRange = NSRange(location: (input.stringValue as NSString).length, length: 0) }
        // A spoken search lists the folders while you speak
        if searchMode { app.runSearch(input.stringValue) }
    }
    var boxText: String { input.stringValue }
    func setBoxText(_ text: String) { input.stringValue = text }

    @objc private func inputEntered() { if searchMode || !isBusy { send() } }
    @objc private func modeChanged() { setMode(search: modeSwitch.selectedSegment == 1) }

    /// Turns the box into a folder search and back
    func setMode(search: Bool) {
        searchMode = search
        modeSwitch.selectedSegment = search ? 1 : 0
        if !dictation.isListening { input.placeholderString = hint }
        sendButton.title = search ? "Search" : (isBusy ? "Stop" : "Send")
        modelMenu.isHidden = search
        shareBox.isHidden = search
        focus()
    }

    /// Typing in search mode lists the folders as you go
    func controlTextDidChange(_ note: Notification) {
        if searchMode { app.runSearch(input.stringValue) }
    }

    /// Puts paths in the box, ready for a question about them
    func offer(_ paths: [String]) {
        setMode(search: false)
        var text = input.stringValue
        if !text.isEmpty && !text.hasSuffix(" ") { text += " " }
        input.stringValue = text + paths.map { "\"" + $0 + "\"" }.joined(separator: " ") + " "
        focus()
        if let editor = input.currentEditor() { editor.selectedRange = NSRange(location: (input.stringValue as NSString).length, length: 0) }
    }
    @objc private func modelChanged() { UserDefaults.standard.set(models[modelMenu.indexOfSelectedItem].1, forKey: "chatModel") }
    @objc private func shareChanged() { UserDefaults.standard.set(shareBox.state == .on, forKey: "chatShare") }

    private func clear() {
        guard !isBusy else { return }
        lines.removeAll()
        render()
    }

    // ----- asking -----

    func send() {
        guard searchMode else { ask(input.stringValue); return }
        let wanted = input.stringValue
        guard !wanted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        dictation.cancel()
        liveText = ""
        input.stringValue = ""
        app.commitSearch(wanted)
    }

    /// `attachment` is extra material for Claude that is not shown in the chat, such as a folder scan
    func ask(_ raw: String, attachment extra: String? = nil) {
        let question = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, runner == nil else { return }
        dictation.cancel()
        attachment = extra
        input.stringValue = ""
        lines.append(.user(question))
        streaming = ""
        let prompt = buildPrompt()
        let model = models[modelMenu.indexOfSelectedItem].1
        let cli = ClaudeCLI()
        runner = cli
        if !searchMode { sendButton.title = "Stop" }
        render()
        let system = ChatPanel.system
        Thread.detachNewThread {
            let outcome = cli.ask(prompt: prompt, system: system, model: model) { partial in
                Task { @MainActor in self.showPartial(partial, from: cli) }
            }
            Task { @MainActor in self.finish(outcome, from: cli) }
        }
    }

    func stop() { runner?.cancel() }

    /// The state of both panels, then the conversation so far, in the form the claude-cli-setup chat uses
    private func buildPrompt() -> String {
        var prompt = ""
        if shareBox.state == .on { prompt += app.chatContext() + "\n" }
        else { prompt += "[The user has chosen not to share the file lists. You cannot see the panels; say so if it matters.]\n\n" }
        prompt += ProjectStore.shared.describe(limit: 300) + "\n"
        if let extra = attachment {
            prompt += extra + "\n\n"
            attachment = nil
        }
        prompt += "[Conversation]\n"
        var turns: [String] = []
        for line in lines {
            switch line {
            case .user(let text): turns.append("User: " + text)
            case .claude(let text): turns.append("Assistant: " + text)
            case .note(let text): turns.append("(ProjectOS: " + text + ")")
            }
        }
        prompt += turns.suffix(24).joined(separator: "\n\n")
        return prompt + "\n\nRespond now with your next message."
    }

    private func showPartial(_ text: String, from cli: ClaudeCLI) {
        guard runner === cli else { return }
        var shown = ChatPanel.visible(text, partial: true)
        // A long action line (a whole project tree) takes a while to arrive
        if text.contains("<projectos") { shown += (shown.isEmpty ? "" : "\n") + "(writing the list... \(text.count - shown.count) characters so far)" }
        streaming = shown
        render()
    }

    private func finish(_ outcome: ChatOutcome, from cli: ClaudeCLI) {
        guard runner === cli else { return }
        runner = nil
        streaming = nil
        sendButton.title = searchMode ? "Search" : "Send"
        switch outcome {
        case .reply(let text):
            applyReply(text)
            app.chatFinished(lastNotes.first { $0.hasPrefix("Added ") })
        case .failure(let problem):
            lines.append(.note(problem))
            render()
            app.chatFinished("Claude did not finish. See the chat.")
        }
    }

    // ----- replies and actions -----

    /// The text a person should read: action lines taken out
    static func visible(_ text: String, partial: Bool = false) -> String {
        var shown = text
        if let pattern = try? NSRegularExpression(pattern: "<projectos>.*?</projectos>", options: [.dotMatchesLineSeparators]) {
            shown = pattern.stringByReplacingMatches(in: shown, range: NSRange(shown.startIndex..., in: shown), withTemplate: "")
        }
        if let open = shown.range(of: "<projectos") { shown = String(shown[..<open.lowerBound]) }
        if partial {
            // The start of an action line that is still arriving
            let tag = "<projectos"
            for length in stride(from: tag.count - 1, through: 1, by: -1) where shown.hasSuffix(String(tag.prefix(length))) {
                shown = String(shown.dropLast(length))
                break
            }
        }
        return shown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func actions(in text: String) -> [[String: Any]] {
        guard let pattern = try? NSRegularExpression(pattern: "<projectos>(.*?)</projectos>", options: [.dotMatchesLineSeparators]) else { return [] }
        var found: [[String: Any]] = []
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range(at: 1), in: text), let data = String(text[range]).data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            found.append(object)
        }
        return found
    }

    /// Shows Claude's answer and carries out the open and tick actions it asked for
    func applyReply(_ text: String) {
        let shown = ChatPanel.visible(text)
        lastReply = shown
        lastNotes = []
        if !shown.isEmpty { lines.append(.claude(shown)) }
        for action in ChatPanel.actions(in: text) {
            let note = perform(action)
            lastNotes.append(note)
            lines.append(.note(note))
        }
        render()
    }

    private func perform(_ action: [String: Any]) -> String {
        let kind = (action["action"] as? String ?? "").lowercased()
        switch kind {
        case "add_projects":
            let incoming = (action["projects"] as? [[String: Any]] ?? []).map {
                Project(name: $0["name"] as? String ?? "", path: $0["path"] as? String ?? "", group: $0["group"] as? String ?? "")
            }
            let result = ProjectStore.shared.merge(incoming)
            app.refreshPanes()
            var note = "Added \(result.added) project shortcut(s)"
            if result.updated > 0 { note += ", updated \(result.updated)" }
            if result.skipped > 0 { note += ". Skipped \(result.skipped) that are not folders on this Mac" }
            return note + ". Click Projects above a panel to use them."
        case "remove_projects":
            let paths = (action["paths"] as? [Any] ?? []).compactMap { $0 as? String }
            let names = (action["names"] as? [Any] ?? []).compactMap { $0 as? String }
            let gone = ProjectStore.shared.remove(paths: paths, names: names)
            return gone == 0 ? "No project shortcut matched." : "Removed \(gone) project shortcut(s). The folders themselves are untouched."
        case "scan_projects":
            return app.findProjects(root: nil) ? "Reading your folder names for Claude..." : "The folder scan was not started."
        default:
            break
        }
        let side = (action["side"] as? String ?? "").lowercased()
        guard let pane = app.pane(named: side) else { return "Skipped an action with no left or right side." }
        let where_ = pane === app.panes[0] ? "left" : "right"
        switch kind {
        case "open":
            let path = ((action["path"] as? String ?? "") as NSString).expandingTildeInPath
            guard !path.isEmpty, isFolder(path) else { return "Could not open '\(action["path"] as? String ?? "")' on the \(where_): it is not a folder." }
            guard pane.open(path) else { return "Could not open \(path) on the \(where_)." }
            return "Opened \(pane.path) on the \(where_)."
        case "sort":
            let by = (action["by"] as? String ?? "").lowercased()
            guard ["name", "ext", "size", "date"].contains(by) else { return "Skipped a sort by '\(by)': only name, ext, size and date work." }
            let order = (action["order"] as? String ?? "").lowercased()
            let ascending = order.isEmpty ? (by == "name" || by == "ext") : order.hasPrefix("asc")
            pane.setSort(by, ascending: ascending)
            let how = by == "size" ? (ascending ? "smallest first" : "biggest first") : (by == "date" ? (ascending ? "oldest first" : "newest first") : (ascending ? "A to Z" : "Z to A"))
            return "Sorted the \(where_) by \(by), \(how)."
        case "mark", "unmark":
            let names = (action["names"] as? [Any] ?? []).compactMap { $0 as? String }
            let pattern = action["pattern"] as? String
            let on = kind == "mark"
            if on && names.isEmpty && (pattern ?? "").isEmpty { return "Skipped a tick action that named nothing." }
            let changed = pane.setMarks(names: names, pattern: pattern, on: on)
            if changed == 0 { return on ? "Nothing new to tick on the \(where_)." : "Nothing was ticked on the \(where_)." }
            return "\(on ? "Ticked" : "Unticked") \(changed) item(s) on the \(where_)."
        default:
            return "Skipped an action ProjectOS does not know: \(kind)."
        }
    }

    // ----- drawing -----

    private func render() {
        let text = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 12)
        let bold = NSFont.boldSystemFont(ofSize: 12)
        func add(_ who: String?, _ what: String, _ color: NSColor, _ font: NSFont = body) {
            if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
            if let who = who {
                text.append(NSAttributedString(string: who + "  ", attributes: [.font: bold, .foregroundColor: color]))
            }
            text.append(NSAttributedString(string: what, attributes: [.font: font, .foregroundColor: who == nil ? color : NSColor.labelColor]))
        }
        if lines.isEmpty && streaming == nil {
            add(nil, "Ask Claude about the two folders. It can open a folder or tick files for you. Copying, moving and deleting stay with you (F5, F6, F8, F9).\nClaude sees the names, sizes and dates in both panels, never what is inside a file. It runs through the Claude CLI on this Mac.",
                .secondaryLabelColor, .systemFont(ofSize: 11))
        }
        for line in lines {
            switch line {
            case .user(let said): add("You", said, .labelColor)
            case .claude(let said): add("Claude", said, .controlAccentColor)
            case .note(let said): add(nil, said, .secondaryLabelColor, .systemFont(ofSize: 11))
            }
        }
        if let partial = streaming { add("Claude", partial.isEmpty ? "..." : partial, .controlAccentColor) }
        transcript.textStorage?.setAttributedString(text)
        transcript.scrollToEndOfDocument(nil)
    }
}
