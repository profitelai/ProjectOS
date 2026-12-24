// ProjectOS for macOS - transfer engine (copy, move, zip). No window code in this file.
import Foundation
import Darwin

// ---------------- Helpers ----------------

final class Lock {
    private let l: UnsafeMutablePointer<os_unfair_lock>
    init() { l = .allocate(capacity: 1); l.initialize(to: os_unfair_lock()) }
    deinit { l.deinitialize(count: 1); l.deallocate() }
    @inline(__always) func sync<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(l); defer { os_unfair_lock_unlock(l) }
        return body()
    }
}

func formatSize(_ bytes: Int64) -> String {
    let b = Double(bytes)
    if bytes >= 1 << 30 { return String(format: "%.2f GB", b / 1073741824.0) }
    if bytes >= 1 << 20 { return String(format: "%.2f MB", b / 1048576.0) }
    if bytes >= 1 << 10 { return String(format: "%.1f KB", b / 1024.0) }
    return "\(bytes) B"
}

func formatTime(_ seconds: Double) -> String {
    if seconds >= 3600 { return "\(Int(seconds / 3600)) h \(Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)) min" }
    if seconds >= 60 { return "\(Int(seconds / 60)) min \(Int(seconds.truncatingRemainder(dividingBy: 60))) s" }
    return "\(Int(seconds.rounded(.up))) s"
}

func joinPath(_ dir: String, _ name: String) -> String { dir.hasSuffix("/") ? dir + name : dir + "/" + name }

func errnoText(_ code: Int32 = errno) -> String { String(cString: strerror(code)) }

/// True when something with this name is there, a broken link included
func lexists(_ path: String) -> Bool { var st = stat(); return lstat(path, &st) == 0 }

func isFolder(_ path: String) -> Bool {
    var st = stat()
    return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
}

/// Device and inode: two names with the same pair are the same folder, whatever the spelling
func fileID(_ path: String) -> (dev_t, ino_t)? {
    var st = stat()
    return stat(path, &st) == 0 ? (st.st_dev, st.st_ino) : nil
}

func volumeType(_ path: String) -> String {
    var fs = statfs()
    guard statfs(path, &fs) == 0 else { return "" }
    return withUnsafePointer(to: &fs.f_fstypename) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
    }
}

private func modified(_ st: stat) -> Double { Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 }

// ---------------- What to transfer ----------------

struct Item {
    let name: String
    let path: String
    let isDir: Bool      // a real folder, not a link to one
}

enum TransferKind {
    case copy, move, zip
    var verb: String { self == .copy ? "Copy" : (self == .move ? "Move" : "Zip") }
}

struct TransferSpec {
    var kind: TransferKind
    var items: [Item]
    var source: String
    var destination: String
    var mirror = false
    var newer = true
    var log = false
    var title = ""
}

/// Named after the single item, or after the folder the items are in. An existing zip is never overwritten.
func zipPath(for spec: TransferSpec) -> String {
    var base: String
    if spec.items.count == 1 {
        let name = spec.items[0].name
        base = spec.items[0].isDir ? name : (name as NSString).deletingPathExtension
        if base.isEmpty { base = name }
    } else {
        base = (spec.source as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "")
    }
    if base.isEmpty { base = "archive" }
    var path = joinPath(spec.destination, base + ".zip")
    var n = 2
    while lexists(path) || lexists(path + ".partial") {
        path = joinPath(spec.destination, "\(base) (\(n)).zip")
        n += 1
    }
    return path
}

// ---------------- Engine ----------------

// copyfile(3) values, written out because not every macro reaches Swift
private let kCopyAll: UInt32 = 0x0F            // ACL | STAT | XATTR | DATA
private let kCopyMetadata: UInt32 = 0x07       // ACL | STAT | XATTR
private let kCopyNoFollowSrc: UInt32 = 1 << 18
private let kStateStatusCB: UInt32 = 6
private let kStateStatusCtx: UInt32 = 7
private let kStateCopied: UInt32 = 8
private let kCopyData: Int32 = 4               // COPYFILE_COPY_DATA
private let kProgress: Int32 = 4               // COPYFILE_PROGRESS
private let kStageError: Int32 = 3            // COPYFILE_ERR
private let kContinue: Int32 = 0
private let kQuit: Int32 = 2

