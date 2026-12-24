// ProjectOS for macOS - speak instead of typing.
// On macOS 26 and later this uses Apple's SpeechAnalyzer: the words are worked out on this Mac, it keeps listening
// for as long as the mic is on, and it writes punctuation. Older systems fall back to the earlier speech service.
import AppKit
import Speech
import AVFoundation

/// Counts the sound arriving from the microphone, so a silent or blocked microphone can be told apart from a quiet room
private final class AudioMeter {
    private let lock = Lock()
    private var buffers = 0
    private var peak: Float = 0

    func add(_ buffer: AVAudioPCMBuffer) {
        var top: Float = 0
        if let data = buffer.floatChannelData {
            let samples = UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength))
            for sample in samples where abs(sample) > top { top = abs(sample) }
        }
        lock.sync { buffers += 1; if top > peak { peak = top } }
    }

    var reading: (buffers: Int, peak: Float) { lock.sync { (buffers, peak) } }
}

// ---------------- The macOS 26 engine ----------------

/// Sound goes in with `feed`, words come out through the two callbacks: `onLive` for the phrase still being spoken
/// (it replaces the last live phrase) and `onFinal` for a phrase that is settled.
@available(macOS 26.0, *)
final class SpeechStream: @unchecked Sendable {
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var target: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var reader: Task<Void, Never>?
    private(set) var language = ""

    func open(language wanted: String, hints: [String], status: @escaping @MainActor (String) -> Void,
              onLive: @escaping @MainActor (String) -> Void, onFinal: @escaping @MainActor (String) -> Void,
              onEnd: @escaping @MainActor (String?) -> Void) async throws {
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: wanted))
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale = locale else { throw NSError(domain: "ProjectOS", code: 1, userInfo: [NSLocalizedDescriptionKey: "No speech model for \(wanted)"]) }
        language = locale.identifier(.bcp47)
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        if await AssetInventory.status(forModules: [transcriber]) != .installed,
           let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            await status("Getting the mic ready...")
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !hints.isEmpty {
            // Names on screen, so they are more likely to be written the way they are spelled
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(hints.prefix(200))
            try? await analyzer.setContext(context)
        }
        target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.continuation = continuation
        self.analyzer = analyzer
        try await analyzer.start(inputSequence: stream)
        reader = Task {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    if result.isFinal { await onFinal(text) } else { await onLive(text) }
                }
                await onEnd(nil)
            } catch {
                await onEnd(error.localizedDescription)
            }
        }
    }

    /// Called from the microphone's own thread, one buffer at a time
    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let target = target, let continuation = continuation else { return }
        if buffer.format == target {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            converter?.primeMethod = .none
        }
        guard let converter = converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var given = false
        var problem: NSError?
        let status = converter.convert(to: out, error: &problem) { _, state in
            if given { state.pointee = .noDataNow; return nil }
            given = true
            state.pointee = .haveData
            return buffer
        }
        if (status == .haveData || status == .inputRanDry) && out.frameLength > 0 {
            continuation.yield(AnalyzerInput(buffer: out))
        }
    }

    /// No more sound: the last words still come out, then `onEnd` is called
    func close() async {
        continuation?.finish()
        continuation = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await reader?.value
    }

    /// Stop at once and drop what is still on its way
    func abort() async {
        continuation?.finish()
        continuation = nil
        reader?.cancel()
        await analyzer?.cancelAndFinishNow()
    }
}

// ---------------- The mic ----------------

@MainActor final class Dictation: NSObject {
    private var engine = AVAudioEngine()
    private var meter = AudioMeter()
    private var session = 0
    private var idle: Timer?
    private var soundCheck: Timer?
    private var modern: AnyObject?                  // SpeechStream on macOS 26
    private var words = 0
    private(set) var isListening = false
    private(set) var engineName = ""

    // The earlier speech service, for systems before macOS 26
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var legacyText = ""

    /// The phrase being spoken right now; each call replaces the one before
    var onLive: ((String) -> Void)?
    /// A phrase that is settled and stays
    var onFinal: ((String) -> Void)?
    var onState: ((Bool) -> Void)?
    var onProblem: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    /// Names on screen that should be spelled right
    var hints: (() -> [String])?

