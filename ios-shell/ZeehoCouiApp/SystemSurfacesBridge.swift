import Foundation
import UIKit
import CoreLocation
import WidgetKit
import ActivityKit
import ZeehoSystemShared

/// The sole COUI/native boundary for iOS Widgets, Live Activities, and Background Location Keep-Alive.
/// Responses distinguish a committed snapshot from an asynchronously queued ActivityKit update.
final class IosSystemSurfaces: NSObject, IosSystemSurfacesDelegate {
    static let shared = IosSystemSurfaces()
    private let lock = NSRecursiveLock()
    private var generation: UInt64 = 0
    private var enabled = false
    private let configurationKey = "zeehocoui.system-surfaces.configuration.v1"
    private var pendingDeepLinkCommand: ZeehoWidgetCommandMailbox.Command?

    private override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: configurationKey),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let persisted = object["enabled"] as? Bool {
            self.enabled = persisted
        } else if (try? SystemSnapshotStore.currentOwner()) != nil {
            self.enabled = true
        }
    }

    private var configurationObject: [String: Any] {
        var base: [String: Any]
        if let data = UserDefaults.standard.data(forKey: configurationKey),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            base = object
        } else {
            base = [
                "enabled": false, "dualDisplay": false, "independentRefreshEnabled": false,
                "settings": ["showName": true, "showTime": true, "darkMode": -1, "stats": [],
                             "mediumStats": [], "statsHidden": false,
                             "chargingStats": [], "mediumChargingStats": []],
                "liveVehicle": true, "liveCharging": true, "liveActivityKind": NSNull(),
            ]
        }
        base["keepAliveMode"] = IosLocationKeepAliveManager.shared.mode.rawValue
        return base
    }

    private struct Configuration: Codable {
        let enabled: Bool
        let dualDisplay: Bool?
        let settings: Appearance?
        let liveVehicle: Bool?
        let liveCharging: Bool?
        let liveActivityKind: ZeehoActivityKind?
        let independentRefreshEnabled: Bool?
        let keepAliveMode: String?
    }

    private struct Appearance: Codable {
        let showName: Bool?
        let showTime: Bool?
        let darkMode: Int?
        let stats: [WidgetStatField]?
        let mediumStats: [WidgetStatField]?
        let statsHidden: Bool?
        let chargingStats: [WidgetStatField]?
        let mediumChargingStats: [WidgetStatField]?
        let compactLeading: WidgetStatField?
        let compactTrailing: WidgetStatField?
        func bind(to owner: SystemSnapshotOwner) throws -> SystemWidgetSettings {
            try SystemWidgetSettings(accountHash: owner.accountHash ?? owner.accountVINHash,
                showName: showName ?? true, showTime: showTime ?? true, darkMode: darkMode ?? -1,
                stats: stats ?? [], mediumStats: mediumStats ?? [], statsHidden: statsHidden ?? false,
                chargingStats: chargingStats ?? [],
                mediumChargingStats: mediumChargingStats ?? []).validated()
        }
    }

    private struct Envelope: Decodable {
        let readOnly: Bool?
        let snapshot: SystemSnapshot?
        let configuration: Configuration?
        let credential: WidgetCredential?
        let credentialApproved: Bool?
        let revokeCredential: Bool?
        let clear: Bool?
        let keepAliveMode: String?
        let chargingHint: Bool?
        let vehicleArtURL: String?
    }

    func appGroupIdentifier() -> String { AppGroup.current() }

    func synchronize(payload: String) -> String {
        lock.lock(); defer { lock.unlock() }
        guard let data = payload.data(using: .utf8), data.count <= 40 * 1024 else {
            return response(false, "payload_too_large")
        }
        do {
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            let snapshotCharging = envelope.snapshot?.vehicle?.visibleCharging()
            let effectiveCharging = envelope.chargingHint ?? snapshotCharging

            // Standalone keep-alive mode update (works even when widget sharing is disabled).
            if let requestedMode = envelope.keepAliveMode {
                let parsed = IosKeepAliveMode(rawValue: requestedMode) ?? .off
                IosLocationKeepAliveManager.shared.setMode(parsed, charging: effectiveCharging, requestPermission: parsed != .off)
                if envelope.configuration == nil && envelope.snapshot == nil && envelope.clear != true && envelope.revokeCredential != true {
                    return response(true, "keep_alive_updated")
                }
            } else if let modeRaw = envelope.configuration?.keepAliveMode {
                let parsed = IosKeepAliveMode(rawValue: modeRaw) ?? .off
                IosLocationKeepAliveManager.shared.setMode(parsed, charging: effectiveCharging, requestPermission: false)
            } else if let charging = effectiveCharging {
                IosLocationKeepAliveManager.shared.updateChargingState(charging)
            }

            if envelope.revokeCredential == true {
                if SystemSnapshotStore.isAvailable() {
                    guard WidgetCredentialStore.clear() else {
                        throw SystemSnapshotError("credential_revocation_failed")
                    }
                }
                var configuration = configurationObject
                configuration["independentRefreshEnabled"] = false
                UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: configuration), forKey: configurationKey)
                enabled = configuration["enabled"] as? Bool ?? false
                return response(true, "credential_revoked")
            }

            if envelope.readOnly == true || (envelope.clear != true && envelope.configuration == nil && envelope.snapshot == nil) {
                enabled = configurationObject["enabled"] as? Bool ?? false
                return response(true, "configuration")
            }

            generation &+= 1
            let ticket = generation
            guard envelope.clear != true, let configuration = envelope.configuration,
                  configuration.enabled else {
                UserDefaults.standard.removeObject(forKey: configurationKey)
                enabled = false
                try revoke()
                queueActivity(nil, kind: nil, ticket: ticket)
                if envelope.clear == true {
                    IosLocationKeepAliveManager.shared.updateChargingState(false)
                }
                return response(true, "cleared")
            }

            guard let value = envelope.snapshot else { return response(false, "snapshot_required") }
            let snapshot = try value.validated(expectedOwner: value.owner)
            let boundSettings = try configuration.settings?.bind(to: snapshot.owner)
            if let credential = envelope.credential {
                guard configuration.independentRefreshEnabled == true, envelope.credentialApproved == true,
                      credential.ownerID == snapshot.owner.ownerIdentifierString, credential.isUsable() else {
                    return response(false, "credential_confirmation_required")
                }
            }
            // A late result must never inherit another account's credential or pending action.
            let previous = try SystemSnapshotStore.currentOwner()
            if previous != snapshot.owner {
                guard WidgetCredentialStore.clear() else { throw SystemSnapshotError("credential_revocation_failed") }
                WidgetFetchCache.clear()
                ZeehoWidgetCommandMailbox.clear()
            }
            try SystemSnapshotStore.activate(snapshot.owner)
            WidgetHistoryStore.setActiveOwner(snapshot.owner.ownerIdentifierString)
            UserDefaults.standard.set(AppGroup.current(), forKey: "zeehocoui.ios.app-group.identifier.v1")
            try SystemSnapshotStore.write(snapshot, expectedOwner: snapshot.owner)
            if let settings = boundSettings {
                try SystemSnapshotStore.writeWidgetSettings(settings, expectedOwner: snapshot.owner)
            }
            try SystemSnapshotStore.writeDualDisplay(configuration.dualDisplay ?? false, expectedOwner: snapshot.owner)
            try SystemSnapshotStore.writeWidgetRefreshConfiguration(SystemWidgetRefreshConfiguration(enabled: true), expectedOwner: snapshot.owner)
            if configuration.independentRefreshEnabled != true {
                guard WidgetCredentialStore.clear() else { throw SystemSnapshotError("credential_revocation_failed") }
            } else if let credential = envelope.credential {
                guard envelope.credentialApproved == true,
                      credential.ownerID == snapshot.owner.ownerIdentifierString else {
                    return response(false, "credential_confirmation_required")
                }
                guard WidgetCredentialStore.save(credential) else {
                    return response(false, "credential_storage_unavailable")
                }
            }
            UserDefaults.standard.set(try JSONEncoder().encode(configuration), forKey: configurationKey)
            enabled = true
            WidgetCenter.shared.reloadTimelines(ofKind: "ZeehoVehicleWidget")
            if let url = envelope.vehicleArtURL {
                VehicleArtDownloader.downloadIfNeeded(url, ownerID: snapshot.owner.ownerIdentifierString)
            }

            let selectedKind: ZeehoActivityKind?
            if configuration.liveCharging == true && snapshot.vehicle?.visibleCharging() == true { selectedKind = .charging }
            else if configuration.liveVehicle == true { selectedKind = .vehicle }
            else if configuration.liveVehicle != nil || configuration.liveCharging != nil { selectedKind = nil }
            else { selectedKind = configuration.liveActivityKind }
            let activityCode = queueActivity(snapshot, kind: selectedKind, ticket: ticket)
            return response(true, activityCode)
        } catch let error as SystemSnapshotError {
            enabled = false
            if SystemSnapshotStore.isAvailable() { WidgetCredentialStore.clear() }
            queueActivity(nil, kind: nil, ticket: generation)
            return response(false, error.code)
        } catch {
            enabled = false
            if SystemSnapshotStore.isAvailable() { WidgetCredentialStore.clear() }
            queueActivity(nil, kind: nil, ticket: generation)
            // Do not return exception text: decoder/storage errors can contain sensitive values.
            return response(false, "system_surface_sync_failed")
        }
    }

    /// One-shot mailbox consumption never executes a vehicle command. The COUI caller
    /// must revalidate its live session/owner, then show a fresh explicit confirmation.
    /// Also delivers internal background keep-alive refresh ticks to keep charging records & Live Activities fresh.
    func pollAction() -> String? {
        lock.lock(); defer { lock.unlock() }
        if let pending = IosLocationKeepAliveManager.shared.consumePendingRefreshTick(),
           let owner = try? SystemSnapshotStore.currentOwner(),
           pending.ownerID == owner.ownerIdentifierString {
            // Each queued timer tick receives UUID().uuidString before it reaches this poll boundary.
            let tick: [String: Any] = [
                "id": pending.id,
                "action": "background_refresh",
                "ownerID": pending.ownerID,
                "epoch": pending.epoch,
                "createdAt": pending.createdAt,
                "expiresAt": pending.expiresAt,
                "requiresConfirmation": false,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: tick) {
                return String(data: data, encoding: .utf8)
            }
        }
        let effectiveEnabled = enabled
            || (configurationObject["enabled"] as? Bool ?? false)
            || ((try? SystemSnapshotStore.currentOwner()) != nil)
        guard effectiveEnabled, let owner = try? SystemSnapshotStore.currentOwner() else { return nil }
        let ownerID = owner.ownerIdentifierString
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        var resolvedAction = ZeehoWidgetCommandMailbox.consume(ownerID: ownerID, now: nowMs)
        if resolvedAction == nil, let queued = pendingDeepLinkCommand {
            pendingDeepLinkCommand = nil
            let validOwner = queued.ownerID.isEmpty || queued.ownerID == ownerID
            let fresh = nowMs >= queued.createdAt && (nowMs - queued.createdAt) <= ZeehoWidgetCommandMailbox.maxAgeMs
            if validOwner && fresh {
                resolvedAction = ZeehoWidgetCommandMailbox.Command(
                    id: queued.id,
                    action: queued.action,
                    ownerID: ownerID,
                    createdAt: queued.createdAt
                )
            }
        }
        guard let action = resolvedAction else { return nil }
        let value: [String: Any] = ["id": action.id, "action": action.action,
            "ownerID": action.ownerID, "createdAt": action.createdAt,
            "expiresAt": action.createdAt + ZeehoWidgetCommandMailbox.maxAgeMs, "requiresConfirmation": true]
        guard let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func handleOpenURL(_ url: URL) {
        // URLs never trigger direct execution; valid actions are validated and queued for explicit confirmation UI.
        guard url.scheme == "zeehocoui" else { return }
        if url.host == "open" {
            NotificationCenter.default.post(name: Notification.Name("ZeehoCouiWidgetConfirmationAvailable"), object: nil)
            return
        }
        guard url.host == "widget-confirm" else { return }

        let allowedActions: Set<String> = ["unlock", "lock", "horn", "seat", "loud"]
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = comps.queryItems,
           let action = items.first(where: { $0.name == "action" })?.value,
           allowedActions.contains(action) {
            let requestedOwner = items.first(where: { $0.name == "owner" })?.value ?? ""
            let activeOwnerID = (try? SystemSnapshotStore.currentOwner())?.ownerIdentifierString ?? ""
            let ownerMatches = requestedOwner.isEmpty || activeOwnerID.isEmpty || requestedOwner == activeOwnerID
            if ownerMatches {
                let targetOwner = !requestedOwner.isEmpty ? requestedOwner : activeOwnerID
                let posted = !targetOwner.isEmpty && ZeehoWidgetCommandMailbox.post(action, ownerID: targetOwner)
                if !posted {
                    lock.lock()
                    pendingDeepLinkCommand = ZeehoWidgetCommandMailbox.Command(
                        id: UUID().uuidString,
                        action: action,
                        ownerID: targetOwner,
                        createdAt: Int64(Date().timeIntervalSince1970 * 1000)
                    )
                    lock.unlock()
                }
            }
        }
        NotificationCenter.default.post(name: Notification.Name("ZeehoCouiWidgetConfirmationAvailable"), object: nil)
    }

    private func revoke() throws {
        guard SystemSnapshotStore.isAvailable() else {
            WidgetCenter.shared.reloadTimelines(ofKind: "ZeehoVehicleWidget")
            return
        }
        // Revoke the active owner first so in-flight extension requests cannot commit.
        // Cleanup must report IO/Keychain failures instead of claiming successful logout.
        if let owner = try SystemSnapshotStore.currentOwner() {
            try SystemSnapshotStore.clearAccount(expectedOwner: owner)
        }
        guard try SystemSnapshotStore.currentOwner() == nil else {
            throw SystemSnapshotError("shared_revocation_failed")
        }
        guard WidgetCredentialStore.clear() else { throw SystemSnapshotError("credential_revocation_failed") }
        SystemSnapshotStore.resetAll()
        WidgetFetchCache.clear()
        ZeehoWidgetCommandMailbox.clear()
        pendingDeepLinkCommand = nil
        WidgetCenter.shared.reloadTimelines(ofKind: "ZeehoVehicleWidget")
    }

    private func response(_ ok: Bool, _ code: String) -> String {
        var liveAuthorized = false
        if #available(iOS 16.1, *) {
            liveAuthorized = ActivityAuthorizationInfo().areActivitiesEnabled
        }
        let runtime: [String: Any] = [
            "liveActivityAuthorized": liveAuthorized,
            "liveActivityOutcome": CouiLiveActivityStatusStore.shared.latestOutcome,
            "keepAliveMode": IosLocationKeepAliveManager.shared.mode.rawValue,
            "keepAliveActive": IosLocationKeepAliveManager.shared.isActive,
            "keepAliveStatus": IosLocationKeepAliveManager.shared.runtimeStatus,
            "keepAliveError": IosLocationKeepAliveManager.shared.runtimeError,
            "locationAuth": IosLocationKeepAliveManager.shared.locationAuthString,
            "appGroupAvailable": SystemSnapshotStore.isAvailable(),
        ]
        var object: [String: Any] = [
            "ok": ok,
            "code": code,
            "configuration": configurationObject,
            "runtime": runtime,
        ]
        if SystemSnapshotStore.isAvailable(), let owner = try? SystemSnapshotStore.currentOwner() {
            var ownerObject: [String: Any] = ["accountVINHash": owner.accountVINHash, "scopeID": owner.scopeID]
            if let accountHash = owner.accountHash { ownerObject["accountHash"] = accountHash }
            object["owner"] = ownerObject
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"code\":\"encoding_failed\"}"
        }
        return text
    }

    private func queueActivity(_ snapshot: SystemSnapshot?, kind: ZeehoActivityKind?, ticket: UInt64) -> String {
        guard #available(iOS 16.1, *) else {
            CouiLiveActivityStatusStore.shared.record(CouiLiveActivityStatus(
                outcome: .unavailable, ownerID: snapshot?.owner.ownerIdentifierString,
                kind: kind?.rawValue, generation: ticket, activityID: nil, errorType: nil))
            return "snapshot_written_activity_unavailable"
        }
        Task { await CouiLiveActivities.shared.synchronize(snapshot, kind: kind, generation: ticket) }
        guard let kind else {
            CouiLiveActivityStatusStore.shared.record(CouiLiveActivityStatus(
                outcome: .disabled, ownerID: snapshot?.owner.ownerIdentifierString,
                kind: nil, generation: ticket, activityID: nil, errorType: nil))
            return "snapshot_written_activity_disabled"
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            CouiLiveActivityStatusStore.shared.record(CouiLiveActivityStatus(
                outcome: .disabled, ownerID: snapshot?.owner.ownerIdentifierString,
                kind: kind.rawValue, generation: ticket, activityID: nil, errorType: nil))
            return "snapshot_written_activity_disabled"
        }
        CouiLiveActivityStatusStore.shared.record(CouiLiveActivityStatus(
            outcome: .queued, ownerID: snapshot?.owner.ownerIdentifierString,
            kind: kind.rawValue, generation: ticket, activityID: nil, errorType: nil))
        // This is only a scheduling receipt. ActivityKit acceptance is recorded by the actor.
        return "snapshot_written_activity_queued"
    }
}

