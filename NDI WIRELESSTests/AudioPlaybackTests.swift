//
//  AudioPlaybackTests.swift
//  NDI WIRELESSTests
//
//  Unit tests for planar Float32 audio copy / channel-stride / silence-fill kernel
//  and the single-active-audio-source operator state machine.
//

import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import NDI_WIRELESS

struct NDIAudioBufferCopyTests {
    private func approxEqual(_ lhs: [Float], _ rhs: [Float], tolerance: Float = 1e-5) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { abs($0 - $1) <= tolerance }
    }

    @Test func monoDuplicatesChannelZeroToLeftAndRight() {
        let mono: [Float] = [2.5, -5.0, 7.5, -1.0]
        var left = [Float](repeating: 99, count: 4)
        var right = [Float](repeating: 99, count: 4)

        let peaks = mono.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 4 * MemoryLayout<Float>.stride,
                        channelCount: 1,
                        sampleCount: 4,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 4
                    )
                }
            }
        }

        let expected = mono.map { $0 * NDIAudioBufferCopy.playbackGain }
        #expect(approxEqual(left, expected))
        #expect(approxEqual(right, expected))
        #expect(peaks?.leftPeak == 7.5)
        #expect(peaks?.rightPeak == 7.5)
    }

    @Test func stereoCopiesChannelsHonoringPaddedChannelStride() {
        // Stride of 5 floats per channel with 3 valid samples; padding holds 99.0 which
        // must never be copied or read.
        let planar: [Float] = [
            1.0, -4.0, 2.0, 99.0, 99.0,
            -3.0, 6.0, -2.0, 99.0, 99.0,
        ]
        var left = [Float](repeating: -1, count: 3)
        var right = [Float](repeating: -1, count: 3)

        let peaks = planar.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 5 * MemoryLayout<Float>.stride,
                        channelCount: 2,
                        sampleCount: 3,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 3
                    )
                }
            }
        }

        #expect(approxEqual(left, [0.1, -0.4, 0.2]))
        #expect(approxEqual(right, [-0.3, 0.6, -0.2]))
        #expect(peaks?.leftPeak == 4.0)
        #expect(peaks?.rightPeak == 6.0)
    }

    @Test func multiChannelCopiesFirstTwoChannelsAndIgnoresRest() {
        // 4 channels, 2 samples each, stride 2 floats.
        let planar: [Float] = [
            1.0, 2.0,     // ch 0 -> L
            -5.0, 3.0,    // ch 1 -> R
            9.0, 9.0,     // ch 2 (ignored)
            -9.0, -9.0,   // ch 3 (ignored)
        ]
        var left = [Float](repeating: 0, count: 2)
        var right = [Float](repeating: 0, count: 2)

        let peaks = planar.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 2 * MemoryLayout<Float>.stride,
                        channelCount: 4,
                        sampleCount: 2,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 2
                    )
                }
            }
        }

        #expect(approxEqual(left, [0.1, 0.2]))
        #expect(approxEqual(right, [-0.5, 0.3]))
        #expect(peaks?.leftPeak == 2.0)
        #expect(peaks?.rightPeak == 5.0)
    }

    @Test func zeroSamplesAndNilDataZeroFillSilenceCleanly() {
        var left: [Float] = [1, 2, 3, 4]
        var right: [Float] = [-1, -2, -3, -4]

        let nilResult = left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                NDIAudioBufferCopy.copyPlanarFloat32(
                    from: nil,
                    channelStrideInBytes: 0,
                    channelCount: 2,
                    sampleCount: 4,
                    toLeft: lBuf.baseAddress!,
                    toRight: rBuf.baseAddress!,
                    frameCount: 4
                )
            }
        }
        #expect(nilResult == nil)
        #expect(left == [0, 0, 0, 0])
        #expect(right == [0, 0, 0, 0])

        left = [1, 2, 3, 4]
        right = [-1, -2, -3, -4]
        let dummy: [Float] = [0.5, 0.5]
        let zeroResult = dummy.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 8,
                        channelCount: 2,
                        sampleCount: 0,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 4
                    )
                }
            }
        }
        #expect(zeroResult == nil)
        #expect(left == [0, 0, 0, 0])
        #expect(right == [0, 0, 0, 0])
    }

    @Test func shortFrameZeroFillsRemainingTail() {
        let planar: [Float] = [
            2.0, 4.0,
            -3.0, -6.0,
        ]
        var left: [Float] = [9, 9, 9, 9]
        var right: [Float] = [9, 9, 9, 9]

        let peaks = planar.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 2 * MemoryLayout<Float>.stride,
                        channelCount: 2,
                        sampleCount: 2,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 4
                    )
                }
            }
        }

        #expect(approxEqual(left, [0.2, 0.4, 0, 0]))
        #expect(approxEqual(right, [-0.3, -0.6, 0, 0]))
        #expect(peaks?.leftPeak == 4.0)
        #expect(peaks?.rightPeak == 6.0)
    }

    @Test func fullScaleNDIZeroDBFSPlaysAtUnityWithoutClippingAndReportsFullScaleMeter() {
        // Under NDI's +20 dB headroom convention, ±10.0 linear is 0 dBFS.
        let planar: [Float] = [
            10.0, -10.0,
            -10.0, 10.0,
        ]
        var left = [Float](repeating: 0, count: 2)
        var right = [Float](repeating: 0, count: 2)

        let peaks = planar.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 2 * MemoryLayout<Float>.stride,
                        channelCount: 2,
                        sampleCount: 2,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 2
                    )
                }
            }
        }

        #expect(approxEqual(left, [1.0, -1.0]))
        #expect(approxEqual(right, [-1.0, 1.0]))
        #expect(peaks?.leftPeak == 10.0)
        #expect(peaks?.rightPeak == 10.0)
        #expect(AudioLevelMeter.dbfs(peaks?.leftPeak ?? 0) == 0.0)

        let meter = AudioLevelMeter()
        meter.tryRecordStereo(left: peaks?.leftPeak ?? 0, right: peaks?.rightPeak ?? 0, at: 1)
        let snapshot = meter.snapshot(at: 1)
        #expect(snapshot?.channels == [0.0, 0.0])
        #expect(snapshot?.isClipped == true)
    }

    @Test func nominalPlus4dBuSignalPlaysAtMinus20dBFSWithoutClipping() {
        // Under NDI's +20 dB headroom convention, ±1.0 linear is +4 dBu (-20 dBFS).
        let planar: [Float] = [
            1.0, -1.0,
            -1.0, 1.0,
        ]
        var left = [Float](repeating: 0, count: 2)
        var right = [Float](repeating: 0, count: 2)

        let peaks = planar.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 2 * MemoryLayout<Float>.stride,
                        channelCount: 2,
                        sampleCount: 2,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 2
                    )
                }
            }
        }

        #expect(approxEqual(left, [0.1, -0.1]))
        #expect(approxEqual(right, [-0.1, 0.1]))
        #expect(peaks?.leftPeak == 1.0)
        #expect(peaks?.rightPeak == 1.0)
        #expect(AudioLevelMeter.dbfs(peaks?.leftPeak ?? 0) == -20.0)

        let meter = AudioLevelMeter()
        meter.tryRecordStereo(left: peaks?.leftPeak ?? 0, right: peaks?.rightPeak ?? 0, at: 1)
        let snapshot = meter.snapshot(at: 1)
        #expect(snapshot?.channels == [-20.0, -20.0])
        #expect(snapshot?.isClipped == false)
    }

    @Test func overFullScaleAndNonFiniteSamplesAreSafelyClampedAndSanitized() {
        let planar: [Float] = [
            15.0, -15.0, .nan, .infinity,
            -.infinity, 15.0, -15.0, .nan,
        ]
        var left = [Float](repeating: 99, count: 4)
        var right = [Float](repeating: 99, count: 4)

        let peaks = planar.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 4 * MemoryLayout<Float>.stride,
                        channelCount: 2,
                        sampleCount: 4,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 4
                    )
                }
            }
        }

        #expect(approxEqual(left, [1.0, -1.0, 0.0, 0.0]))
        #expect(approxEqual(right, [0.0, 1.0, -1.0, 0.0]))
        #expect(peaks?.leftPeak == 15.0)
        #expect(peaks?.rightPeak == 15.0)
    }

    @Test func malformedStereoStrideZeroFillsSilence() {
        let planar: [Float] = [0.5, 0.5, 0.5, 0.5]
        var left: [Float] = [1, 1]
        var right: [Float] = [1, 1]

        let peaks = planar.withUnsafeBytes { raw in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    NDIAudioBufferCopy.copyPlanarFloat32(
                        from: raw.baseAddress,
                        channelStrideInBytes: 4, // too small for 2 Float32 samples (8 bytes)
                        channelCount: 2,
                        sampleCount: 2,
                        toLeft: lBuf.baseAddress!,
                        toRight: rBuf.baseAddress!,
                        frameCount: 2
                    )
                }
            }
        }

        #expect(peaks == nil)
        #expect(left == [0, 0])
        #expect(right == [0, 0])
    }

    @Test func tryRecordStereoUpdatesMeterLevelsAndDecay() {
        let meter = AudioLevelMeter()
        let fullScale: Float = powf(10, AudioLevelMeter.headroomDB / 20)
        meter.tryRecordStereo(left: 1.0, right: fullScale, at: 10)

        let first = meter.snapshot(at: 10)
        #expect(first?.channels.count == 2)
        #expect(abs((first?.channels[0] ?? 0) - (-AudioLevelMeter.headroomDB)) < 0.01)
        #expect(first?.channels[1] == 0)
        #expect(first?.isClipped == true)

        // Quieter block one second later decays instead of snapping straight down.
        meter.tryRecordStereo(left: 0, right: 0, at: 11)
        let decayed = meter.snapshot(at: 11)
        #expect(abs((decayed?.channels[1] ?? 0) - (-AudioLevelMeter.releaseDBPerSecond)) < 0.01)
    }

    @Test func renderBlockAndSourceNodeExecuteOffMainThreadWithoutActorIsolationTrap() async throws {
        nonisolated final class TestPullSource: NDIAudioPullSource {
            let leftValue: Float
            let rightValue: Float
            init(leftValue: Float, rightValue: Float) {
                self.leftValue = leftValue
                self.rightValue = rightValue
            }
            func pullStereoAudio(
                sampleRate: Int32,
                left: UnsafeMutablePointer<Float>,
                right: UnsafeMutablePointer<Float>,
                frameCount: Int
            ) -> Bool {
                for i in 0..<frameCount {
                    left[i] = leftValue
                    right[i] = rightValue
                }
                return true
            }
        }

        let slot = ActiveAudioSourceSlot()
        slot.set(TestPullSource(leftValue: 0.25, rightValue: -0.5))

        // 1. Direct AVAudioSourceNodeRenderBlock invocation on a background queue.
        let renderBlock = NDIAudioPlayer.makeRenderBlock(slot: slot, requestedRate: 48_000)
        let (status, isSilent, ranOffMain, leftSample, rightSample) = await withCheckedContinuation {
            (continuation: CheckedContinuation<(OSStatus, Bool, Bool, Float, Float), Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                let offMain = !Thread.isMainThread
                let frameCount: AVAudioFrameCount = 64
                guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
                      let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                    continuation.resume(returning: (-1, true, offMain, 0, 0))
                    return
                }
                pcmBuffer.frameLength = frameCount

                var silence: ObjCBool = true
                var timestamp = AudioTimeStamp()
                let result = renderBlock(&silence, &timestamp, frameCount, pcmBuffer.mutableAudioBufferList)
                let l = pcmBuffer.floatChannelData?[0][0] ?? 0
                let r = pcmBuffer.floatChannelData?[1][0] ?? 0
                continuation.resume(returning: (result, silence.boolValue, offMain, l, r))
            }
        }

        #expect(ranOffMain)
        #expect(status == noErr)
        #expect(!isSilent)
        #expect(abs(leftSample - 0.25) < 1e-5)
        #expect(abs(rightSample - -0.5) < 1e-5)

        // 2. End-to-end AVAudioSourceNode render through AVAudioEngine offline mode off-main-thread.
        // Construct, run, and stop the non-Sendable AVAudioEngine/AVAudioFormat entirely
        // on the background queue so the @Sendable closure captures only `slot` (Sendable).
        let (offlineOK, offlineOffMain, offlineLeft, offlineRight) = await withCheckedContinuation {
            (continuation: CheckedContinuation<(Bool, Bool, Float, Float), Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                let offMain = !Thread.isMainThread
                guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
                      let outBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128) else {
                    continuation.resume(returning: (false, offMain, 0, 0))
                    return
                }
                let engine = AVAudioEngine()
                let node = NDIAudioPlayer.makeSourceNode(
                    format: format,
                    slot: slot,
                    requestedRate: 48_000
                )
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: format)
                do {
                    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 128)
                    try engine.start()
                    defer { engine.stop() }
                    let renderStatus = try engine.renderOffline(64, to: outBuffer)
                    let l = outBuffer.floatChannelData?[0][0] ?? 0
                    let r = outBuffer.floatChannelData?[1][0] ?? 0
                    continuation.resume(returning: (renderStatus == .success, offMain, l, r))
                } catch {
                    engine.stop()
                    continuation.resume(returning: (false, offMain, 0, 0))
                }
            }
        }

        #expect(offlineOffMain)
        #expect(offlineOK)
        #expect(abs(offlineLeft - 0.25) < 1e-5)
        #expect(abs(offlineRight - -0.5) < 1e-5)
    }
}

