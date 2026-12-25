import Foundation
import SyncthingKit

/// The shell script that does the work on the server.
///
/// It's one script rather than a series of commands so that a single connection, and with it a single
/// login, is enough. It's also exactly what `manualCommands` offers to people who'd rather run it
/// themselves, which is why it's written to be read. It keeps to POSIX sh and the options that GNU,
/// BSD and BusyBox tools have in common.
struct RemoteScript {
    enum Action {
        case setUp(ServerSetupRequest)
        /// Without a device, everything SyncBar set up goes. With one, the rest stays for as long as other
        /// Macs use the server. Nothing happens if the server has another ID than expected.
        case remove(DeviceID?, expecting: DeviceID? = nil)
        /// Prints Syncthing's configuration, then waits for the end of the input.
        case showConfiguration
        /// Tells every few seconds how busy the server is, for as long as somebody listens.
        case watchHealth
    }

    var action: Action
    var release: LinuxRelease = .bundled
    /// Starts the lines meant for the app. Without a mark, the script talks to a person.
    var mark: String?

    var text: String {
        let (steps, start) = switch action {
        case .setUp: (Self.setup, "setup")
        case .remove: (Self.removal, "remove")
        case .showConfiguration: (Self.tunnel, "show_configuration")
        case .watchHealth: (Self.health, "watch_health")
        }
        // The last line starts it all. Until then nothing but definitions has been read, so a connection
        // that breaks halfway does no harm. The input stays available as number 3, for the download. (Not
        // written as `setup 3<&0 </dev/null`: undoing both at once crashes the bash that macOS comes with.)
        return [parameters, Self.shared, steps, "exec 3<&0; \(start) </dev/null 2>&1; exit\n"].joined(separator: "\n")
    }

    /// Everything that comes from outside the script. It's all in one place, and all of it is quoted.
    private var parameters: String {
        var values: [(String, String)] = []
        switch action {
        case .setUp(let request):
            values = [
                ("MAC_ID", request.macID.rawValue),
                ("MAC_NAME", Self.deviceName(request.macName)),
                ("BASE_DIR", Self.folder(request.baseDirectory)),
                ("MEET_OTHERS", request.meetsOtherServers ? "yes" : ""),
                ("UNTRUSTED", request.isUntrusted ? "yes" : ""),
            ]
        case .remove(let mac, let server): values = [("MAC_ID", mac?.rawValue ?? ""), ("SERVER_ID", server?.rawValue ?? "")]
        case .showConfiguration, .watchHealth: break
        }
        values.append(("MARK", mark ?? ""))
        let assignments = values.map { "\($0)=\($1.shellQuoted)\n" }.joined()
        guard case .setUp = action else { return assignments }

        let cases = LinuxRelease.platforms.compactMap { platform in
            release.assets[platform].map { asset in
                """
                    \(platform))
                      ASSET_URL=\(asset.url.absoluteString.shellQuoted)
                      ASSET_SHA256=\(asset.sha256.shellQuoted)
                      ASSET_SIZE=\(asset.size) ;;

                """
            }
        }
        return """
            \(assignments)
            # Syncthing \(release.version), as published on https://github.com/syncthing/syncthing/releases
            release_for() {
              case $1 in
            \(cases.joined())    *) ASSET_URL='' ASSET_SHA256='' ASSET_SIZE=0 ;;
              esac
            }

            """
    }

    /// Syncthing accepts any name, but one with line breaks or a leading dash would confuse its command
    /// line and, later, people.
    static func deviceName(_ name: String) -> String {
        let words = name.split { $0.isWhitespace || $0.unicodeScalars.contains(where: \.isControl) }
        let clean = words.joined(separator: " ").drop { $0 == "-" || $0 == " " }.prefix(80)
        return clean.isEmpty ? "Mac" : String(clean)
    }

    static func folder(_ path: String) -> String {
        var clean = String(String.UnicodeScalarView(path.unicodeScalars.filter { !$0.isControl })).trimmingCharacters(in: .whitespaces)
        while clean.count > 1, clean.hasSuffix("/") { clean.removeLast() }
        return clean.isEmpty ? "~/Sync" : clean
    }
}

extension String {
    /// As a single word for a POSIX shell. Nothing is special between single quotes, so only those need
    /// attention.
    var shellQuoted: String { "'" + replacing("'", with: #"'\''"#) + "'" }
}