// MARK: - Background Location Keep-Alive (Off / Charging-Only / Always)

private enum IosKeepAliveMode: String {
    case off
    case charging
    case always
}

/// A timer tick is an opaque, owner-bound one-shot event. It never carries a location.
fileprivate struct IosKeepAliveTick {
    let id: String
    let ownerID: String
    let epoch: String
    let createdAt: Int64
    let expiresAt: Int64
}

/// Low-power CoreLocation background keep-alive for iOS.
/// Uses 3km coarse accuracy + CLLocationDistanceMax so GPS radio stays off while keeping
/// the process eligible to poll charging state, record battery ledger samples, and update
/// Live Activities & Widgets. Automatically stops when charging finishes in `.charging` mode.
fileprivate final class IosLocationKeepAliveManager: NSObject, CLLocationManagerDelegate {
    static let shared = IosLocationKeepAliveManager()

    private let modeKey = "zeehocoui.ios.keepalive.mode.v1"
    private let pendingKey = "zeehocoui.ios.keepalive.pending.v1"
    private let lock = NSRecursiveLock()
    private var manager: CLLocationManager?
    private var refreshTimer: DispatchSourceTimer?
    private var currentMode: IosKeepAliveMode
    private var lastCharging = false
    private var activeFlag = false
    private var pendingRefreshTicks: [IosKeepAliveTick] = []
    private let maxPendingRefreshTicks = 8
    private var refreshIntervalSeconds: Int?
    private var permissionUpgradeRequested = false
    private var runtimeStatusValue = "off"
    private var runtimeErrorValue = ""

    private override init() {
        let saved = UserDefaults.standard.string(forKey: modeKey) ?? IosKeepAliveMode.off.rawValue
        currentMode = IosKeepAliveMode(rawValue: saved) ?? .off
        super.init()
        lock.lock()
        restorePendingLocked()
        lock.unlock()
    }

    var mode: IosKeepAliveMode {
        lock.lock(); defer { lock.unlock() }
        return currentMode
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return activeFlag
    }

    var runtimeStatus: String {
        lock.lock(); defer { lock.unlock() }
        return runtimeStatusValue
    }

    var runtimeError: String {
        lock.lock(); defer { lock.unlock() }
        return runtimeErrorValue
    }

    var locationAuthString: String {
        let status: CLAuthorizationStatus
        if let mgr = manager {
            status = mgr.authorizationStatus
        } else {
            status = CLLocationManager().authorizationStatus
        }
        switch status {
        case .authorizedAlways: return "always"
        case .authorizedWhenInUse: return "whenInUse"
        case .denied, .restricted: return "denied"
        default: return "notDetermined"
        }
    }

    func setMode(_ newMode: IosKeepAliveMode, charging: Bool?, requestPermission: Bool) {
        lock.lock()
        currentMode = newMode
        if let charging { lastCharging = charging }
        if requestPermission { permissionUpgradeRequested = true }
        if newMode == .off {
            permissionUpgradeRequested = false
            pendingRefreshTicks.removeAll(keepingCapacity: true)
            persistPendingLocked()
            runtimeStatusValue = "off"
            runtimeErrorValue = ""
        }
        UserDefaults.standard.set(newMode.rawValue, forKey: modeKey)
        lock.unlock()
        if Thread.isMainThread {
            reconcileOnMain(requestPermission: requestPermission)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.reconcileOnMain(requestPermission: requestPermission)
            }
        }
    }

    func updateChargingState(_ charging: Bool) {
        lock.lock()
        let changed = lastCharging != charging
        lastCharging = charging
        let mode = currentMode
        lock.unlock()
        guard changed || (mode == .charging && charging != isActive) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.reconcileOnMain(requestPermission: false)
        }
    }

    private func persistPendingLocked() {
        let rows: [[String: Any]] = pendingRefreshTicks.map { tick in
            ["id": tick.id, "ownerID": tick.ownerID, "epoch": tick.epoch,
             "createdAt": tick.createdAt, "expiresAt": tick.expiresAt]
        }
        UserDefaults.standard.set(rows, forKey: pendingKey)
    }

    private func restorePendingLocked() {
        let rows = UserDefaults.standard.array(forKey: pendingKey) as? [[String: Any]] ?? []
        pendingRefreshTicks = rows.compactMap { row in
            guard let id = row["id"] as? String, let ownerID = row["ownerID"] as? String,
                  let epoch = row["epoch"] as? String,
                  let createdAt = (row["createdAt"] as? NSNumber)?.int64Value,
                  let expiresAt = (row["expiresAt"] as? NSNumber)?.int64Value else { return nil }
            return IosKeepAliveTick(id: id, ownerID: ownerID, epoch: epoch, createdAt: createdAt, expiresAt: expiresAt)
        }
        pendingRefreshTicks = Array(pendingRefreshTicks.suffix(maxPendingRefreshTicks))
    }

    private func enqueueRefreshTick() {
        lock.lock()
        let eligible = activeFlag
        lock.unlock()
        guard eligible, let owner = try? SystemSnapshotStore.currentOwner() else { return }
        let createdAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        let tick = IosKeepAliveTick(
            id: "keepalive-\(UUID().uuidString)",
            ownerID: owner.ownerIdentifierString,
            epoch: owner.scopeID,
            createdAt: createdAt,
            expiresAt: createdAt + 60_000
        )
        lock.lock()
        defer { lock.unlock() }
        guard activeFlag else { return }
        if pendingRefreshTicks.count >= maxPendingRefreshTicks {
            pendingRefreshTicks.removeFirst()
        }
        pendingRefreshTicks.append(tick)
        persistPendingLocked()
    }

    fileprivate func consumePendingRefreshTick() -> IosKeepAliveTick? {
        lock.lock(); defer { lock.unlock() }
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        while let first = pendingRefreshTicks.first, first.expiresAt <= now {
            pendingRefreshTicks.removeFirst()
        }
        guard !pendingRefreshTicks.isEmpty else {
            persistPendingLocked()
            return nil
        }
        let tick = pendingRefreshTicks.removeFirst()
        persistPendingLocked()
        return tick
    }

    private func ensureManagerOnMain() -> CLLocationManager {
        if let existing = manager { return existing }
        let mgr = CLLocationManager()
        mgr.delegate = self
        // Lowest-power location configuration: prevents suspension without draining GPS.
        mgr.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        mgr.distanceFilter = CLLocationDistanceMax
        mgr.pausesLocationUpdatesAutomatically = false
        if #available(iOS 11.0, *) {
            mgr.showsBackgroundLocationIndicator = false
        }
        manager = mgr
        return mgr
    }

    private func reconcileOnMain(requestPermission: Bool) {
        lock.lock()
        let mode = currentMode
        let charging = lastCharging
        lock.unlock()

        let shouldRun: Bool
        switch mode {
        case .off: shouldRun = false
        case .charging: shouldRun = charging
        case .always: shouldRun = true
        }

        if mode == .off {
            stopOnMain(status: "off")
            return
        }

        let mgr = ensureManagerOnMain()
        let status = mgr.authorizationStatus
        if requestPermission { permissionUpgradeRequested = true }
        let shouldRequestUpgrade: Bool = {
            lock.lock(); defer { lock.unlock() }
            return permissionUpgradeRequested
        }()
        if shouldRequestUpgrade {
            switch status {
            case .notDetermined:
                mgr.requestWhenInUseAuthorization()
            case .authorizedWhenInUse:
                mgr.requestAlwaysAuthorization()
            case .authorizedAlways, .denied, .restricted:
                break
            @unknown default:
                break
            }
        }

        guard shouldRun else {
            stopOnMain(status: "waiting_for_charge")
            return
        }

        // While-Using authorization cannot keep the app eligible in the background.
        guard status == .authorizedAlways else {
            stopOnMain(status: "permission_required")
            return
        }

        startOnMain(mgr: mgr, intervalSeconds: charging ? 60 : 90)
    }

    private func startOnMain(mgr: CLLocationManager, intervalSeconds: Int) {
        let hasBgLocMode = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true
        guard hasBgLocMode else {
            stopOnMain(status: "system_error")
            return
        }
        mgr.allowsBackgroundLocationUpdates = true
        mgr.pausesLocationUpdatesAutomatically = false
        lock.lock()
        let alreadyActive = activeFlag
        let timerNeedsRestart = !alreadyActive || refreshIntervalSeconds != intervalSeconds || refreshTimer == nil
        if !timerNeedsRestart {
            lock.unlock()
            return
        }
        activeFlag = true
        runtimeStatusValue = "running"
        runtimeErrorValue = ""
        refreshTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(intervalSeconds), repeating: .seconds(intervalSeconds))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.enqueueRefreshTick()
        }
        refreshTimer = timer
        refreshIntervalSeconds = intervalSeconds
        lock.unlock()
        if !alreadyActive { mgr.startUpdatingLocation() }
        timer.resume()
    }

    private func stopOnMain(status: String? = nil) {
        manager?.stopUpdatingLocation()
        lock.lock()
        activeFlag = false
        pendingRefreshTicks.removeAll(keepingCapacity: true)
        persistPendingLocked()
        refreshTimer?.cancel()
        refreshTimer = nil
        refreshIntervalSeconds = nil
        if let status {
            runtimeStatusValue = status
            if status != "system_error" { runtimeErrorValue = "" }
        }
        lock.unlock()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        lock.lock()
        let shouldUpgrade = permissionUpgradeRequested
        let mode = currentMode
        if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
            permissionUpgradeRequested = false
        }
        lock.unlock()
        if mode != .off && shouldUpgrade && manager.authorizationStatus == .authorizedWhenInUse {
            manager.requestAlwaysAuthorization()
        }
        reconcileOnMain(requestPermission: false)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Location callback keeps the background runtime alive; coordinates are intentionally discarded.
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        manager.stopUpdatingLocation()
        lock.lock()
        activeFlag = false
        pendingRefreshTicks.removeAll(keepingCapacity: true)
        refreshTimer?.cancel()
        refreshTimer = nil
        runtimeStatusValue = "system_error"
        runtimeErrorValue = String(describing: type(of: error))
        lock.unlock()
    }
}

