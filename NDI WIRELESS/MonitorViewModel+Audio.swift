//
//  MonitorViewModel+Audio.swift
//  NDI WIRELESS
//
//  Single-active-source audio monitoring state machine, split out of
//  MonitorViewModel.swift to keep both files modular and under 600 lines.
//

import Foundation

extension MonitorViewModel {
    // MARK: - Audio Playback

    /// True when no source is actively playing audio (default on launch).
    var isAudioMuted: Bool {
        activeAudioSourceID == nil
    }

    /// True when `sourceID` is the single stream currently outputting live audio.
    func isAudioActive(for sourceID: String) -> Bool {
        activeAudioSourceID == sourceID
    }

    /// Toggle live audio playback for `sourceID`.
    ///
    /// Selecting audio on a different tile automatically mutes the previously active
    /// tile; tapping the active tile again mutes playback.
    func toggleAudio(for sourceID: String) {
        if activeAudioSourceID == sourceID {
            muteAudio()
        } else {
            activateAudio(for: sourceID)
        }
    }

    /// Route live audio playback to `sourceID` (at most one active source at a time).
    func activateAudio(for sourceID: String) {
        guard selectedSources.contains(sourceID),
              let source = sourceIndex[sourceID] else {
            return
        }
        if layoutMode == .single, primarySourceID != sourceID {
            return
        }
        guard activeAudioSourceID != sourceID else { return }
        activeAudioSourceID = sourceID
        service.setAudioPlaybackSource(source)
    }

    /// Silence live audio playback and deactivate the audio session.
    func muteAudio() {
        guard activeAudioSourceID != nil else { return }
        activeAudioSourceID = nil
        service.setAudioPlaybackSource(nil)
    }

    /// Enforce that Single Monitor never plays audio from a stream that is not on screen.
    func reconcileAudioForActiveView() {
        if layoutMode == .single,
           let activeID = activeAudioSourceID,
           activeID != primarySourceID {
            muteAudio()
        }
    }

    /// Silence audio immediately whenever the app leaves the active foreground state.
    func handleAppInactive() {
        muteAudio()
    }

    /// Silence audio if the active audio source disconnects or stalls.
    func handleConnectionStateChange(for sourceID: String, state: SourceConnectionState) {
        if activeAudioSourceID == sourceID, !state.isLive {
            muteAudio()
        }
    }

    // MARK: - Audio Metering

    var isAudioMeterActive: Bool {
        activeTools.contains(.audioMeters)
    }

    /// For the meter view, which pulls at its own rate. Never stored in observed state.
    func audioLevels(for sourceID: String) -> AudioLevels? {
        sourceIndex[sourceID].flatMap { service.audioLevels(for: $0) }
    }
}
