import AVFoundation
import Observation
import Speech

/// Live speech-to-text with Apple's recogniser, on device when supported.
/// Audio and recognition callbacks run off the main actor, so they're created
/// in `nonisolated` helpers and hop back with `Task { @MainActor in }`.
@MainActor
@Observable
final class SpeechCapture {
    enum Status: Equatable {
        case idle
        case listening
        case denied
        case unavailable
        case interrupted
        case unrecognized
        case failed(String)
    }

    private(set) var transcript = ""
    /// Apple's own words for why recognition ended, to diagnose a silent failure.
    private(set) var failure: String?
    private(set) var status: Status = .idle
    private(set) var isCapturePending = false
    private(set) var isFinalizing = false
    private(set) var needsTranscriptConfirmation = false
    private(set) var sessionRevision = 0
    private(set) var recognitionLocale: Locale
    /// Monotonic counter incremented when a live session emits recognized text.
    private(set) var transcriptRevision = 0
    /// 0...1, for the mic animation.
    private(set) var level: Double = 0

    private let engine = AVAudioEngine()
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var audioObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var finalizationTask: Task<Void, Never>?

    /// The language chosen in Settings → Voice language, or the phone's language.
    static var preferredLocale: Locale {
        let saved = UserDefaults.standard.string(forKey: VoiceLanguage.storageKey) ?? ""
        return saved.isEmpty ? .current : Locale(identifier: saved)
    }

    init(locale: Locale = SpeechCapture.preferredLocale) {
        recognitionLocale = locale
        recognizer = SFSpeechRecognizer(locale: locale)
    }

    /// Change language only between sessions. Keep the reviewed draft and its
    /// revision identity; replacing the entire capture would replay callbacks.
    func selectLocale(_ locale: Locale) {
        guard !isCapturePending else { return }
        recognitionLocale = locale
        recognizer = SFSpeechRecognizer(locale: locale)
        status = .idle
    }

    var isListening: Bool { status == .listening }

    func toggle() async {
        guard !isFinalizing, !isCapturePending || isListening else { return }
        if sessionID != nil {
            stop()
        } else {
            await start()
        }
    }

    func start() async {
        guard sessionID == nil else { return }
        let id = UUID()
        sessionID = id
        isCapturePending = true
        guard let recognizer, recognizer.isAvailable else {
            sessionID = nil
            isCapturePending = false
            status = .unavailable
            return
        }
        let speechAllowed = await SpeechCapture.requestSpeechPermission()
        guard sessionID == id else { return }
        if Task.isCancelled { teardown(); return }
        guard speechAllowed else {
            sessionID = nil
            isCapturePending = false
            status = .denied
            return
        }
        let micAllowed = await AVAudioApplication.requestRecordPermission()
        guard sessionID == id else { return }
        if Task.isCancelled { teardown(); return }
        guard micAllowed else {
            sessionID = nil
            isCapturePending = false
            status = .denied
            return
        }

        // Availability can change while either permission dialog is on screen.
        guard recognizer.isAvailable else {
            teardown()
            status = .unavailable
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            sessionActive = true
            observeAudioChanges(id: id)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            // The Simulator claims on-device support, then fails to start (kLSRErrorDomain 300).
            #if !targetEnvironment(simulator)
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            #endif
            self.request = request

            try SpeechCapture.installTap(on: engine.inputNode, request: request) { [weak self] level in
                Task { @MainActor in
                    guard let self, self.sessionID == id,
                          self.isListening, !self.isFinalizing else { return }
                    let smoothed = SpeechMeter.smoothed(previous: self.level, target: level)
                    if smoothed != self.level { self.level = smoothed }
                }
            }
            tapInstalled = true
            engine.prepare()
            try engine.start()

            sessionRevision &+= 1
            transcript = ""
            failure = nil
            transcriptRevision &+= 1
            needsTranscriptConfirmation = false
            status = .listening
            task = SpeechCapture.recognize(with: recognizer, request: request) { [weak self] text, isFinal, failed, reason in
                Task { @MainActor in
                    if let reason, self?.sessionID == id { self?.failure = reason }
                    self?.receiveRecognition(session: id, text: text, isFinal: isFinal, failed: failed)
                }
            }
        } catch {
            status = .failed(error.localizedDescription)
            teardown()
        }
    }

