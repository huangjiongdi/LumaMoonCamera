import UIKit

enum CameraHaptics {
    private static let selection = UISelectionFeedbackGenerator()
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let notification = UINotificationFeedbackGenerator()

    static func prepare() {
        selection.prepare()
        light.prepare()
        medium.prepare()
    }

    static func zoomTick() {
        selection.selectionChanged()
        selection.prepare()
    }

    static func shutter() {
        light.impactOccurred(intensity: 0.72)
        light.prepare()
    }

    static func modeChanged() {
        medium.impactOccurred(intensity: 0.55)
        medium.prepare()
    }

    static func saved() {
        notification.notificationOccurred(.success)
    }

    static func failure() {
        notification.notificationOccurred(.error)
    }
}
