import AVFoundation
import OpusFileBridge

private final class PlaybackRing: @unchecked Sendable {
    let pointer: OpaquePointer
    init(tracks: Int) throws {
        guard let pointer = gday_playback_create(UInt32(tracks), StreamingPlayback.capacity) else {
            throw ServiceError("Playback supports up to 32 audio tracks.")
        }
        self.pointer = pointer
    }
    deinit { gday_playback_destroy(pointer) }
}

/// Owns all decoder/engine operations on one serial queue. The source node only
/// touches the C SPSC ring. All tracks advance under one consumer cursor, so a
/// slow disk inserts shared silence rather than letting one track drift.
final class StreamingPlayback: @unchecked Sendable {
    static let capacity: UInt32 = 16384  // 341 ms at 48 kHz, independent of duration.
    static let blockSize: UInt32 = 4096
    struct Snapshot: Sendable {
        let time: Double
        let playing: Bool
        let ended: Bool
        let revision: UUID
        let error: String?
        let requiresReload: Bool
        let trackErrors: [Int: String]
        /// Monotonic uptime when the transport sampled `time`, so a late delivery keeps its age.
        let sampledAt: TimeInterval
        /// Errors and completion must reach the main actor; clock samples may be superseded.
        var isEvent: Bool { error != nil || ended }
    }
    var onUpdate: (@Sendable (Snapshot) -> Void)?
    private let queue = DispatchQueue(label: "com.gdaymeetings.playback", qos: .userInitiated)
    private var readers: [(any StreamingAudioReading)?] = []
    private var trackErrors: [Int: String] = [:]
    private var mutedTracks: Set<Int> = []
    private let openReader: @Sendable (URL) throws -> any StreamingAudioReading
    private var buffers: [AVAudioPCMBuffer] = []
    private var ring: PlaybackRing?
    private var engine: AVAudioEngine?
    private var pitch: AVAudioUnitTimePitch?
    private var timer: DispatchSourceTimer?
    private var configurationObserver: NSObjectProtocol?
    private var playing = false
    private var closed = false
    private var requiresReload = false
    private var origin: Int64 = 0
    private var produced: Int64 = 0
    private var totalFrames: Int64 = 0
    private var endFrame: Int64 = 0
    private var revision = UUID()
    private var drainStarted: TimeInterval?
    /// Invalidates a deferred engine pause when a later command takes over.
    private var pauseGeneration = 0
    private let silent: Bool
    private let manualRendering: Bool

    init(
        silent: Bool = false, manualRendering: Bool = false,
        openReader: @escaping @Sendable (URL) throws -> any StreamingAudioReading = {
            try StreamingAudioReader.open($0)
        }
    ) {
        self.openReader = openReader
        self.silent = silent
        self.manualRendering = manualRendering
    }
    deinit {
        timer?.cancel()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        engine?.stop()
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let result: T = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
        try Task.checkCancellation()
        return result
    }

