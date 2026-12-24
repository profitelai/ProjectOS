// ProjectOS for macOS - folder search: finds folders by name. Plain matching on this Mac, no AI, nothing is sent anywhere.
import Foundation

struct FolderHit {
    let name: String
    let path: String
    let score: Int
    let saved: String?      // the name of the project shortcut that points here, if there is one
}

/// Letters and digits only, lower case, no accents: "Blue-Bird.ca" becomes "bluebirdca".
/// So a dash, a dot, a space or a capital never stands between a search and a folder.
func searchKey(_ text: String) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(text.utf8.count)
    var plain = true
    for byte in text.utf8 {
        if byte >= 0x80 { plain = false; break }
        if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A) { out.append(byte) }
        else if byte >= 0x41 && byte <= 0x5A { out.append(byte + 32) }
    }
    if plain { return out }
    out.removeAll(keepingCapacity: true)
    let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    for scalar in folded.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
        out.append(contentsOf: Array(String(scalar).utf8))
    }
    return out
}

/// What the user typed or said, made ready to match
struct SearchQuery {
    let shown: String           // tidy text, for the history and the heading
    let joined: [UInt8]         // the whole thing as one key
    let words: [[UInt8]]        // each word as a key
    let base: [UInt8]           // for a domain name: the name without its ending ("bluebird" from "bluebird.ca")

    init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // A spoken search ends with a full stop
        while let last = text.last, ".?!,;:".contains(last) { text.removeLast() }
        // A pasted web address: keep the site name
        if let scheme = text.range(of: "://") {
            text = String(text[scheme.upperBound...])
            if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        }
        if text.lowercased().hasPrefix("www.") { text = String(text.dropFirst(4)) }
        text = text.trimmingCharacters(in: .whitespaces)
        let whole = searchKey(text)
        guard whole.count >= 2 else { return nil }
        shown = text
        joined = whole
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { searchKey(String($0)) }.filter { !$0.isEmpty }
        words = parts.count > 1 ? parts : []

        // "shop.example.com" is mostly about "example"
        var core: [UInt8] = []
        let labels = text.lowercased().split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let looksLikeSite = labels.count >= 2 && !text.contains(" ") && labels.allSatisfy { !$0.isEmpty }
            && (labels.last ?? "").count >= 2 && (labels.last ?? "").count <= 10 && (labels.last ?? "").allSatisfy { $0.isLetter }
        if looksLikeSite {
            var at = labels.count - 2
            if at >= 1 && ["co", "com", "org", "net", "gov", "ac", "edu"].contains(labels[at]) { at -= 1 }
            core = searchKey(labels[at])
        }
        base = core.count >= 2 && core != whole ? core : []
    }
}

/// The folder names of this Mac, read once and searched in memory
final class FolderIndex {
    static let shared = FolderIndex()

    private final class Snapshot {
        var names: [String] = []        // folder name; for a starting folder, its whole path
        var parents: [Int32] = []       // index of the folder it is in, -1 for a starting folder
        var blob: [UInt8] = []          // every name key, one per line
        var starts: [Int32] = []        // where each key starts in the blob

        func path(_ index: Int) -> String {
            var parts: [String] = []
            var at = index
            while at >= 0 {
                parts.append(names[at])
                at = Int(parents[at])
            }
            var out = parts.removeLast()
            for part in parts.reversed() { out = joinPath(out, part) }
            return out
        }

        func add(_ name: String, parent: Int32, keyOf: String) -> Int32 {
            names.append(name)
            parents.append(parent)
            starts.append(Int32(blob.count))
            blob.append(contentsOf: searchKey(keyOf))
            blob.append(0x0A)
            return Int32(names.count - 1)
        }

        /// The entries whose key holds `needle`
        func entries(holding needle: [UInt8]) -> [Int] {
            guard !needle.isEmpty, blob.count >= needle.count else { return [] }
            var found: [Int] = []
            blob.withUnsafeBytes { whole in
                needle.withUnsafeBytes { wanted in
                    guard let base = whole.baseAddress, let pattern = wanted.baseAddress else { return }
                    var offset = 0
                    var last = -1
                    while offset <= whole.count - needle.count,
                          let hit = memmem(base + offset, whole.count - offset, pattern, needle.count) {
                        let position = base.distance(to: UnsafeRawPointer(hit))
                        // Which entry is this position in: the last start at or before it
                        var low = 0, high = starts.count - 1
                        while low < high {
                            let middle = (low + high + 1) / 2
                            if Int(starts[middle]) <= position { low = middle } else { high = middle - 1 }
                        }
                        if low != last { found.append(low); last = low }
                        // Carry on from the next entry
                        offset = low + 1 < starts.count ? Int(starts[low + 1]) : whole.count
                    }
                }
            }
            return found
        }

