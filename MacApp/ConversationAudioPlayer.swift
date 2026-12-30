import Foundation
import AVFAudio
import Combine

/// Local audio playback controller for reviewing recorded conversations on Mac.
/// Supports multi-segment playback, seeking to any transcript utterance or Watch mark, and playback rate control.
@MainActor
public final class ConversationAudioPlayer: NSObject, ObservableObject {
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var activeConversationID: UUID?
    @Published public private(set) var activeSegmentIndex: Int = 0
    @Published public private(set) var currentTime: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    @Published public var playbackRate: Float = 1.0 {
        didSet {
            player?.rate = playbackRate
        }
    }

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var segmentURLs: [URL] = []
    private var segmentIDs: [UUID] = []

    public func load(conversation: ConversationRecord, audioURLProvider: (AudioSegmentMetadata) -> URL) {
        if activeConversationID == conversation.id && segmentIDs == conversation.segments.map(\.id) {
            return
        }
        stop()
        activeConversationID = conversation.id
        let ordered = conversation.segments.sorted { $0.startedAt < $1.startedAt }
        segmentIDs = ordered.map(\.id)
        segmentURLs = ordered.map(audioURLProvider)
        activeSegmentIndex = 0
        if !segmentURLs.isEmpty {
            prepareSegment(index: 0, autoPlay: false)
        }
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            if player == nil, !segmentURLs.isEmpty {
                prepareSegment(index: activeSegmentIndex, autoPlay: true)
            } else {
                player?.enableRate = true
                player?.rate = playbackRate
                player?.play()
                isPlaying = true
                startTimer()
            }
        }
    }

    public func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    public func stop() {
        player?.stop()
        player = nil
        isPlaying = false
        timer?.invalidate()
        timer = nil
        currentTime = 0
        duration = 0
    }

    public func seek(to seconds: TimeInterval) {
        guard let player else { return }
        let clamped = min(max(0, seconds), player.duration)
        player.currentTime = clamped
        currentTime = clamped
    }

    public func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    public func jumpTo(segmentID: UUID, offsetSeconds: TimeInterval, autoPlay: Bool = true) {
        guard let idx = segmentIDs.firstIndex(of: segmentID) else { return }
        if idx != activeSegmentIndex || player == nil {
            prepareSegment(index: idx, autoPlay: false)
        }
        seek(to: offsetSeconds)
        if autoPlay {
            player?.enableRate = true
            player?.rate = playbackRate
            player?.play()
            isPlaying = true
            startTimer()
        }
    }

    private func prepareSegment(index: Int, autoPlay: Bool) {
        guard segmentURLs.indices.contains(index) else { return }
        activeSegmentIndex = index
        let url = segmentURLs[index]
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let newPlayer = try AVAudioPlayer(contentsOf: url)
            newPlayer.delegate = self
            newPlayer.enableRate = true
            newPlayer.rate = playbackRate
            newPlayer.prepareToPlay()
            player = newPlayer
            duration = newPlayer.duration
            currentTime = 0
            if autoPlay {
                newPlayer.play()
                isPlaying = true
                startTimer()
            } else {
                isPlaying = false
            }
        } catch {
            isPlaying = false
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                self.duration = player.duration
            }
        }
    }
}

extension ConversationAudioPlayer: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            let nextIndex = self.activeSegmentIndex + 1
            if self.segmentURLs.indices.contains(nextIndex) {
                self.prepareSegment(index: nextIndex, autoPlay: true)
            } else {
                self.isPlaying = false
                self.timer?.invalidate()
                self.timer = nil
                self.currentTime = self.duration
            }
        }
    }
}
