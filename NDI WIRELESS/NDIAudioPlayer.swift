//
//  NDIAudioPlayer.swift
//  NDI WIRELESS
//
//  Real-time stereo audio playback engine for the active NDI stream.
//  Uses AVAudioEngine + AVAudioSourceNode pulling planar Float32 audio from the
//  active stream's framesync without blocking or allocating on the audio thread.
//

import AVFoundation
import Foundation
import Synchronization

// MARK: - Pull Source Protocol

/// A thread-safe audio source that the real-time `AVAudioSourceNode` render callback
/// can pull non-interleaved stereo Float32 samples from without blocking.
nonisolated protocol NDIAudioPullSource: AnyObject, Sendable {
    /// Fill `left` and `right` with `frameCount` samples at `sampleRate` Hz.
    ///
    /// Must be real-time safe: never block on contended locks, never allocate on the
    /// heap, and return `false` if unavailable so the caller can zero-fill silence.
    func pullStereoAudio(
        sampleRate: Int32,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Bool
}

// MARK: - Pure-Swift Planar Float32 Copy Kernel

/// Pure-Swift, real-time-safe planar Float32 to stereo non-interleaved copy helpers.
///
/// Kept free of NDI C types so the simulator build and unit tests can exercise every
/// channel layout, stride, truncation, and silence path directly.
nonisolated enum NDIAudioBufferCopy {
    /// Linear playback gain converting NDI planar Float32 (where `1.0` is +4 dBu with
    /// `AudioLevelMeter.headroomDB` of headroom) to Core Audio / `AVAudioEngine`
    /// full-scale (`±1.0 = 0 dBFS`). Derived from `AudioLevelMeter.headroomDB` so
    /// playback and metering share one calibration knob (`0.1` for 20 dB headroom).
    static let playbackGain: Float = powf(10.0, -AudioLevelMeter.headroomDB / 20.0)

    /// Copy planar Float32 samples into stereo `leftOut` and `rightOut` buffers, scaling
    /// playback by `playbackGain`, sanitizing non-finite values to `0`, and clamping
    /// playback output to `[-1.0, 1.0]`.
    ///
    /// - Mono (`channelCount == 1`): duplicates channel 0 into both L and R.
    /// - Stereo (`channelCount == 2`) or multi-channel (`channelCount > 2`): copies
    ///   channel 0 to L and channel 1 (at `channelStrideInBytes`) to R.
    /// - Nil data, zero samples, zero channels, or invalid stride: zero-fills silence.
    /// - Short frame (`sampleCount < frameCount`): copies available samples and
    ///   zero-fills the remaining tail so no stale samples or clicks escape.
    ///
    /// - Returns: Unscaled linear `(leftPeak, rightPeak)` for `AudioLevelMeter`
    ///   (which applies `headroomDB` itself), or `nil` when silence was filled.
    @discardableResult
    static func copyPlanarFloat32(
        from sourceData: UnsafeRawPointer?,
        channelStrideInBytes: Int,
        channelCount: Int,
        sampleCount: Int,
        toLeft leftOut: UnsafeMutablePointer<Float>,
        toRight rightOut: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> (leftPeak: Float, rightPeak: Float)? {
        guard frameCount > 0 else { return nil }

        let sampleStride = MemoryLayout<Float>.stride
        let fullByteCount = frameCount * sampleStride

        guard let sourceData, channelCount > 0, sampleCount > 0 else {
            memset(leftOut, 0, fullByteCount)
            memset(rightOut, 0, fullByteCount)
            return nil
        }

        let copyCount = min(sampleCount, frameCount)
        let copyByteCount = copyCount * sampleStride

        // Multi-channel planar buffers must have a stride large enough to hold channel 0
        // without overlapping channel 1. For mono, a stride of 0 is tolerated; any
        // positive stride smaller than the copied block is rejected as malformed.
        if channelCount >= 2 {
            guard channelStrideInBytes >= copyByteCount else {
                memset(leftOut, 0, fullByteCount)
                memset(rightOut, 0, fullByteCount)
                return nil
            }
        } else if channelStrideInBytes != 0 && channelStrideInBytes < copyByteCount {
            memset(leftOut, 0, fullByteCount)
            memset(rightOut, 0, fullByteCount)
            return nil
        }

        let gain = Self.playbackGain
        var leftPeak: Float = 0

        // Channel 0 -> Left (scaled & clamped for playback; unscaled finite peak for meter)
        for i in 0..<copyCount {
            let raw = sourceData.loadUnaligned(fromByteOffset: i * sampleStride, as: Float.self)
            if raw.isFinite {
                let mag = abs(raw)
                if mag > leftPeak { leftPeak = mag }
                leftOut[i] = min(1.0, max(-1.0, raw * gain))
            } else {
                leftOut[i] = 0
            }
        }

        let rightPeak: Float
        if channelCount == 1 {
            // Mono: duplicate scaled & sanitized Left into Right
            memcpy(rightOut, leftOut, copyByteCount)
            rightPeak = leftPeak
        } else {
            // Stereo or multi-channel (>2): channel 1 -> Right
            let ch1Base = sourceData.advanced(by: channelStrideInBytes)
            var peak: Float = 0
            for i in 0..<copyCount {
                let raw = ch1Base.loadUnaligned(fromByteOffset: i * sampleStride, as: Float.self)
                if raw.isFinite {
                    let mag = abs(raw)
                    if mag > peak { peak = mag }
                    rightOut[i] = min(1.0, max(-1.0, raw * gain))
                } else {
                    rightOut[i] = 0
                }
            }
            rightPeak = peak
        }

        // Zero-fill any tail beyond `copyCount`
        if copyCount < frameCount {
            let tailBytes = (frameCount - copyCount) * sampleStride
            memset(leftOut.advanced(by: copyCount), 0, tailBytes)
            memset(rightOut.advanced(by: copyCount), 0, tailBytes)
        }

        return (leftPeak, rightPeak)
    }

    /// Zero-fill every buffer in an `AudioBufferList` cleanly.
    static func zeroFill(audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let maxBytes = max(0, frameCount) * MemoryLayout<Float>.stride
        for index in 0..<buffers.count {
            guard let data = buffers[index].mData else { continue }
            let byteCount = min(Int(buffers[index].mDataByteSize), maxBytes)
            if byteCount > 0 {
                memset(data, 0, byteCount)
            }
        }
    }
}

// MARK: - Real-Time Source Slot

/// Lock-protected reference to the currently playing audio source.
///
/// The audio render thread uses `withLockIfAvailable` so it never blocks if the main
/// actor is swapping or clearing the source.
nonisolated final class ActiveAudioSourceSlot: Sendable {
    private let source = Mutex<(any NDIAudioPullSource)?>(nil)

    func set(_ newSource: (any NDIAudioPullSource)?) {
        source.withLock { $0 = newSource }
    }

    func pullIfAvailable(
        sampleRate: Int32,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Bool {
        let pulled = source.withLockIfAvailable { current -> Bool in
            guard let current else { return false }
            return current.pullStereoAudio(
                sampleRate: sampleRate,
                left: left,
                right: right,
                frameCount: frameCount
            )
        }
        return pulled ?? false
    }
}

// MARK: - Audio Engine

/// Manages `AVAudioSession`, `AVAudioEngine`, and an `AVAudioSourceNode` for live
/// playback of a single NDI stream.
///
/// Session activation is lazy: `AVAudioSession` is only activated when `start(source:)`
/// is called and is deactivated on `stop()`, so launching muted never disrupts other
/// audio or grabs the audio hardware unnecessarily.
final class NDIAudioPlayer {
    private let sourceSlot = ActiveAudioSourceSlot()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configuredSampleRate: Double = 0
    private var isPlayingIntent = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    init() {
        installSessionObservers()
    }

    isolated deinit {
        sourceSlot.set(nil)
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        teardownEngine()
    }

    /// Start (or switch) live audio playback to `source`.
    func start(source: any NDIAudioPullSource) {
        sourceSlot.set(source)
        isPlayingIntent = true

        if engine?.isRunning == true {
            return
        }

        activateSessionAndStartEngine()
    }

    /// Stop live audio playback, detach the source, and deactivate the audio session.
    func stop() {
        isPlayingIntent = false
        sourceSlot.set(nil)
        teardownEngine()
        deactivateSession()
    }

    // MARK: - Engine Setup & Teardown

    private func activateSessionAndStartEngine() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            return
        }
        #endif

        let engine = self.engine ?? AVAudioEngine()
        let hwSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let sampleRate = hwSampleRate > 0 ? hwSampleRate : 48_000

        if self.engine == nil || sourceNode == nil || configuredSampleRate != sampleRate {
            teardownEngine()
            guard buildEngine(sampleRate: sampleRate) else { return }
        }

        guard let activeEngine = self.engine else { return }
        do {
            if !activeEngine.isRunning {
                try activeEngine.start()
            }
        } catch {
            teardownEngine()
        }
    }

    /// Explicit `@Sendable` Swift function type for the real-time audio render callback.
    /// Bridges directly to `AVAudioSourceNodeRenderBlock` inside `makeSourceNode` without
    /// inheriting `@MainActor` isolation or triggering non-Sendable capture diagnostics.
    typealias RenderBlock = @Sendable (
        UnsafeMutablePointer<ObjCBool>,
        UnsafePointer<AudioTimeStamp>,
        AVAudioFrameCount,
        UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus

    /// Construct the Core Audio render block in an explicitly `nonisolated` context so
    /// Swift 6 (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`) never infers `@MainActor`
    /// isolation or injects `_swift_task_checkIsolatedSwift` into the `@convention(block)`
    /// thunk executed on Core Audio's real-time IO thread.
    nonisolated static func makeRenderBlock(
        slot: ActiveAudioSourceSlot,
        requestedRate: Int32
    ) -> RenderBlock {
        { @Sendable isSilence, _, frameCount, audioBufferList -> OSStatus in
            let frames = Int(frameCount)
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)

            guard buffers.count >= 2,
                  let leftRaw = buffers[0].mData,
                  let rightRaw = buffers[1].mData else {
                NDIAudioBufferCopy.zeroFill(audioBufferList: audioBufferList, frameCount: frames)
                isSilence.pointee = true
                return noErr
            }

            let leftPtr = leftRaw.assumingMemoryBound(to: Float.self)
            let rightPtr = rightRaw.assumingMemoryBound(to: Float.self)

            let pulled = slot.pullIfAvailable(
                sampleRate: requestedRate,
                left: leftPtr,
                right: rightPtr,
                frameCount: frames
            )

            if !pulled {
                NDIAudioBufferCopy.zeroFill(audioBufferList: audioBufferList, frameCount: frames)
                isSilence.pointee = true
            } else {
                isSilence.pointee = false
            }

            return noErr
        }
    }

    /// Construct the `AVAudioSourceNode` in a `nonisolated` context with the real-time
    /// render block.
    nonisolated static func makeSourceNode(
        format: AVAudioFormat,
        slot: ActiveAudioSourceSlot,
        requestedRate: Int32
    ) -> AVAudioSourceNode {
        AVAudioSourceNode(
            format: format,
            renderBlock: makeRenderBlock(slot: slot, requestedRate: requestedRate)
        )
    }

    @discardableResult
    private func buildEngine(sampleRate: Double) -> Bool {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        ) else {
            return false
        }

        let engine = AVAudioEngine()
        let requestedRate = Int32(sampleRate.rounded())
        let node = Self.makeSourceNode(
            format: format,
            slot: sourceSlot,
            requestedRate: requestedRate
        )

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()

        self.engine = engine
        self.sourceNode = node
        self.configuredSampleRate = sampleRate
        return true
    }

    private func teardownEngine() {
        if let engine {
            if engine.isRunning {
                engine.stop()
            }
            if let sourceNode {
                engine.detach(sourceNode)
            }
            engine.reset()
        }
        sourceNode = nil
        engine = nil
        configuredSampleRate = 0
    }

    private func deactivateSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
        #endif
    }

    // MARK: - AVAudioSession Notifications

    private func installSessionObservers() {
        #if os(iOS)
        let center = NotificationCenter.default

        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
            }
        }

        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleRouteChange(reasonRaw: reasonRaw)
            }
        }
        #endif
    }

    #if os(iOS)
    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }

        switch type {
        case .began:
            engine?.pause()
        case .ended:
            guard isPlayingIntent else { return }
            let options = optionsRaw.map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            if options.contains(.shouldResume) {
                activateSessionAndStartEngine()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) {
        guard isPlayingIntent, let reasonRaw,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
            return
        }

        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .categoryChange, .override, .routeConfigurationChange:
            // Rebuild the engine so the source node matches the new hardware sample rate.
            teardownEngine()
            activateSessionAndStartEngine()
        default:
            break
        }
    }
    #endif
}