private final class CopyContext {
    unowned let engine: Engine
    var counted: Int64 = 0
    var problem: Int32 = 0
    init(_ engine: Engine) { self.engine = engine }
}

/// Reports bytes while one large file is copied, and stops the copy on Cancel
private let copyProgress: copyfile_callback_t = { what, stage, state, _, _, ctx in
    guard let ctx = ctx else { return kContinue }
    let context = Unmanaged<CopyContext>.fromOpaque(ctx).takeUnretainedValue()
    if context.engine.cancelled { return kQuit }
    // A failed write (disk full, disk unplugged) must end the copy; "continue" would retry it for ever
    if stage == kStageError {
        context.problem = errno
        return kQuit
    }
    if what == kCopyData && stage == kProgress {
        var copied: off_t = 0
        if copyfile_state_get(state, kStateCopied, &copied) == 0 {
            let now = Int64(copied)
            if now > context.counted {
                context.engine.addDone(now - context.counted)
                context.counted = now
            }
        }
    }
    return kContinue
}

final class Engine {
    enum Phase { case scanning, working, finishing, done }

    struct Result {
        var failures = 0
        var copied = 0          // files written
        var same = 0            // already identical in the destination
        var older = 0           // kept because the destination is newer
        var purged = 0          // extras removed by Mirror
        var cancelled = false
        var seconds = 0.0
        var errors: [String] = []
        var logPath: String?
        var output: String?     // the zip that was made
    }

    struct Snapshot {
        let phase: Phase
        let total: Int64
        let done: Int64
        let workStart: Date
    }

    private enum WorkKind: UInt8 { case file, link, drop }
    private struct Work {
        let rel: String
        let size: Int64
        let kind: WorkKind
    }
    private enum Decision { case copy, same, older, conflict }

    /// 16 at a time, as on Windows. PROJECTOS_THREADS=n changes it for a test.
    static let threads: Int = {
        if let text = ProcessInfo.processInfo.environment["PROJECTOS_THREADS"], let n = Int(text), n >= 1, n <= 64 { return n }
        return 16
    }()

    let spec: TransferSpec
    private let lock = Lock()
    private var phase = Phase.scanning
    private var total: Int64 = 0
    private var done: Int64 = 0
    private var cancelFlag = false
    private var outcome = Result()
    private var workStart = Date()
    private var logFile: UnsafeMutablePointer<FILE>?
    private var zipProcess: Process?
    private var nextIndex = 0

    init(_ spec: TransferSpec) { self.spec = spec }

    var cancelled: Bool { lock.sync { cancelFlag } }
    var isDone: Bool { lock.sync { phase == .done } }
    var result: Result { lock.sync { outcome } }
    var snapshot: Snapshot { lock.sync { Snapshot(phase: phase, total: total, done: done, workStart: workStart) } }

    func addDone(_ bytes: Int64) { lock.sync { done += bytes } }

    func start() { Thread.detachNewThread { self.run() } }

    func cancel() {
        let process: Process? = lock.sync { cancelFlag = true; return zipProcess }
        if let process = process, process.isRunning { process.terminate() }
    }

    /// Blocks until the transfer has ended. Used by the command line and by Cancel.
    func wait() { while !isDone { usleep(20_000) } }

    // ----- bookkeeping -----

    private func fail(_ message: String) {
        lock.sync {
            outcome.failures += 1
            if outcome.errors.count < 20 { outcome.errors.append(message) }
        }
        log("ERROR\t" + message)
    }

    private func log(_ line: String) {
        if let file = logFile { fputs(line + "\n", file) }
    }

    private func setPhase(_ value: Phase) { lock.sync { phase = value; if value == .working { workStart = Date() } } }

    private func run() {
        let started = Date()
        if spec.log {
            let dir = NSHomeDirectory() + "/Library/Logs/ProjectOS"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd_HHmmss"
            let path = dir + "/copy_log_\(stamp.string(from: started)).log"
            logFile = fopen(path, "a")
            if logFile != nil { lock.sync { outcome.logPath = path } }
            log("\(spec.kind.verb)\t\(spec.source)\t->\t\(spec.destination)")
        }
        if spec.kind == .zip { runZip() } else { runCopy() }
        let seconds = Date().timeIntervalSince(started)
        let summary: Result = lock.sync {
            outcome.seconds = seconds
            outcome.cancelled = cancelFlag
            return outcome
        }
        log("END\t\(summary.cancelled ? "cancelled" : "finished")\tfailures \(summary.failures)\t\(String(format: "%.1f", seconds)) s")
        if let file = logFile { fclose(file); logFile = nil }
        lock.sync { phase = .done }
    }