    /// What happened, step by step, for when the mic does not behave. Never the words that were said.
    static let logPath = NSHomeDirectory() + "/Library/Logs/ProjectOS/dictation.log"
    private func trace(_ line: String) {
        let folder = (Dictation.logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        guard let data = "\(stamp.string(from: Date()))  \(line)\n".data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: Dictation.logPath) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: Dictation.logPath, contents: data)
        }
    }

    func toggle() { if isListening { stop() } else { start() } }

    /// The mic stays on until it is clicked again. Typing while it is on is fine.
    func start() {
        guard !isListening else { return }
        isListening = true
        session += 1
        let mine = session
        words = 0
        onState?(true)
        trace("mic on. microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)  (0 not asked, 2 denied, 3 allowed)")
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                guard mine == self.session, self.isListening else { return }
                guard granted else {
                    self.trace("microphone permission refused")
                    self.fail("The mic cannot be used yet: the Microphone is switched off for ProjectOS. Open System Settings > Privacy & Security > Microphone, switch ProjectOS on, then click the mic again.")
                    return
                }
                if #available(macOS 26.0, *) { await self.beginModern(mine) } else { self.askThenBeginLegacy(mine) }
            }
        }
    }

    private func fail(_ problem: String) {
        stopSound()
        isListening = false
        onState?(false)
        onProblem?(problem)
    }

    private var language: String { Locale.preferredLanguages.first ?? "en-US" }

    /// Starts the microphone and hands each piece of sound to `receive`
    private func startSound(_ receive: @escaping (AVAudioPCMBuffer) -> Void) -> Bool {
        // A fresh engine each time: one that has been stopped can hold on to an old input format
        engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        trace("microphone format: \(Int(format.sampleRate)) Hz, \(format.channelCount) channel(s)")
        guard format.sampleRate > 0, format.channelCount > 0 else {
            fail("No microphone was found. Check System Settings > Sound > Input.")
            return false
        }
        let meter = AudioMeter()
        self.meter = meter
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            meter.add(buffer)
            receive(buffer)
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            trace("microphone did not start: \(error.localizedDescription)")
            fail("The microphone could not start: \(error.localizedDescription)")
            return false
        }
        let check = Timer(timeInterval: 3, target: self, selector: #selector(checkSound), userInfo: nil, repeats: false)
        RunLoop.main.add(check, forMode: .common)
        soundCheck = check
        restIdle()
        return true
    }

    private func stopSound() {
        idle?.invalidate(); idle = nil
        soundCheck?.invalidate(); soundCheck = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }

    @objc private func checkSound() {
        guard isListening else { return }
        let now = meter.reading
        trace("after 3 s: \(now.buffers) sound buffers, loudest \(String(format: "%.4f", now.peak))")
        if now.buffers == 0 {
            fail("The microphone gives ProjectOS no sound. Check System Settings > Privacy & Security > Microphone, and Sound > Input.")
        } else if now.peak < 0.0005 {
            onProblem?("The microphone is on but hears nothing. Check the input level in System Settings > Sound > Input, then speak.")
        }
    }

    /// A mic left on by mistake switches itself off after two minutes without a word
    private func restIdle() {
        idle?.invalidate()
        let timer = Timer(timeInterval: 120, target: self, selector: #selector(idlePassed), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        idle = timer
    }

    @objc private func idlePassed() {
        trace("two minutes without a word: mic off")
        stop()
    }

    // ----- macOS 26 -----

    @available(macOS 26.0, *)
    private func beginModern(_ mine: Int) async {
        let stream = SpeechStream()
        do {
            try await stream.open(language: language, hints: hints?() ?? [],
                status: { [weak self] text in self?.onStatus?(text) },
                onLive: { [weak self] text in
                    guard let self = self, mine == self.session else { return }
                    self.restIdle()
                    self.onLive?(text)
                },
                onFinal: { [weak self] text in
                    guard let self = self, mine == self.session else { return }
                    self.words += 1
                    self.restIdle()
                    self.onFinal?(text)
                },
                onEnd: { [weak self] problem in
                    guard let self = self, mine == self.session else { return }
                    self.trace("recognition ended. phrases: \(self.words). \(problem ?? "no error")")
                    if let problem = problem, self.isListening { self.fail("Speech recognition stopped: \(problem)") }
                })
        } catch {
            trace("the macOS 26 speech engine did not start: \(error.localizedDescription). Using the earlier service.")
            guard mine == session, isListening else { return }
            askThenBeginLegacy(mine)
            return
        }
        guard mine == session, isListening else {
            await stream.abort()
            return
        }
        modern = stream
        engineName = "on this Mac, \(stream.language)"
        trace("engine: SpeechAnalyzer, \(stream.language), on this Mac")
        if startSound({ buffer in stream.feed(buffer) }) { trace("listening") } else { await stream.abort(); modern = nil }
    }

    // ----- before macOS 26 -----

    private func askThenBeginLegacy(_ mine: Int) {
        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard mine == self.session, self.isListening else { return }
                guard status == .authorized else {
                    self.fail("The mic cannot be used yet: Speech Recognition is switched off for ProjectOS. Open System Settings > Privacy & Security > Speech Recognition, switch ProjectOS on, then click the mic again.")
                    return
                }
                self.beginLegacy(mine, restart: false)
            }
        }
    }

    private func beginLegacy(_ mine: Int, restart: Bool) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            fail("Speech recognition is not available on this Mac right now.")
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        self.recognizer = recognizer
        self.request = request
        legacyText = ""
        engineName = "Apple speech service, \(recognizer.locale.identifier)"
        trace("engine: earlier speech service, \(recognizer.locale.identifier)")
        if !restart && !startSound({ [weak self] buffer in
            // The request changes when a phrase ends, so ask for the current one each time
            DispatchQueue.main.async { self?.request?.append(buffer) }
        }) { return }
        task = recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let ended = (result?.isFinal ?? false) || error != nil
            Task { @MainActor in
                guard mine == self.session else { return }
                if let text = text, !text.isEmpty {
                    self.legacyText = text
                    self.restIdle()
                    self.onLive?(text)
                }
                guard ended else { return }
                // This service ends a phrase after a pause; keep the words and carry on listening
                if !self.legacyText.isEmpty { self.words += 1; self.onFinal?(self.legacyText) }
                self.task = nil
                if self.isListening { self.beginLegacy(mine, restart: true) }
            }
        }
    }

    // ----- stopping -----

    /// Mic off; the last words still arrive
    func stop() {
        guard isListening else { return }
        isListening = false
        stopSound()
        let now = meter.reading
        trace("mic off. \(now.buffers) sound buffers, loudest \(String(format: "%.4f", now.peak)), phrases so far \(words)")
        if #available(macOS 26.0, *), let stream = modern as? SpeechStream {
            modern = nil
            Task { await stream.close() }
        }
        request?.endAudio()
        onState?(false)
    }

    /// Mic off, and anything still on its way is dropped (used when the question is sent)
    func cancel() {
        let wasOn = isListening
        session += 1
        isListening = false
        stopSound()
        if #available(macOS 26.0, *), let stream = modern as? SpeechStream {
            modern = nil
            Task { await stream.abort() }
        }
        task?.cancel()
        task = nil
        request = nil
        if wasOn {
            trace("mic off (question sent)")
            onState?(false)
        }
    }

    /// For `projectos speech-status`: what this Mac offers, without asking for anything
    static func report() -> String {
        func name(_ status: AVAuthorizationStatus) -> String {
            switch status {
            case .authorized: return "allowed"
            case .denied: return "denied"
            case .restricted: return "restricted"
            default: return "not asked yet"
            }
        }
        var engine = "earlier Apple speech service (macOS before 26)"
        if #available(macOS 26.0, *) { engine = "SpeechAnalyzer, on this Mac (macOS 26)" }
        return """
        language: \(Locale.preferredLanguages.first ?? "en-US")
        speech engine: \(engine)
        microphone permission: \(name(AVCaptureDevice.authorizationStatus(for: .audio)))
        microphone found: \(AVCaptureDevice.default(for: .audio)?.localizedName ?? "none")
        """
    }
}