        func key(_ index: Int) -> ArraySlice<UInt8> {
            let from = Int(starts[index])
            let to = (index + 1 < starts.count ? Int(starts[index + 1]) : blob.count) - 1
            return blob[from..<to]
        }
    }

    private let lock = NSLock()
    private var parts: [(root: String, snap: Snapshot)] = []    // one list per starting folder, each renewed on its own
    private var builtAt: Date?
    private var building = false
    private var stale = false
    private var loaded = false
    private var report: [String] = []
    var lastReport: [String] { lock.lock(); defer { lock.unlock() }; return report }
    /// Set by the scripted test, so it reads its own folder and never the real home
    var rootsForTest: [String]?
    /// Where the lists are kept between runs, so a search answers at once after a restart
    var saveFolder: String? = NSHomeDirectory() + "/Library/Application Support/ProjectOS/index"

    var count: Int { lock.lock(); defer { lock.unlock() }; return parts.reduce(0) { $0 + $1.snap.names.count } }
    var isBuilding: Bool { lock.lock(); defer { lock.unlock() }; return building }
    var isEmpty: Bool { count == 0 }
    func markStale() { lock.lock(); stale = true; lock.unlock() }

    static let skipNames: Set<String> = ["node_modules", "venv", "__pycache__", "DerivedData", "Pods", "site-packages", "Caches", "bower_components"]
    static let skipEndings: Set<String> = ["app", "bundle", "framework", "photoslibrary", "xcodeproj", "xcworkspace", "dbseospider",
                                           "sparsebundle", "pkg", "lproj", "xcassets", "musiclibrary", "tvlibrary", "imovielibrary",
                                           "fcpbundle", "logicx", "plugin", "kext", "appex", "xcarchive", "docset", "playground"]