    // ----- copy and move -----

    /// How far apart two times may be and still count as the same age. Network and FAT disks round their times.
    private func tolerance() -> Double {
        let types = [volumeType(spec.source), volumeType(spec.destination)]
        if types.allSatisfy({ $0 == "apfs" }) { return 0.001 }
        if types.allSatisfy({ $0 == "apfs" || $0 == "hfs" }) { return 1.0 }
        return 2.0
    }

    private func decide(_ source: stat, destination: String, tolerance: Double) -> Decision {
        var there = stat()
        if lstat(destination, &there) != 0 { return .copy }
        let type = there.st_mode & S_IFMT
        if type == S_IFDIR { return .conflict }
        if type != S_IFREG { return .copy }
        let gap = modified(there) - modified(source)
        if abs(gap) <= tolerance && there.st_size == source.st_size { return .same }
        if spec.newer && gap > tolerance { return .older }
        return .copy
    }

    private func runCopy() {
        let move = spec.kind == .move
        let tol = tolerance()
        var plan: [Work] = []
        var newDirs: [String] = []      // to create, parents first
        var sourceDirs: [String] = []   // every folder seen, parents first
        var bytes: Int64 = 0

        for item in spec.items {
            if cancelled { break }
            let target = joinPath(spec.destination, item.name)
            // Moving on the same disk is only a rename, so do it at once when nothing is in the way
            if move && !lexists(target) && rename(item.path, target) == 0 {
                log("Moved\t\(item.name)")
                lock.sync { outcome.copied += 1 }
                continue
            }
            scan(item, move: move, tolerance: tol, plan: &plan, newDirs: &newDirs, sourceDirs: &sourceDirs, bytes: &bytes)
        }
        lock.sync { total = bytes }
        setPhase(.working)

        for rel in newDirs where !cancelled {
            if mkdir(joinPath(spec.destination, rel), 0o755) != 0 && errno != EEXIST { fail("\(rel): \(errnoText())") }
        }

        // The disk can make instant copies when both folders are on the same APFS volume
        var canClone = false
        if let a = fileID(spec.source), let b = fileID(spec.destination) {
            canClone = a.0 == b.0 && volumeType(spec.destination) == "apfs"
        }

        if !plan.isEmpty && !cancelled {
            let group = DispatchGroup()
            let workers = min(Engine.threads, plan.count)
            for _ in 0..<workers {
                group.enter()
                let thread = Thread {
                    while !self.cancelled {
                        let index: Int = self.lock.sync { let i = self.nextIndex; self.nextIndex += 1; return i }
                        if index >= plan.count { break }
                        self.transfer(plan[index], move: move, canClone: canClone)
                    }
                    group.leave()
                }
                thread.stackSize = 1 << 20
                thread.start()
            }
            group.wait()
        }
        if cancelled { return }
        setPhase(.finishing)

        // New folders take the dates and permissions of the originals, deepest first so the dates stay
        for rel in newDirs.reversed() {
            _ = copyfile(joinPath(spec.source, rel), joinPath(spec.destination, rel), nil, kCopyMetadata)
        }
        if move {
            // Only empty folders go; anything left behind is reported by the window
            for rel in sourceDirs.reversed() { _ = rmdir(joinPath(spec.source, rel)) }
        }
        if spec.mirror && !move {
            for item in spec.items where item.isDir && !cancelled { purge(item) }
        }
    }

