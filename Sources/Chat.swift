// ProjectOS for macOS - talks to Claude through the Claude CLI on this Mac.
// Follows github.com/profitelai/claude-cli-setup: the app shells out to `claude -p` and never holds an API key.
// The sign-in is the CLI's own (`claude auth login`), so calls run on the Claude plan and are not billed per token.
import Foundation

enum ChatOutcome {
    case reply(String)
    case failure(String)
}

final class ClaudeCLI: @unchecked Sendable {
    static let loginHint = "The Claude CLI on this Mac is not signed in, or its sign-in has run out. Open Terminal, run  claude auth login  and try again."
    static let missingHint = "The Claude CLI was not found on this Mac. Open Terminal and run  npm install -g @anthropic-ai/claude-code  then  claude auth login"

    private static let cacheLock = Lock()
    private static var cached: (tool: String, path: String)?

    private let lock = Lock()
    private var process: Process?
    private var stopped = false

    /// Folders a login shell would search. An app opened from the Dock does not get them by itself.
    private static func shellPath() -> [String] {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh")
        process.arguments = ["-lic", "printf '__FC__%s__FC__' \"$PATH\""]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return [] }
        // A shell start-up file that waits for an answer must not hold the chat up
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { if process.isRunning { process.terminate() } }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let parts = text.components(separatedBy: "__FC__")
        return parts.count >= 3 ? parts[1].split(separator: ":").map(String.init) : []
    }

    /// Finds the `claude` command and the search path its own helpers (node) need
    static func locate() -> (tool: String, path: String)? {
        if let hit = cacheLock.sync({ cached }) { return hit }
        let files = FileManager.default
        let home = NSHomeDirectory()
        let environment = ProcessInfo.processInfo.environment
        var folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        folders += shellPath()
        folders += [home + "/.claude/local", home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                    home + "/.npm-global/bin", home + "/.volta/bin", home + "/.bun/bin"]
        let nvm = home + "/.nvm/versions/node"
        if let versions = try? files.contentsOfDirectory(atPath: nvm) {
            for version in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
                folders.append(nvm + "/" + version + "/bin")
            }
        }
        folders += ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        folders = folders.filter { !$0.isEmpty && seen.insert($0).inserted }

        var tool: String?
        if let forced = environment["PROJECTOS_CLAUDE"], files.isExecutableFile(atPath: forced) { tool = forced }
        else { tool = folders.map { $0 + "/claude" }.first { files.isExecutableFile(atPath: $0) } }
        guard let found = tool else { return nil }
        let own = (found as NSString).deletingLastPathComponent
        let hit = (tool: found, path: ([own] + folders.filter { $0 != own }).joined(separator: ":"))
        cacheLock.sync { cached = hit }
        return hit
    }

    func cancel() {
        let running: Process? = lock.sync { stopped = true; return process }
        if let running = running, running.isRunning { running.terminate() }
    }

    /// One question, one answer. Blocks until Claude has answered; `onText` gets the answer so far as it arrives.
    func ask(prompt: String, system: String, model: String, onText: (String) -> Void) -> ChatOutcome {
        guard let cli = ClaudeCLI.locate() else { return .failure(ClaudeCLI.missingHint) }
        // A folder of its own, so no project instructions from elsewhere on the disk are picked up
        let folder = NSHomeDirectory() + "/Library/Application Support/ProjectOS/chat"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli.tool)
        // No tools, no plug-ins, no saved session: Claude can only answer in text. It cannot touch a file.
        var arguments = ["-p", prompt, "--exclude-dynamic-system-prompt-sections", "--system-prompt", system,
                         "--tools", "", "--setting-sources", "local", "--strict-mcp-config", "--no-session-persistence",
                         "--disable-slash-commands", "--output-format", "stream-json", "--verbose", "--include-partial-messages"]
        if !model.isEmpty { arguments += ["--model", model] }
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // Without an API key in its environment the CLI can only use the plan sign-in, so nothing is billed per call
        for key in ["ANTHROPIC_API_KEY", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"] { environment.removeValue(forKey: key) }
        environment["PATH"] = cli.path
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let errorLock = Lock()
        var errorText = Data()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { errorLock.sync { errorText.append(chunk) } }
        }
        do { try process.run() } catch {
            errors.fileHandleForReading.readabilityHandler = nil
            return .failure("The Claude CLI could not start: \(error.localizedDescription)")
        }
        lock.sync { self.process = process }

        var streamed = ""
        var final: String?
        var failed = false
        var rest = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            rest.append(chunk)
            while let newline = rest.firstIndex(of: 0x0A) {
                let line = rest[rest.startIndex..<newline]
                rest.removeSubrange(rest.startIndex...newline)
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let type = object["type"] as? String else { continue }
                if type == "stream_event", let event = object["event"] as? [String: Any],
                   let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let text = delta["text"] as? String {
                    streamed += text
                    onText(streamed)
                } else if type == "result" {
                    final = object["result"] as? String
                    failed = (object["is_error"] as? Bool) ?? false
                }
            }
        }
        process.waitUntilExit()
        errors.fileHandleForReading.readabilityHandler = nil
        lock.sync { self.process = nil }
        if lock.sync({ stopped }) { return .failure("Stopped.") }

        if let text = final, !failed, process.terminationStatus == 0 {
            return .reply(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if final == nil && !streamed.isEmpty && process.terminationStatus == 0 {
            return .reply(streamed.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var problem = (final ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if problem.isEmpty { problem = String(decoding: errorLock.sync { errorText }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        if problem.isEmpty { problem = "The Claude CLI ended with code \(process.terminationStatus)." }
        if problem.range(of: "oauth|authenticat|log ?in|expired|credential|not logged|api key", options: [.regularExpression, .caseInsensitive]) != nil {
            return .failure(ClaudeCLI.loginHint + "\n(" + problem.prefix(200) + ")")
        }
        return .failure(String(problem.prefix(600)))
    }
}

/// projectos ask "question": a quick check from Terminal that the Claude CLI answers
func runAsk(_ arguments: [String]) -> Int32 {
    guard arguments.count >= 3 else {
        print("Usage: projectos ask \"question\"")
        return 2
    }
    let prompt = "User: \(arguments[2])\n\nRespond now with your next message."
    switch ClaudeCLI().ask(prompt: prompt, system: "You are a brief, helpful assistant. Plain text only.",
                           model: arguments.count >= 4 ? arguments[3] : "haiku", onText: { _ in }) {
    case .reply(let text):
        print(text)
        return 0
    case .failure(let problem):
        print(problem)
        return 1
    }
}
