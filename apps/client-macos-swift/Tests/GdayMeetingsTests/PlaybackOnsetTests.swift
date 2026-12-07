import AVFoundation
import Foundation
import OpusFileBridge
import Testing

@testable import GdayMeetings

/// Harmonic syllables whose pitch term is multiplied by time, so the chirp
/// sweeps into aliased high frequencies. The libopus speech encoder codes it in
/// hybrid mode with DTX pauses, which reproduced post-seek tonal bursts with
/// only libopusfile's 80 ms pre-roll.
private func hybridStress(_ frame: Int, amplitude: Float) -> Float {
    let t = Double(frame) / 48000
    let cycle = t.truncatingRemainder(dividingBy: 4)
    if cycle > 3 { return 0 }
    let syllable = (cycle * 4).truncatingRemainder(dividingBy: 1)
    guard syllable < 0.75 else { return 0 }
    let envelope = sin(Double.pi * syllable / 0.75)
    let f0 = 140 + 40 * sin(2 * Double.pi * 0.7 * t)
    var value = 0.0
    for harmonic in 1...8 { value += sin(2 * Double.pi * f0 * Double(harmonic) * t) / Double(harmonic) }
    return amplitude * Float(envelope * value / 2.7)
}

private func writeOpus(to url: URL, seconds: Double, sample: (Int) -> Float) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
    let writer = try SpeechOpusWriter(url: url, format: format)
    let total = Int(seconds * 48000)
    var frame = 0
    while frame < total {
        let count = min(4800, total - frame)
        buffer.frameLength = AVAudioFrameCount(count)
        for index in 0..<count { buffer.floatChannelData![0][index] = sample(frame + index) }
        try writer.append(buffer)
        frame += count
    }
    try writer.finish()
}

private func read(_ decoder: OpusFileDecoder, frames: Int) throws -> [Float] {
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: StreamingAudioReader.format, frameCapacity: 4800))
    var samples: [Float] = []
    while samples.count < frames {
        try decoder.read(into: buffer, frames: 4800)
        if buffer.frameLength == 0 { break }
        samples += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
    }
    return Array(samples.prefix(frames))
}

private func peak<C: Collection>(_ samples: C) -> Float where C.Element == Float {
    samples.reduce(0) { max($0, abs($1)) }
}

private final class ConstantReader: StreamingAudioReading {
    let totalFrames: Int64 = 48000 * 200
    let value: Float
    init(value: Float) { self.value = value }
    func seek(frame: Int64) throws {}
    func read(into buffer: AVAudioPCMBuffer, frames: AVAudioFrameCount) throws {
        buffer.frameLength = frames
        for channel in 0..<2 { buffer.floatChannelData![channel].update(repeating: value, count: Int(frames)) }
    }
}

/// A square wave that flips every 100 ms of media time, so the first flip
/// after a seek reveals the exact media frame the output started from.
private final class SquareReader: StreamingAudioReading {
    let totalFrames: Int64 = 48000 * 200
    private var position: Int64 = 0
    func seek(frame: Int64) throws { position = frame }
    func read(into buffer: AVAudioPCMBuffer, frames: AVAudioFrameCount) throws {
        buffer.frameLength = frames
        for frame in 0..<Int(frames) {
            let value: Float = (position + Int64(frame)) / 4800 % 2 == 0 ? 0.25 : -0.25
            buffer.floatChannelData![0][frame] = value
            buffer.floatChannelData![1][frame] = value
        }
        position += Int64(frames)
    }
}

private func render(_ player: StreamingPlayback, frames: Int) async throws -> [Float] {
    var samples: [Float] = []
    while samples.count < frames {
        let audio = try await player.renderOffline(frames: 4096)
        samples += UnsafeBufferPointer(start: audio.floatChannelData![0], count: Int(audio.frameLength))
    }
    return Array(samples.prefix(frames))
}

