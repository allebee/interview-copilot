import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Captures audio output of a set of processes (or all system audio) with a
/// Core Audio process tap (macOS 14.2+), converts it to 16 kHz mono float32
/// and hands it to `onSamples`.
final class AudioTap {
    enum Source: Equatable {
        case zoom
        case system
    }

    var onSamples: ((Data) -> Void)?
    var onStatus: ((String) -> Void)?

    private(set) var isRunning = false
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tappedProcesses: [AudioObjectID] = []
    private let ioQueue = DispatchQueue(label: "zc.audio.io", qos: .userInteractive)
    private var converter: AVAudioConverter?
    private var monoFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    // MARK: - Process discovery

    static func audioProcesses() -> [(id: AudioObjectID, pid: pid_t, bundle: String)] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { id in
            (id, pidOf(id), bundleOf(id))
        }
    }

    private static func pidOf(_ id: AudioObjectID) -> pid_t {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var pid: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &pid)
        return pid
    }

    private static func bundleOf(_ id: AudioObjectID) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var str: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &str) == noErr, let s = str else { return "" }
        return s.takeRetainedValue() as String
    }

    static func zoomProcessIDs() -> [AudioObjectID] {
        audioProcesses().filter { $0.bundle.lowercased().hasPrefix("us.zoom") }.map { $0.id }.sorted()
    }

    /// The tap must be rebuilt when Zoom's set of audio processes changes.
    func needsRestart(for source: Source) -> Bool {
        guard source == .zoom else { return !isRunning }
        let now = AudioTap.zoomProcessIDs()
        return now != tappedProcesses
    }

    // MARK: - Start / stop

    func start(source: Source) throws {
        stop()
        let desc: CATapDescription
        switch source {
        case .zoom:
            let ids = AudioTap.zoomProcessIDs()
            guard !ids.isEmpty else {
                tappedProcesses = []
                onStatus?("waiting for Zoom audio…")
                return
            }
            tappedProcesses = ids
            desc = CATapDescription(stereoMixdownOfProcesses: ids)
        case .system:
            tappedProcesses = []
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        desc.uuid = UUID()
        desc.name = "InterviewCopilot tap"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), "create process tap")
        tapID = tap

        // Tap stream format
        var fmtAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &size, &asbd), "read tap format")
        guard let tapFormat = AVAudioFormat(streamDescription: &asbd) else {
            throw TapError("unsupported tap format")
        }

        // Aggregate device that contains only the tap, clocked by the default output device
        let outputUID = try AudioTap.defaultOutputUID()
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "InterviewCopilot",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "create aggregate device")
        aggID = agg

        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: tapFormat.sampleRate, channels: 1, interleaved: false)!
        monoFormat = mono
        converter = AVAudioConverter(from: mono, to: outFormat)

        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggID, ioQueue) { [weak self] _, inData, _, _, _ in
            self?.handle(inData, format: tapFormat)
        }, "create IO proc")
        procID = proc
        try check(AudioDeviceStart(aggID, procID), "start device")
        isRunning = true
        onStatus?(source == .zoom ? "listening to Zoom" : "listening to all system audio")
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggID, p)
                AudioDeviceDestroyIOProcID(aggID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        converter = nil
        isRunning = false
    }

    // MARK: - Audio path

    private func handle(_ inData: UnsafePointer<AudioBufferList>, format: AVAudioFormat) {
        guard let input = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inData, deallocator: nil),
              let mono = monoFormat, let conv = converter,
              let channels = input.floatChannelData else { return }
        let frames = Int(input.frameLength)
        guard frames > 0, let monoBuf = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)) else { return }
        monoBuf.frameLength = AVAudioFrameCount(frames)
        let dst = monoBuf.floatChannelData![0]
        let nch = Int(format.channelCount)
        if format.isInterleaved {
            let src = channels[0]
            for i in 0..<frames {
                var s: Float = 0
                for c in 0..<nch { s += src[i * nch + c] }
                dst[i] = s / Float(nch)
            }
        } else {
            for i in 0..<frames {
                var s: Float = 0
                for c in 0..<nch { s += channels[c][i] }
                dst[i] = s / Float(nch)
            }
        }

        let ratio = outFormat.sampleRate / mono.sampleRate
        let cap = AVAudioFrameCount(Double(frames) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return monoBuf
        }
        let n = Int(out.frameLength)
        if n > 0 {
            onSamples?(Data(bytes: out.floatChannelData![0], count: n * MemoryLayout<Float>.size))
        }
    }

    // MARK: - Helpers

    private static func defaultOutputUID() throws -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev), "default output device")
        var uidAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try check(AudioObjectGetPropertyData(dev, &uidAddr, 0, nil, &size, &uid), "output device UID")
        guard let u = uid else { throw TapError("no output device UID") }
        return u.takeRetainedValue() as String
    }
}

struct TapError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

private func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw TapError("\(what) failed (OSStatus \(status))") }
}

/// Default microphone → 16 kHz mono float32 (the "Я" channel).
final class MicCapture {
    var onSamples: ((Data) -> Void)?
    let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private(set) var isRunning = false

    /// Apple Voice Processing (the FaceTime pipeline): echo cancellation against what the Mac plays,
    /// noise suppression and AGC. Removes the interviewer's voice from the speakers and room noise.
    var voiceProcessing = true
    private(set) var voiceProcessingActive = false

    private(set) var lastVPError = ""

