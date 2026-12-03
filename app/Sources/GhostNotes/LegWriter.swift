import AVFoundation
import Accelerate
import Foundation

/// Writes one segment of one capture leg (system or mic) as a 48 kHz mono 16-bit CAF.
/// All file access happens on `queue`; capture callbacks hand converted buffers to it.
///
/// The file is kept on the host clock: when a buffer arrives later than the samples written so
/// far account for (dropped buffers, a device hiccup) the gap is filled with silence, and when the
/// leg runs ahead of the clock (device clock drift) the excess is dropped. Both legs therefore stay
/// aligned with each other however long the recording runs.
final class LegWriter {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                      channels: 1, interleaved: false)!
    /// Timing differences below this are jitter, not lost or extra audio.
    static let tolerance: Double = 0.04
    /// A jump this large is a bad timestamp, not lost audio: the clock is re-anchored instead of
    /// writing that much silence. Ordinary gaps (a stalled device) are filled in full.
    static let maxGapFill: Double = 30 * 60

    let queue: DispatchQueue
    let url: URL
    private var file: AVAudioFile?
    private var failed = false
    private var hostStart: Double?
    /// Queue-confined; read after `close()`.
    private(set) var framesWritten = 0
    private(set) var framesFilled = 0
    private(set) var framesDropped = 0
    /// Host-clock seconds of the first sample; devices can take seconds to deliver after starting.
    private(set) var firstSampleHost: Double?

    /// RMS and duration (seconds) of every written buffer, called on `queue`.
    var onLevel: ((Float, Double) -> Void)?
    /// First write failure only, called on `queue`.
    var onWriteError: ((Error) -> Void)?
    /// Tests set this to make writes fail the way a full disk does.
    var simulateWriteFailure = false
    private(set) var failedWrites = 0
    /// Host-clock seconds of the first sample, called once on `queue`.
    var onFirstSample: ((Double) -> Void)?

    init(url: URL, label: String) throws {
        self.url = url
        queue = DispatchQueue(label: "io.github.ritvikdayal.ghostnotes.\(label)")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    static func nowHostSeconds() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

    /// Must run on `queue`. `hostSeconds` is the host-clock time of the buffer's first sample, or
    /// nil when the source gives none (then the arrival time is used).
    func write(_ buffer: AVAudioPCMBuffer, hostSeconds: Double?) {
        guard file != nil, buffer.frameLength > 0 else { return }
        let sr = Self.format.sampleRate
        let t = hostSeconds ?? (Self.nowHostSeconds() - Double(buffer.frameLength) / sr)
        if hostStart == nil {
            hostStart = t
            firstSampleHost = t
            onFirstSample?(t)
        }
        var buf = buffer
        let drift = t - (hostStart! + Double(framesWritten) / sr)
        if drift > Self.maxGapFill {
            Log.info("\(url.lastPathComponent): \(Int(drift)) s timestamp jump; re-anchoring instead of filling")
            hostStart = t - Double(framesWritten) / sr
        } else if drift > Self.tolerance {
            writeSilence(Int(drift * sr))
        } else if drift < -Self.tolerance {
            let excess = Int(-drift * sr)
            guard excess < Int(buf.frameLength), let tail = Self.dropping(excess, from: buf) else {
                framesDropped += Int(buf.frameLength)
                return
            }
            framesDropped += excess
            buf = tail
        }
        append(buf)
        if let p = buf.floatChannelData?[0] {
            var rms: Float = 0
            vDSP_rmsqv(p, 1, &rms, vDSP_Length(buf.frameLength))
            onLevel?(rms, Double(buf.frameLength) / sr)
        }
    }

    /// Drains pending writes and closes the file. Later writes are ignored.
    func close() {
        queue.sync { file = nil }
    }

    /// False when the write failed (a full disk).
    @discardableResult
    private func append(_ buf: AVAudioPCMBuffer) -> Bool {
        guard let file else { return false }
        do {
            if simulateWriteFailure { throw CocoaError(.fileWriteOutOfSpace) }
            try file.write(from: buf)
            // Only audio that reached the file counts: after a failed write the next one finds the clock
            // ahead and fills the hole with silence, so later audio stays in place.
            framesWritten += Int(buf.frameLength)
            return true
        } catch {
            failedWrites += 1
            if !failed {
                failed = true
                onWriteError?(error)
            }
            return false
        }
    }

    private func writeSilence(_ frames: Int) {
        var left = frames
        while left > 0 {
            let n = min(left, 48_000)
            guard let z = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(n)) else { return }
            z.frameLength = AVAudioFrameCount(n)
            if let p = z.floatChannelData?[0] { p.update(repeating: 0, count: n) }
            // While the disk is full, stop at the first failure: the gap is filled once writes work again.
            guard append(z) else { return }
            framesFilled += n
            left -= n
        }
    }

    static func dropping(_ n: Int, from buf: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let keep = Int(buf.frameLength) - n
        guard keep > 0, let out = AVAudioPCMBuffer(pcmFormat: buf.format, frameCapacity: AVAudioFrameCount(keep)),
              let src = buf.floatChannelData?[0], let dst = out.floatChannelData?[0] else { return nil }
        out.frameLength = AVAudioFrameCount(keep)
        dst.update(from: src + n, count: keep)
        return out
    }
}
