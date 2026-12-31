import Foundation
import WatchKit
import WatchConnectivity
import Combine

/// Handles zero-cloud Apple Watch -> iPhone sync via OS-managed `WCSession.transferFile`:
/// - Apple Watch does not support native Tailscale/VPN tunnels when traveling, so Watch ALWAYS
///   transfers clips directly to the paired iPhone over local Bluetooth / Wi-Fi Direct.
/// - `WCSession.transferFile` runs inside watchOS `wcsessiond` even when the Watch screen is off
///   and locked. By queueing each finalized clip immediately while the audio session is awake and
///   keeping a healthy OS-managed queue (up to 16 off-charger / 32 on-charger) backed by
///   `.backgroundTask(.watchConnectivity)`, transfers complete reliably without unlocking the Watch.
/// - iPhone (which is on local Wi-Fi or Tailscale) transcribes incoming clips locally with `tinyasr`
///   and takes full charge of uploading to Mac whenever Watch/iPhone is charging or on demand.
@MainActor
public final class WatchSyncCoordinator: NSObject, ObservableObject {
    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var isCharging: Bool = false
    @Published public private(set) var lastSyncDate: Date?
    @Published public private(set) var syncStatusMessage: String = "Transfers automatically → iPhone"
    @Published public private(set) var syncedSegmentsCount: Int = 0
    @Published public private(set) var inFlightRelayCount: Int = 0

    private let store: LocalSegmentStore
    private weak var recorder: WatchAudioRecorder?
    private var batteryCheckTimer: Timer?
    private var batteryStateObserver: NSObjectProtocol?
    private var inFlightRelayIDs: Set<UUID> = []
    private var isHandlingCharger: Bool = false
    private var autoUploadToMacRequested: Bool = false
    private var statusPublishPolicy = WatchStatusPublishPolicy()
    private var lastHandledSyncRequestID: Double = 0
    private var lastHandledControlRequestID: Double = 0
    private var pendingRemoteStartExpiry: Date?

    /// Healthy OS-managed `WCSession.transferFile` batch size so `wcsessiond` keeps transferring
    /// continuously while the Watch screen is off/locked without waiting for frequent app wakes.
    private static let maxConcurrentTransfersOffCharger = 16
    private static let maxConcurrentTransfersOnCharger = 32