    func prepare(files: [URL], unavailableTracks: [Int: String] = [:]) async throws -> Double {
        try await perform { [self] in
            guard !closed, !files.isEmpty else { throw CancellationError() }
            trackErrors = unavailableTracks
            readers = files.enumerated().map { index, file in
                guard trackErrors[index] == nil else { return nil }
                do {
                    let reader = try openReader(file)
                    guard reader.totalFrames > 0 else { throw ServiceError("This audio track is empty.") }
                    return reader
                }
                catch {
                    trackErrors[index] = error.localizedDescription
                    return nil
                }
            }
            publish()
            try requirePlayableTrack()
            totalFrames = readers.compactMap { $0?.totalFrames }.max() ?? 0
            endFrame = totalFrames
            guard totalFrames > 0 else { throw ServiceError("This recording is empty.") }
            let ring = try PlaybackRing(tracks: readers.count)
            // Nothing renders yet; the first Play fades in from silence.
            gday_playback_silence(ring.pointer)
            self.ring = ring
            updateMix()
            buffers = try readers.map { _ in
                guard
                    let buffer = AVAudioPCMBuffer(pcmFormat: StreamingAudioReader.format, frameCapacity: Self.blockSize)
                else {
                    throw ServiceError("Cannot allocate playback buffer.")
                }
                return buffer
            }
            let engine = AVAudioEngine()
            let source = AVAudioSourceNode(format: StreamingAudioReader.format) { _, _, frames, audio in
                let buffers = UnsafeMutableAudioBufferListPointer(audio)
                guard buffers.count == 2, let left = buffers[0].mData, let right = buffers[1].mData else {
                    return kAudio_ParamError
                }
                gday_playback_render(
                    ring.pointer, left.assumingMemoryBound(to: Float.self), right.assumingMemoryBound(to: Float.self),
                    frames)
                return noErr
            }
            let pitch = AVAudioUnitTimePitch()
            engine.attach(source)
            engine.attach(pitch)
            engine.connect(source, to: pitch, format: StreamingAudioReader.format)
            engine.connect(pitch, to: engine.mainMixerNode, format: StreamingAudioReader.format)
            engine.mainMixerNode.outputVolume = silent ? 0 : 1
            if manualRendering {
                try engine.enableManualRenderingMode(
                    .offline, format: StreamingAudioReader.format, maximumFrameCount: Self.blockSize)
            }
            self.engine = engine
            self.pitch = pitch
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                self?.audioConfigurationChanged()
            }
            try fill()
            return Double(totalFrames) / 48000
        }
    }

    /// A prepared, paused engine also receives route notifications. Invalidate it
    /// for the next explicit Play, but only report an interrupted playback session.
    func audioConfigurationChanged() {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            let interrupted = self.playing
            self.requiresReload = true
            self.playing = false
            self.haltEngine()
            self.timer?.cancel()
            self.timer = nil
            self.publish(
                error: interrupted ? "Audio output changed. Press Play to resume with the current device." : nil)
        }
    }

    func seek(to seconds: Double, revision: UUID, end: Double? = nil) async throws {
        try await perform { [self] in try seekOnQueue(to: seconds, revision: revision, end: end) }
    }

    /// Enqueue before publishing UI changes. Seeking and resuming stay together
    /// on the transport queue, so a busy main actor cannot postpone either step.
    func requestSeek(
        to seconds: Double, revision: UUID, end: Double? = nil, resumeRate: Double?,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        queue.async { [self] in
            do {
                try seekOnQueue(to: seconds, revision: revision, end: end)
                if let resumeRate { try playOnQueue(rate: resumeRate) }
                completion(.success(()))
            }
            catch { completion(.failure(error)) }
        }
    }

    private func seekOnQueue(to seconds: Double, revision: UUID, end: Double?) throws {
        guard !closed, let ring, let engine else { throw CancellationError() }
        guard seconds.isFinite, end == nil || end!.isFinite else {
            throw ServiceError("The audio range is invalid.")
        }
        playing = false
        pauseGeneration += 1
        timer?.cancel()
        timer = nil
        // Pause quiesces the consumer before resetting the SPSC ring and keeps
        // the graph's prepared resources. Clear the time-pitch history so a seek
        // cannot replay audio retained from the previous position.
        engine.pause()
        pitch?.auAudioUnit.reset()
        let duration = Double(totalFrames) / 48000
        endFrame = Int64((min(duration, max(0, end ?? duration)) * 48000).rounded())
        origin = min(endFrame, Int64((min(duration, max(0, seconds)) * 48000).rounded()))
        produced = origin
        self.revision = revision
        drainStarted = nil
        // Also silences the output: the next Play fades in from zero.
        gday_playback_reset(ring.pointer)
        for index in readers.indices {
            guard let reader = readers[index] else { continue }
            do { try reader.seek(frame: min(origin, reader.totalFrames)) }
            catch { failTrack(index, error: error) }
        }
        try requirePlayableTrack()
        try fill()
        publish()
    }

    func play(rate: Double) async throws {
        try await perform { [self] in try playOnQueue(rate: rate) }
    }

    func requestPlay(rate: Double, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async { [self] in
            do {
                try playOnQueue(rate: rate)
                completion(.success(()))
            }
            catch { completion(.failure(error)) }
        }
    }

    private func playOnQueue(rate: Double) throws {
        guard !closed, let engine, let pitch, let ring else { throw CancellationError() }
        guard !requiresReload else {
            throw ServiceError("Audio output changed. Press Play to resume with the current device.")
        }
        pitch.rate = Float(rate)
        try fill()
        // Resuming during a pause fade continues the ramp from its current level.
        pauseGeneration += 1
        gday_playback_fade(ring.pointer, 1)
        if !engine.isRunning { try engine.start() }
        playing = true
        drainStarted = nil
        if !manualRendering {
            // Buffer maintenance is independent of display refresh. Even at 2×,
            // the ring holds 170 ms; a 50 ms refill leaves ample headroom.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.05, leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in
                guard let self, !self.closed, self.playing else { return }
                do {
                    try self.fill()
                    self.updateEnd()
                    self.publish()
                }
                catch { self.fail(error.localizedDescription) }
            }
            self.timer?.cancel()
            self.timer = timer
            timer.resume()
        }
        publish()
    }
    func pause() {
        queue.async { [self] in
            guard !closed else { return }
            playing = false
            timer?.cancel()
            timer = nil
            guard let ring, let engine, engine.isRunning, !manualRendering else {
                haltEngine()
                publish()
                return
            }
            // Fade out instead of cutting the signal mid-waveform. Rendering
            // stops consuming once silent; the engine pauses after the faded
            // audio has passed through time-pitch to the output.
            gday_playback_fade(ring.pointer, 0)
            pauseGeneration += 1
            let generation = pauseGeneration
            publish()
            queue.asyncAfter(deadline: .now() + Self.fadeOutDelay(pitch: pitch)) { [weak self] in
                guard let self, !self.closed, !self.playing, self.pauseGeneration == generation else { return }
                self.haltEngine()
                self.publish()
            }
        }
    }

    /// Fade length at the current speed, plus time-pitch latency and an
    /// allowance for audio time-pitch has already pulled ahead of its output
    /// (about 75 ms in offline renders) and one output I/O cycle.
    private static func fadeOutDelay(pitch: AVAudioUnitTimePitch?) -> TimeInterval {
        let fade = Double(GDAY_PLAYBACK_FADE_FRAMES) / StreamingAudioReader.sampleRate
        return fade / Double(max(0.25, pitch?.rate ?? 1)) + min(0.2, pitch?.auAudioUnit.latency ?? 0) + 0.12
    }

    /// Pauses immediately. Time-pitch pulls source audio ahead of its output,
    /// so clear that unfaded history too; the next Play fades in from silence.
    private func haltEngine() {
        engine?.pause()
        pitch?.auAudioUnit.reset()
        if let ring { gday_playback_silence(ring.pointer) }
    }
    func setRate(_ rate: Double) { queue.async { [self] in pitch?.rate = Float(rate) } }
    func setMuted(_ muted: Set<Int>) {
        queue.async { [self] in
            mutedTracks = muted
            updateMix()
        }
    }
    func close(removing temporary: [URL] = []) {
        queue.async { [self] in
            closeOnQueue(removing: temporary)
        }
    }
    func shutdown(removing temporary: [URL] = []) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                closeOnQueue(removing: temporary)
                continuation.resume()
            }
        }
    }
    private func closeOnQueue(removing temporary: [URL]) {
        closed = true
        playing = false
        timer?.cancel()
        timer = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine?.stop()
        engine = nil
        pitch = nil
        readers = []
        buffers = []
        ring = nil
        for url in temporary { try? FileManager.default.removeItem(at: url) }
    }

    private func fill() throws {
        guard let ring else { return }
        while produced < endFrame, gday_playback_free(ring.pointer) >= Self.blockSize {
            let count = UInt32(min(Int64(Self.blockSize), endFrame - produced))
            for (index, reader) in readers.enumerated() {
                let buffer = buffers[index]
                let channels = buffer.floatChannelData!
                channels[0].update(repeating: 0, count: Int(Self.blockSize))
                channels[1].update(repeating: 0, count: Int(Self.blockSize))
                if let reader, produced < reader.totalFrames {
                    do { try reader.read(into: buffer, frames: Self.blockSize) }
                    catch {
                        failTrack(index, error: error)
                        channels[0].update(repeating: 0, count: Int(Self.blockSize))
                        channels[1].update(repeating: 0, count: Int(Self.blockSize))
                    }
                }
                // Shorter tracks remain silent on the shared timeline.
                gday_playback_write_track(ring.pointer, UInt32(index), channels[0], channels[1], count)
            }
            try requirePlayableTrack()
            gday_playback_commit(ring.pointer, count)
            produced += Int64(count)
        }
    }
    private func failTrack(_ index: Int, error: Error) {
        trackErrors[index] = error.localizedDescription
        readers[index] = nil
        updateMix()
    }

    private func requirePlayableTrack() throws {
        guard readers.contains(where: { $0 != nil }) else {
            publish()
            let detail = trackErrors.sorted { $0.key < $1.key }.first?.value ?? ""
            throw ServiceError("No audio tracks can be played. " + detail)
        }
    }

    private func updateMix() {
        guard let ring else { return }
        var mask: UInt32 = 0
        for index in readers.indices where readers[index] != nil && !mutedTracks.contains(index) {
            mask |= 1 << UInt32(index)
        }
        gday_playback_set_audible(ring.pointer, mask)
    }

    private var position: Double {
        min(
            Double(endFrame) / 48000,
            Double(origin + Int64(ring.map { gday_playback_consumed($0.pointer) } ?? 0)) / 48000)
    }
    private func updateEnd() {
        guard let ring, produced >= endFrame, gday_playback_available(ring.pointer) == 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if drainStarted == nil { drainStarted = now }
        // Let time-pitch/output latency drain instead of truncating the last block.
        let tail = max(0.1, (pitch?.auAudioUnit.latency ?? 0) + (engine?.outputNode.presentationLatency ?? 0))
        if now - (drainStarted ?? now) >= tail {
            playing = false
            haltEngine()
            timer?.cancel()
            timer = nil
        }
    }
    private func publish(error: String? = nil) {
        onUpdate?(
            Snapshot(
                time: position, playing: playing,
                ended: !playing && produced >= endFrame && position >= Double(endFrame) / 48000,
                revision: revision, error: error, requiresReload: requiresReload, trackErrors: trackErrors,
                sampledAt: ProcessInfo.processInfo.systemUptime))
    }
    private func fail(_ message: String) {
        playing = false
        haltEngine()
        timer?.cancel()
        timer = nil
        publish(error: message)
    }

    /// Exercises the real engine graph without a device or audible output.
    func renderOffline(frames: UInt32) async throws -> AVAudioPCMBuffer {
        try await perform { [self] in
            guard manualRendering, let engine,
                let result = AVAudioPCMBuffer(pcmFormat: StreamingAudioReader.format, frameCapacity: frames)
            else { throw ServiceError("Offline rendering is not enabled.") }
            try fill()
            let status = try engine.renderOffline(frames, to: result)
            guard status == .success else { throw ServiceError("Offline render failed: \(status.rawValue)") }
            return result
        }
    }
}
