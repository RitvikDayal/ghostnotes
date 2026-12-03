import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

enum SystemAudioTapError: Error, CustomStringConvertible {
    case tapCreationFailed(OSStatus)
    case outputDeviceUnavailable(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    case noTapStreamFormat
    case converterCreationFailed

    var description: String {
        switch self {
        case .tapCreationFailed(let s): return "AudioHardwareCreateProcessTap failed (OSStatus \(s)): system-audio permission likely denied"
        case .outputDeviceUnavailable(let s): return "no default output device (OSStatus \(s))"
        case .aggregateCreationFailed(let s): return "AudioHardwareCreateAggregateDevice failed (OSStatus \(s))"
        case .ioProcCreationFailed(let s): return "AudioDeviceCreateIOProcIDWithBlock failed (OSStatus \(s))"
        case .deviceStartFailed(let s): return "AudioDeviceStart failed (OSStatus \(s))"
        case .noTapStreamFormat: return "could not read the tap's stream format"
        case .converterCreationFailed: return "could not create the system-audio converter"
        }
    }
}

/// System-audio capture via a CoreAudio process tap (macOS 14.4+): a global stereo tap of every
/// process, inside a private aggregate device clocked by the default output device, feeding a
/// `LegWriter`. One instance per segment; the recorder starts a new one when the output device changes.
final class SystemAudioTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var started = false
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    /// Called on the main thread when this capture can no longer be trusted (the clock device
    /// died or changed sample rate, or the tap's format changed); the recorder starts a new segment.
    var onInvalidated: ((String) -> Void)?

    /// Throws loudly on any failure, after releasing whatever was created.
    func start(writer: LegWriter) throws {
        do {
            try startUnchecked(writer: writer)
        } catch {
            teardown()
            throw error
        }
    }