@MainActor
struct AudioPlaybackStateMachineTests {
    private let camA = NDISource(id: "cam-a", name: "Camera A", ipAddress: "192.168.1.10")
    private let camB = NDISource(id: "cam-b", name: "Camera B", ipAddress: "192.168.1.20")

    private func makeViewModel(service: MockNDIService = MockNDIService()) -> (MonitorViewModel, MockNDIService) {
        let vm = MonitorViewModel(
            service: service,
            pathMonitor: NetworkPathMonitor(debounceSeconds: 3_600),
            bandwidthStore: UserDefaults(suiteName: "AudioPlaybackTests.\(UUID().uuidString)")!
        )
        return (vm, service)
    }

    @Test func defaultsToMutedOnLaunch() {
        let (vm, mock) = makeViewModel()
        #expect(vm.isAudioMuted)
        #expect(vm.activeAudioSourceID == nil)
        #expect(mock.activeAudioSourceID == nil)
    }

    @Test func multiViewEnforcesSingleActiveAudioSourceExclusivity() {
        let (vm, mock) = makeViewModel()
        vm.layoutMode = .multi
        vm.startReceiving(camA)
        vm.startReceiving(camB)

        // Toggle A on
        vm.toggleAudio(for: camA.id)
        #expect(vm.activeAudioSourceID == camA.id)
        #expect(!vm.isAudioMuted)
        #expect(vm.isAudioActive(for: camA.id))
        #expect(!vm.isAudioActive(for: camB.id))
        #expect(mock.activeAudioSourceID == camA.id)

        // Selecting B automatically mutes A and activates B
        vm.toggleAudio(for: camB.id)
        #expect(vm.activeAudioSourceID == camB.id)
        #expect(!vm.isAudioActive(for: camA.id))
        #expect(vm.isAudioActive(for: camB.id))
        #expect(mock.activeAudioSourceID == camB.id)

        // Tapping B again mutes completely
        vm.toggleAudio(for: camB.id)
        #expect(vm.isAudioMuted)
        #expect(vm.activeAudioSourceID == nil)
        #expect(mock.activeAudioSourceID == nil)

        vm.stopAll()
    }

