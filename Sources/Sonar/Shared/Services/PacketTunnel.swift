import Foundation

@MainActor
final class PacketTunnel {
    private var lease: URL?
    private let helperPath = "/Library/PrivilegedHelperTools/com.g3ntrix.sonar-tun"
    private let bridgePath = "/Library/PrivilegedHelperTools/com.g3ntrix.sonar-tun2socks"

    static func uplink() async -> String? {
        let result = await Shell.run("/sbin/route", ["-n", "get", "default"], timeout: 5)
        for line in result.out.components(separatedBy: .newlines) {
            let fields = line.split { $0.isWhitespace }
            if fields.count == 2, fields[0] == "interface:" { return String(fields[1]) }
        }
        return nil
    }

    static func dnsServers(on interface: String) async -> [String] {
        let result = await Shell.run("/usr/sbin/scutil", ["--dns"], timeout: 5)
        return uplinkResolvers(result.out, interface: interface)
    }

    static func uplinkResolvers(_ output: String, interface: String) -> [String] {
        var addresses = Set<String>()
        for block in output.components(separatedBy: "resolver #").dropFirst() {
            let lines = block.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard lines.contains(where: { $0.hasPrefix("if_index") && $0.hasSuffix("(\(interface))") }) else { continue }
            for line in lines where line.hasPrefix("nameserver[") {
                if let address = line.split(separator: " ").last, IPv4.isValid(String(address)) {
                    addresses.insert(String(address))
                }
            }
        }
        return addresses.sorted()
    }

    func start(port: Int, server: String, bypassIPs: [String]) async throws {
        guard let helper = Bundle.main.url(forResource: "sonar-tun", withExtension: nil),
              let bridge = Bundle.main.url(forResource: "tun2socks", withExtension: nil) else {
            throw failure("The system-wide tunnel helper is missing from this build.")
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sonar-tun-\(getpid())-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        lease = directory
        do {
            try await installHelperIfNeeded(helper: helper, bridge: bridge)
        } catch {
            if lease == directory { stop() }
            throw error
        }
        guard lease == directory else { throw CancellationError() }
        let arguments = ["-n", helperPath, "start", String(port), directory.path, String(getpid()), server] + bypassIPs.filter { $0 != server }
        let result = await Shell.run("/usr/bin/sudo", arguments, timeout: 15)
        guard result.status == 0, lease == directory else {
            if lease == directory { stop() }
            throw failure(result.err.isEmpty ? "Could not start the system-wide tunnel." : result.err)
        }
    }

    private func installHelperIfNeeded(helper: URL, bridge: URL) async throws {
        let probe = await Shell.run("/usr/bin/sudo", ["-n", helperPath, "version"], timeout: 5)
        if probe.status == 0, probe.out.trimmingCharacters(in: .whitespacesAndNewlines) == "3" { return }

        let user = NSUserName()
        guard user.range(of: #"^[a-zA-Z_][a-zA-Z0-9_.-]*$"#, options: .regularExpression) != nil else {
            throw failure("Could not authorize the tunnel helper for this macOS account.")
        }
        let rule = "\(user) ALL=(root) NOPASSWD: \(helperPath) version, \(helperPath) start *\n"
        let encodedRule = Data(rule.utf8).base64EncodedString()
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        let script = """
        set -eu
        PATH=/usr/bin:/bin:/usr/sbin:/sbin
        umask 077
        stage=$(mktemp -d /private/var/run/sonar-install.XXXXXX)
        trap 'rm -rf "$stage"' EXIT
        install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools /etc/sudoers.d
        install -o root -g wheel -m 755 \(quote(helper.path)) "$stage/helper"
        install -o root -g wheel -m 755 \(quote(bridge.path)) "$stage/bridge"
        printf %s \(quote(encodedRule)) | base64 -D > "$stage/rule"
        chown root:wheel "$stage/rule"
        chmod 440 "$stage/rule"
        /usr/sbin/visudo -cf "$stage/rule" >/dev/null
        mv -f "$stage/bridge" \(quote(bridgePath))
        mv -f "$stage/helper" \(quote(helperPath))
        mv -f "$stage/rule" /etc/sudoers.d/sonar-packet-tunnel
        """
        let command = "/bin/bash -c " + quote(script)
        let appleScript = """
        on run argv
            do shell script (item 1 of argv) with administrator privileges
        end run
        """
        let result = await Shell.run("/usr/bin/osascript", ["-e", appleScript, command], timeout: 120)
        guard result.status == 0 else {
            throw failure(result.err.isEmpty ? "Could not install the tunnel helper." : result.err)
        }
    }

    func stop() {
        if let lease { try? FileManager.default.removeItem(at: lease) }
        lease = nil
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "Sonar.PacketTunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
