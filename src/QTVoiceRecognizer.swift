// 本地语音输入：用 macOS 26 起系统自带的端侧识别模型（SpeechAnalyzer），声音不离开本机。
// 只做「录音 → 文字」，按键、提示条、上屏都在 Obj-C 那边（QTVoiceInput.m）。
// Obj-C 侧按名字 NSClassFromString(@"QTVoiceRecognizer") 取用，不依赖生成的 Swift 头文件。
import AVFoundation
import Foundation
import Speech
#if canImport(FoundationModels)
import FoundationModels
#endif

@objc(QTVoiceRecognizer)
public final class QTVoiceRecognizer: NSObject {
    /// 系统是否有端侧识别（macOS 26 及以上）。
    @objc public static var isSupported: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// 识别过程中的文字，主线程回调：(已确定的部分, 还会变的部分)。
    @objc public var onPartial: ((String, String) -> Void)?
    /// 麦克风音量（0…1，约每 50 毫秒一次），主线程回调，给声波动画用。
    @objc public var onLevel: ((Float) -> Void)?
    /// 第一次使用前系统要下载中文语音模型时回调（主线程）。
    @objc public var onPreparing: (() -> Void)?

    private var session: AnyObject?

    @objc public var isRunning: Bool { session != nil }

    /// 系统自带的端侧大模型（Apple Intelligence）能不能用来做语义整理。
    /// 中国大陆等地区系统会报「设备不符合条件」，这时只用本地规则和词库。
    @objc public static var canRefine: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// 语义整理：去口头禅、改明显的同音错字，不改写、不增删意思。
    /// 超时（默认 1.5 秒）、出错、或改动太大时回调 nil，调用方用原文。主线程回调。
    @objc(refineText:timeout:completion:)
    public static func refine(_ text: String, timeout: TimeInterval, completion: @escaping (String?) -> Void) {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *), canRefine, !text.isEmpty {
            let box = RefineOnce(completion)
            let task = Task {
                let session = LanguageModelSession(instructions: """
                    你是中文语音输入的校对助手。用户给你一段语音识别出来的文字。
                    只做两件事：1. 改正明显的同音错别字（比如「会议既要」改成「会议纪要」）；2. 去掉没有意义的口头禅（嗯、呃、句首单独的啊、那个）。
                    句末的语气词（吧、呢、吗、啊、呀、啦、嘛）要保留。不要改写句子，不要增删内容，不要回答问题，不要解释。
                    只输出改好的文字本身。
                    """)
                let response = try? await session.respond(to: text, options: GenerationOptions(temperature: 0))
                box.finish(response.map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { task.cancel(); box.finish(nil) }
            return
        }
        #endif
        DispatchQueue.main.async { completion(nil) }
    }

    /// 提前下载、准备中文模型，避免第一次按键时等待。
    @objc(prepareWithCompletion:)
    public func prepare(completion: ((Bool) -> Void)?) {
        guard #available(macOS 26.0, *) else { completion?(false); return }
        Task {
            let ok = (try? await VoiceSession.ensureAssets(dictation: false)) != nil
            await MainActor.run { completion?(ok) }
        }
    }

    /// 开始录音识别。completion 在主线程回调：(最终文字, 错误说明)，二者至多一个非空；取消时都为空。
    @objc(startWithVocabulary:dictation:completion:)
    public func start(vocabulary: [String], dictation: Bool,
                      completion: @escaping (String?, String?) -> Void) -> Bool {
        guard #available(macOS 26.0, *) else { completion(nil, "需要 macOS 26 或更新版本。"); return false }
        guard session == nil else { return false }
        let new = VoiceSession(vocabulary: vocabulary, dictation: dictation)
        new.onPartial = { [weak self] done, pending in self?.onPartial?(done, pending) }
        new.onLevel = { [weak self] level in self?.onLevel?(level) }
        new.onPreparing = { [weak self] in self?.onPreparing?() }
        session = new
        new.start { [weak self, weak new] text, error in
            if let self, let new, self.session === new { self.session = nil }
            completion(text, error)
        }
        return true
    }

    /// 测试用：把音频文件当麦克风，按 0.1 秒一块喂进同一条识别流程。
    @objc(transcribeFile:completion:)
    public func transcribe(file path: String, completion: @escaping (String?, String?) -> Void) -> Bool {
        guard #available(macOS 26.0, *) else { completion(nil, "需要 macOS 26 或更新版本。"); return false }
        guard session == nil else { return false }
        let new = VoiceSession(vocabulary: [], dictation: false)
        new.onPartial = { [weak self] done, pending in self?.onPartial?(done, pending) }
        session = new
        new.startFile(path) { [weak self, weak new] text, error in
            if let self, let new, self.session === new { self.session = nil }
            completion(text, error)
        }
        return true
    }

    /// 松开按键：停止录音，等最后一段识别完再回调。
    @objc public func stop() {
        guard #available(macOS 26.0, *), let s = session as? VoiceSession else { return }
        s.stop()
    }

    /// 放弃这次录音，不回调文字。
    @objc public func cancel() {
        guard #available(macOS 26.0, *), let s = session as? VoiceSession else { return }
        session = nil
        s.cancel()
    }
}

@available(macOS 26.0, *)
// 状态只在主线程改；音频回调只碰线程安全的 continuation。
private final class VoiceSession: @unchecked Sendable {
    static let locale = Locale(identifier: "zh-CN")
    /// 送给识别器的格式：16 kHz 单声道 16 位整数。
    /// macOS 27.2 实测：Float32 缓冲区一交给 AnalyzerInput 就崩溃（hex 用的 Float32 在这里不行），Int16 正常。
    static let audioFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                           channels: 1, interleaved: true)!
    static let maxSeconds: TimeInterval = 120

