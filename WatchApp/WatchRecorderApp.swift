import SwiftUI
import WatchKit

@main
struct WatchRecorderWatchApp: App {
    @StateObject private var recorder: WatchAudioRecorder
    @StateObject private var syncCoordinator: WatchSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let store = LocalSegmentStore()
        let rec = WatchAudioRecorder(store: store)
        let sync = WatchSyncCoordinator(store: store, recorder: rec)
        _recorder = StateObject(wrappedValue: rec)
        _syncCoordinator = StateObject(wrappedValue: sync)
        WatchIntentRouter.recorder = rec
    }

    var body: some Scene {
        WindowGroup {
            WatchContentView(recorder: recorder, syncCoordinator: syncCoordinator)
                .onAppear {
                    WatchIntentRouter.recorder = recorder
                    syncCoordinator.updateChargingState(autoTrigger: false)
                    syncCoordinator.scheduleNextNighttimeRefresh()
                    if syncCoordinator.isCharging && recorder.settings.autoSyncWhileCharging {
                        Task { await syncCoordinator.handleChargerConnected() }
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        recorder.retryResumeIfInterrupted()
                        syncCoordinator.consumePendingRemoteStartIfNeeded()
                        syncCoordinator.updateChargingState(autoTrigger: false)
                        syncCoordinator.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                        if syncCoordinator.isCharging && recorder.settings.autoSyncWhileCharging {
                            Task { await syncCoordinator.handleChargerConnected() }
                        }
                    }
                }
        }
        .backgroundTask(.appRefresh) { _ in
            await syncCoordinator.handleBackgroundRefresh()
        }
    }
}
