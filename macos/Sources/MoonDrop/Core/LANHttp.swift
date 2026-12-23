import Foundation

/// 局域网直连专用的 URLSession：绝不使用系统 HTTP / HTTPS / SOCKS 代理。
///
/// 背景（实测踩过）：macOS 系统代理（如 Clash 127.0.0.1:7890）的绕过名单通常只有
/// 127.*、10.*、192.168.* 和 *.local，不含 IPv6 字面量（fd7e:… / fe80:…）。
/// 用 URLSession.shared 发送时，IPv4 直连超时后轮到 IPv6 备选取址，请求会被发给本地代理，
/// 代理回 HTTP 502，既打断了真实直连又污染了错误码。局域网互传本来也不该经过任何代理。
enum LANHttp {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        // 空字典显式关闭全部代理（已实测：同地址默认 session 得 502，空字典 session 直连目标）
        config.connectionProxyDictionary = [:]
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()
}
