import SwiftUI
import AVFoundation

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    /// 缓存上一次写入的旋转角与缩放：只要值没变就绝不重复写 AVFoundation。
    var appliedRotation: CGFloat = .nan
    var appliedPreviewScale: CGFloat = 1
    private var appliedMotion: CGPoint = .zero
    private var appliedRoll: CGFloat = 0

    /// 实时 AI 超清望远的贴图，叠在取景框中央。
    private let enhanceLayer = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        enhanceLayer.opacity = 0
        enhanceLayer.masksToBounds = true
        // 铺满整个取景框：不再居中缩成 66% 宽的小窗，也不再裁圆角。
        enhanceLayer.contentsGravity = .resizeAspectFill
        enhanceLayer.cornerRadius = 0
        layer.addSublayer(enhanceLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        enhanceLayer.frame = bounds
        CATransaction.commit()
    }

    /// 由 CameraController 直接调用，不经过 SwiftUI。
    /// - Parameters:
    ///   - scale: 数字变焦放大倍数。
    ///   - motion: 极致防抖的反向偏移（归一化到取景框宽高）。
    ///   - roll: 反向微旋角（弧度）。
    func applyZoomScale(_ scale: CGFloat, motion: CGPoint = .zero, roll: CGFloat = 0) {
        let clamped = max(1, min(2, scale))
        let moved = abs(clamped - appliedPreviewScale) > 0.005
            || abs(motion.x - appliedMotion.x) > 0.0005
            || abs(motion.y - appliedMotion.y) > 0.0005
            || abs(roll - appliedRoll) > 0.0004
        guard moved else { return }
        appliedPreviewScale = clamped
        appliedMotion = motion
        appliedRoll = roll
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 先缩放，再微旋，最后按传感器算出来的量反向平移：画面被"扶正"。
        var transform = CGAffineTransform(scaleX: clamped, y: clamped)
        if abs(roll) > 0.0002 { transform = transform.rotated(by: roll) }
        if abs(motion.x) > 0.0005 || abs(motion.y) > 0.0005 {
            transform = transform.translatedBy(x: motion.x * bounds.width,
                                               y: motion.y * bounds.height)
        }
        previewLayer.setAffineTransform(transform)
        enhanceLayer.setAffineTransform(transform)
        CATransaction.commit()
    }

    func showEnhanced(_ image: UIImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let cgImage = image?.cgImage {
            enhanceLayer.contents = cgImage
            enhanceLayer.opacity = 1
        } else {
            enhanceLayer.contents = nil
            enhanceLayer.opacity = 0
        }
        CATransaction.commit()
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    /// 把 UIView 交给 CameraController：预览缩放与实时超清贴图都由 controller 直接操作 CALayer，
    /// 所以拖动变焦时 SwiftUI 不会因为取景框而重建。
    let onMake: (PreviewUIView) -> Void

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.frame = view.bounds
        if let connection = view.previewLayer.connection, connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
            view.appliedRotation = 90
        }
        onMake(view)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.frame != uiView.bounds {
            uiView.previewLayer.frame = uiView.bounds
        }
        if let connection = uiView.previewLayer.connection,
           uiView.appliedRotation.isNaN,
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
            uiView.appliedRotation = 90
        }
    }
}
