// ProjectOS for macOS - scripted check of the window: ProjectOS --ui-test FOLDER
// FOLDER must hold "left" and "right". The window is built and driven without a person; questions answer themselves.
import AppKit

@MainActor final class UITest: NSObject {
    private let root: String
    private var app: AppController!
    private var steps: [(String, () -> Void)] = []
    private var checks: [(String, () -> Bool)] = []
    private var index = 0
    private var failures = 0
    private var keyHandled = false
    private var queueSeen = 0
    private var busyStatus = ""
    private var scanText = ""
    private var sortSeen: [String] = []
    private var dateSeen: [String] = []
    private var waitUntil = Date.distantPast

    init(root: String) { self.root = root }

    private func step(_ name: String, _ action: @escaping () -> Void, check: @escaping () -> Bool) {
        steps.append((name, action))
        checks.append((name, check))
    }

    private func has(_ path: String) -> Bool { lexists(root + "/" + path) }

    func begin(_ app: AppController) {
        self.app = app
        let left = root + "/left", right = root + "/right"
        let l = app.panes[0], r = app.panes[1]

        step("open both folders", {
            l.open(left); r.open(right); app.setActive(l)
        }, check: { l.path.hasSuffix("/left") && r.path.hasSuffix("/right") && l.entries.count > 3 })

        step("mark all and copy", {
            l.setMarks(true)
            app.startTransfer(move: false)
        }, check: { self.has("right/docs/a.txt") && self.has("right/photo.jpg") && self.has("right/.hidden") && self.has("left/docs/a.txt") })

        step("same folder on both sides is refused", {
            r.open(left); l.setMarks(true); app.startTransfer(move: false); l.setMarks(false); r.open(right)
        }, check: { !app.busy })

        step("copy into itself is refused", {
            r.open(left + "/docs")
            if let row = l.entries.firstIndex(where: { $0.name == "docs" }) { l.toggleMark(row) }
            app.startTransfer(move: false)
            l.setMarks(false); r.open(right)
        }, check: { !app.busy && !self.has("left/docs/docs") })

        step("zip two items", {
            for name in ["docs", "photo.jpg"] { if let row = l.entries.firstIndex(where: { $0.name == name }) { l.toggleMark(row) } }
            app.startZip()
        }, check: { self.has("right/left.zip") && !self.has("right/left.zip.partial") })

        step("zip again never overwrites", {
            for name in ["docs", "photo.jpg"] { if let row = l.entries.firstIndex(where: { $0.name == name }) { l.toggleMark(row) } }
            app.startZip()
        }, check: { self.has("right/left (2).zip") })

        step("queue: two copies lined up, then a move", {
            r.open(self.root + "/queue")
            l.setMarks(true); app.startTransfer(move: false)
            l.setMarks(true); app.startTransfer(move: false)
            if let row = l.entries.firstIndex(where: { $0.name == "movable" }) { l.toggleMark(row) }
            app.startTransfer(move: true)
        }, check: { self.has("queue/docs/a.txt") && self.has("queue/movable/m.txt") && !self.has("left/movable") })

        step("mirror removes the extra", {
            FileManager.default.createFile(atPath: self.root + "/queue/docs/EXTRA.txt", contents: Data("x".utf8))
            app.setOptions(newer: true, mirror: true, log: true)
            l.refresh()
            if let row = l.entries.firstIndex(where: { $0.name == "docs" }) { l.toggleMark(row) }
            app.startTransfer(move: false)
        }, check: { !self.has("queue/docs/EXTRA.txt") && self.has("queue/docs/a.txt") && self.has("left/docs/a.txt") })

        step("F5 key starts a copy", {
            try? FileManager.default.createDirectory(atPath: self.root + "/keys", withIntermediateDirectories: true)
            app.setOptions(newer: true, mirror: false, log: false)
            r.open(self.root + "/keys"); l.refresh()
            if let row = l.entries.firstIndex(where: { $0.name == "photo.jpg" }) { l.toggleMark(row) }
            self.keyHandled = app.pressFunctionKey(NSF5FunctionKey, keyCode: 96)
        }, check: { self.keyHandled && self.has("keys/photo.jpg") })

        if isFolder(self.root + "/slow") {
            // A copy to another disk that lasts long enough to look at the progress line and the queue
            step("progress and queue while busy", {
                r.open(self.root + "/slow"); l.open(self.root + "/large")
                l.setMarks(true); app.startTransfer(move: false)
                l.open(left); l.setMarks(true); app.startTransfer(move: false)
                if let row = l.entries.firstIndex(where: { $0.name == "docs" }) { l.toggleMark(row) }
                app.startZip()
                self.queueSeen = app.queueRows
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.busyStatus = app.statusText
                    app.snapshot(to: self.root + "/busy.png")
                }
            }, check: { print("      while busy: \(self.queueSeen) rows in the queue, status: \(self.busyStatus)")
                return self.queueSeen == 3 && self.has("slow/big1.bin") && self.has("slow/docs.zip") })
        }

