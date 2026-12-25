import SwiftUI

struct WelcomeStep: View {
    var body: some View {
        VStack(spacing: 20) {
            StepHeader(title: Text("Keep this Mac and your server in sync"),
                       message: Text("Three short steps, then it takes care of itself."))
            VStack(alignment: .leading, spacing: 12) {
                Fact(symbol: "arrow.down.circle.fill", style: Palette.mac, title: "Install Syncthing", text: "The free tool that syncs quietly in the background")
                Fact(symbol: "server.rack", style: Palette.server, title: "Connect your server", text: "Set up over SSH, or paired if it already runs Syncthing")
                Fact(symbol: "folder.fill", style: Palette.inSync, title: "Choose a folder", text: "Copied to the server, then kept the same on both sides")
            }
            .frame(width: 400)
            Text("Already using Syncthing? SyncBar works with it.").font(.callout).foregroundStyle(.secondary)
        }
    }
}
