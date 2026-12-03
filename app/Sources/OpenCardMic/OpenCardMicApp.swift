import SwiftUI
import UIKit

/// Terminated while the call keep-alive was running: the controller tells the user that call recording is off.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    static weak var controller: SyncController?

    func applicationWillTerminate(_ application: UIApplication) {
        AppDelegate.controller?.appWillTerminate()
    }
}

@main
struct OpenCardMicApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = OpenCardMicApp.makeController()

    private static func makeController() -> SyncController {
        let controller = SyncController()
        #if DEBUG
        if let fixture = UIFixture.current { controller.apply(fixture: UIFixtureData.snapshot(for: fixture)) }
        #endif
        return controller
    }

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
                .onAppear {
                    AppDelegate.controller = controller
                    controller.clearAppClosedWarning()
                }
                .onOpenURL { url in
                    _ = controller.proposeSetup(url.absoluteString, source: .link)
                }
        }
    }
}
