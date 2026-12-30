import SwiftUI
import Photos

@main
struct LumaMoonCameraApp: App {
    @StateObject private var camera = CameraController()

    var body: some Scene {
        WindowGroup {
            CameraRootView()
                .environmentObject(camera)
                .preferredColorScheme(.dark)
                .task {
                    camera.start()
                    await Self.requestPhotoAccess()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    camera.applicationDidEnterBackground()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    camera.applicationWillEnterForeground()
                }
        }
    }

    /// Asks for photo-library write access on first launch so saving never silently fails.
    private static func requestPhotoAccess() async {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard status == .notDetermined else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in continuation.resume() }
        }
    }
}