    /// Where the folder names are read from: the home folder first, then cloud drives, then other disks
    private func plan() -> [(root: String, depth: Int, seconds: Double)] {
        if let test = rootsForTest { return test.map { ($0, 12, 20) } }
        let home = NSHomeDirectory()
        var all: [(root: String, depth: Int, seconds: Double)] = [(home, 14, 45)]
        let storage = home + "/Library/CloudStorage"
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: storage)) ?? []).sorted() where !name.hasPrefix(".") {
            all.append((storage + "/" + name, 8, 60))
        }
        let icloud = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        if isFolder(icloud) { all.append((icloud, 8, 30)) }
        // Other disks and network shares. Installer images are read-only and hold no projects.
        for volume in mountedVolumes() where volume.path.hasPrefix("/Volumes/") {
            let readOnly = (try? URL(fileURLWithPath: volume.path).resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
            if !readOnly { all.append((volume.path, 6, 30)) }
        }
        return all
    }

    private func saveFile(for root: String) -> String? {
        guard let folder = saveFolder else { return nil }
        let name = root.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        return folder + "/" + String(name.suffix(120)) + ".txt"
    }

    /// One line for the starting folder, then "number of the folder it is in <tab> name" for each folder
    private func save(_ snap: Snapshot, root: String) {
        guard let file = saveFile(for: root), let folder = saveFolder else { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var text = root + "\n"
        text.reserveCapacity(snap.names.count * 24)
        for index in 1..<max(snap.names.count, 1) { text += "\(snap.parents[index])\t\(snap.names[index])\n" }
        try? text.write(toFile: file, atomically: true, encoding: .utf8)
    }

    /// Reads the lists saved by an earlier run. Cheap, and done once.
    func loadSaved() {
        lock.lock()
        let first = !loaded
        loaded = true
        lock.unlock()
        guard first, rootsForTest == nil, let folder = saveFolder else { return }
        var found: [(root: String, snap: Snapshot)] = []
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() where name.hasSuffix(".txt") {
            guard let text = try? String(contentsOfFile: folder + "/" + name, encoding: .utf8) else { continue }
            var lines = text.split(separator: "\n", omittingEmptySubsequences: true)[...]
            guard let root = lines.popFirst().map(String.init), isFolder(root) else { continue }
            let snap = Snapshot()
            _ = snap.add(root, parent: -1, keyOf: (root as NSString).lastPathComponent)
            var sound = true
            for line in lines {
                guard let tab = line.firstIndex(of: "\t"), let parent = Int32(line[..<tab]), parent >= 0, Int(parent) < snap.names.count else { sound = false; break }
                let folderName = String(line[line.index(after: tab)...])
                _ = snap.add(folderName, parent: parent, keyOf: folderName)
            }
            if sound { found.append((root, snap)) }
        }
        lock.lock()
        if parts.isEmpty { parts = found; stale = true }
        lock.unlock()
    }

    /// Reads the folder names again when there are none yet or they are old. `done` runs on the main thread after each starting folder.
    func refresh(olderThan seconds: Double, done: @escaping @MainActor (_ finished: Bool) -> Void) {
        loadSaved()
        lock.lock()
        let fresh = builtAt.map { Date().timeIntervalSince($0) < seconds } ?? false
        if building || (fresh && !stale) { lock.unlock(); return }
        building = true
        stale = false
        lock.unlock()
        let wanted = plan()
        Thread.detachNewThread {
            var lines: [String] = []
            for (number, stage) in wanted.enumerated() {
                let snap = Snapshot()
                let began = Date()
                let cut = self.read(stage.root, depth: stage.depth, seconds: stage.seconds, into: snap)
                lines.append(String(format: "%@: %d folders in %.1f s%@", (stage.root as NSString).lastPathComponent, snap.names.count,
                                    Date().timeIntervalSince(began), cut ? " (stopped at the time limit, nearest folders first)" : ""))
                let last = number == wanted.count - 1
                self.lock.lock()
                if let at = self.parts.firstIndex(where: { $0.root == stage.root }) { self.parts[at].snap = snap } else { self.parts.append((stage.root, snap)) }
                if last {
                    // A disk that was taken out is no longer searched
                    let keep = Set(wanted.map { $0.root })
                    self.parts.removeAll { !keep.contains($0.root) }
                    self.building = false
                    self.builtAt = Date()
                    self.report = lines
                }
                self.lock.unlock()
                self.save(snap, root: stage.root)
                Task { @MainActor in done(last) }
            }
        }
    }

    /// Shallow folders first, so the ones that matter are in even when the time runs out
    @discardableResult private func read(_ root: String, depth: Int, seconds: Double, into work: Snapshot) -> Bool {
        let home = NSHomeDirectory()
        let started = Date()
        var queue: [(index: Int32, path: String, level: Int)] = []
        queue.append((work.add(root, parent: -1, keyOf: (root as NSString).lastPathComponent), root, 0))
        var head = 0
        var looked = 0
        while head < queue.count {
            let (parent, folder, level) = queue[head]
            head += 1
            looked += 1
            if work.names.count > 700_000 || (looked % 64 == 0 && Date().timeIntervalSince(started) > seconds) { return true }
            guard let dir = opendir(folder) else { continue }
            while let next = readdir(dir) {
                var record = next.pointee
                if record.d_type != DT_DIR && record.d_type != DT_LNK && record.d_type != DT_UNKNOWN { continue }
                let name = withUnsafePointer(to: &record.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(record.d_namlen) + 1) { String(cString: $0) }
                }
                if name.hasPrefix(".") || name.hasPrefix("$") || name.contains("\n") { continue }
                var isDir = record.d_type == DT_DIR
                var isLink = false
                if record.d_type == DT_UNKNOWN {
                    var st = stat()
                    isDir = lstat(joinPath(folder, name), &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
                } else if record.d_type == DT_LNK {
                    // A link to a folder is listed, never walked into
                    isLink = isFolder(joinPath(folder, name))
                    isDir = isLink
                }
                guard isDir else { continue }
                if FolderIndex.skipNames.contains(name) { continue }
                if name.contains("."), FolderIndex.skipEndings.contains((name as NSString).pathExtension.lowercased()) { continue }
                if folder == home && name == "Library" { continue }
                let index = work.add(name, parent: parent, keyOf: name)
                if !isLink && level + 1 < depth { queue.append((index, joinPath(folder, name), level + 1)) }
            }
            closedir(dir)
        }
        return false
    }

    /// Best matches first. Project shortcuts are searched by their own name too.
    func search(_ query: SearchQuery, limit: Int = 300) -> [FolderHit] {
        loadSaved()
        lock.lock()
        let snaps = parts.map { $0.snap }
        lock.unlock()

        func score(_ key: ArraySlice<UInt8>) -> Int {
            func holds(_ needle: [UInt8]) -> Bool {
                guard !needle.isEmpty, key.count >= needle.count else { return false }
                return key.withUnsafeBytes { whole in
                    needle.withUnsafeBytes { wanted in memmem(whole.baseAddress, whole.count, wanted.baseAddress, needle.count) != nil }
                }
            }
            if key.elementsEqual(query.joined) { return 100 }
            if key.starts(with: query.joined) { return 85 }
            if holds(query.joined) { return 70 }
            if !query.base.isEmpty {
                if key.elementsEqual(query.base) { return 62 }
                if key.starts(with: query.base) { return 52 }
                if holds(query.base) { return 42 }
            }
            if !query.words.isEmpty && query.words.allSatisfy(holds) { return 56 }
            return 0
        }

        let saved = Dictionary(ProjectStore.shared.projects.map { ($0.path, $0.name) }, uniquingKeysWith: { first, _ in first })
        let home = NSHomeDirectory()
        func depth(_ path: String) -> Int {
            let inside = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count)) : path
            return inside.split(separator: "/").count
        }

        var best: [String: FolderHit] = [:]
        func take(_ name: String, _ path: String, _ points: Int) {
            guard points > 0 else { return }
            let shortcut = saved[path]
            // A name spelled just as typed comes before one that only fits once dashes and dots are ignored
            let literal = name.range(of: query.shown, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            let total = points * 100 + (shortcut == nil ? 0 : 900) + (literal ? 300 : 0) - min(depth(path), 20) * 12 - min(name.count, 60)
            if let had = best[path], had.score >= total { return }
            best[path] = FolderHit(name: name, path: path, score: total, saved: shortcut)
        }

        for snap in snaps {
            var candidates = Set(snap.entries(holding: query.joined))
            if !query.base.isEmpty { candidates.formUnion(snap.entries(holding: query.base)) }
            if let longest = query.words.max(by: { $0.count < $1.count }) { candidates.formUnion(snap.entries(holding: longest)) }
            for index in candidates {
                let points = score(snap.key(index))
                guard points > 0 else { continue }
                let path = snap.path(index)
                take((path as NSString).lastPathComponent, path, points)
            }
        }
        // A shortcut is found by the name the user gave it, whatever its folder is called
        for project in ProjectStore.shared.projects {
            let key = searchKey(project.name)
            let points = score(key[...])
            if points > 0, isFolder(project.path) { take((project.path as NSString).lastPathComponent, project.path, points) }
        }
        let ranked = best.values.sorted {
            $0.score != $1.score ? $0.score > $1.score : $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        return Array(ranked.prefix(limit))
    }
}