// MARK: - Live Activities

private enum CouiLiveActivityOutcome: String, Sendable {
    case idle
    case queued
    case unavailable
    case disabled
    case requiresForeground = "requires_foreground"
    case sourceStale = "source_stale"
    case requestFailed = "request_failed"
    case started
    case updated
    case ended
}

private struct CouiLiveActivityStatus: Sendable {
    let outcome: CouiLiveActivityOutcome
    let ownerID: String?
    let kind: String?
    let generation: UInt64
    let activityID: String?
    let errorType: String?
}

private final class CouiLiveActivityStatusStore: @unchecked Sendable {
    static let shared = CouiLiveActivityStatusStore()
    private let lock = NSLock()
    private var latest: CouiLiveActivityStatus?

    var latestOutcome: String {
        lock.lock(); defer { lock.unlock() }
        return latest?.outcome.rawValue ?? CouiLiveActivityOutcome.idle.rawValue
    }

    func record(_ status: CouiLiveActivityStatus) {
        lock.lock()
        latest = status
        lock.unlock()
    }
}

@available(iOS 16.1, *)
private actor CouiLiveActivities {
    static let shared = CouiLiveActivities()
    private var generation: UInt64 = 0
    private var currentOwner: SystemSnapshotOwner?
    private let gate = SystemActivityOperationGate.shared
    private var syncing = false
    private var pending: (snapshot: SystemSnapshot?, kind: ZeehoActivityKind?, ticket: UInt64)?
    /// 本地强引用缓存刚创建成功的实时活动，防止 ActivityKit 跨进程列表短暂滞后导致并发重复创建 2~5 个副本。
    private var trackedActivities: [String: Activity<ZeehoActivityAttributes>] = [:]

    private func record(_ outcome: CouiLiveActivityOutcome, owner: SystemSnapshotOwner?,
                        kind: ZeehoActivityKind?, ticket: UInt64, activityID: String? = nil,
                        errorType: String? = nil) {
        CouiLiveActivityStatusStore.shared.record(CouiLiveActivityStatus(
            outcome: outcome, ownerID: owner?.ownerIdentifierString, kind: kind?.rawValue,
            generation: ticket, activityID: activityID, errorType: errorType))
    }

    func synchronize(_ snapshot: SystemSnapshot?, kind: ZeehoActivityKind?, generation ticket: UInt64) async {
        guard ticket >= generation else { return }
        generation = ticket
        currentOwner = snapshot?.owner
        pending = (snapshot, kind, ticket)
        // 严格串行化，彻底消除 Swift actor 在 await 挂起点重入造成的并发多次 Activity.request 竞态
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        while let next = pending {
            pending = nil
            await runSynchronize(next.snapshot, kind: next.kind, ticket: next.ticket)
        }
    }

    private func runSynchronize(_ snapshot: SystemSnapshot?, kind: ZeehoActivityKind?, ticket: UInt64) async {
        var allById = trackedActivities
        for activity in Activity<ZeehoActivityAttributes>.activities {
            allById[activity.id] = activity
        }
        // 清理系统已终止的陈旧引用
        for (id, activity) in allById where activity.activityState == .ended || activity.activityState == .dismissed {
            trackedActivities.removeValue(forKey: id)
            allById.removeValue(forKey: id)
        }

        // 全局强制只保留最多 1 个匹配当前车辆与类型的活跃实时活动，其余多余/过期(.stale)/重复副本一律立即结束
        var keptID: String? = nil
        if let snapshot = snapshot, let kind = kind {
            if let existing = allById.values.first(where: {
                $0.attributes.owner == snapshot.owner && $0.attributes.kind == kind && $0.activityState == .active
            }) {
                keptID = existing.id
            }
        }

        for activity in allById.values {
            await gate.acquire(activity.id)
            if activity.id != keptID {
                if #available(iOS 16.2, *) { await activity.end(nil, dismissalPolicy: .immediate) }
                else { await activity.end(dismissalPolicy: .immediate) }
                trackedActivities.removeValue(forKey: activity.id)
                record(.ended, owner: activity.attributes.owner, kind: activity.attributes.kind,
                       ticket: ticket, activityID: activity.id)
            } else if let snapshot = snapshot, let kind = kind {
                let previous: ZeehoActivityAttributes.ContentState
                if #available(iOS 16.2, *) { previous = activity.content.state }
                else { previous = activity.contentState }
                let next = SystemActivityPolicy.presentation(snapshot, previous: previous.snapshot, kind: kind)
                let settings = (try? SystemSnapshotStore.widgetSettings(expectedOwner: snapshot.owner))
                let isChargingKind = kind == .charging
                let visibleStats = isChargingKind
                    ? (settings?.chargingStats.isEmpty == false ? settings?.chargingStats : [.voltage, .current, .power, .soc, .range, .total])
                    : (settings?.stats.isEmpty == false ? settings?.stats : [.soc, .range])
                let state = ZeehoActivityAttributes.ContentState(snapshot: next,
                    chargeStartedAt: SystemActivityPolicy.chargeStartedAt(kind: kind, snapshot: next, previous: previous.chargeStartedAt),
                    compactLeading: settings?.compactLeading,
                    compactTrailing: settings?.compactTrailing,
                    stats: visibleStats)
                if #available(iOS 16.2, *) {
                    await activity.update(ActivityContent(state: state, staleDate: SystemActivityPolicy.staleDate(next, kind: kind)))
                } else { await activity.update(using: state) }
                trackedActivities[activity.id] = activity
                record(.updated, owner: snapshot.owner, kind: kind, ticket: ticket, activityID: activity.id)
            }
            await gate.release(activity.id)
        }

        guard ticket == generation, keptID == nil, let snapshot = snapshot, let kind = kind,
              currentOwner == snapshot.owner else { return }
        guard !snapshot.isStale() else {
            record(.sourceStale, owner: snapshot.owner, kind: kind, ticket: ticket)
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            record(.disabled, owner: snapshot.owner, kind: kind, ticket: ticket)
            return
        }
        // 二次兜底复查：若系统列表刚刚同步出匹配的活跃活动，绝不重复创建
        if Activity<ZeehoActivityAttributes>.activities.contains(where: {
            $0.attributes.owner == snapshot.owner && $0.attributes.kind == kind && $0.activityState == .active
        }) { return }
        // Never fabricate a live activity from unknown inputs; align freshness window with snapshot TTL (900s).
        guard let source = SystemActivityPolicy.latestSourceAt(snapshot, kind: kind),
              SystemSnapshotFreshness.isFresh(source, maxAgeSeconds: kind == .ride || kind == .gauge ? 10 : 900) else {
            record(.sourceStale, owner: snapshot.owner, kind: kind, ticket: ticket)
            return
        }
        if kind == .charging && snapshot.vehicle?.visibleCharging() != true {
            record(.sourceStale, owner: snapshot.owner, kind: kind, ticket: ticket)
            return
        }
        if kind == .ride && snapshot.ride?.state == .ended {
            record(.sourceStale, owner: snapshot.owner, kind: kind, ticket: ticket)
            return
        }
        let foreground = await MainActor.run { UIApplication.shared.applicationState == .active }
        guard foreground, generation == ticket else {
            record(.requiresForeground, owner: snapshot.owner, kind: kind, ticket: ticket)
            return
        }
        let state = ZeehoActivityAttributes.ContentState(snapshot: snapshot,
            chargeStartedAt: SystemActivityPolicy.chargeStartedAt(kind: kind, snapshot: snapshot, previous: nil))
        let attributes = ZeehoActivityAttributes(owner: snapshot.owner, kind: kind)
        do {
            let activity: Activity<ZeehoActivityAttributes>
            if #available(iOS 16.2, *) {
                activity = try Activity.request(attributes: attributes,
                    content: ActivityContent(state: state, staleDate: SystemActivityPolicy.staleDate(snapshot, kind: kind)), pushType: nil)
            } else {
                activity = try Activity.request(attributes: attributes, contentState: state, pushType: nil)
            }
            trackedActivities[activity.id] = activity
            record(.started, owner: snapshot.owner, kind: kind, ticket: ticket, activityID: activity.id)
        } catch {
            // Keep the real failure observable without exposing ActivityKit error payloads.
            record(.requestFailed, owner: snapshot.owner, kind: kind, ticket: ticket,
                   errorType: String(describing: type(of: error)))
        }
    }
}
