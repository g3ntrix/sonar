import Foundation

/// Builds the Xray JSON with the tested outbound shape.
enum XrayConfig {
    struct LAN {
        var user: String
        var password: String
    }

    static func build(secrets: ProfileSecrets, settings s: TunnelSettings, lan: LAN?, bypass: BypassSettings = .init(), directInterface: String? = nil, logLevel: String = "warning") -> [String: Any] {
        let sniff: [String: Any] = ["enabled": true, "destOverride": ["http", "tls", "quic"]]
        var tunnelSniff = sniff
        if directInterface != nil { tunnelSniff["routeOnly"] = true }
        var inbounds: [[String: Any]] = [
            ["tag": "socks", "port": s.socksPort, "listen": "127.0.0.1", "protocol": "socks",
             "settings": ["udp": true], "sniffing": tunnelSniff],
            ["tag": "socks2", "port": s.socks2Port, "listen": "127.0.0.1", "protocol": "socks",
             "settings": ["udp": true], "sniffing": sniff],
            ["tag": "http", "port": s.httpPort, "listen": "127.0.0.1", "protocol": "http", "sniffing": sniff],
        ]
        if let lan {
            inbounds.append([
                "tag": "lan", "port": s.lanPort, "listen": "0.0.0.0", "protocol": "socks",
                "settings": ["auth": "password", "accounts": [["user": lan.user, "pass": lan.password]], "udp": true], "sniffing": sniff,
            ])
        }
        let outbound: [String: Any] = [
            "tag": "proxy",
            "protocol": "hysteria",
            "settings": ["version": 2, "address": "127.0.0.1", "port": s.relayLocalPort],
            "streamSettings": [
                "network": "hysteria",
                "hysteriaSettings": ["version": 2, "auth": secrets.hysteriaPassword],
                "security": "tls",
                "tlsSettings": ["serverName": s.sni, "pinnedPeerCertSha256": secrets.certPin, "alpn": ["h3"]],
                "finalmask": [
                    "udp": [["type": "salamander", "settings": ["password": secrets.obfsPassword]]],
                    "quicParams": ["congestion": "brutal", "brutalUp": "\(s.brutalUpMbps)mbps", "brutalDown": "\(s.brutalDownMbps)mbps"],
                ],
            ],
        ]
        var result: [String: Any] = ["log": ["loglevel": logLevel], "inbounds": inbounds, "outbounds": [outbound]]
        var domains = BypassSettings.entries(bypass.domains).map { $0.contains(":") ? $0 : "domain:" + $0 }
        var ips = BypassSettings.entries(bypass.ips)
        if bypass.iran {
            domains += ["domain:ir", "geosite:category-ir"]
        }
        if bypass.local {
            domains += ["domain:local", "domain:localhost", "domain:home.arpa", "regexp:^[^.]+$"]
            ips += ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "127.0.0.0/8", "fc00::/7", "fe80::/10", "::1"]
        }
        var rules: [[String: Any]] = []
        if !domains.isEmpty { rules.append(["type": "field", "domain": domains, "outboundTag": "direct"]) }
        if !ips.isEmpty { rules.append(["type": "field", "ip": ips, "outboundTag": "direct"]) }
        if !rules.isEmpty {
            var direct: [String: Any] = ["tag": "direct", "protocol": "freedom"]
            if let interface = directInterface {
                direct["streamSettings"] = ["sockopt": ["interface": interface]]
            }
            result["outbounds"] = [outbound, direct]
            result["routing"] = ["domainStrategy": "IPIfNonMatch", "rules": rules]
        }
        return result
    }

    static func data(_ config: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
    }

    /// Writes the config to a private (0600) temp file. The caller deletes it on stop.
    static func writeTemp(_ config: [String: Any]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonar-\(UUID().uuidString.prefix(8)).json")
        let d = try data(config)
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let h = try FileHandle(forWritingTo: url)
        try h.write(contentsOf: d)
        try h.close()
        return url
    }
}