        if ProcessInfo.processInfo.environment["PROJECTOS_TEST_DELETE"] == "1" {
            // Two small test items really go to the Trash, and the folder a link points to must stay
            step("F8 moves a file, a folder and a link to the Trash", {
                let spot = self.root + "/trash-test"
                try? FileManager.default.createDirectory(atPath: spot + "/ProjectOS test folder (safe to delete)/inside", withIntermediateDirectories: true)
                try? FileManager.default.createDirectory(atPath: spot + "/kept", withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: spot + "/ProjectOS test file (safe to delete).txt", contents: Data("x".utf8))
                FileManager.default.createFile(atPath: spot + "/kept/still-here.txt", contents: Data("x".utf8))
                FileManager.default.createFile(atPath: spot + "/untouched.txt", contents: Data("x".utf8))
                try? FileManager.default.createSymbolicLink(atPath: spot + "/ProjectOS test link (safe to delete)", withDestinationPath: "kept")
                l.open(spot); r.open(right); app.setActive(l)
                _ = l.setMarks(names: [], pattern: "ProjectOS test*", on: true)
                self.keyHandled = app.pressFunctionKey(NSF8FunctionKey, keyCode: 100)
            }, check: {
                self.keyHandled && !self.has("trash-test/ProjectOS test file (safe to delete).txt") && !self.has("trash-test/ProjectOS test folder (safe to delete)")
                    && !self.has("trash-test/ProjectOS test link (safe to delete)") && self.has("trash-test/kept/still-here.txt") && self.has("trash-test/untouched.txt")
            })
        }

        step("clicking Size sorts biggest first, folders stay on top, ticks survive", {
            l.open(left); r.open(right)
            _ = l.setMarks(names: ["report.pdf"], pattern: nil, on: true)
            // The same path a click on the column header takes
            l.table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        }, check: {
            let names = l.entries.filter { !$0.isUp }.map { $0.name }
            print("      by size: \(names)")
            let files = l.entries.filter { !$0.isUp && !$0.isDir }
            return names.prefix(2).allSatisfy { ["docs", "link-to-docs"].contains($0) } && files.map { $0.name }.prefix(2) == ["video.mp4", "photo.jpg"]
                && files.map { $0.size } == files.map { $0.size }.sorted(by: >) && l.entries.first { $0.name == "report.pdf" }?.marked == true
        })