    /// Ends audio capture and gives the recognizer a short window to flush trailing words.
    func stop() {
        guard status == .listening, !isFinalizing else { return }
        isFinalizing = true
        let activeSession = sessionID
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        level = 0
        request?.endAudio()
        finalizationTask?.cancel()
        finalizationTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard !Task.isCancelled, let self, self.sessionID == activeSession else { return }
            self.needsTranscriptConfirmation = !self.transcript.isEmpty
            self.teardown()
            if self.status == .listening { self.status = .interrupted }
        }
    }

    /// Aborts recognition immediately (used when dismissing the sheet).
    func cancel() {
        teardown()
        if status == .listening {
            status = .idle
        }
    }

    /// Ends active recognition due to an audio interruption or route loss, preserving
    /// any text already captured while surfacing an accurate status to the user.
    func interrupt() {
        let wasListening = status == .listening
        teardown()
        if wasListening {
            needsTranscriptConfirmation = !transcript.isEmpty
            status = .interrupted
        }
    }

    /// Testable entry point for recognition callbacks; ignores callbacks whose session token is stale.
    func receiveRecognition(session: UUID, text: String?, isFinal: Bool, failed: Bool) {
        guard sessionID == session else { return }
        handle(text: text, isFinal: isFinal, failed: failed)
    }

    private func handle(text: String?, isFinal: Bool, failed: Bool) {
        // The recognizer may repeat an identical partial hypothesis. Do not
        // trigger another financial parse or reset the reviewed draft for it.
        if let text, !text.isEmpty, text != transcript {
            transcript = text
            transcriptRevision &+= 1
        }
        if isFinal || failed {
            needsTranscriptConfirmation = !transcript.isEmpty && (failed || text?.isEmpty != false)
            teardown()
            if status == .listening {
                status = transcript.isEmpty ? .unrecognized : (needsTranscriptConfirmation ? .interrupted : .idle)
            }
        }
    }

    private func observeAudioChanges(id: UUID) {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        let inactiveNotification: Notification.Name
        if #available(iOS 27.0, *) {
            inactiveNotification = AVAudioSession.didBecomeInactiveNotification
        } else {
            inactiveNotification = AVAudioSession.interruptionNotification
        }
        audioObservers = [inactiveNotification, AVAudioSession.routeChangeNotification].map { name in
            center.addObserver(forName: name, object: session, queue: nil) { [weak self] notification in
                if name == AVAudioSession.routeChangeNotification {
                    guard let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                          reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue || reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue else { return }
                } else if name == AVAudioSession.interruptionNotification {
                    guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          type == AVAudioSession.InterruptionType.began.rawValue else { return }
                }
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.interrupt()
                }
            }
        }
    }

    private func teardown() {
        finalizationTask?.cancel()
        finalizationTask = nil
        sessionID = nil
        isCapturePending = false
        isFinalizing = false
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        task?.cancel()
        task = nil
        request = nil
        level = 0
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
        audioObservers.removeAll()
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: Off-main helpers

    private nonisolated static func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private nonisolated static func installTap(
        on input: AVAudioInputNode,
        request: SFSpeechAudioBufferRecognitionRequest,
        onLevel: @escaping @Sendable (Double) -> Void
    ) throws {
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
            throw CocoaError(.featureUnsupported)
        }
        // The iOS 27 tap takes 100–400 ms buffers; 100 ms keeps the level meter lively.
        let frames = AVAudioFrameCount(max(4_800, format.sampleRate * 0.1))
        // The request is only appended to from the audio thread while it's live.
        nonisolated(unsafe) let request = request
        if #available(iOS 27.0, *) {
            try input.installAudioTap(onBus: 0, bufferSize: frames, format: format) { buffer, _ in
                // The tap hands over a read-only buffer; the recogniser takes a mutable copy.
                let copy = AVAudioPCMBuffer(copying: buffer)
                request.append(copy)
                onLevel(SpeechCapture.rmsLevel(of: copy))
            }
        } else {
            input.installTap(onBus: 0, bufferSize: frames, format: format) { buffer, _ in
                request.append(buffer)
                onLevel(SpeechCapture.rmsLevel(of: buffer))
            }
        }
    }

    private nonisolated static func recognize(
        with recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onUpdate: @escaping @Sendable (String?, Bool, Bool, String?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let reason = (error as NSError?).map { "\($0.domain) \($0.code): \($0.localizedDescription)" }
            onUpdate(result?.bestTranscription.formattedString, result?.isFinal ?? false, error != nil, reason)
        }
    }

    private nonisolated static func rmsLevel(of buffer: AVAudioPCMBuffer) -> Double {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0,
              buffer.format.channelCount > 0, buffer.stride > 0 else { return 0 }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        var energy = 0.0
        // Each channel pointer contains frameLength samples separated by stride.
        // Pool channels correctly for both planar and interleaved Float32 input.
        for channelIndex in 0..<channelCount {
            let channel = channels[channelIndex]
            for frame in 0..<frames {
                let sample = Double(channel[frame * buffer.stride])
                if sample.isFinite {
                    let bounded = min(1, max(-1, sample))
                    energy += bounded * bounded
                }
            }
        }
        return SpeechMeter.level(sumSquared: energy, sampleCount: frames * channelCount)
    }
}


/// Presentation-only audio envelope. No sample arrays, recordings, FFT or
/// changes to the recognition buffers. Bounded attack/release with a dead band.
enum SpeechMeter {
    nonisolated static func level(sumSquared: Double, sampleCount: Int) -> Double {
        guard sampleCount > 0, sumSquared.isFinite, sumSquared >= 0 else { return 0 }
        return min(1, sqrt(sumSquared / Double(sampleCount)) * 12)
    }

    nonisolated static func smoothed(previous: Double, target: Double) -> Double {
        let previous = previous.isFinite ? min(1, max(0, previous)) : 0
        let target = target.isFinite ? min(1, max(0, target)) : 0
        let next = previous + (target - previous) * (target > previous ? 0.65 : 0.35)
        if target == 0 && next < 0.02 { return 0 }
        if abs(next - previous) < 0.015 {
            return target == 0 ? next : previous
        }
        return next
    }
}
