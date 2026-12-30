import Foundation
import AVFAudio
import Combine

/// Plays recorded conversation segments fetched on demand from the Mac app into RAM.
/// Audio stays strictly in memory and is never persisted to iPhone storage or iCloud.
@MainActor
public final class CompanionAudioPlayer: NSObject, ObservableObject {
    @Published public private(set) var activeConversationID: UUID?
    @Published public private(set) var activeSegmentIndex: Int = 0
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var currentTime: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    @Published public private(set) var errorMessage: String?
    @Published public var playbackRate: Float = 1.0 {
        didSet {
            if let player, player.isPlaying {
                player.rate = playbackRate
            }
        }
    }

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var segments: [AudioSegmentMetadata] = []
    private var audioCache: [UUID: Data] = [:]
    private var fetcher: ((UUID) async throws -> Data)?

    public func prepare(conversation: ConversationRecord, fetcher: @escaping (UUID) async throws -> Data) {
        self.fetcher = fetcher
        if activeConversationID == conversation.id {
            self.segments = conversation.segments.sorted { $0.startedAt < $1.startedAt }
            return
        }
        stop()
        activeConversationID = conversation.id
        segments = conversation.segments.sorted { $0.startedAt < $1.startedAt }
        activeSegmentIndex = 0
        duration = segments.first?.durationSeconds ?? conversation.totalAudioDuration
        currentTime = 0
        errorMessage = nil
    }

    public func togglePlayPause() {
        if let player {
            if player.isPlaying {
                player.pause()
                isPlaying = false
                stopTimer()
            } else {
                configureAudioSession()
                player.enableRate = true
                player.rate = playbackRate
                player.play()
                isPlaying = true
                startTimer()
            }
            return
        }

        Task {
            await loadAndPlay(segmentIndex: activeSegmentIndex, offset: currentTime, autoPlay: true)
        }
    }

    public func jumpTo(segmentID: UUID, offsetSeconds: TimeInterval, autoPlay: Bool = true) {
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        if idx == activeSegmentIndex, let player {
            let clamped = max(0, min(offsetSeconds, player.duration))
            player.currentTime = clamped
            currentTime = clamped
            if autoPlay && !player.isPlaying {
                configureAudioSession()
                player.enableRate = true
                player.rate = playbackRate
                player.play()
                isPlaying = true
                startTimer()
            }
            return
        }

        Task {
            await loadAndPlay(segmentIndex: idx, offset: offsetSeconds, autoPlay: autoPlay)
        }
    }

    public func seek(to seconds: TimeInterval) {
        guard let player else {
            currentTime = max(0, min(seconds, duration))
            return
        }
        let clamped = max(0, min(seconds, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    public func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    public func stop() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        isLoading = false
        currentTime = 0
        duration = 0
        activeConversationID = nil
        activeSegmentIndex = 0
        segments = []
        audioCache.removeAll()
        errorMessage = nil
    }

    private func loadAndPlay(segmentIndex: Int, offset: TimeInterval, autoPlay: Bool) async {
        guard segments.indices.contains(segmentIndex), let fetcher else { return }
        let segment = segments[segmentIndex]
        let expectedConversationID = activeConversationID

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let data: Data
            if let cached = audioCache[segment.id] {
                data = cached
            } else {
                let fetched = try await fetcher(segment.id)
                guard activeConversationID == expectedConversationID else { return }
                audioCache[segment.id] = fetched
                data = fetched
            }

            configureAudioSession()
            let newPlayer = try AVAudioPlayer(data: data)
            newPlayer.delegate = self
            newPlayer.enableRate = true
            newPlayer.prepareToPlay()

            stopTimer()
            player?.stop()
            player = newPlayer
            activeSegmentIndex = segmentIndex
            duration = newPlayer.duration
            let clamped = max(0, min(offset, newPlayer.duration))
            newPlayer.currentTime = clamped
            currentTime = clamped

            if autoPlay {
                newPlayer.rate = playbackRate
                newPlayer.play()
                isPlaying = true
                startTimer()
            } else {
                isPlaying = false
            }
        } catch {
            errorMessage = error.localizedDescription
            isPlaying = false
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                self.isPlaying = player.isPlaying
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

extension CompanionAudioPlayer: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            let nextIndex = self.activeSegmentIndex + 1
            if self.segments.indices.contains(nextIndex) {
                await self.loadAndPlay(segmentIndex: nextIndex, offset: 0, autoPlay: true)
            } else {
                self.stopTimer()
                self.isPlaying = false
                self.currentTime = self.duration
            }
        }
    }
}