    public init(store: LocalSegmentStore, recorder: WatchAudioRecorder) {
        self.store = store
        self.recorder = recorder
        super.init()

        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        updateChargingState(autoTrigger: false)
        activateWatchConnectivity()
        startChargingObserver()

        recorder.onSegmentFinalized = { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleNewSegmentSaved()
            }
        }
        recorder.onChargerDetectedWhileMonitoring = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handleChargerConnected()
            }
        }
        recorder.onStateChanged = { [weak self] oldState, newState in
            Task { @MainActor [weak self] in
                self?.handleRecorderStateChanged(from: oldState, to: newState)
            }
        }
        recorder.onPeriodicStatusTick = { [weak self] in
            Task { @MainActor [weak self] in
                self?.publishWatchStatusIfNeeded(reason: .periodicHeartbeat)
            }
        }
    }

    deinit {
        batteryCheckTimer?.invalidate()
        if let obs = batteryStateObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func updateChargingState(autoTrigger: Bool = true) {
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let nowCharging = (device.batteryState == .charging || device.batteryState == .full)
        let chargingChanged = (isCharging != nowCharging)
        let becameCharging = !isCharging && nowCharging
        isCharging = nowCharging

        if autoTrigger && becameCharging {
            Task { await handleChargerConnected() }
        } else if !nowCharging && !isSyncing && store.pendingSegments().isEmpty {
            syncStatusMessage = lastSyncDate == nil ? "Transfers automatically → iPhone" : "All clips sent to iPhone"
        }

        if chargingChanged {
            publishWatchStatusIfNeeded(reason: .chargingChanged)
        }
    }

    /// Called immediately when the Watch is placed on the charger (even while monitoring in background).
    /// Finalizes any open recording, notifies iPhone (`isCharging = true`) so iPhone starts uploading
    /// to Mac over Wi-Fi / Tailscale, and enqueues all remaining Watch clips into `wcsessiond`.
    public func handleChargerConnected() async {
        guard !isHandlingCharger else { return }
        isHandlingCharger = true
        defer { isHandlingCharger = false }

        isCharging = true
        store.appendDiagnostic("Charger connected (state=\(WKInterfaceDevice.current().batteryState.rawValue))")
        scheduleNextNighttimeRefresh()

        let autoSyncMac = (recorder?.settings.autoSyncWhileCharging == true)
        if autoSyncMac {
            autoUploadToMacRequested = true
        }

        let wasActive = (recorder?.state.isActive == true)
        if wasActive && autoSyncMac {
            recorder?.finalizePendingSegmentKeepSessionAwake()
        }

        // Notify iPhone immediately that Watch is charging so iPhone uploads any clips it already has to Mac.
        publishWatchStatusIfNeeded(reason: .chargingChanged)

        let pending = store.pendingSegments()
        if !pending.isEmpty {
            enqueuePendingTransfersToPhone(forceReset: false, autoUploadToMac: autoSyncMac)
        } else {
            syncStatusMessage = lastSyncDate == nil ? "Charging · 0 clips on Watch" : "All clips sent to iPhone"
        }

        if wasActive && autoSyncMac {
            recorder?.stopMonitoring(reason: .manualStop)
        }
    }

    /// Called the instant a speech segment finishes writing on Watch (while the audio background session
    /// is already awake). Hands the segment to `wcsessiond` immediately so it transfers in the background
    /// even after the Watch screen locks.
    public func handleNewSegmentSaved() async {
        updateChargingState(autoTrigger: false)
        scheduleNextNighttimeRefresh()
        if isCharging && recorder?.settings.autoSyncWhileCharging == true {
            await handleChargerConnected()
        } else {
            enqueuePendingTransfersToPhone(forceReset: false, autoUploadToMac: false)
            publishWatchStatusIfNeeded(reason: .segmentSaved)
        }
    }

    /// Triggered manually from Watch Page 2 or remotely from iPhone.
    public func syncNow(forceReset: Bool = false, requestMacUploadOnPhone: Bool = false) async {
        guard !isSyncing else { return }

        if case .recordingConversation = recorder?.state {
            recorder?.stopMonitoring(reason: .manualStop)
        }

        if requestMacUploadOnPhone {
            autoUploadToMacRequested = true
        }

        let pending = store.pendingSegments()
        guard !pending.isEmpty else {
            autoUploadToMacRequested = false
            syncStatusMessage = "All clips sent to iPhone"
            recorder?.refreshQueueStats()
            publishWatchStatusIfNeeded(reason: .syncFinished)
            return
        }

        isSyncing = true
        defer {
            isSyncing = false
            recorder?.refreshQueueStats()
        }

        let queued = enqueuePendingTransfersToPhone(
            forceReset: forceReset,
            autoUploadToMac: requestMacUploadOnPhone || (isCharging && recorder?.settings.autoSyncWhileCharging == true)
        )
        if queued > 0 || inFlightRelayCount > 0 {
            publishWatchStatusIfNeeded(reason: .syncFinished)
        }
    }

    /// Feeds pending Watch segments into watchOS `WCSession.transferFile` (deduplicated by `segmentID`).
    /// Never cancels active OS transfers unless `forceReset == true` or a transfer references a deleted file.
    @discardableResult
    public func enqueuePendingTransfersToPhone(
        forceReset: Bool = false,
        autoUploadToMac: Bool = false
    ) -> Int {
        guard WCSession.isSupported() else {
            syncStatusMessage = "WatchConnectivity unsupported"
            return 0
        }
        let session = WCSession.default
        guard session.activationState == .activated else {
            syncStatusMessage = "Waiting for iPhone connection"
            return 0
        }

        let pending = store.pendingSegments()
        let pendingIDs = Set(pending.map(\.id))
        let outstanding = session.outstandingFileTransfers

        if forceReset && !outstanding.isEmpty {
            for transfer in outstanding {
                transfer.cancel()
            }
            inFlightRelayIDs.removeAll()
            inFlightRelayCount = 0
            store.appendDiagnostic("User reset \(outstanding.count) Watch->iPhone transfer(s); re-queueing")
        } else {
            var liveIDs: Set<UUID> = []
            for transfer in outstanding {
                guard let segIDStr = transfer.file.metadata?["segmentID"] as? String,
                      let segID = UUID(uuidString: segIDStr) else {
                    continue
                }
                if pendingIDs.contains(segID) {
                    liveIDs.insert(segID)
                } else {
                    // Clean up orphaned transfer whose clip was already removed.
                    transfer.cancel()
                }
            }
            inFlightRelayIDs = liveIDs
            inFlightRelayCount = liveIDs.count
        }

        guard !pending.isEmpty else {
            autoUploadToMacRequested = false
            syncStatusMessage = "All clips sent to iPhone"
            return 0
        }

        let maxInFlight = isCharging ? Self.maxConcurrentTransfersOnCharger : Self.maxConcurrentTransfersOffCharger
        let slotsAvailable = max(0, maxInFlight - inFlightRelayIDs.count)
        let shouldFlagMacUpload = autoUploadToMac || autoUploadToMacRequested || (isCharging && recorder?.settings.autoSyncWhileCharging == true)

        var queued = 0
        if slotsAvailable > 0 {
            for segment in pending {
                guard queued < slotsAvailable else { break }
                guard !inFlightRelayIDs.contains(segment.id) else { continue }
                let url = store.baseDirectory.appendingPathComponent(segment.fileName)
                guard FileManager.default.fileExists(atPath: url.path),
                      let encodedMeta = try? SyncProtocol.encodeMetadataHeader(segment) else {
                    continue
                }
                inFlightRelayIDs.insert(segment.id)
                session.transferFile(url, metadata: [
                    "segmentID": segment.id.uuidString,
                    "metadataBase64": encodedMeta,
                    "watchCharging": isCharging,
                    "autoUploadToMac": shouldFlagMacUpload
                ])
                queued += 1
            }
        }

        inFlightRelayCount = inFlightRelayIDs.count
        if queued > 0 {
            store.appendDiagnostic("Queued \(queued) clip(s) -> iPhone (\(inFlightRelayCount) active, \(pending.count) total, charging=\(isCharging), autoMac=\(shouldFlagMacUpload))")
        }

        if inFlightRelayCount > 0 {
            syncStatusMessage = "Sending \(inFlightRelayCount) of \(pending.count) → iPhone"
        } else {
            syncStatusMessage = "\(pending.count) clip\(pending.count == 1 ? "" : "s") waiting for iPhone"
        }
        return queued
    }

    /// Background `.appRefresh` handler: updates charging state and ensures all pending clips
    /// are handed to `wcsessiond` even if Watch was placed on the charger while screen was off.
    public func handleBackgroundRefresh() async {
        updateChargingState(autoTrigger: false)
        let pendingCount = store.pendingSegments().count
        store.appendDiagnostic("Background refresh wake: charging=\(isCharging) pending=\(pendingCount)")
        if isCharging && recorder?.settings.autoSyncWhileCharging == true {
            await handleChargerConnected()
        } else if pendingCount > 0 {
            enqueuePendingTransfersToPhone(forceReset: false, autoUploadToMac: false)
            publishWatchStatusIfNeeded(reason: .periodicHeartbeat)
        } else {
            publishWatchStatusIfNeeded(reason: .periodicHeartbeat)
        }
        scheduleNextNighttimeRefresh()
    }

    /// Background `.watchConnectivity` handler: keeps the Watch app alive briefly while `wcsessiond`
    /// delivers completed `didFinish fileTransfer` and `didReceiveApplicationContext` callbacks
    /// in the background (screen off/locked), then refills the OS transfer queue for any remaining clips.
    public func handleWatchConnectivityBackgroundTask() async {
        updateChargingState(autoTrigger: false)
        store.appendDiagnostic("WatchConnectivity background wake: charging=\(isCharging) pending=\(store.pendingSegments().count)")

        if WCSession.isSupported() {
            let session = WCSession.default
            if session.activationState != .activated {
                session.delegate = self
                session.activate()
            }
            // Allow wcsessiond up to ~8s to deliver pending callbacks before watchOS suspends us again.
            let deadline = Date().addingTimeInterval(8.0)
            while Date() < deadline {
                if session.activationState == .activated && !session.hasContentPending {
                    // Brief settle tick for any MainActor Tasks spawned by delegate callbacks.
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    break
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }

        if !store.pendingSegments().isEmpty {
            let autoMac = autoUploadToMacRequested || (isCharging && recorder?.settings.autoSyncWhileCharging == true)
            enqueuePendingTransfersToPhone(forceReset: false, autoUploadToMac: autoMac)
        }
        publishWatchStatusIfNeeded(reason: .syncFinished)
        scheduleNextNighttimeRefresh()
    }

    public func scheduleNextNighttimeRefresh() {
        let hasPending = !store.pendingSegments().isEmpty
        let interval: TimeInterval
        if isCharging && hasPending {
            interval = 5 * 60
        } else if hasPending {
            interval = 15 * 60
        } else {
            interval = 60 * 60
        }
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date().addingTimeInterval(interval),
            userInfo: nil
        ) { _ in }
    }

    // MARK: - Low-Power Watch Status Mirroring to iPhone

    public func currentWatchStatusSnapshot(now: Date = Date()) -> WatchStatusSnapshot {
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let rawLevel = device.batteryLevel
        let batteryPercent: Int? = rawLevel >= 0 ? Int((rawLevel * 100).rounded()) : nil
        let charging = (device.batteryState == .charging || device.batteryState == .full)

        let mode: WatchRecorderMode
        var errorMsg: String?
        var activeStart: Date?
        switch recorder?.state ?? .idle {
        case .idle:
            mode = .idle
        case .listening:
            mode = .listening
        case .recordingConversation(let startedAt):
            mode = .recordingConversation
            activeStart = startedAt
        case .interrupted:
            mode = .interrupted
        case .pausedLowBattery:
            mode = .pausedLowBattery
        case .error(let msg):
            mode = .error
            errorMsg = msg
        }

        return WatchStatusSnapshot(
            mode: mode,
            errorMessage: errorMsg,
            statusNote: recorder?.lastStatusNote ?? "Ready",
            updatedAt: now,
            activeSegmentStartedAt: activeStart,
            pendingSegmentCount: recorder?.pendingSegmentCount ?? 0,
            pendingBytes: recorder?.pendingBytes ?? 0,
            segmentsRecordedToday: recorder?.segmentsRecordedToday ?? 0,
            speechSecondsCapturedToday: recorder?.speechSecondsCapturedToday ?? 0,
            isCharging: charging,
            batteryPercent: batteryPercent,
            isSyncing: isSyncing || inFlightRelayCount > 0,
            lastSyncDate: lastSyncDate,
            syncStatusMessage: syncStatusMessage
        )
    }

    public func consumePendingRemoteStartIfNeeded() {
        guard let expiry = pendingRemoteStartExpiry else { return }
        pendingRemoteStartExpiry = nil
        guard expiry > Date(), let recorder, !recorder.state.isActive else { return }
        store.appendDiagnostic("Applying pending remote Start Monitoring on foreground")
        recorder.startMonitoring()
    }

    public func publishWatchStatusIfNeeded(reason: WatchStatusPublishReason) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let now = Date()
        let snapshot = currentWatchStatusSnapshot(now: now)
        guard statusPublishPolicy.shouldPublish(snapshot, reason: reason, now: now) else { return }
        do {
            let data = try SyncProtocol.makeJSONEncoder().encode(snapshot)
            try WCSession.default.updateApplicationContext(["watchStatusJSON": data])
            statusPublishPolicy.recordPublished(snapshot, at: now)
        } catch {
            store.appendDiagnostic("Watch status context update failed: \(error.localizedDescription)")
        }
    }

    private func handleRecorderStateChanged(from oldState: WatchAudioRecorder.State, to newState: WatchAudioRecorder.State) {
        let isSpeechToggle: Bool
        switch (oldState, newState) {
        case (.listening, .recordingConversation), (.recordingConversation, .listening):
            isSpeechToggle = true
        default:
            isSpeechToggle = false
        }
        publishWatchStatusIfNeeded(reason: isSpeechToggle ? .speechStateChanged : .lifecycleTransition)
    }

    // MARK: - Private Helpers

    private func startChargingObserver() {
        batteryStateObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("WKInterfaceDeviceBatteryStateDidChangeNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateChargingState(autoTrigger: true)
            }
        }
        batteryCheckTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateChargingState(autoTrigger: true)
            }
        }
    }

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }
}