/// What was searched and which folders were opened from a search, newest first
enum SearchHistory {
    static var store = UserDefaults.standard
    private static let queriesKey = "searchQueries", openedKey = "searchOpened"

    static var queries: [String] { store.stringArray(forKey: queriesKey) ?? [] }
    static var opened: [String] { store.stringArray(forKey: openedKey) ?? [] }

    private static func put(_ value: String, in key: String, keep: Int) {
        var list = store.stringArray(forKey: key) ?? []
        list.removeAll { $0.caseInsensitiveCompare(value) == .orderedSame }
        list.insert(value, at: 0)
        store.set(Array(list.prefix(keep)), forKey: key)
    }

    static func remember(query: String) { put(query, in: queriesKey, keep: 15) }
    static func remember(opened path: String) { put(path, in: openedKey, keep: 15) }
    static func clear() {
        store.removeObject(forKey: queriesKey)
        store.removeObject(forKey: openedKey)
    }
}

/// `projectos find WORDS`: the same search from Terminal, with how long it took
func runFind(_ arguments: [String]) -> Int32 {
    guard arguments.count >= 3, let query = SearchQuery(arguments.dropFirst(2).joined(separator: " ")) else {
        print("Usage: projectos find NAME   (a project or domain name, two letters or more)")
        return 2
    }
    let started = Date()
    FolderIndex.shared.saveFolder = nil     // a check from Terminal reads fresh and leaves the app's saved lists alone
    let wait = DispatchSemaphore(value: 0)
    FolderIndex.shared.refresh(olderThan: 0) { finished in if finished { wait.signal() } }
    // The stages report on the main thread, so keep it turning while we wait
    while wait.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    let read = Date().timeIntervalSince(started)
    let asked = Date()
    let hits = FolderIndex.shared.search(query)
    let took = Date().timeIntervalSince(asked)
    print(String(format: "Read %d folder names in %.1f s. Search took %.1f ms. %d folder(s) for \"%@\":", FolderIndex.shared.count, read, took * 1000, hits.count, query.shown))
    for line in FolderIndex.shared.lastReport { print("  read " + line) }
    for hit in hits.prefix(40) { print("  " + hit.path + (hit.saved.map { "   [project: \($0)]" } ?? "")) }
    if hits.count > 40 { print("  ... and \(hits.count - 40) more") }
    return hits.isEmpty ? 1 : 0
}