    private func scan(_ item: Item, move: Bool, tolerance tol: Double, plan: inout [Work],
                      newDirs: inout [String], sourceDirs: inout [String], bytes: inout Int64) {
        let targetRoot = joinPath(spec.destination, item.name)
        let rootLength = item.path.utf8.count
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(item.path), nil]
        defer { free(argv[0]) }
        guard let tree = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
            fail("\(item.name): \(errnoText())")
            return
        }
        defer { fts_close(tree) }

        var there: [Bool] = []   // per depth: does the matching destination folder exist already
        var same = 0, older = 0
        while let entry = fts_read(tree) {
            if cancelled { break }
            let info = Int32(entry.pointee.fts_info)
            let level = Int(entry.pointee.fts_level)
            let suffix = String(cString: entry.pointee.fts_path + rootLength)
            let rel = item.name + suffix
            let parentThere = level == 0 || there[level - 1]

            switch info {
            case FTS_D:
                var exists = false
                if parentThere {
                    var st = stat()
                    if stat(targetRoot + suffix, &st) == 0 {
                        if (st.st_mode & S_IFMT) == S_IFDIR { exists = true } else {
                            fail("\(rel): a file with the same name is in the way")
                            fts_set(tree, entry, FTS_SKIP)
                            continue
                        }
                    }
                }
                if there.count <= level { there.append(exists) } else { there[level] = exists }
                if !exists { newDirs.append(rel) }
                sourceDirs.append(rel)
            case FTS_F:
                let st = entry.pointee.fts_statp.pointee
                let size = Int64(st.st_size)
                let decision = parentThere ? decide(st, destination: targetRoot + suffix, tolerance: tol) : .copy
                switch decision {
                case .copy:
                    plan.append(Work(rel: rel, size: size, kind: .file))
                    bytes += size
                case .same:
                    same += 1
                    log("Same\t\(size)\t\(rel)")
                    if move { plan.append(Work(rel: rel, size: 0, kind: .drop)) }
                case .older:
                    older += 1
                    log("Kept newer\t\(size)\t\(rel)")
                case .conflict:
                    fail("\(rel): a folder with the same name is in the way")
                }
            case FTS_SL, FTS_SLNONE:
                let target = targetRoot + suffix
                if parentThere && isRealFolder(target) {
                    fail("\(rel): a folder with the same name is in the way")
                } else if parentThere, let here = linkTarget(String(cString: entry.pointee.fts_path)), here == linkTarget(target) {
                    same += 1
                    if move { plan.append(Work(rel: rel, size: 0, kind: .drop)) }
                } else {
                    plan.append(Work(rel: rel, size: 0, kind: .link))
                }
            case FTS_DNR, FTS_ERR, FTS_NS:
                fail("\(rel): \(errnoText(entry.pointee.fts_errno))")
            default:
                break
            }
        }
        lock.sync { outcome.same += same; outcome.older += older }
    }

    private func linkTarget(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(path, &buffer, Int(PATH_MAX))
        guard length >= 0 else { return nil }
        buffer[length] = 0
        return String(cString: buffer)
    }

    private func isRealFolder(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// A name next to the target, so a copy that stops halfway never leaves a broken file under the real name
    private func partialName(for target: String) -> String {
        let cut = target.lastIndex(of: "/") ?? target.startIndex
        return String(target[...cut]) + ".projectos-" + String(UInt64.random(in: 0...UInt64.max), radix: 36) + ".partial"
    }

    private func transfer(_ work: Work, move: Bool, canClone: Bool) {
        let source = joinPath(spec.source, work.rel)
        let target = joinPath(spec.destination, work.rel)

        switch work.kind {
        case .drop:
            if unlink(source) != 0 { fail("\(work.rel): \(errnoText())") }
            return
        case .link:
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlink(source, &buffer, Int(PATH_MAX))
            guard length >= 0 else { fail("\(work.rel): \(errnoText())"); return }
            buffer[length] = 0
            let partial = partialName(for: target)
            guard symlink(buffer, partial) == 0 else { fail("\(work.rel): \(errnoText())"); return }
            guard rename(partial, target) == 0 else {
                let problem = errnoText()
                unlink(partial)
                fail("\(work.rel): \(problem)")
                return
            }
            log("Link\t0\t\(work.rel)")
        case .file:
            let partial = partialName(for: target)
            var copied = false
            if canClone && clonefile(source, partial, UInt32(CLONE_NOFOLLOW)) == 0 {
                copied = true
                addDone(work.size)
            } else {
                var counted: Int64 = 0
                var status: Int32
                var reason: Int32 = 0
                if work.size >= 4 << 20, let state = copyfile_state_alloc() {
                    // Large file: report bytes as they go
                    let context = CopyContext(self)
                    let pointer = Unmanaged.passUnretained(context).toOpaque()
                    copyfile_state_set(state, kStateStatusCB, unsafeBitCast(copyProgress, to: UnsafeRawPointer.self))
                    copyfile_state_set(state, kStateStatusCtx, pointer)
                    status = copyfile(source, partial, state, kCopyAll | kCopyNoFollowSrc)
                    reason = context.problem != 0 ? context.problem : errno
                    counted = context.counted
                    copyfile_state_free(state)
                } else {
                    status = copyfile(source, partial, nil, kCopyAll | kCopyNoFollowSrc)
                    reason = errno
                }
                let problem = errnoText(reason)
                if status == 0 {
                    copied = true
                    if work.size > counted { addDone(work.size - counted) }
                } else {
                    unlink(partial)
                    if !cancelled { fail("\(work.rel): \(problem)") }
                    return
                }
            }
            if copied {
                guard rename(partial, target) == 0 else {
                    let problem = errnoText()
                    unlink(partial)
                    fail("\(work.rel): \(problem)")
                    return
                }
                log("New File\t\(work.size)\t\(work.rel)")
            }
        }
        lock.sync { outcome.copied += 1 }
        if move && unlink(source) != 0 { fail("\(work.rel): copied, but the original could not be removed: \(errnoText())") }
    }

    /// Mirror: removes what is in the destination folder but not in the source folder. Links are never followed.
    private func purge(_ item: Item) {
        let targetRoot = joinPath(spec.destination, item.name)
        var st = stat()
        // The source must still be a folder, or everything in the destination would look like an extra
        guard lstat(item.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
        let rootLength = targetRoot.utf8.count
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(targetRoot), nil]
        defer { free(argv[0]) }
        guard let tree = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(tree) }
        while let entry = fts_read(tree) {
            if cancelled { break }
            if entry.pointee.fts_level == 0 { continue }
            let info = Int32(entry.pointee.fts_info)
            guard info == FTS_D || info == FTS_F || info == FTS_SL || info == FTS_SLNONE || info == FTS_DEFAULT else { continue }
            let path = String(cString: entry.pointee.fts_path)
            let suffix = String(cString: entry.pointee.fts_path + rootLength)
            var original = stat()
            // Only a clear "not there" counts; a folder that cannot be read is left alone
            guard lstat(item.path + suffix, &original) != 0, errno == ENOENT else { continue }
            if info == FTS_D {
                fts_set(tree, entry, FTS_SKIP)
                do { try FileManager.default.removeItem(atPath: path) } catch {
                    fail("\(item.name)\(suffix): extra could not be removed: \(error.localizedDescription)")
                    continue
                }
            } else if unlink(path) != 0 {
                fail("\(item.name)\(suffix): extra could not be removed: \(errnoText())")
                continue
            }
            log("Extra removed\t\(item.name)\(suffix)")
            lock.sync { outcome.purged += 1 }
        }
    }

    // ----- zip -----

    private func runZip() {
        // Measure first so the window can show a percentage
        var sizes: [String: Int64] = [:]
        var bytes: Int64 = 0
        for item in spec.items {
            if cancelled { return }
            let rootLength = item.path.utf8.count
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(item.path), nil]
            defer { free(argv[0]) }
            guard let tree = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { continue }
            while let entry = fts_read(tree) {
                if Int32(entry.pointee.fts_info) == FTS_F {
                    let size = Int64(entry.pointee.fts_statp.pointee.st_size)
                    sizes[item.name + String(cString: entry.pointee.fts_path + rootLength)] = size
                    bytes += size
                }
            }
            fts_close(tree)
        }
        lock.sync { total = bytes }
        setPhase(.working)

        let out = zipPath(for: spec)
        let partial = out + ".partial"
        let average = sizes.isEmpty ? 0 : bytes / Int64(sizes.count)
        var counted: Int64 = 0

        // Names go to zip in batches that fit on one command line; later batches add to the same file
        var batches: [[String]] = [[]]
        var length = 0
        for item in spec.items {
            if length + item.name.utf8.count > 200_000 && !batches[batches.count - 1].isEmpty {
                batches.append([])
                length = 0
            }
            batches[batches.count - 1].append(item.name)
            length += item.name.utf8.count + 1
        }

        // These formats are already compressed, so they are only stored
        let stored = ".zip:.7z:.rar:.gz:.jpg:.jpeg:.png:.gif:.webp:.heic:.mp3:.m4a:.mp4:.mov:.mkv:.avi:.docx:.xlsx:.pptx:.pdf"
        var failed = false
        for batch in batches where !failed && !cancelled {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.currentDirectoryURL = URL(fileURLWithPath: spec.source)
            process.arguments = ["-r", "-1", "-y", "-n", stored, partial, "--"] + batch
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do { try process.run() } catch {
                fail("zip could not start: \(error.localizedDescription)")
                failed = true
                break
            }
            lock.sync { zipProcess = process }
            var rest = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                rest.append(chunk)
                while let newline = rest.firstIndex(of: 0x0A) {
                    let line = String(decoding: rest[rest.startIndex..<newline], as: UTF8.self)
                    rest.removeSubrange(rest.startIndex...newline)
                    if let range = line.range(of: "adding: ") {
                        var name = String(line[range.upperBound...])
                        if let tail = name.range(of: " (", options: .backwards) { name = String(name[..<tail.lowerBound]) }
                        if name.hasSuffix("/") { continue }
                        let size = sizes[name] ?? average
                        counted += size
                        addDone(size)
                        lock.sync { outcome.copied += 1 }
                        log("New File\t\(size)\t\(name)")
                    } else if line.contains("zip warning") || line.contains("zip error") {
                        fail(line.trimmingCharacters(in: .whitespaces))
                    }
                }
            }
            process.waitUntilExit()
            lock.sync { zipProcess = nil }
            if process.terminationStatus != 0 && !cancelled {
                if result.failures == 0 { fail("zip ended with code \(process.terminationStatus)") }
                failed = true
            }
        }

        if cancelled || failed {
            unlink(partial)
            return
        }
        setPhase(.finishing)
        if bytes > counted { addDone(bytes - counted) }
        if rename(partial, out) != 0 {
            fail("\((out as NSString).lastPathComponent): \(errnoText())")
            unlink(partial)
            return
        }
        lock.sync { outcome.output = out }
    }
}

