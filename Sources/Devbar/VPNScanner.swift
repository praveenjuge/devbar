import AppKit

/// One VPN connection that is currently up.
struct ConnectedVPN: Sendable, Equatable {
    /// Service ID from `scutil --nc list`.
    var id: String
    var name: String
    /// The VPN app's name ("Tailscale") or the protocol ("L2TP"), if known.
    var kind: String?
}

/// Lists connected VPNs: a GUI for `scutil --nc list | grep Connected`.
/// That list covers VPN apps (Tailscale, WireGuard, and others built on
/// Network Extension) and macOS's L2TP and Cisco IPSec VPNs.
enum VPNScanner {
    /// Runs `scutil` off the main thread.
    static func scan() async -> [ConnectedVPN] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: scanBlocking())
            }
        }
    }

    static func scanBlocking() -> [ConnectedVPN] {
        guard let (status, output) = scutil(["--nc", "list"]), status == 0 else { return [] }
        return parse(output).map { vpn in
            // App VPNs name their app by bundle ID; show the app's name.
            var vpn = vpn
            if let bundleID = vpn.kind, bundleID.contains("."),
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                vpn.kind = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
            }
            return vpn
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Connected services from lines such as
    /// `* (Connected)      8F2A…61C7 VPN (io.tailscale.ipn.macsys) "Tailscale"   [VPN:io.tailscale.ipn.macsys]`
    /// or `* (Connected)      940C…149F PPP --> L2TP       "Office" [PPP:L2TP]`.
    /// `kind` is the bracket's subtype (a bundle ID or protocol), else its type.
    static func parse(_ output: String) -> [ConnectedVPN] {
        output.split(separator: "\n").compactMap { line in
            guard let open = line.firstIndex(of: "("),
                  let close = line[open...].firstIndex(of: ")"),
                  line[line.index(after: open)..<close] == "Connected",
                  let id = line[line.index(after: close)...].split(separator: " ").first,
                  let firstQuote = line.firstIndex(of: "\""),
                  let lastQuote = line.lastIndex(of: "\""), lastQuote > firstQuote else { return nil }
            let name = String(line[line.index(after: firstQuote)..<lastQuote])
            var kind: String?
            if let bracket = line[lastQuote...].firstIndex(of: "["),
               let end = line[bracket...].firstIndex(of: "]") {
                let type = line[line.index(after: bracket)..<end]
                kind = type.split(separator: ":", maxSplits: 1).last.map(String.init)
            }
            return ConnectedVPN(id: String(id), name: name, kind: kind?.isEmpty == false ? kind : nil)
        }
    }

    /// Asks macOS to disconnect the VPN, like its Disconnect button. Returns
    /// false if `scutil` failed, such as when the VPN is already gone.
    static func disconnect(_ vpn: ConnectedVPN) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: scutil(["--nc", "stop", vpn.id])?.status == 0)
            }
        }
    }

    private static func scutil(_ arguments: [String]) -> (status: Int32, output: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
