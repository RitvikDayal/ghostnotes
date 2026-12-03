import AVFoundation
import Foundation

enum MicRecorderError: Error, CustomStringConvertible {
    case noInputDevice
    case engineStartFailed(String)

    var description: String {
        switch self {
        case .noInputDevice: return "no microphone input available"
        case .engineStartFailed(let m): return "AVAudioEngine start failed: \(m)"
        }
    }
}

/// Microphone capture via AVAudioEngine.inputNode → 48 kHz mono → a `LegWriter`.
/// One instance per segment: a route change gets a fresh engine, since the old input format may be stale.
final class MicRecorder {
    private let engine = AVAudioEngine()
    private var installed = false

    func start(writer: LegWriter) throws {
        let input = engine.inputNode
        let probe = input.outputFormat(forBus: 0)
        guard probe.sampleRate > 0, probe.channelCount > 0 else { throw MicRecorderError.noInputDevice }

        // format: nil taps in whatever format the hardware delivers. Passing a format read a moment
        // earlier raises an uncatchable exception if a Bluetooth switch changes it in between.
        var converter: AVAudioConverter?
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, when in
            let inFormat = buffer.format
            if converter?.inputFormat != inFormat {
                converter = AVAudioConverter(from: inFormat, to: LegWriter.format)
                // Without this the converter keeps only the first channel of a multi-channel input.
                converter?.downmix = true
            }
            guard let converter else { return }
            let ratio = LegWriter.format.sampleRate / inFormat.sampleRate
            guard let out = AVAudioPCMBuffer(pcmFormat: LegWriter.format,
                                             frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio + 16)) else { return }
            var supplied = false
            var convErr: NSError?
            let status = converter.convert(to: out, error: &convErr) { _, outStatus in
                if supplied { outStatus.pointee = .noDataNow; return nil }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, out.frameLength > 0 else { return }
            let host: Double? = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil
            writer.queue.async { writer.write(out, hostSeconds: host) }
        }
        installed = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw MicRecorderError.engineStartFailed(error.localizedDescription)
        }
        Log.info("mic started (in: \(Int(probe.sampleRate))Hz \(probe.channelCount)ch) → \(writer.url.lastPathComponent)")
    }

    /// Stops the engine and removes the tap. Idempotent. The caller closes the writer afterwards.
    func stop() {
        if engine.isRunning { engine.stop() }
        if installed {
            engine.inputNode.removeTap(onBus: 0)
            installed = false
        }
    }
}
