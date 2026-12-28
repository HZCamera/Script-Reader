import Foundation
import AVFoundation
import Speech

/// Listens to the mic once and uses that single feed for both the level meter
/// (which drives "predict ahead") and speech recognition.
///
/// iOS 26 and later: Apple's SpeechAnalyzer, on-device, with fast "volatile" results.
/// Earlier iOS: SFSpeechRecognizer, on-device when the phone supports it.
final class SpeechEngine {
    private static let externalPorts: [AVAudioSession.Port] = [.usbAudio, .headsetMic, .lineIn]

    var onEvent: (([String: Any]) -> Void)?

    private let audio = AVAudioEngine()
    private let queue = DispatchQueue(label: "sidesprompter.speech")
    private var running = false
    private var starting = false
    private var engineName = ""
    private var contextual: [String] = []
    private var levelCounter = 0
    private var observers: [NSObjectProtocol] = []

    // Older engine
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var legacyFailures = 0

    // iOS 26 engine (stored untyped so this class still builds for older iOS)
    private var analyzerBox: AnyObject?

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.routeChanged()
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            self?.interrupted(note)
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Commands from the page

    func start(contextual words: [String]) {
        queue.async {
            self.contextual = words
            if self.running {
                // Already listening: the page started a fresh session after a pause. Carry on.
                self.emit(["type": "start", "engine": self.engineName])
                return
            }
            if self.starting { return }
            self.starting = true
            Task { await self.begin() }
        }
    }

    func stop() {
        queue.async {
            let wasActive = self.running || self.starting
            self.running = false
            self.starting = false
            self.stopAudio()
            self.task?.cancel()
            self.task = nil
            self.request?.endAudio()
            self.request = nil
            if #available(iOS 26.0, *), let session = self.analyzerBox as? AnalyzerSession {
                session.stop()
            }
            self.analyzerBox = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            _ = wasActive
            self.emit(["type": "end"])
        }
    }

    func reportRoute() {
        let input = AVAudioSession.sharedInstance().currentRoute.inputs.first
        emit(["type": "route", "name": input?.portName ?? ""])
    }

    // MARK: - Starting

    private func begin() async {
        let micAllowed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            AVAudioApplication.requestRecordPermission { cont.resume(returning: $0) }
        }
        guard micAllowed else {
            fail(code: "not-allowed", message: "Microphone access is off. Turn it on in Settings › Sides Prompter.")
            return
        }

        do {
            try configureSession()
        } catch {
            fail(code: "audio-capture", message: "Couldn't open the microphone: \(error.localizedDescription)")
            return
        }

        var name = ""
        if #available(iOS 26.0, *) {
            emit(["type": "status", "text": "Preparing Apple's speech model…"])
            let session = AnalyzerSession()
            do {
                try await session.start(
                    onStatus: { [weak self] text in self?.emit(["type": "status", "text": text]) },
                    onText: { [weak self] text, isFinal in
                        self?.emit(["type": "result", "text": text, "final": isFinal])
                    },
                    onFinished: { [weak self] in self?.analyzerFinished() }
                )
                analyzerBox = session
                name = "Apple on-device"
            } catch {
                analyzerBox = nil
                name = ""   // fall back to the older engine below
            }
        }

        if name.isEmpty {
            let status = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
            }
            guard status == .authorized else {
                fail(code: "not-allowed", message: "Speech recognition is off. Turn it on in Settings › Sides Prompter.")
                return
            }
            guard let rec = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer(), rec.isAvailable else {
                fail(code: "service-not-allowed", message: "Speech recognition isn't available right now.")
                return
            }
            recognizer = rec
            name = rec.supportsOnDeviceRecognition ? "iPhone on-device" : "Apple server"
            queue.async { self.newLegacyTask() }
        }

        do {
            try startAudio()
        } catch {
            fail(code: "audio-capture", message: "Couldn't start the microphone: \(error.localizedDescription)")
            return
        }

        queue.async {
            guard self.starting else { self.stopAudio(); return }   // stopped while starting
            self.starting = false
            self.running = true
            self.engineName = name
            self.legacyFailures = 0
            self.reportRoute()
            self.emit(["type": "start", "engine": name])
        }
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // .measurement turns off the iPhone's voice processing, which keeps a Comtek or lav feed clean.
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
        try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        // Prefer a plugged-in source (Comtek through an adapter, USB interface) over the built-in mic.
        if let external = session.availableInputs?.first(where: { Self.externalPorts.contains($0.portType) }) {
            try? session.setPreferredInput(external)
        }
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func fail(code: String, message: String) {
        queue.async {
            self.starting = false
            self.running = false
            self.emit(["type": "error", "code": code, "message": message])
            self.emit(["type": "end"])
        }
    }

    // MARK: - Audio

    private func startAudio() throws {
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "SidesPrompter", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input found."])
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        audio.prepare()
        try audio.start()
    }

    private func stopAudio() {
        audio.inputNode.removeTap(onBus: 0)
        if audio.isRunning { audio.stop() }
    }

    /// Runs on the audio thread for every ~20 ms of sound.
    private func process(_ buffer: AVAudioPCMBuffer) {
        if let samples = buffer.floatChannelData?[0] {
            let count = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<count {
                let v = samples[i]
                sum += v * v
            }
            let rms = count > 0 ? (sum / Float(count)).squareRoot() : 0
            levelCounter += 1
            if levelCounter % 2 == 0 {
                emit(["type": "level", "rms": Double(rms)])
            }
        }
        request?.append(buffer)
        if #available(iOS 26.0, *), let session = analyzerBox as? AnalyzerSession {
            session.feed(buffer)
        }
    }

    private func routeChanged() {
        queue.async {
            self.reportRoute()
            guard self.running else { return }
            // The input format can change when a Comtek or USB interface is plugged in or out.
            let session = AVAudioSession.sharedInstance()
            if let external = session.availableInputs?.first(where: { Self.externalPorts.contains($0.portType) }) {
                try? session.setPreferredInput(external)
            }
            self.stopAudio()
            do {
                try self.startAudio()
            } catch {
                self.emit(["type": "error", "code": "audio-capture", "message": "Lost the microphone after it changed. Press Listen again."])
            }
        }
    }

    private func interrupted(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw), type == .ended else { return }
        queue.async {
            guard self.running else { return }
            try? AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
            self.stopAudio()
            try? self.startAudio()
        }
    }

    // MARK: - Older engine (before iOS 26)

    /// Must run on `queue`.
    private func newLegacyTask() {
        task?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer?.supportsOnDeviceRecognition == true {
            req.requiresOnDeviceRecognition = true
        }
        req.contextualStrings = contextual
        req.addsPunctuation = false
        request = req
        task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self else { return }
            let text = result.map { Self.lastWords($0.bestTranscription.formattedString, count: 30) }
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            self.queue.async {
                guard req === self.request else { return }   // an old session we replaced or cancelled
                if let text = text {
                    self.emit(["type": "result", "text": text, "final": isFinal])
                    if !failed { self.legacyFailures = 0 }
                }
                if isFinal {
                    self.request = nil
                    self.restartLegacy(after: 0)
                } else if failed {
                    // Sessions end after a silence or about a minute: start a new one, backing off if it keeps failing.
                    self.request = nil
                    self.legacyFailures += 1
                    self.restartLegacy(after: min(2.0, 0.15 * Double(self.legacyFailures)))
                }
            }
        }
    }

    private func restartLegacy(after delay: Double) {
        queue.asyncAfter(deadline: .now() + delay) {
            guard self.running || self.starting, self.recognizer != nil, self.request == nil else { return }
            self.newLegacyTask()
        }
    }

    private static func lastWords(_ text: String, count: Int) -> String {
        let parts = text.split(separator: " ")
        return parts.suffix(count).joined(separator: " ")
    }

    // MARK: - iOS 26 engine

    private var analyzerRestarts: [Date] = []

    private func analyzerFinished() {
        // The analyzer stopped on its own. Start a fresh one if we're still listening.
        queue.asyncAfter(deadline: .now() + 0.3) {
            guard self.running else { return }
            guard #available(iOS 26.0, *) else { return }
            let now = Date()
            self.analyzerRestarts = self.analyzerRestarts.filter { now.timeIntervalSince($0) < 20 } + [now]
            if self.analyzerRestarts.count > 4 {
                self.emit(["type": "error", "code": "network", "message": "Speech recognition keeps stopping. Press Listen again."])
                return
            }
            let session = AnalyzerSession()
            Task {
                do {
                    try await session.start(
                        onStatus: { _ in },
                        onText: { [weak self] text, isFinal in
                            self?.emit(["type": "result", "text": text, "final": isFinal])
                        },
                        onFinished: { [weak self] in self?.analyzerFinished() }
                    )
                    self.queue.async { self.analyzerBox = session }
                } catch {
                    self.emit(["type": "error", "code": "network", "message": "Speech recognition stopped. Press Listen again."])
                }
            }
        }
    }

    private func emit(_ event: [String: Any]) {
        onEvent?(event)
    }
}

