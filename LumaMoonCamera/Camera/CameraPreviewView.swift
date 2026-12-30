import SwiftUI
import AVFoundation

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let extraDigitalZoom: CGFloat

    /// 预览总放大上限，与成片的 12× 裁切上限一致。超过 12× 的部分只在后处理里体现，
    /// 预览层绝不缩放 20–60 倍：那样的 layer 重采样会把主线程和 GPU 一起拖死，表现为“点高倍就卡死”。
    private static let maximumPreviewMagnification: CGFloat = 12

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.clipsToBounds = true
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.frame = view.bounds
        if let connection = view.previewLayer.connection, connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer.frame = uiView.bounds
        let requested = min(Self.maximumPreviewMagnification, max(1, extraDigitalZoom))
        var residual = requested
        if let connection = uiView.previewLayer.connection {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
            // 先用系统提供的硬件裁切放大（不重采样、几乎零开销）。
            // videoMaxScaleAndCropFactor > 1 就代表该连接支持裁切放大，没有单独的 supported 布尔值。
            let maxScale = max(1, min(connection.videoMaxScaleAndCropFactor, requested))
            if maxScale > 1.0001 {
                let applied = min(requested, maxScale)
                if abs(connection.videoScaleAndCropFactor - applied) > 0.01 {
                    connection.videoScaleAndCropFactor = applied
                }
                residual = requested / max(1, applied)
            }
        }
        // 剩下的零头才用 layer 变换，且严格限制在 2 倍以内。
        let scale = min(2, max(1, residual))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        uiView.previewLayer.setAffineTransform(scale > 1.0001 ? CGAffineTransform(scaleX: scale, y: scale) : .identity)
        CATransaction.commit()
    }
}