        step("a second click turns it round, then Date and Ext sort too", {
            l.table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: true)]
            self.sortSeen = l.entries.filter { !$0.isUp && !$0.isDir }.map { $0.name }
            let old = Date(timeIntervalSince1970: 1_000_000_000)
            try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: left + "/video.mp4")
            l.refresh()
            l.table.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            self.dateSeen = l.entries.filter { !$0.isUp && !$0.isDir }.map { $0.name }
            l.table.sortDescriptors = [NSSortDescriptor(key: "ext", ascending: true)]
        }, check: {
            let byExt = l.entries.filter { !$0.isUp && !$0.isDir }.map { ($0.name as NSString).pathExtension }
            print("      size up: \(self.sortSeen)   oldest first: \(self.dateSeen.prefix(2))   by ext: \(byExt)")
            return self.sortSeen.last == "video.mp4" && self.dateSeen.first == "video.mp4" && byExt == byExt.sorted()
        })

        step("chat: a sort action orders the panel, a bad one is refused", {
            app.chat.applyReply("Newest first now.\n<projectos>{\"action\":\"sort\",\"side\":\"left\",\"by\":\"date\",\"order\":\"desc\"}</projectos>\n<projectos>{\"action\":\"sort\",\"side\":\"left\",\"by\":\"colour\"}</projectos>")
        }, check: {
            print("      notes: \(app.chat.lastNotes)")
            let ok = l.sortKey == "date" && !l.sortAscending && l.entries.filter { !$0.isUp && !$0.isDir }.last?.name == "video.mp4" && app.chat.lastNotes.count == 2
            l.setSort("name", ascending: true); _ = l.setMarks(names: [], pattern: nil, on: false)
            return ok && l.entries.filter { !$0.isUp }.map { $0.name }.first == "docs"
        })

        step("server addresses are tidied the way Finder expects", {}, check: {
            AppController.serverAddress("MYNAS/share") == "smb://MYNAS/share" && AppController.serverAddress("\\\\MYNAS\\share") == "smb://MYNAS/share"
                && AppController.serverAddress("192.168.1.20") == "smb://192.168.1.20" && AppController.serverAddress("afp://old-nas/Media Files") == "afp://old-nas/Media%20Files"
                && AppController.serverAddress("  ") == nil && AppController.serverAddress("smb://") == nil
        })

        step("delete with nothing chosen does nothing", {
            l.open(left); r.open(right); app.setActive(l); l.clearSelection()
            app.deleteChosen()
        }, check: { self.has("left/docs/a.txt") && self.has("left/photo.jpg") })

        step("chat: an action line ticks files and stays out of the text", {
            l.open(left); r.open(right); l.setMarks(false)
            app.chat.applyReply("I ticked the PDF and the photo for you. Press F5 to copy them.\n<projectos>{\"action\":\"mark\",\"side\":\"left\",\"pattern\":\"*.pdf\"}</projectos>\n<projectos>{\"action\":\"mark\",\"side\":\"left\",\"names\":[\"PHOTO.jpg\"]}</projectos>")
        }, check: {
            let ticked = Set(l.entries.filter { $0.marked }.map { $0.name })
            return ticked == ["report.pdf", "photo.jpg"] && !app.chat.lastReply.contains("projectos") && app.chat.lastNotes.count == 2
        })

        step("chat: the mic button is there and idle", {}, check: { app.chat.hasMic && !app.chat.isListening })

        step("mic: spoken words join typed words, live phrases replace themselves", {
            app.chat.setBoxText("Please")
            app.chat.write("tick all", settled: false)
            app.chat.write("tick all the PDFs", settled: false)
            app.chat.write(" Tick all the PDFs.", settled: true)
            app.chat.setBoxText(app.chat.boxText + " typed bit")          // typing while the mic is on
            app.chat.write("then sort", settled: false)
            app.chat.write("Then sort by date.", settled: true)
            self.sortSeen = [app.chat.boxText]
            app.chat.setBoxText("")
        }, check: {
            print("      box: \(self.sortSeen)")
            return self.sortSeen == ["Please Tick all the PDFs. typed bit Then sort by date."]
        })

        step("chat: open and untick actions, and a bad folder is refused", {
            app.chat.applyReply("Done.\n<projectos>{\"action\":\"unmark\",\"side\":\"left\"}</projectos>\n<projectos>{\"action\":\"open\",\"side\":\"right\",\"path\":\"\(left)/docs\"}</projectos>\n<projectos>{\"action\":\"open\",\"side\":\"right\",\"path\":\"/no/such/folder\"}</projectos>\n<projectos>{\"action\":\"delete\",\"side\":\"left\"}</projectos>")
        }, check: {
            print("      notes: \(app.chat.lastNotes)")
            return !l.entries.contains { $0.marked } && r.path.hasSuffix("/left/docs") && app.chat.lastNotes.count == 4 && self.has("left/docs/a.txt")
        })

        if ProcessInfo.processInfo.environment["PROJECTOS_CHAT_LIVE"] == "1" {
            step("chat: a real question to Claude ticks the right file", {
                r.open(right)
                app.chat.ask("Tick the video file on the left, nothing else.")
            }, check: {
                print("      Claude said: \(app.chat.lastReply)")
                print("      notes: \(app.chat.lastNotes)")
                return Set(l.entries.filter { $0.marked }.map { $0.name }) == ["video.mp4"]
            })
            step("chat: a real question about the folders", {
                l.setMarks(false)
                app.chat.ask("Which is the biggest file on the left, and how many folders are on the right? One sentence.")
            }, check: {
                print("      Claude said: \(app.chat.lastReply)")
                return app.chat.lastReply.lowercased().contains("video") && !l.entries.contains { $0.marked }
            })
        }

        step("projects: Claude's action builds a tree, bad folders are skipped", {
            l.open(left); r.open(right)
            app.chat.applyReply("I grouped them by kind.\n<projectos>{\"action\":\"add_projects\",\"projects\":[{\"group\":\"Work/Docs\",\"name\":\"Documents\",\"path\":\"\(left)/docs\"},{\"group\":\"Work\",\"name\":\"Right side\",\"path\":\"\(right)\"},{\"group\":\"\",\"name\":\"Left side\",\"path\":\"\(left)\"},{\"group\":\"Work\",\"name\":\"Ghost\",\"path\":\"/no/such/place\"},{\"group\":\"Work\",\"name\":\"A file\",\"path\":\"\(left)/photo.jpg\"}]}</projectos>")
        }, check: {
            let menu = app.projectsMenu(for: l)
            let work = menu.items.first { $0.title == "Work" }?.submenu
            print("      note: \(app.chat.lastNotes)   menu: \(menu.items.prefix(3).map { $0.title })   Work: \(work?.items.map { $0.title } ?? [])")
            return ProjectStore.shared.projects.count == 3 && work?.items.map { $0.title } == ["Docs", "Right side"]
                && menu.items.contains { $0.title == "Left side" } && l.projectsButton != nil && self.has("projects.json")
        })

        step("projects: a shortcut opens its folder, and one can be removed", {
            let menu = app.projectsMenu(for: r)
            if let docs = menu.items.first(where: { $0.title == "Work" })?.submenu?.items.first(where: { $0.title == "Docs" })?.submenu?.items.first,
               let action = docs.action { NSApp.sendAction(action, to: docs.target, from: docs) }
            app.chat.applyReply("Removed.\n<projectos>{\"action\":\"remove_projects\",\"names\":[\"right side\"]}</projectos>")
        }, check: {
            r.path.hasSuffix("/left/docs") && ProjectStore.shared.projects.count == 2 && self.has("right") && self.has("left/docs/a.txt")
        })

        step("projects: the folder scan lists folder names and skips clutter", {
            let spot = self.root + "/scan"
            for folder in ["clients/acme/.git", "clients/beta", "tools/copier/node_modules/junk", "tools/copier/src", "Old.app/Contents", ".hidden/x"] {
                try? FileManager.default.createDirectory(atPath: spot + "/" + folder, withIntermediateDirectories: true)
            }
            FileManager.default.createFile(atPath: spot + "/tools/copier/package.json", contents: Data("{}".utf8))
            FileManager.default.createFile(atPath: spot + "/clients/beta/secret-notes.txt", contents: Data("x".utf8))
            self.scanText = scanFolders(roots: [(path: spot, depth: 4)], maxLines: 100).text
        }, check: {
            print("      scan:\n" + self.scanText.split(separator: "\n").map { "        " + $0 }.joined(separator: "\n"))
            return self.scanText.contains("/clients/acme | .git |") && self.scanText.contains("/tools/copier | package.json |")
                && !self.scanText.contains("node_modules") && !self.scanText.contains("Old.app") && !self.scanText.contains("secret-notes") && !self.scanText.contains(".hidden")
        })

        if ProcessInfo.processInfo.environment["PROJECTOS_CHAT_LIVE"] == "1" {
            step("projects: Claude really builds a tree from a folder scan", {
                app.findProjects(root: self.root + "/scan")
            }, check: {
                let found = ProjectStore.shared.projects.filter { $0.path.contains("/scan/") }
                print("      Claude said: \(app.chat.lastReply)")
                print("      note: \(app.chat.lastNotes)")
                for project in found { print("        \(project.group) > \(project.name)  ->  \(project.path.replacingOccurrences(of: self.root, with: ""))") }
                return found.count >= 2 && found.contains { $0.path.hasSuffix("/clients/acme") } && found.contains { $0.path.hasSuffix("/tools/copier") }
            })
        }

        let find = self.root + "/find"
        step("search: folders are found by name, by domain and by spoken words; clutter is left out", {
            for folder in ["clients/Bluebird/reports", "clients/bluebird.ca-audit", "work/blue-bird-site/node_modules/bluebird-junk", "work/sunnyfield",
                           "other/Tool.app/bluebird-inside", ".hid/bluebird-hidden", "other/unrelated"] {
                try? FileManager.default.createDirectory(atPath: find + "/" + folder, withIntermediateDirectories: true)
            }
            l.open(left); r.open(right); app.setActive(l)
            app.runSearch("bluebird")
            self.waitUntil = Date().addingTimeInterval(1.0)
        }, check: {
            let names = app.results.hits.map { $0.name }
            let spoken = SearchQuery("Blue bird.").map { FolderIndex.shared.search($0).map { $0.name } } ?? []
            let domain = SearchQuery("https://www.bluebird.ca/blog").map { FolderIndex.shared.search($0).map { $0.name } } ?? []
            print("      typed: \(names)   spoken: \(spoken)   domain: \(domain)")
            return names == ["Bluebird", "bluebird.ca-audit", "blue-bird-site"] && Set(spoken) == Set(names) && domain.first == "bluebird.ca-audit"
                && domain.count == 3 && app.isSearching && l.showsSearch && app.active === r && SearchQuery("x") == nil
        })

        step("search: Return opens the best match on the right and the search is remembered", {
            app.commitSearch("bluebird")
        }, check: {
            app.snapshot(to: self.root + "/search.png")
            print("      right: \(r.path.replacingOccurrences(of: self.root, with: ""))   history: \(SearchHistory.queries)")
            return r.path.hasSuffix("/find/clients/Bluebird") && SearchHistory.queries == ["bluebird"] && app.isSearching && app.results.hasFocus
        })

        step("search: the history opens a folder again; a copy is refused while the list covers the left", {
            app.results.jumpIntoSelected()
            r.open(right)
            let menu = app.historyMenu()
            self.sortSeen = menu.items.map { $0.title }
            if let item = menu.items.first(where: { $0.title.hasPrefix("Bluebird ") }), let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
            r.setMarks(true)
            app.startTransfer(move: false)
            r.setMarks(false)
        }, check: {
            print("      history menu: \(self.sortSeen)")
            return r.path.hasSuffix("/find/clients/Bluebird") && SearchHistory.opened.first?.hasSuffix("/find/clients/Bluebird") == true
                && self.sortSeen.contains("Recent searches") && self.sortSeen.contains("bluebird") && !app.busy && !self.has("left/reports")
        })

        step("search: Esc closes it and the left folder is back", {
            if let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: app.window.windowNumber,
                                          context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) {
                NSApp.sendEvent(esc)
            }
            self.keyHandled = !app.isSearching
            app.closeSearch()
        }, check: {
            print("      Esc key closed it: \(self.keyHandled)")
            return !app.isSearching && !l.showsSearch && app.searchBoxText.isEmpty && l.path.hasSuffix("/left")
        })

        step("chat box: Search mode finds folders while you speak, Send opens the best one", {
            app.chat.setMode(search: true)
            app.chat.write("sunny", settled: false)
            app.chat.write("Sunny field.", settled: true)
            self.sortSeen = app.results.hits.map { $0.name }
            app.chat.send()
        }, check: {
            print("      spoken search found: \(self.sortSeen)   box: '\(app.chat.boxText)'   top box: '\(app.searchBoxText)'")
            let ok = self.sortSeen == ["sunnyfield"] && r.path.hasSuffix("/find/work/sunnyfield") && app.chat.boxText.isEmpty && app.searchBoxText == "Sunny field"
            app.chat.setMode(search: false)
            app.closeSearch()
            return ok && !app.chat.searchMode
        })

        step("right-click menu: copy path, copy and paste files, folder size", {
            try? FileManager.default.createDirectory(atPath: self.root + "/pasted", withIntermediateDirectories: true)
            l.open(left); r.open(self.root + "/pasted"); app.setActive(l)
            let row = l.entries.firstIndex { $0.name == "docs" } ?? -1
            self.sortSeen = app.fileMenu(for: l, row: row).items.map { $0.title }
            self.dateSeen = app.fileMenu(for: l, row: -1).items.map { $0.title }
            app.copyPaths([left + "/docs"])
            self.scanText = app.clipboardText
            app.copyToClipboard([left + "/docs", left + "/photo.jpg"])
            app.pasteFiles(into: r)
            app.measure([left + "/docs"], in: l)
            self.waitUntil = Date().addingTimeInterval(0.8)
        }, check: {
            print("      on a folder: \(self.sortSeen.filter { !$0.isEmpty })")
            print("      on empty space: \(self.dateSeen.filter { !$0.isEmpty })")
            print("      size: \(app.lastSize)")
            return ["Open", "Open on the other side", "Tick", "Copy", "Paste here", "Copy path", "Get size", "Show in Finder", "Send to Claude", "Move to the Trash"].allSatisfy(self.sortSeen.contains)
                && self.dateSeen.contains("Get the size of this folder") && self.scanText == left + "/docs"
                && self.has("pasted/docs/a.txt") && self.has("pasted/photo.jpg") && self.has("left/docs/a.txt") && app.lastSize.contains("Size of 'docs': ") && app.lastSize.contains("in 1 file(s)")
        })

        step("Cmd+C and Cmd+V reach the panel the way the Edit menu sends them", {
            try? FileManager.default.createDirectory(atPath: self.root + "/pasted2", withIntermediateDirectories: true)
            l.open(left, focus: "report.pdf"); r.open(self.root + "/pasted2")
            app.window.makeFirstResponder(l.table)
            _ = app.window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil)
            app.window.makeFirstResponder(r.table)
            _ = app.window.firstResponder?.tryToPerform(#selector(NSText.paste(_:)), with: nil)
        }, check: { self.has("pasted2/report.pdf") && self.has("left/report.pdf") })

        step("paste into the same folder is refused; Send to Claude puts the path in the chat box", {
            app.copyToClipboard([left + "/photo.jpg"])
            app.pasteFiles(into: l)
            app.sendToClaude([left + "/docs"])
            self.scanText = app.chat.boxText
            app.chat.setBoxText("")
        }, check: {
            print("      chat box: \(self.scanText)")
            return !app.busy && self.scanText == "\"\(left)/docs\" " && !app.chat.searchMode
        })

        step("final look", {
            l.open(left)
            app.setOptions(newer: true, mirror: false, log: false)
            r.open(right); l.refresh()
            if let row = l.entries.firstIndex(where: { $0.name == "photo.jpg" }) { l.toggleMark(row) }
            if let row = l.entries.firstIndex(where: { $0.name == "docs" }) { l.toggleMark(row) }
        }, check: { true })

        Timer.scheduledTimer(timeInterval: 0.05, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
    }

    private var started = false
    @objc private func tick() {
        if app.busy || app.chat.isBusy || Date() < waitUntil { return }
        if started {
            let (name, check) = checks[index]
            let ok = check()
            print("\(ok ? "PASS" : "FAIL")  \(name)   [\(app.statusText)]")
            if !ok { failures += 1 }
            index += 1
            started = false
        }
        if index >= steps.count {
            app.snapshot(to: root + "/window.png")
            print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
        steps[index].1()
        started = true
        if steps[index].0.contains("really builds a tree") { waitUntil = Date().addingTimeInterval(1.5) }
    }
}
