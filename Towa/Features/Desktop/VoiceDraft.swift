import AVFoundation
import Observation
import Speech

/// 一个片段在定稿前会反复改写。始终用最新假设替换临时部分，保留已经定稿的前缀。
nonisolated struct DraftTranscript {
    private var confirmed = ""

    mutating func update(_ text: String, final: Bool) -> String {
        let current = confirmed + text
        if final { confirmed = current }
        return current.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor struct DraftRecognizer {
    typealias Input = @MainActor @Sendable () throws -> (Double, AsyncStream<Data>)
    typealias Result = @MainActor @Sendable (String, Bool) -> Void
    let run: (Locale, @escaping Input, @escaping Result) async throws -> Void

    static func local() -> Self {
        Self { locale, start, receive in
            guard let language = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
                throw VoiceDraft.Failure.language
            }
            let transcriber = DictationTranscriber(locale: language, preset: .progressiveLongDictation)
            do {
                if let assets = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await assets.downloadAndInstall()
                }
            } catch { throw VoiceDraft.Failure.download }
            try Task.checkCancellation()
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw VoiceDraft.Failure.language
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            try await analyzer.prepareToAnalyze(in: format)
            try Task.checkCancellation()
            let (rate, samples) = try start()
            let (input, sink) = AsyncStream<AnalyzerInput>.makeStream()
            try await analyzer.start(inputSequence: input)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await result in transcriber.results {
                        try Task.checkCancellation()
                        await receive(String(result.text.characters), result.isFinal)
                    }
                }
                group.addTask {
                    try await convert(samples, rate: rate, format: format, sink: sink)
                    try Task.checkCancellation()
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                do {
                    while try await group.next() != nil {}
                } catch {
                    group.cancelAll()
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
            }
        }
    }

    @concurrent private static func convert(_ samples: AsyncStream<Data>, rate: Double, format: AVAudioFormat,
                                            sink: AsyncStream<AnalyzerInput>.Continuation) async throws {
        defer { sink.finish() }
        guard let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let converter = AVAudioConverter(from: source, to: format) else { throw MicEncoder.Failure.format }
        converter.primeMethod = .none
        for await bytes in samples {
            try Task.checkCancellation()
            let count = bytes.count / MemoryLayout<Float>.stride
            let capacity = AVAudioFrameCount(ceil(Double(count) * format.sampleRate / rate)) + 64
            guard let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count)),
                  let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw MicEncoder.Failure.format }
            pcm.frameLength = AVAudioFrameCount(count)
            bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: pcm.floatChannelData![0], count: count * 4))
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true
                state.pointee = .haveData
                return pcm
            }
            if status == .error { throw error ?? MicEncoder.Failure.conversion }
            if output.frameLength > 0 { sink.yield(AnalyzerInput(buffer: output)) }
        }
    }
}

@MainActor @Observable final class VoiceDraft {
    enum Phase { case idle, preparing, listening, finishing }
    enum Failure: Error { case permission, language, download, unavailable, silence }
    private(set) var phase = Phase.idle
    var failure: Failure?
    var busy: Bool { phase != .idle }
    private let source: MicrophoneSource
    private let recognizer: DraftRecognizer
    @ObservationIgnored private var job: Task<Void, Never>?
    private var revision = 0

    init(source: MicrophoneSource, recognizer: DraftRecognizer) {
        self.source = source
        self.recognizer = recognizer
    }

    static func available(microphone: DesktopMicrophone.State) -> Bool {
        microphone == .off
    }

    func begin(locale: Locale, existing: String, write: @escaping (String) -> Void) {
        guard !busy else { return }
        revision += 1
        let id = revision
        phase = .preparing
        failure = nil
        job = Task {
            var transcript = DraftTranscript()
            var last = ""
            defer {
                if revision == id {
                    if phase == .listening { source.stop() }
                    phase = .idle
                    job = nil
                }
            }
            do {
                guard await source.permission() else { throw Failure.permission }
                try Task.checkCancellation()
                try await recognizer.run(locale, { [self] in
                    guard revision == id, phase == .preparing else { throw CancellationError() }
                    phase = .listening
                    return try source.start()
                }, { [self] text, final in
                    guard revision == id, phase == .listening || phase == .finishing else { return }
                    last = transcript.update(text, final: final)
                    write(last.isEmpty ? existing : PromptText.append([last], to: existing))
                })
                if id == revision && last.isEmpty { failure = .silence }
            } catch {
                if id == revision { failure = error as? Failure ?? .unavailable }
            }
        }
    }

    func finish() {
        guard phase == .listening else { return }
        phase = .finishing
        source.stop()
    }

    /// 退出会话保留已经显示的文本，后到的识别结果不能落入另一台 Mac 的草稿。
    func cancel() {
        revision += 1
        job?.cancel()
        job = nil
        if phase == .listening { source.stop() }
        phase = .idle
        failure = nil
    }
}