    var onPartial: ((String, String) -> Void)?
    var onLevel: ((Float) -> Void)?
    private var lastLevelTime: TimeInterval = 0
    var onPreparing: (() -> Void)?

    private let vocabulary: [String]
    private let dictation: Bool
    private let engine = AVAudioEngine()
    private var continuation: AudioTee?
    private var work: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var completion: ((String?, String?) -> Void)?
    private var cancelled = false
    private var finished = false
    private var limitTimer: Timer?

    init(vocabulary: [String], dictation: Bool) {
        self.vocabulary = vocabulary
        self.dictation = dictation
    }

    static func makeModule(dictation: Bool) -> any SpeechModule {
        if dictation {
            return DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                        reportingOptions: [.volatileResults], attributeOptions: [])
        }
        // 上屏用的「准」识别器：不开 fastResults（FLEURS 字错率 9.0%，开了是 9.6%）。
        return SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
    }

    /// 显示用的「快」识别器：.fastResults 让字边说边出（不开的话系统攒到十几秒或说完才给，11-25 实测）。
    /// 两个识别器挂在同一个 SpeechAnalyzer 上，共用一份音频；FLEURS 上最终字错率 9.2%。
    static func makeDisplayModule() -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [],
                          reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    }

    /// 中文模型没装就装上（系统统一下载管理，只需一次）。返回时已可用，否则抛错。
    @discardableResult
    static func ensureAssets(dictation: Bool, preparing: (() -> Void)? = nil) async throws -> Bool {
        let module = makeModule(dictation: dictation)
        if await AssetInventory.status(forModules: [module]) == .installed { return true }
        preparing?()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        guard await AssetInventory.status(forModules: [module]) == .installed else {
            throw NSError(domain: "QTVoice", code: 1, userInfo: [NSLocalizedDescriptionKey: "中文语音模型还没装好，请稍后再试。"])
        }
        return true
    }

    func start(completion: @escaping (String?, String?) -> Void) {
        self.completion = completion
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    // 弹授权框期间用户多半已经松开按键；授权后这一次不录，下次按住即可。
                    self.finish(nil, granted ? "已允许麦克风，请重新按住快捷键说话。" : "没有麦克风权限，可在「系统设置 › 隐私与安全性 › 麦克风」里打开 Ztype。")
                }
            }
        default:
            finish(nil, "没有麦克风权限，可在「系统设置 › 隐私与安全性 › 麦克风」里打开 Ztype。")
        }
    }

    func startFile(_ path: String, completion: @escaping (String?, String?) -> Void) {
        self.completion = completion
        let (continuation, stream, displayStream) = AudioTee.make()
        self.continuation = continuation
        do {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            let source = file.processingFormat
            guard let converter = AVAudioConverter(from: source, to: Self.audioFormat) else { finish(nil, "音频格式不支持。"); return }
            let chunk = AVAudioFrameCount(source.sampleRate / 10)
            var buffers: [AVAudioPCMBuffer] = []
            while file.framePosition < file.length {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunk) else { break }
                try file.read(into: buffer, frameCount: chunk)
                if let out = Self.convert(buffer, with: converter) { buffers.append(out) }
            }
            // 环境变量 QT_VOICE_REALTIME=1：按真实说话速度每 0.1 秒喂一块（模拟麦克风），否则一次喂完。
            if ProcessInfo.processInfo.environment["QT_VOICE_REALTIME"] == "1" {
                Thread.detachNewThread {
                    for buffer in buffers { continuation.yield(buffer); Thread.sleep(forTimeInterval: 0.1) }
                    continuation.finish()
                }
                self.continuation = nil
            } else {
                for buffer in buffers { continuation.yield(buffer) }
                continuation.finish(); self.continuation = nil
            }
        } catch { finish(nil, "读不了音频文件。"); return }
        analyze(stream, display: displayStream)
    }

    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) -> AVAudioPCMBuffer? {
        let target = audioFormat
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard error == nil, out.frameLength > 0 else { return nil }
        // AnalyzerInput 要求缓冲区刚好装满（容量 = 实际帧数），否则直接崩溃；拷一份刚好大小的。
        guard let exact = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: out.frameLength),
              let from = out.int16ChannelData?[0], let to = exact.int16ChannelData?[0] else { return nil }
        exact.frameLength = out.frameLength
        to.update(from: from, count: Int(out.frameLength))
        return exact
    }

    private func begin() {
        let (continuation, stream, displayStream) = AudioTee.make()
        self.continuation = continuation
        // 先开麦克风、把声音攒进队列，模型准备好后从头读，不丢开头几个字。
        let input = engine.inputNode
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let converter = AVAudioConverter(from: hardware, to: Self.audioFormat) else {
            finish(nil, "没有可用的麦克风。"); return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { [weak self] buffer, _ in
            guard let out = Self.convert(buffer, with: converter) else { return }
            continuation.yield(out)
            self?.reportLevel(out)
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            finish(nil, "打不开麦克风，请检查声音输入设备。"); return
        }
        limitTimer = Timer.scheduledTimer(withTimeInterval: Self.maxSeconds, repeats: false) { [weak self] _ in self?.stop() }
        analyze(stream, display: displayStream)
    }

    private func analyze(_ stream: AsyncStream<AnalyzerInput>, display displayStream: AsyncStream<AnalyzerInput>) {
        let vocabulary = self.vocabulary, dictation = self.dictation
        let preparing = { [weak self] in DispatchQueue.main.async { self?.onPreparing?() } }
        work = Task { [weak self] in
            do {
                try await Self.ensureAssets(dictation: dictation, preparing: preparing)
                let module = Self.makeModule(dictation: dictation)
                let display = Self.makeDisplayModule()
                let analyzer = SpeechAnalyzer(modules: [module])
                // 显示用的识别器单独一个分析器：挂在同一个分析器上会被「准」的拖慢，又变成说完才出字（实测）。
                let displayAnalyzer = SpeechAnalyzer(modules: [display])
                await MainActor.run { self?.analyzer = analyzer }
                if !vocabulary.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings[.general] = vocabulary
                    try await analyzer.setContext(context)
                }
                try await analyzer.prepareToAnalyze(in: Self.audioFormat)
                try await displayAnalyzer.prepareToAnalyze(in: Self.audioFormat)
                let displayRun = Task {
                    if let last = try? await displayAnalyzer.analyzeSequence(displayStream) {
                        try? await displayAnalyzer.finalizeAndFinish(through: last)
                    } else { await displayAnalyzer.cancelAndFinishNow() }
                }
                let results = Task { try await Self.collect(module, partial: { _, _ in }) }
                let shown = Task { _ = try? await Self.collect(display, partial: { done, pending in
                    DispatchQueue.main.async { self?.onPartial?(done, pending) }
                }) }
                if let last = try await analyzer.analyzeSequence(stream) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                let text = try await results.value
                shown.cancel(); displayRun.cancel()
                Task { await displayAnalyzer.cancelAndFinishNow() }
                await MainActor.run { self?.finish(text, nil) }
            } catch {
                await MainActor.run {
                    guard let self, !self.cancelled else { return }
                    self.finish(nil, (error as NSError).domain == "QTVoice" ? error.localizedDescription : "语音识别没有完成，请再试一次。")
                }
            }
        }
    }

    /// 均方根音量换成 0…1（按分贝，-50 dB 以下算安静），限流到约 20 次/秒。
    private func reportLevel(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.int16ChannelData?[0], buffer.frameLength > 0 else { return }
        var sum: Double = 0
        for i in 0..<Int(buffer.frameLength) { let v = Double(samples[i]) / 32768; sum += v * v }
        let rms = (sum / Double(buffer.frameLength)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        let level = Float(min(max((db + 50) / 40, 0), 1))
        let now = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async { [weak self] in
            guard let self, now - self.lastLevelTime >= 0.045 else { return }
            self.lastLevelTime = now
            self.onLevel?(level)
        }
    }

    private static func collect(_ module: any SpeechModule, partial: @escaping (String, String) -> Void) async throws -> String {
        var final = ""
        func handle(_ text: AttributedString, _ isFinal: Bool) {
            let piece = String(text.characters)
            if isFinal { final += piece; partial(final, "") } else { partial(final, piece) }
        }
        if let transcriber = module as? SpeechTranscriber {
            for try await result in transcriber.results { handle(result.text, result.isFinal) }
        } else if let transcriber = module as? DictationTranscriber {
            for try await result in transcriber.results { handle(result.text, result.isFinal) }
        }
        return final
    }

    private func stopAudio() {
        limitTimer?.invalidate(); limitTimer = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        continuation?.finish(); continuation = nil
    }

    func stop() { stopAudio() }

    func cancel() {
        cancelled = true
        stopAudio()
        work?.cancel()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        completion = nil
        finished = true
    }

    private func finish(_ text: String?, _ error: String?) {
        guard !finished else { return }
        finished = true
        stopAudio()
        let done = completion; completion = nil
        done?(cancelled ? nil : text, cancelled ? nil : error)
    }
}

