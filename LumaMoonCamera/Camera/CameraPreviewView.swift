import SwiftUI
import AVFoundation

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    /// 缓存上一次写入的旋转角与缩放：只要值没变就绝不重复写 AVFoundation。
    var appliedRotation: CGFloat = .nan
    var appliedPreviewScale: CGFloat = 1

    /// 实时 AI 超清望远的贴图，叠在取景框中央。
    private let enhanceLayer = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        enhanceLayer.opacity = 0
        enhanceLayer.masksToBounds = true
        enhanceLayer.cornerRadius = 10
        layer.addSublayer(enhanceLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let width = bounds.width * 0.66
        let height = width * 4 / 3
        enhanceLayer.frame = CGRect(x: (bounds.width - width) / 2,
                                    y: (bounds.height - height) / 2,
                                    width: width,
                                    height: height)
        CATransaction.commit()
    }

    /// 由 CameraController 直接调用，不经过 SwiftUI。
    func applyZoomScale(_ scale: CGFloat) {
        let clamped = max(1, min(2, scale))
        guard abs(clamped - appliedPreviewScale) > 0.005 else { return }
        appliedPreviewScale = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.setAffineTransform(clamped > 1.0001
            ? CGAffineTransform(scaleX: clamped, y: clamped)
            : .identity)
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
