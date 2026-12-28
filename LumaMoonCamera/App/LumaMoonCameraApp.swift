import SwiftUI

@main
struct LumaMoonCameraApp: App {
    @StateObject private var camera = CameraController()

    var body: some Scene {
        WindowGroup {
            CameraRootView()
                .environmentObject(camera)
                .preferredColorScheme(.dark)
                .task { camera.start() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    camera.applicationDidEnterBackground()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    camera.applicationWillEnterForeground()
                }
        }
    }
}
