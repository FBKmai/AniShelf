import Foundation

extension URLSessionConfiguration {
    /// Override ordinary system web/SOCKS proxies only for this session. A device VPN
    /// still owns its routes; do not change system settings or fall back to a proxy.
    func preferDirectConnection() {
        connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
    }
}