// ---------------- Command line ----------------

/// projectos copy|move SOURCE DESTINATION [--newer]: everything inside SOURCE goes into DESTINATION
func runCommandLine(_ arguments: [String]) -> Int32 {
    let flags = Set(arguments.filter { $0.hasPrefix("--") })
    let paths = arguments.dropFirst(2).filter { !$0.hasPrefix("--") }
    guard paths.count == 2 else {
        FileHandle.standardError.write("Usage: projectos copy|move SOURCE DESTINATION [--newer] [--progress]\n".data(using: .utf8)!)
        return 2
    }
    let source = (paths[0] as NSString).standardizingPath
    let destination = (paths[1] as NSString).standardizingPath
    guard lexists(source) else {
        print("Source not found: \(source)")
        return 1
    }
    var spec = TransferSpec(kind: arguments[1] == "move" ? .move : .copy, items: [], source: source, destination: destination)
    spec.newer = flags.contains("--newer")
    if isFolder(source) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: source)) ?? []
        spec.items = names.map { name -> Item in
            var st = stat()
            let path = joinPath(source, name)
            let real = lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            return Item(name: name, path: path, isDir: real)
        }
    } else {
        spec.source = (source as NSString).deletingLastPathComponent
        spec.items = [Item(name: (source as NSString).lastPathComponent, path: source, isDir: false)]
    }
    do { try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true) } catch {
        print("Cannot create destination: \(error.localizedDescription)")
        return 1
    }
    let engine = Engine(spec)
    engine.start()
    if flags.contains("--progress") {
        // One line per change of percentage, for scripts and for testing
        var shown = -1
        while !engine.isDone {
            let now = engine.snapshot
            if now.phase != .scanning && now.total > 0 {
                let percent = Int(100 * now.done / now.total)
                if percent != shown { shown = percent; print("\(percent)%  \(formatSize(now.done)) of \(formatSize(now.total))") }
            }
            usleep(50_000)
        }
    }
    engine.wait()
    let result = engine.result
    for line in result.errors { print("  " + line) }
    if result.failures > 0 {
        print("FAILED (\(result.failures) problem(s))")
        return 1
    }
    let done = engine.snapshot.done
    var line = String(format: "Done in %.1f s", result.seconds)
    if done > 0 && result.seconds > 0 { line += " at \(formatSize(Int64(Double(done) / result.seconds)))/s" }
    line += ": \(result.copied) copied"
    if result.same > 0 { line += ", \(result.same) already the same" }
    if result.older > 0 { line += ", \(result.older) kept because the destination is newer" }
    print(line)
    return 0
}
