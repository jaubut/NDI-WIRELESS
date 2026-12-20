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
    /// Copy planar Float32 samples into stereo `leftOut` and `rightOut` buffers.
    ///
    /// - Mono (`channelCount == 1`): duplicates channel 0 into both L and R.
    /// - Stereo (`channelCount == 2`) or multi-channel (`channelCount > 2`): copies
    ///   channel 0 to L and channel 1 (at `channelStrideInBytes`) to R.
    /// - Nil data, zero samples, zero channels, or invalid stride: zero-fills silence.
    /// - Short frame (`sampleCount < frameCount`): copies available samples and
    ///   zero-fills the remaining tail so no stale samples or clicks escape.
    ///
    /// - Returns: Linear `(leftPeak, rightPeak)` for metering, or `nil` when silence was filled.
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

        let fullByteCount = frameCount * MemoryLayout<Float>.stride

        guard let sourceData, channelCount > 0, sampleCount > 0 else {
            memset(leftOut, 0, fullByteCount)
            memset(rightOut, 0, fullByteCount)
            return nil
        }

        let copyCount = min(sampleCount, frameCount)
        let copyByteCount = copyCount * MemoryLayout<Float>.stride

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

        // Channel 0 -> Left
        memcpy(leftOut, sourceData, copyByteCount)

        if channelCount == 1 {
            // Mono: duplicate channel 0 into Right
            memcpy(rightOut, sourceData, copyByteCount)
        } else {
            // Stereo or multi-channel (>2): channel 1 -> Right
            let ch1Ptr = sourceData.advanced(by: channelStrideInBytes)
            memcpy(rightOut, ch1Ptr, copyByteCount)
        }

        // Zero-fill any tail beyond `copyCount`
        if copyCount < frameCount {
            let tailBytes = (frameCount - copyCount) * MemoryLayout<Float>.stride
            memset(leftOut.advanced(by: copyCount), 0, tailBytes)
            memset(rightOut.advanced(by: copyCount), 0, tailBytes)
        }

        // Compute linear peaks without allocating
        var leftPeak: Float = 0
        for i in 0..<copyCount {
            let sample = abs(leftOut[i])
            if sample > leftPeak { leftPeak = sample }
        }

        let rightPeak: Float
        if channelCount == 1 {
            rightPeak = leftPeak
        } else {
            var peak: Float = 0
            for i in 0..<copyCount {
                let sample = abs(rightOut[i])
                if sample > peak { peak = sample }
            }
            rightPeak = peak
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
private nonisolated final class ActiveAudioSourceSlot: Sendable {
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

    @discardableResult
    private func buildEngine(sampleRate: Double) -> Bool {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        ) else {
            return false
        }

        let engine = AVAudioEngine()
        let slot = self.sourceSlot
        let requestedRate = Int32(sampleRate.rounded())

        let node = AVAudioSourceNode(format: format) { isSilence, _, frameCount, audioBufferList -> OSStatus in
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
