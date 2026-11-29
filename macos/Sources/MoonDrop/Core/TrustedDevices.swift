import Foundation

/// 信任的设备：被信任的一方发文件过来不再逐次确认，直接接收。
struct TrustedDevice: Identifiable, Hashable {
    let key: String
    let name: String

    var id: String { key }
}

/// 信任名单的存储。
///
/// 键优先用对方自报的设备 ID（begin 请求里的 fromid），旧版本不发 ID 时退回按设备名记，
/// 这样对端没升级也能先按名字信任；名字改了会失去信任，方向是安全的。
final class TrustedDeviceStore {

    static let shared = TrustedDeviceStore()

    private static let storageKey = "com.macdrop.trustedDevices"

    private let defaults = UserDefaults.standard

    static func key(deviceID: String?, senderName: String) -> String {
        let trimmedID = (deviceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty { return "id:\(trimmedID)" }
        return "name:" + senderName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 按名字排序，菜单里更好找
    var all: [TrustedDevice] {
        guard let stored = defaults.array(forKey: Self.storageKey) as? [[String: String]] else {
            return []
        }
        let items = stored.compactMap { entry -> TrustedDevice? in
            guard let key = entry["key"], !key.isEmpty else { return nil }
            return TrustedDevice(key: key, name: entry["name"] ?? key)
        }
        return items.sorted { $0.name.localizedLowercase < $1.name.localizedLowercase }
    }

    func isTrusted(deviceID: String?, senderName: String) -> Bool {
        let key = Self.key(deviceID: deviceID, senderName: senderName)
        return all.contains { $0.key == key }
    }

    func trust(deviceID: String?, senderName: String) {
        let key = Self.key(deviceID: deviceID, senderName: senderName)
        let trimmed = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = all.filter { $0.key != key }
        items.append(TrustedDevice(key: key, name: trimmed.isEmpty ? "局域网设备" : trimmed))
        save(items)
    }

    func revoke(key: String) {
        save(all.filter { $0.key != key })
    }

    private func save(_ items: [TrustedDevice]) {
        defaults.set(items.map { ["key": $0.key, "name": $0.name] }, forKey: Self.storageKey)
    }
}