    private func startUnchecked(writer: LegWriter) throws {
        // The process list is an exclusion list here. `stereoMixdownOfProcesses: []` is an
        // inclusion list, and an empty one taps nothing (the system side records silence).
        // GhostNotes' own process is not excluded: in testing, an exclusion delayed the first
        // system audio by 2.6-6 s. Its prompt chime is short, and the prompt needs 2 s of sound to close.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var newTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &newTap)
        guard tapStatus == noErr, newTap != kAudioObjectUnknown else {
            throw SystemAudioTapError.tapCreationFailed(tapStatus)
        }
        tapID = newTap
        var tapASBD = try readTapStreamFormat(tapID)
        let tapUUID = try readTapUUID(tapID)

        let tapOnly = ProcessInfo.processInfo.environment["GHOSTNOTES_TAP_ONLY"] == "1"
        var aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "GhostNotes System Tap",
            kAudioAggregateDeviceUIDKey as String: "io.github.ritvikdayal.ghostnotes.agg.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [kAudioSubTapUIDKey as String: tapUUID, kAudioSubTapDriftCompensationKey as String: true]
            ],
        ]
        // Input streams of the clock device come before the tap in the aggregate's input buffers.
        var skipBuffers = 0
        var clockDevice = AudioObjectID(kAudioObjectUnknown)
        if !tapOnly {
            let output = try readDefaultOutputDevice()
            clockDevice = output.id
            skipBuffers = inputStreamCount(of: output.id)
            aggDesc[kAudioAggregateDeviceMainSubDeviceKey as String] = output.uid
            aggDesc[kAudioAggregateDeviceSubDeviceListKey as String] = [[kAudioSubDeviceUIDKey as String: output.uid]]
        }

        var newAgg = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAgg)
        guard aggStatus == noErr, newAgg != kAudioObjectUnknown else {
            throw SystemAudioTapError.aggregateCreationFailed(aggStatus)
        }
        aggregateID = newAgg

        guard let inFormat = AVAudioFormat(streamDescription: &tapASBD) else { throw SystemAudioTapError.noTapStreamFormat }
        guard let converter = AVAudioConverter(from: inFormat, to: LegWriter.format) else {
            throw SystemAudioTapError.converterCreationFailed
        }
        converter.downmix = true
        let channels = Int(inFormat.channelCount)
        let interleaved = inFormat.isInterleaved
        let ratio = LegWriter.format.sampleRate / inFormat.sampleRate
        let neededBuffers = interleaved ? 1 : channels
        var loggedShape = false  // touched only on the IO thread

        // Real-time thread: copy the tap's samples out and hand off; conversion and file I/O
        // run on the writer queue. The HAL buffers are invalid once this block returns.
        let ioBlock: AudioDeviceIOBlock = { _, inInputData, inInputTime, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            if !loggedShape {
                loggedShape = true
                let shape = abl.map { "\($0.mNumberChannels)ch/\($0.mDataByteSize)B" }.joined(separator: ", ")
                writer.queue.async { Log.info("system tap buffers: [\(shape)], tap at index \(skipBuffers), \(channels)ch") }
            }
            // An unexpected layout is skipped rather than guessed: a guess could record a headset's mic as system audio.
            let base = skipBuffers
            guard abl.count >= base + neededBuffers else { return }
            let first = abl[base]
            guard let firstData = first.mData, first.mDataByteSize > 0 else { return }
            if interleaved && Int(first.mNumberChannels) != channels { return }
            let bytesPerFrame = MemoryLayout<Float>.size * (interleaved ? channels : 1)
            let frames = Int(first.mDataByteSize) / bytesPerFrame
            guard frames > 0,
                  let src = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frames)),
                  let dstChannels = src.floatChannelData else { return }
            src.frameLength = AVAudioFrameCount(frames)
            if interleaved {
                memcpy(dstChannels[0], firstData, frames * bytesPerFrame)
            } else {
                for ch in 0..<channels {
                    let b = abl[base + ch]
                    guard let d = b.mData else { continue }
                    memcpy(dstChannels[ch], d, min(Int(b.mDataByteSize), frames * MemoryLayout<Float>.size))
                }
            }
            let stamp = inInputTime.pointee
            let host: Double? = stamp.mFlags.contains(.hostTimeValid) ? AVAudioTime.seconds(forHostTime: stamp.mHostTime) : nil
            writer.queue.async {
                let cap = AVAudioFrameCount(Double(frames) * ratio + 16)
                guard let out = AVAudioPCMBuffer(pcmFormat: LegWriter.format, frameCapacity: cap) else { return }
                var supplied = false
                var convErr: NSError?
                let status = converter.convert(to: out, error: &convErr) { _, outStatus in
                    if supplied { outStatus.pointee = .noDataNow; return nil }
                    supplied = true
                    outStatus.pointee = .haveData
                    return src
                }
                guard status != .error, out.frameLength > 0 else { return }
                writer.write(out, hostSeconds: host)
            }
        }

        var newProc: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&newProc, aggregateID, nil, ioBlock)
        guard procStatus == noErr, let proc = newProc else {
            throw SystemAudioTapError.ioProcCreationFailed(procStatus)
        }
        ioProcID = proc
        let startStatus = AudioDeviceStart(aggregateID, proc)
        guard startStatus == noErr else { throw SystemAudioTapError.deviceStartFailed(startStatus) }
        started = true
        if clockDevice != kAudioObjectUnknown {
            watch(clockDevice, kAudioDevicePropertyDeviceIsAlive, "output device disconnected")
            watch(clockDevice, kAudioDevicePropertyNominalSampleRate, "output device changed sample rate")
        }
        watch(tapID, kAudioTapPropertyFormat, "system audio format changed")
        Log.info("system tap started (\(channels)ch @ \(Int(inFormat.sampleRate))Hz\(tapOnly ? ", tap-only aggregate" : "")) → \(writer.url.lastPathComponent)")
    }

    /// Stops the device and releases IOProc, aggregate and tap. Idempotent. After this returns no
    /// more IO callbacks run, so the caller can close the writer (which drains its queue).
    func stop() { teardown() }

    private func watch(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ reason: String) {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.started else { return }
            Log.info("system tap invalidated: \(reason)")
            self.onInvalidated?(reason)
        }
        if AudioObjectAddPropertyListenerBlock(object, &addr, .main, block) == noErr {
            listeners.append((object, addr, block))
        }
    }

    private func teardown() {
        for (object, addr, block) in listeners {
            var a = addr
            AudioObjectRemovePropertyListenerBlock(object, &a, .main, block)
        }
        listeners = []
        if started, aggregateID != kAudioObjectUnknown, let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
        }
        started = false
        if aggregateID != kAudioObjectUnknown, let proc = ioProcID {
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func readTapStreamFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd)
        guard status == noErr, asbd.mSampleRate > 0 else { throw SystemAudioTapError.noTapStreamFormat }
        return asbd
    }

    private func readDefaultOutputDevice() throws -> (id: AudioObjectID, uid: String) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let devStatus = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        guard devStatus == noErr, deviceID != kAudioObjectUnknown else {
            throw SystemAudioTapError.outputDeviceUnavailable(devStatus)
        }
        var uidAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        // CoreAudio returns a +1-retained CFString; Unmanaged balances it.
        var unmanaged: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<CFString?>.size)
        let uidStatus = withUnsafeMutablePointer(to: &unmanaged) { ptr -> OSStatus in
            AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, ptr)
        }
        guard uidStatus == noErr, let cfUID = unmanaged?.takeRetainedValue() else {
            throw SystemAudioTapError.outputDeviceUnavailable(uidStatus)
        }
        return (deviceID, cfUID as String)
    }

    private func inputStreamCount(of device: AudioObjectID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                              mScope: kAudioObjectPropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    private func readTapUUID(_ tap: AudioObjectID) throws -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr -> OSStatus in
            AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfUID = unmanaged?.takeRetainedValue() else {
            throw SystemAudioTapError.tapCreationFailed(status)
        }
        return cfUID as String
    }
}
