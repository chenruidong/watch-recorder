import SwiftUI
import BackgroundTasks

@main
struct WatchRecorderCompanionApp: App {
    @StateObject private var model: CompanionSyncModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let sharedModel = CompanionSyncModel()
        _model = StateObject(wrappedValue: sharedModel)
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: CompanionSyncModel.backgroundTranscribeTaskIdentifier,
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                sharedModel.handleBackgroundProcessingTask(processingTask)
            }
        }
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: CompanionSyncModel.backgroundMacSyncTaskIdentifier,
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                sharedModel.handleBackgroundMacSyncTask(processingTask)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            CompanionContentView(model: model)
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        model.updatePhoneChargingState(autoTrigger: false)
                        model.refreshRelayStats()
                        model.requestWatchStatus(force: false)
                        model.promotePhoneTranscriptionToForeground()
                        if model.shouldAutoUploadAllToMac && !model.phoneConversations.isEmpty {
                            Task { await model.uploadPhoneConversationsToMac(includeUnreviewed: true) }
                        } else if model.phoneKeptWaitingCount > 0 || model.relayQueueCount > 0 {
                            Task { await model.relayPendingToMac() }
                        }
                        if model.settings.isSyncConfigured {
                            Task { await model.refreshConversations() }
                        }
                    case .background:
                        model.handleDidEnterBackground()
                    default:
                        break
                    }
                }
        }
    }
}