struct PlaybackOnsetTests {
    /// Fresh decoders, as playback opens them, must start every seek at the
    /// continuous-decode level and exact frame instead of a decoder burst.
    @Test func seekedOpusOnsetMatchesContinuousDecode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("stress.opus")
        try writeOpus(to: url, seconds: 10) { hybridStress($0, amplitude: 0.1) }
        let reference = try read(OpusFileDecoder(url), frames: 10 * 48000)
        var worstExcess: Float = 0
        var worstDifference: Float = 0
        var worstOnset: Float = 0
        for step in 0..<94 {
            let start = Int64(step) * 4800 + Int64(step * 37 % 960)
            let decoder = try OpusFileDecoder(url)
            try decoder.seek(frame: start)
            #expect(decoder.position == start)
            let onset = try read(decoder, frames: 4800)
            let expected = reference[Int(start)..<Int(start) + onset.count]
            worstOnset = max(worstOnset, peak(onset))
            worstExcess = max(worstExcess, peak(onset) - peak(expected))
            worstDifference = max(worstDifference, zip(onset, expected).map { abs($0 - $1) }.max() ?? 0)
        }
        print(
            "Onset after seek: worst first-100 ms peak \(worstOnset), excess \(worstExcess), difference \(worstDifference)"
        )
        // Before extra pre-roll: 6 of these positions burst, the worst to 1.006.
        #expect(worstExcess < 0.02)
        #expect(worstDifference < 0.05)
    }

    @Test func playbackFadesInAfterSeekAtTheRequestedFrame() async throws {
        let player = StreamingPlayback(manualRendering: true, openReader: { _ in SquareReader() })
        defer { player.close() }
        _ = try await player.prepare(files: [URL(fileURLWithPath: "/synthetic")])
        // A citation at 02:32.08 lands 960 frames before the next 100 ms flip.
        try await player.seek(to: 152.08, revision: UUID())
        try await player.play(rate: 1)
        let audio = try await render(player, frames: 4800)
        let fade = Int(GDAY_PLAYBACK_FADE_FRAMES)
        #expect(abs(audio[0]) < 0.001)
        for index in 0..<fade { #expect(abs(audio[index]) <= 0.25 * Float(index + 1) / Float(fade) + 0.0001) }
        #expect(audio[fade - 1] > 0 && audio[fade] < 0)
        // The graph settles a step edge over a few hundred frames; level, not
        // exact value, is the contract after the flip.
        #expect(audio[fade...].allSatisfy { abs($0 + 0.25) < 0.01 })
    }

    @Test func resumeAfterPauseFadesInFromSilence() async throws {
        let player = StreamingPlayback(manualRendering: true, openReader: { _ in ConstantReader(value: 0.25) })
        defer { player.close() }
        _ = try await player.prepare(files: [URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b")])
        try await player.play(rate: 1)
        let first = try await render(player, frames: 4096)
        #expect(abs(first[0]) < 0.001)
        #expect(abs(first[4095] - 0.25) < 0.0001)
        player.pause()
        try await player.play(rate: 1)
        let resumed = try await render(player, frames: 4096)
        #expect(abs(resumed[0]) < 0.001)
        #expect(abs(resumed[4095] - 0.25) < 0.0001)
    }

    /// The real-device pause path: rendering ramps down, then holds the cursor
    /// exactly where audible output stopped, and resumes from there.
    @Test func ringFadesOutAndHoldsTheCursor() throws {
        let ring = try #require(gday_playback_create(1, 16384))
        defer { gday_playback_destroy(ring) }
        let input = [Float](repeating: 0.5, count: 8192)
        gday_playback_write_track(ring, 0, input, input, 8192)
        gday_playback_commit(ring, 8192)
        var left = [Float](repeating: 0, count: 2048)
        var right = left
        gday_playback_silence(ring)
        gday_playback_fade(ring, 1)
        #expect(gday_playback_render(ring, &left, &right, 2048) == 2048)
        #expect(left[0] < 0.001 && abs(left[2047] - 0.5) < 0.0001)
        gday_playback_fade(ring, 0)
        let faded = gday_playback_render(ring, &left, &right, 2048)
        let fade = Int(GDAY_PLAYBACK_FADE_FRAMES)
        #expect(abs(Int(faded) - fade) <= 1)
        #expect(zip(left, left.dropFirst()).prefix(Int(faded)).allSatisfy { $0 >= $1 })
        #expect(left[Int(faded)...].allSatisfy { $0 == 0 })
        let held = gday_playback_consumed(ring)
        #expect(gday_playback_render(ring, &left, &right, 2048) == 0)
        #expect(left.allSatisfy { $0 == 0 } && gday_playback_consumed(ring) == held)
        #expect(gday_playback_underruns(ring) == 0)
        gday_playback_fade(ring, 1)
        #expect(gday_playback_render(ring, &left, &right, 2048) == 2048)
        #expect(left[0] < 0.001 && abs(left[2047] - 0.5) < 0.0001)
    }
}
