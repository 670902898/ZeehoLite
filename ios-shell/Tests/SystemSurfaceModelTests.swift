import Foundation
import XCTest
import ZeehoSystemShared

/// Synthetic inputs only: no App Group IO, Keychain access, networking or real identity.
final class SystemSurfaceModelTests: XCTestCase {
    private let timestamp: Int64 = 1_800_000_000_000
    private var now: Date { Date(timeIntervalSince1970: Double(timestamp) / 1000) }
    private var owner: SystemSnapshotOwner {
        SystemSnapshotOwner(scopeID: "synthetic_epoch_1", accountVINHash: String(repeating: "a", count: 64),
                            accountHash: String(repeating: "b", count: 64))
    }
    private func decode(vehicle: [String: Any], lifetime: Int64 = 180_000) throws -> SystemSnapshot {
        let object: [String: Any] = ["version": 1, "owner": ["scopeID": owner.scopeID,
            "accountVINHash": owner.accountVINHash, "accountHash": owner.accountHash!],
            "capturedAt": timestamp, "expiresAt": timestamp + lifetime, "vehicle": vehicle]
        return try JSONDecoder().decode(SystemSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }
    func testUnknownIsNotZeroOrFalse() throws {
        let value = try decode(vehicle: ["updatedAt": timestamp])
        _ = try value.validated(expectedOwner: owner, now: now)
        XCTAssertNil(value.vehicle?.visibleSOCPercent(at: now))
        XCTAssertNil(value.vehicle?.visibleCharging(at: now))
    }
    func testOwnerEpochAndAccountIsolation() throws {
        let value = try decode(vehicle: ["updatedAt": timestamp])
        let anotherEpoch = SystemSnapshotOwner(scopeID: "synthetic_epoch_2", accountVINHash: owner.accountVINHash,
                                               accountHash: owner.accountHash)
        XCTAssertThrowsError(try value.validated(expectedOwner: anotherEpoch, now: now)) {
            XCTAssertEqual(($0 as? SystemSnapshotError)?.code, "snapshot_owner_mismatch")
        }
        let anotherAccount = SystemSnapshotOwner(scopeID: owner.scopeID, accountVINHash: owner.accountVINHash,
                                                 accountHash: String(repeating: "c", count: 64))
        XCTAssertFalse(owner.sharesAccount(with: anotherAccount))
    }
    func testTTLAndFutureSourcesRejected() throws {
        let overlong = try decode(vehicle: ["updatedAt": timestamp], lifetime: SystemSnapshot.maxLifetimeMs + 1)
        XCTAssertThrowsError(try overlong.validated(expectedOwner: owner, now: now))
        let futureSource = try decode(vehicle: ["updatedAt": timestamp, "socPercent": 50,
                                               "socUpdatedAt": timestamp + 1])
        XCTAssertThrowsError(try futureSource.validated(expectedOwner: owner, now: now))
    }
    func testWrapperTimestampCannotRefreshCoreMeasurement() throws {
        let value = try decode(vehicle: ["updatedAt": timestamp, "socPercent": 50,
            "socUpdatedAt": timestamp - 181_000, "statsUpdatedAt": timestamp])
        _ = try value.validated(expectedOwner: owner, now: now)
        XCTAssertNil(value.vehicle?.visibleSOCPercent(at: now))
        XCTAssertEqual(SystemActivityPolicy.widgetSourceAt(value, at: now), timestamp - 181_000)
    }
    func testSettingsRejectDuplicatesAndKeepHiddenSlots() throws {
        let good = SystemWidgetSettings(accountHash: owner.accountHash!, stats: [.voltage, .range], statsHidden: true)
        XCTAssertEqual(try good.validated().stats, [.voltage, .range])
        XCTAssertTrue(try good.validated().statsHidden)
        let duplicate = SystemWidgetSettings(accountHash: owner.accountHash!, stats: [.soc, .soc])
        XCTAssertThrowsError(try duplicate.validated())
    }
    func testSettingsCodableRoundTripPreservesEveryField() throws {
        let value = SystemWidgetSettings(accountHash: owner.accountHash!, vehicleID: owner.ownerIdentifierString,
            showName: false, showTime: false, darkMode: 1, stats: [.voltage, .range],
            mediumStats: [.integral, .unread], statsHidden: true,
            chargingStats: [.current, .power], mediumChargingStats: [.soc, .range])
        let data = try JSONEncoder().encode(value.validated())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["accountHash", "vehicleID", "showName", "showTime",
                                             "darkMode", "stats", "mediumStats", "statsHidden",
                                             "chargingStats", "mediumChargingStats",
                                             "compactLeading", "compactTrailing"]))
        let restored = try JSONDecoder().decode(SystemWidgetSettings.self, from: data).validated()
        XCTAssertEqual(restored, value)
        XCTAssertTrue(restored.statsHidden)
        var legacy = object
        legacy.removeValue(forKey: "statsHidden")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let compatible = try JSONDecoder().decode(SystemWidgetSettings.self, from: legacyData).validated()
        XCTAssertFalse(compatible.statsHidden)
        XCTAssertEqual(compatible.stats, value.stats)
        XCTAssertEqual(compatible.chargingStats, [])
        XCTAssertEqual(restored.chargingStats, [.current, .power])
        XCTAssertEqual(restored.mediumStats, [.integral, .unread])
        XCTAssertEqual(restored.mediumChargingStats, [.soc, .range])
    }
    func testLegacySharedStatsListFillsTheMediumSlots() throws {
        // 旧版本只有一份共用列表：大号原样保留，中号按当年的展示口径取前两格。
        let legacy: [String: Any] = ["accountHash": owner.accountHash!,
                                     "stats": ["soc", "range", "voltage"],
                                     "chargingStats": ["current", "power", "soc"]]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        let decoded = try JSONDecoder().decode(SystemWidgetSettings.self, from: data).validated()
        XCTAssertEqual(decoded.stats, [.soc, .range, .voltage])
        XCTAssertEqual(decoded.mediumStats, [.soc, .range])
        XCTAssertEqual(decoded.mediumChargingStats, [.current, .power])
    }
    func testCredentialTimeAndMaterialIsolation() {
        let value = WidgetCredential(ownerID: owner.ownerIdentifierString, vin: "SYNTHETIC_ONLY",
            token: "synthetic-token", appID: "synthetic-app", appSecret: "synthetic-secret", updatedAt: timestamp)
        XCTAssertTrue(value.isUsable(at: now))
        XCTAssertFalse(value.isUsable(at: now.addingTimeInterval(30 * 24 * 3600)))
        var rotated = value; rotated.token = "synthetic-rotated-token"
        XCTAssertFalse(value.matchesMaterial(rotated))
    }
    func testIsolatedGroupNeverProbesLegacyContainer() {
        var probed: [String] = []
        let identifier = AppGroup.current(containerProbe: { candidate in
            probed.append(candidate)
            XCTAssertFalse(candidate.hasPrefix("group.io.github.lswlc33.dashboard"), "must never probe legacy dashboard group")
            return nil
        })
        XCTAssertEqual(identifier, "group.io.github.lswlc33.zeehocoui.ios")
        XCTAssertTrue(probed.contains("group.io.github.lswlc33.zeehocoui.ios"))
    }
}