    @Test func stoppingActiveSourceMutesAudioWhileStoppingOtherKeepsAudio() {
        let (vm, mock) = makeViewModel()
        vm.layoutMode = .multi
        vm.startReceiving(camA)
        vm.startReceiving(camB)
        vm.toggleAudio(for: camA.id)

        // Stopping B does not mute A
        vm.stopReceiving(camB)
        #expect(vm.activeAudioSourceID == camA.id)
        #expect(mock.activeAudioSourceID == camA.id)

        // Stopping A mutes audio
        vm.stopReceiving(camA)
        #expect(vm.isAudioMuted)
        #expect(mock.activeAudioSourceID == nil)

        vm.stopAll()
    }

    @Test func switchingPrimaryInSingleViewSilencesPreviousStream() {
        let (vm, mock) = makeViewModel()
        vm.startReceiving(camA)
        vm.startReceiving(camB)
        vm.selectPrimary(camA)

        vm.toggleAudio(for: camA.id)
        #expect(vm.activeAudioSourceID == camA.id)

        // Switching primary to camB mutes camA automatically
        vm.selectPrimary(camB)
        #expect(vm.isAudioMuted)
        #expect(mock.activeAudioSourceID == nil)

        vm.stopAll()
    }

    @Test func switchingFromMultiViewToSingleViewMutesHiddenActiveTile() {
        let (vm, mock) = makeViewModel()
        vm.layoutMode = .multi
        vm.startReceiving(camA)
        vm.startReceiving(camB)
        vm.primarySourceID = camA.id

        // Listen to B in multi-view
        vm.toggleAudio(for: camB.id)
        #expect(vm.activeAudioSourceID == camB.id)

        // Switch to single view (which displays primarySourceID = camA)
        vm.layoutMode = .single
        vm.reconcileAudioForActiveView()
        #expect(vm.isAudioMuted)
        #expect(mock.activeAudioSourceID == nil)

        vm.stopAll()
    }

