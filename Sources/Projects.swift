// ProjectOS for macOS - project shortcuts: a tree of named links to folders, kept by ProjectOS.
// A shortcut is only a bookmark in ProjectOS's own list. Nothing on disk is created, moved or changed.
import Foundation

struct Project: Codable, Equatable {
    var name: String
    var path: String
    var group: String      // "" for the top level; "Clients/Acme" nests
}

final class ProjectStore {
    static let shared = ProjectStore()
    private(set) var projects: [Project] = []
    private(set) var file: String
    private var unreadable = false

    private init() {
        file = ProcessInfo.processInfo.environment["PROJECTOS_PROJECTS_FILE"]
            ?? NSHomeDirectory() + "/Library/Application Support/ProjectOS/projects.json"
        load()
    }

    func use(file: String) { self.file = file; load() }

    /// Read again from disk, so a list edited by hand is picked up
    func load() {
        unreadable = false
        guard let data = FileManager.default.contents(atPath: file) else { projects = []; return }
        if let list = try? JSONDecoder().decode([Project].self, from: data) { projects = list } else {
            projects = []
            unreadable = true
        }
    }

    private func save() {
        let files = FileManager.default
        try? files.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // A list that could not be read is kept aside, never overwritten
        if unreadable && files.fileExists(atPath: file) {
            try? files.moveItem(atPath: file, toPath: file + ".unreadable-\(Int(Date().timeIntervalSince1970))")
            unreadable = false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(projects) { try? data.write(to: URL(fileURLWithPath: file), options: .atomic) }
    }

    static func tidyGroup(_ group: String) -> String {
        group.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "/")
    }

    static func tidyPath(_ path: String) -> String {
        ((path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath as NSString).standardizingPath
    }

    /// Adds shortcuts, or updates the name and group of ones already there (matched by folder). Only real folders are taken.
    func merge(_ incoming: [Project]) -> (added: Int, updated: Int, skipped: Int) {
        var added = 0, updated = 0, skipped = 0
        for var project in incoming {
            project.path = ProjectStore.tidyPath(project.path)
            project.name = project.name.trimmingCharacters(in: .whitespaces)
            project.group = ProjectStore.tidyGroup(project.group)
            if project.name.isEmpty { project.name = (project.path as NSString).lastPathComponent }
            guard !project.path.isEmpty, isFolder(project.path), projects.count < 500 else { skipped += 1; continue }
            if let index = projects.firstIndex(where: { $0.path == project.path }) {
                if projects[index] != project { projects[index] = project; updated += 1 }
            } else {
                projects.append(project)
                added += 1
            }
        }
        if added + updated > 0 { save() }
        return (added, updated, skipped)
    }

    func remove(paths: [String], names: [String]) -> Int {
        let gone = Set(paths.map(ProjectStore.tidyPath))
        let named = Set(names.map { $0.lowercased() })
        let before = projects.count
        projects.removeAll { gone.contains($0.path) || named.contains($0.name.lowercased()) }
        if projects.count != before { save() }
        return before - projects.count
    }

    func removeAll() {
        projects.removeAll()
        save()
    }

    var groups: [String] { Array(Set(projects.map { $0.group }.filter { !$0.isEmpty })).sorted() }

    /// The list as text for the chat
    func describe(limit: Int) -> String {
        if projects.isEmpty { return "PROJECTS: none saved yet.\n" }
        var out = "PROJECTS (name | group | folder):\n"
        for project in projects.prefix(limit) { out += "\(project.name) | \(project.group.isEmpty ? "-" : project.group) | \(project.path)\n" }
        if projects.count > limit { out += "... and \(projects.count - limit) more\n" }
        return out
    }
}

/// Reads folder NAMES under a starting folder, shallow folders first, for Claude to pick the projects from.
/// One line per folder: path | marker files found | items inside | last changed. No file contents, no file names.
func scanFolders(roots: [(path: String, depth: Int)], maxLines: Int, seconds: Double = 25) -> (text: String, count: Int, cutShort: Bool) {
    let home = NSHomeDirectory()
    let markers: Set<String> = [".git", "package.json", "pyproject.toml", "requirements.txt", "CLAUDE.md", "AGENTS.md", "README.md",
                                "Cargo.toml", "go.mod", "docker-compose.yml", "index.html", "Makefile", "Gemfile", "composer.json"]
    let skipNames: Set<String> = ["node_modules", "venv", "__pycache__", "build", "dist", "DerivedData", "Pods", "target", "vendor",
                                  "site-packages", "cache", "Caches", "tmp", "logs"]
    let skipAtHome: Set<String> = ["Library", "Applications", "Music", "Movies", "Pictures", "Public"]
    let skipEndings: Set<String> = ["app", "bundle", "framework", "photoslibrary", "xcodeproj", "xcworkspace", "dbseospider",
                                    "sparsebundle", "pkg", "lproj", "xcassets"]
    let stamp = DateFormatter()
    stamp.dateFormat = "yyyy-MM-dd"
    let started = Date()

    var lines: [String] = []
    var cutShort = false
    var queue: [(path: String, level: Int, depth: Int)] = roots.map { ($0.path, 0, $0.depth) }
    var head = 0
    while head < queue.count {
        if lines.count >= maxLines || Date().timeIntervalSince(started) > seconds { cutShort = true; break }
        let (folder, level, depth) = queue[head]
        head += 1
        guard let dir = opendir(folder) else { continue }
        var inside: [String] = []
        var found: [String] = []
        var count = 0
        while let next = readdir(dir) {
            var record = next.pointee
            let name = withUnsafePointer(to: &record.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(record.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if markers.contains(name) { found.append(name) }
            if name.hasPrefix(".") { continue }
            count += 1
            var isDir = record.d_type == DT_DIR
            if record.d_type == DT_UNKNOWN {
                var st = stat()
                isDir = lstat(joinPath(folder, name), &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            }
            guard isDir, !skipNames.contains(name), !skipEndings.contains((name as NSString).pathExtension.lowercased()) else { continue }
            if folder == home && skipAtHome.contains(name) { continue }
            inside.append(name)
        }
        closedir(dir)
        if level > 0 {
            var st = stat()
            let changed = stat(folder, &st) == 0 ? stamp.string(from: Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))) : "?"
            let shown = folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
            lines.append("\(shown) | \(found.sorted().joined(separator: ",")) | \(count) items | \(changed)")
        }
        if level < depth {
            inside.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            if inside.count > 80 { lines.append("(\(folder): \(inside.count - 80) more folders not listed)") }
            for name in inside.prefix(80) { queue.append((joinPath(folder, name), level + 1, depth)) }
        }
    }
    return (lines.joined(separator: "\n"), lines.count, cutShort)
}

/// Where to look when the user asks for all their projects: the home folder and any cloud drives
func homeScanRoots() -> [(path: String, depth: Int)] {
    let home = NSHomeDirectory()
    var roots: [(path: String, depth: Int)] = [(home, 4)]
    let cloud = home + "/Library/CloudStorage"
    for name in ((try? FileManager.default.contentsOfDirectory(atPath: cloud)) ?? []).sorted() where !name.hasPrefix(".") {
        roots.append((cloud + "/" + name, 3))
    }
    return roots
}