@available(iOS 26.0, *)
final class AnalyzerSession {
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var resultsTask: Task<Void, Never>?
    private var stopped = false

    func start(onStatus: @escaping (String) -> Void,
               onText: @escaping (String, Bool) -> Void,
               onFinished: @escaping () -> Void) async throws {
        let transcriber = SpeechTranscriber(
            locale: Locale(identifier: "en-US"),
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],   // rough words straight away, corrected as more audio arrives
            attributeOptions: []
        )
        // The model downloads once (needs signal), then works offline.
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            onStatus("Downloading Apple's speech model (one time only)…")
            try await install.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.continuation = continuation

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    onText(String(result.text.characters), result.isFinal)
                }
            } catch {}
            if let self = self, !self.stopped { onFinished() }
        }
        try await analyzer.start(inputSequence: stream)
    }

    /// Called on the audio thread.
    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let continuation = continuation else { return }
        if let target = format {
            if let converted = convert(buffer, to: target) {
                continuation.yield(AnalyzerInput(buffer: converted))
            }
        } else {
            continuation.yield(AnalyzerInput(buffer: buffer))
        }
    }

    func stop() {
        stopped = true
        continuation?.finish()
        continuation = nil
        let analyzer = self.analyzer
        self.analyzer = nil
        resultsTask?.cancel()
        Task {
            try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to target: AVAudioFormat) -> AVAudioPCMBuffer? {
        let source = buffer.format
        if source == target { return buffer }
        if converter == nil || converter?.inputFormat != source || converter?.outputFormat != target {
            converter = AVAudioConverter(from: source, to: target)
            converter?.primeMethod = .none
        }
        guard let converter = converter else { return nil }
        let ratio = target.sampleRate / source.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error || output.frameLength == 0 { return nil }
        return output
    }
}