extension WatchSyncCoordinator: WCSessionDelegate {
    nonisolated public func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if activationState == .activated {
            let ctx = session.receivedApplicationContext
            Task { @MainActor in
                if !ctx.isEmpty {
                    self.applyReceivedContext(ctx)
                }
                self.updateChargingState(autoTrigger: false)
                if self.isCharging && self.recorder?.settings.autoSyncWhileCharging == true {
                    await self.handleChargerConnected()
                } else if !self.store.pendingSegments().isEmpty {
                    self.enqueuePendingTransfersToPhone(forceReset: false, autoUploadToMac: false)
                }
                self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
            }
        }
    }

    nonisolated public func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.applyReceivedContext(applicationContext)
        }
    }

    nonisolated public func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let command = message["command"] as? String
        switch command {
        case "getWatchStatus":
            Task { @MainActor in
                let snapshot = self.currentWatchStatusSnapshot()
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    replyHandler(["watchStatusJSON": data])
                } else {
                    replyHandler([:])
                }
            }
        case "syncNow", "syncToMac":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Watch->iPhone->Mac sync requested from iPhone")
                await self.syncNow(forceReset: false, requestMacUploadOnPhone: true)
                let snapshot = self.currentWatchStatusSnapshot()
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    replyHandler(["watchStatusJSON": data])
                } else {
                    replyHandler([:])
                }
            }
        case "syncToPhone":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Watch->iPhone sync requested from iPhone")
                await self.syncNow(forceReset: false, requestMacUploadOnPhone: false)
                let snapshot = self.currentWatchStatusSnapshot()
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    replyHandler(["watchStatusJSON": data])
                } else {
                    replyHandler([:])
                }
            }
        case "startMonitoring":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Start Monitoring requested from iPhone")
                let result = await self.recorder?.startMonitoringFromRemote() ?? (started: false, message: "Recorder unavailable")
                if !result.started {
                    self.pendingRemoteStartExpiry = Date().addingTimeInterval(180)
                } else {
                    self.pendingRemoteStartExpiry = nil
                }
                self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                let snapshot = self.currentWatchStatusSnapshot()
                var reply: [String: Any] = ["remoteCommandSuccess": result.started]
                if let msg = result.message { reply["remoteCommandMessage"] = msg }
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    reply["watchStatusJSON"] = data
                }
                replyHandler(reply)
            }
        case "stopMonitoring":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Stop Monitoring requested from iPhone")
                self.pendingRemoteStartExpiry = nil
                if self.recorder?.state.isActive == true {
                    WKInterfaceDevice.current().play(.stop)
                    self.recorder?.stopMonitoring(reason: .manualStop)
                }
                self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                let snapshot = self.currentWatchStatusSnapshot()
                var reply: [String: Any] = ["remoteCommandSuccess": true]
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    reply["watchStatusJSON"] = data
                }
                replyHandler(reply)
            }
        default:
            replyHandler([:])
        }
    }

    nonisolated public func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let segIDString = fileTransfer.file.metadata?["segmentID"] as? String
        Task { @MainActor in
            if let segIDString, let segID = UUID(uuidString: segIDString) {
                self.inFlightRelayIDs.remove(segID)
                self.inFlightRelayCount = self.inFlightRelayIDs.count
                if error == nil {
                    self.store.removeSegment(id: segID)
                    self.syncedSegmentsCount += 1
                    self.lastSyncDate = Date()
                    self.recorder?.refreshQueueStats()
                    self.store.appendDiagnostic("Delivered clip \(segID.uuidString.prefix(8)) -> iPhone")

                    self.updateChargingState(autoTrigger: false)
                    let remaining = self.store.pendingSegments()
                    if !remaining.isEmpty {
                        let autoMac = self.autoUploadToMacRequested || (self.isCharging && self.recorder?.settings.autoSyncWhileCharging == true)
                        _ = self.enqueuePendingTransfersToPhone(forceReset: false, autoUploadToMac: autoMac)
                        self.syncStatusMessage = "Sent \(self.syncedSegmentsCount) → iPhone · \(remaining.count) left"
                    } else {
                        self.autoUploadToMacRequested = false
                        self.syncStatusMessage = "All clips sent to iPhone"
                        WKInterfaceDevice.current().play(.success)
                    }
                    self.publishWatchStatusIfNeeded(reason: .syncFinished)
                } else {
                    self.store.appendDiagnostic("Watch->iPhone transfer error (\(segID.uuidString.prefix(8))): \(error!.localizedDescription)")
                }
            }
        }
    }

    @MainActor
    private func applyReceivedContext(_ context: [String: Any]) {
        if let data = context["settingsJSON"] as? Data,
           let incoming = try? SyncProtocol.makeJSONDecoder().decode(RecorderSettings.self, from: data) {
            recorder?.settings = incoming
            store.appendDiagnostic("Applied iPhone settings: autoSyncOnCharger=\(incoming.autoSyncWhileCharging)")
        }

        updateChargingState(autoTrigger: false)

        if let cmd = context["remoteControlCommand"] as? String,
           let ctrlID = context["remoteControlID"] as? Double,
           ctrlID > lastHandledControlRequestID {
            lastHandledControlRequestID = ctrlID
            let age = Date().timeIntervalSince1970 - ctrlID
            if age < 300 {
                if cmd == "stop" {
                    pendingRemoteStartExpiry = nil
                    if recorder?.state.isActive == true {
                        store.appendDiagnostic("Applying queued iPhone Stop Monitoring command")
                        WKInterfaceDevice.current().play(.stop)
                        recorder?.stopMonitoring(reason: .manualStop)
                        publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                    }
                } else if cmd == "start" {
                    if recorder?.state.isActive != true {
                        store.appendDiagnostic("Applying queued iPhone Start Monitoring command")
                        Task {
                            let res = await self.recorder?.startMonitoringFromRemote() ?? (started: false, message: nil)
                            if !res.started {
                                self.pendingRemoteStartExpiry = Date().addingTimeInterval(180)
                            }
                            self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                        }
                    }
                }
            }
        }

        let pendingCount = store.pendingSegments().count
        if let reqID = context["syncRequestID"] as? Double, reqID > lastHandledSyncRequestID {
            lastHandledSyncRequestID = reqID
            if pendingCount > 0 {
                let targetStr = (context["syncRequestTarget"] as? String) ?? "mac"
                let autoMac = (targetStr == "mac")
                store.appendDiagnostic("Handling queued iPhone sync request (autoMac=\(autoMac), \(pendingCount) clip(s))")
                Task { await syncNow(forceReset: false, requestMacUploadOnPhone: autoMac) }
                return
            }
        }

        if isCharging && recorder?.settings.autoSyncWhileCharging == true && pendingCount > 0 {
            Task { await handleChargerConnected() }
        }
    }
}