/// 回调只走一次（结果和超时谁先到算谁），在主线程。
private final class RefineOnce: @unchecked Sendable {
    private var completion: ((String?) -> Void)?
    private let lock = NSLock()
    init(_ completion: @escaping (String?) -> Void) { self.completion = completion }
    func finish(_ value: String?) {
        lock.lock(); let done = completion; completion = nil; lock.unlock()
        guard let done else { return }
        DispatchQueue.main.async { done(value) }
    }
}

/// 同一份麦克风音频分给两个分析器（上屏用的、显示用的）。线程安全：AsyncStream 的 continuation 可以跨线程 yield。
@available(macOS 26.0, *)
private final class AudioTee: @unchecked Sendable {
    private let main: AsyncStream<AnalyzerInput>.Continuation
    private let display: AsyncStream<AnalyzerInput>.Continuation
    private init(_ main: AsyncStream<AnalyzerInput>.Continuation, _ display: AsyncStream<AnalyzerInput>.Continuation) {
        self.main = main; self.display = display
    }
    static func make() -> (AudioTee, AsyncStream<AnalyzerInput>, AsyncStream<AnalyzerInput>) {
        let (a, ac) = AsyncStream<AnalyzerInput>.makeStream()
        let (b, bc) = AsyncStream<AnalyzerInput>.makeStream()
        return (AudioTee(ac, bc), a, b)
    }
    func yield(_ buffer: AVAudioPCMBuffer) {
        main.yield(AnalyzerInput(buffer: buffer))
        display.yield(AnalyzerInput(buffer: buffer))
    }
    func finish() { main.finish(); display.finish() }
}