/// projectos transcribe-file SOUNDFILE: runs a recording through the same engine the mic uses, to check it without a microphone
func runTranscribeFile(_ arguments: [String]) async -> Int32 {
    guard arguments.count >= 3 else { print("Usage: projectos transcribe-file SOUNDFILE"); return 2 }
    guard #available(macOS 26.0, *) else { print("This check needs macOS 26."); return 1 }
    do {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: arguments[2]))
        let stream = SpeechStream()
        var finals: [String] = []
        var lives = 0
        try await stream.open(language: Locale.preferredLanguages.first ?? "en-US", hints: Array(arguments.dropFirst(3)),
                              status: { print("status: \($0)") }, onLive: { _ in lives += 1 }, onFinal: { finals.append($0) },
                              onEnd: { if let problem = $0 { print("ended with: \(problem)") } })
        // Fed in small pieces at the recording's own format, as the microphone would
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048) else { break }
            try file.read(into: buffer, frameCount: 2048)
            if buffer.frameLength == 0 { break }
            stream.feed(buffer)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        await stream.close()
        print("language: \(stream.language)   live updates: \(lives)   settled phrases: \(finals.count)")
        print("TEXT: " + finals.joined().trimmingCharacters(in: .whitespaces))
        return finals.isEmpty ? 1 : 0
    } catch {
        print("FAILED: \(error.localizedDescription)")
        return 1
    }
}
