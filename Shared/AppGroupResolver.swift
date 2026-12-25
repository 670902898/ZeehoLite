import Foundation

/// App Group 动态解析器（兼容 TrollStore / AltStore / SideStore / 全能签 / 自签）
///
/// 未签名 IPA 被第三方重签工具签名后，实际生效的 App Group 可能不是构建模板里的默认值。
/// 按可靠性逐层探测并选中首个 `containerURL` 可用的组：
/// 1. Info.plist 的 `ZeehoLiteAppGroupID`（重签者显式覆盖）
/// 2. Info.plist 的 `ALTAppGroups`（AltStore / SideStore 自动回写）
/// 3. `embedded.mobileprovision` 内嵌 plist 的 `com.apple.security.application-groups`
///    （若当前是 appex 且未自带描述文件，会顺带尝试宿主 App 的描述文件）
/// 4. 构建默认组 `group.com.zeeholite.app`
public enum AppGroupResolver {
    public static let defaultIdentifier = "group.com.zeeholite.app"

    public struct Resolution: Sendable {
        public let identifier: String
        public let source: String
        public let containerAvailable: Bool
    }

    public static func current(bundle: Bundle = .main) -> String {
        resolve(bundle: bundle).identifier
    }

    public static func containerURL(bundle: Bundle = .main) -> URL? {
        let groupID = current(bundle: bundle)
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    public static func resolve(
        bundle: Bundle = .main,
        probe: (String) -> URL? = { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    ) -> Resolution {
        var firstValid: (String, String)?
        var seen = Set<String>()

        func check(_ candidates: [String], source: String) -> Resolution? {
            for group in candidates where isValidGroupID(group) && seen.insert(group).inserted {
                if firstValid == nil { firstValid = (group, source) }
                if probe(group) != nil {
                    return Resolution(identifier: group, source: source, containerAvailable: true)
                }
            }
            return nil
        }

        let info = bundle.infoDictionary ?? [:]
        if let explicit = info["ZeehoLiteAppGroupID"] as? String,
           let found = check([explicit], source: "info_override") {
            return found
        }
        if let altList = info["ALTAppGroups"] as? [String],
           let found = check(altList, source: "altstore_plist") {
            return found
        }
        if let altSingle = info["ALTAppGroups"] as? String,
           let found = check([altSingle], source: "altstore_plist") {
            return found
        }
        for url in profileCandidates(bundle: bundle) {
            if let groups = provisionedGroups(at: url),
               let found = check(groups, source: "mobileprovision") {
                return found
            }
        }
        if let found = check([defaultIdentifier], source: "template_default") {
            return found
        }
        if let fallback = firstValid {
            return Resolution(identifier: fallback.0, source: fallback.1, containerAvailable: false)
        }
        return Resolution(identifier: defaultIdentifier, source: "template_default", containerAvailable: false)
    }

    private static func provisionedGroups(at url: URL) -> [String]? {
        guard let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                from: data.subdata(in: start.lowerBound..<end.upperBound),
                options: [],
                format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return entitlements["com.apple.security.application-groups"] as? [String]
    }

    private static func profileCandidates(bundle: Bundle) -> [URL] {
        var urls: [URL] = []
        if let own = bundle.path(forResource: "embedded", ofType: "mobileprovision") {
            urls.append(URL(fileURLWithPath: own))
        }
        // appex 位于 Host.app/PlugIns/Ext.appex，向上两级即 Host.app
        let hostApp = bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let hostProfile = hostApp.appendingPathComponent("embedded.mobileprovision")
        if hostProfile.path != urls.first?.path, FileManager.default.fileExists(atPath: hostProfile.path) {
            urls.append(hostProfile)
        }
        return urls
    }

    public static func isValidGroupID(_ value: String) -> Bool {
        guard value.hasPrefix("group."), value.utf8.count <= 256,
              value.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            return false
        }
        let body = String(value.dropFirst("group.".count))
        return body.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { byte in
                (byte >= 0x41 && byte <= 0x5A)
                    || (byte >= 0x61 && byte <= 0x7A)
                    || (byte >= 0x30 && byte <= 0x39)
                    || byte == 0x2D
            }
        }
    }
}
