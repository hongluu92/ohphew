import SwiftUI

/// Quiet text that still reads well: the system's own secondary color has a contrast of only 3.9:1 on white.
extension Text { func quiet() -> some View { foregroundStyle(.primary.opacity(0.75)) } }

/// Shown until there is a folder to protect.
struct WelcomeView: View {
    @ObservedObject var model: Model
    @State private var atLogin = true

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96).accessibilityHidden(true)
            Text("An undo button for AI agents").font(.largeTitle.bold())
            Text("Agent Undo quietly remembers how your folders looked.\nIf an agent deletes or scrambles something, put it back in one click.")
                .quiet().multilineTextAlignment(.center)
            if Model.isApp { Toggle("Open at login, so that protection does not stop when you restart", isOn: $atLogin) }
            Button("Protect Desktop and Documents") { model.setLogin(atLogin); model.protectUsual() }.controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 6)
            Button("Choose Other Folders…") { model.setLogin(atLogin); model.chooseFolders() }
            Text("Everything stays on this Mac. It is not a backup: the history is on the same disk.\nDownloaded libraries (node_modules, .venv) are left out.").font(.caption).quiet().multilineTextAlignment(.center)
            if let e = model.error { Text(e).foregroundStyle(.red).multilineTextAlignment(.center) }
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
            .dropDestination(for: URL.self) { urls, _ in model.add(urls.map(\.path)); return true }
    }
}
