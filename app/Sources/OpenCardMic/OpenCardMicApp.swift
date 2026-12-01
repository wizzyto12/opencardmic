import SwiftUI

@main
struct OpenCardMicApp: App {
    @StateObject private var controller = SyncController()

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
                .onOpenURL { url in
                    _ = controller.proposeSetup(url.absoluteString, source: .link)
                }
        }
    }
}
