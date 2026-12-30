import Foundation
import AppIntents

@MainActor
enum WatchIntentRouter {
    static weak var recorder: WatchAudioRecorder?
}

struct StartConversationMonitoringIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Conversation Recorder"
    static let description = IntentDescription("Starts always-on low-battery conversation monitoring on Apple Watch.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchIntentRouter.recorder?.startMonitoring()
        return .result()
    }
}

struct StopConversationMonitoringIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Conversation Recorder"
    static let description = IntentDescription("Stops conversation monitoring and saves any active clip locally.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchIntentRouter.recorder?.stopMonitoring(reason: .manualStop)
        return .result()
    }
}

struct MarkConversationMomentIntent: AppIntent {
    static let title: LocalizedStringResource = "Mark Conversation Moment"
    static let description = IntentDescription("Adds a timestamp bookmark to the active conversation on Apple Watch.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchIntentRouter.recorder?.addMark()
        return .result()
    }
}

struct WatchRecorderShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartConversationMonitoringIntent(),
            phrases: [
                "Start \(.applicationName)",
                "Start recording with \(.applicationName)"
            ],
            shortTitle: "Start Recorder",
            systemImageName: "waveform.circle"
        )
        AppShortcut(
            intent: StopConversationMonitoringIntent(),
            phrases: [
                "Stop \(.applicationName)",
                "Stop recording in \(.applicationName)"
            ],
            shortTitle: "Stop Recorder",
            systemImageName: "stop.circle"
        )
        AppShortcut(
            intent: MarkConversationMomentIntent(),
            phrases: [
                "Mark moment in \(.applicationName)"
            ],
            shortTitle: "Mark Moment",
            systemImageName: "bookmark"
        )
    }
}