    /// Per-channel input level (dBFS) measured over the first seconds — logged once for diagnostics.
    var onLevels: (([Float]) -> Void)?
    private var levelAcc: [Float] = []
    private var levelFrames = 0
    private var pickChannel = -1               // >= 0: use only this input channel (VP output is multi-channel)
    private var monoInFormat: AVAudioFormat?

    func start() throws {
        stop()
        lastVPError = ""
        if voiceProcessing {
            do {
                do { try startEngine(vp: true) } catch {
                    stop()                       // first VP init often races a device reconfiguration: retry once
                    Thread.sleep(forTimeInterval: 0.4)
                    try startEngine(vp: true)
                }
                return
            } catch {
                lastVPError = "\(error)"
                NSLog("Interview Copilot: voice processing failed, falling back: \(error)")
                stop()
                try? engine.inputNode.setVoiceProcessingEnabled(false)
                engine.reset()
            }
        }
        try startEngine(vp: false)
    }

    private func startEngine(vp: Bool) throws {
        let input = engine.inputNode
        voiceProcessingActive = false
        if input.isVoiceProcessingEnabled != vp { try input.setVoiceProcessingEnabled(vp) }
        if vp {
            // VP is an I/O unit: it needs a complete graph to the output device. Route the mic into the
            // main mixer at zero volume so the output side initializes; nothing is audible.
            engine.connect(input, to: engine.mainMixerNode, format: nil)
            engine.mainMixerNode.outputVolume = 0
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
            input.isVoiceProcessingAGCEnabled = true
            input.isVoiceProcessingBypassed = false
        }
        let inFmt = input.outputFormat(forBus: 0)
        guard inFmt.sampleRate > 0 else { throw TapError("no microphone input") }
        // With VP the processed voice is channel 0; averaging all channels would bury it (~-19 dB at 9 ch).
        pickChannel = (vp && inFmt.channelCount > 1) ? 0 : -1
        let convIn: AVAudioFormat
        if pickChannel >= 0 {
            convIn = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFmt.sampleRate, channels: 1, interleaved: false)!
            monoInFormat = convIn
        } else {
            convIn = inFmt
            monoInFormat = nil
        }
        guard let conv = AVAudioConverter(from: convIn, to: outFormat) else { throw TapError("no converter for mic format") }
        conv.downmix = true
        converter = conv
        levelAcc = Array(repeating: 0, count: Int(inFmt.channelCount))
        levelFrames = 0
        input.installTap(onBus: 0, bufferSize: 4096, format: inFmt) { [weak self] buf, _ in
            self?.handle(buf)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
        voiceProcessingActive = vp
    }

    private func measureLevels(_ b: AVAudioPCMBuffer) {
        guard levelFrames >= 0, let d = b.floatChannelData else { return }
        let n = Int(b.frameLength), chs = Int(b.format.channelCount)
        guard levelAcc.count == chs else { return }
        for c in 0..<chs {
            var sum: Float = 0
            for i in 0..<n {
                let v = b.format.isInterleaved ? d[0][i * chs + c] : d[c][i]
                sum += v * v
            }
            levelAcc[c] += sum
        }
        levelFrames += n
        if levelFrames > Int(b.format.sampleRate * 4) {           // after ~4 s, report once
            let db = levelAcc.map { 10 * log10($0 / Float(levelFrames) + 1e-12) }
            levelFrames = -1
            onLevels?(db)
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        isRunning = false
    }

    private func handle(_ inBuf: AVAudioPCMBuffer) {
        guard let conv = converter else { return }
        measureLevels(inBuf)
        var buf = inBuf
        if pickChannel >= 0, let mono = monoInFormat, let src = inBuf.floatChannelData,
           let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: inBuf.frameLength) {
            m.frameLength = inBuf.frameLength
            let n = Int(inBuf.frameLength), stride = inBuf.stride
            let ch = src[inBuf.format.isInterleaved ? 0 : pickChannel]
            let off = inBuf.format.isInterleaved ? pickChannel : 0
            for i in 0..<n { m.floatChannelData![0][i] = ch[i * (inBuf.format.isInterleaved ? stride : 1) + off] }
            buf = m
        }
        let ratio = outFormat.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buf
        }
        let n = Int(out.frameLength)
        if n > 0 {
            onSamples?(Data(bytes: out.floatChannelData![0], count: n * MemoryLayout<Float>.size))
        }
    }
}

/// Calls back (debounced, on main) when the default input/output device changes, the audio
/// engine reconfigures (AirPods connected, sample-rate change) or the Mac wakes from sleep.
final class DeviceWatcher {
    var onOutputChange: (() -> Void)?
    var onInputChange: (() -> Void)?
    private var pendingOut: DispatchWorkItem?
    private var pendingIn: DispatchWorkItem?
    private var tokens: [NSObjectProtocol] = []

    func start(engine: AVAudioEngine) {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(sys, &addr, DispatchQueue.main) { [weak self] _, _ in self?.output() }
        }
        var inAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(sys, &inAddr, DispatchQueue.main) { [weak self] _, _ in self?.input() }
        tokens.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                             queue: .main) { [weak self] _ in self?.input() })
        tokens.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                        queue: .main) { [weak self] _ in
            self?.output()
            self?.input()
        })
    }

    private func output() {
        pendingOut?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.onOutputChange?() }
        pendingOut = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }

    private func input() {
        pendingIn?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.onInputChange?() }
        pendingIn = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }
}