    @Test func disconnectOrBackgroundingSilencesAudio() {
        let (vm, mock) = makeViewModel()
        vm.layoutMode = .multi
        vm.startReceiving(camA)

        // Connection stall/disconnect mutes audio
        vm.toggleAudio(for: camA.id)
        vm.handleConnectionStateChange(for: camA.id, state: .reconnecting(since: Date()))
        #expect(vm.isAudioMuted)
        #expect(mock.activeAudioSourceID == nil)

        // Backgrounding mutes audio
        vm.toggleAudio(for: camA.id)
        #expect(vm.activeAudioSourceID == camA.id)
        vm.handleAppInactive()
        #expect(vm.isAudioMuted)
        #expect(mock.activeAudioSourceID == nil)

        vm.stopAll()
    }

    @Test func compositeServiceRoutesAudioPlaybackExclusivelyBetweenRealAndDemo() {
        let real = MockNDIService()
        let demo = MockNDIService(singleSource: CompositeNDIService.demoSource)
        let composite = CompositeNDIService(real: real, demo: demo)

        composite.setAudioPlaybackSource(camA)
        #expect(real.activeAudioSourceID == camA.id)
        #expect(demo.activeAudioSourceID == nil)

        composite.setAudioPlaybackSource(CompositeNDIService.demoSource)
        #expect(real.activeAudioSourceID == nil)
        #expect(demo.activeAudioSourceID == CompositeNDIService.demoSource.id)

        composite.setAudioPlaybackSource(nil)
        #expect(real.activeAudioSourceID == nil)
        #expect(demo.activeAudioSourceID == nil)
    }
}
