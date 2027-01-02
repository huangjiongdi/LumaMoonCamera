import SwiftUI
import AVFoundation
import CoreImage
import ImageIO

/// 预览层仿射变换的纯数学部分：抽出来才能写单元测试。
///
/// 之前把平移和缩放拼成 `scale.rotated().translatedBy()`，
/// `translatedBy` 在已缩放的坐标系里生效，位移量被 scale 放大，
/// 于是 300×（视觉放大 1.6×）时画面被推出取景框，只剩左上角一块。
/// 现在统一成「先缩放、再按屏幕像素平移」，并把位移/旋转限幅在安全范围内。
enum PreviewTransform {
    /// 反向抵消最大位移：画面宽/高的 6%。超过这个量就不是防抖，是把画面拖走。
    static let motionLimit: CGFloat = 0.06
    /// 反向微旋上限（弧度），约 1.7 度。
    static let rollLimit: CGFloat = 0.03
    /// 预览层视觉放大的上下限。
    static let scaleRange: ClosedRange<CGFloat> = 1...2
    /// 数字变焦在预览层的放大上限。`scaleRange` 只约束防抖的抖动量，
    /// 变焦这一路必须能跟着显示倍率一直推下去（v11.2 放开到 8×）。
    static let maxZoomScale: CGFloat = 8

    /// 位移上限的硬顶：再大就不是防抖而是把画面拖出取景框。
    static let motionLimitHardCap: CGFloat = 0.18

    /// - Parameters:
    ///   - maxScale: 本帧允许的最大视觉放大。数字变焦这一路要能一直推下去（默认 2 是防抖上限），
    ///     所以调用方按需传 `maxZoomScale`。v11.1 忘了穿这个参数，导致预览层最多只放大 2×，
    ///     高倍变焦在"设备因子触顶"之后画面纹丝不动——用户说的"开关像没开一样"也有这一份。
    ///   - motionLimit: 本帧允许的反向位移上限（随防抖档位放大，硬顶 18%）。
    static func make(scale: CGFloat,
                     motion: CGPoint,
                     roll: CGFloat,
                     size: CGSize,
                     maxScale: CGFloat = scaleRange.upperBound,
                     motionLimit: CGFloat = PreviewTransform.motionLimit) -> CGAffineTransform {
        let clampedScale = min(maxScale, max(scaleRange.lowerBound, scale))
        let limit = min(motionLimitHardCap, max(0, motionLimit))
        let mx = min(limit, max(-limit, motion.x))
        let my = min(limit, max(-limit, motion.y))
        let r = min(rollLimit, max(-rollLimit, roll))
        var transform = CGAffineTransform(scaleX: clampedScale, y: clampedScale)
        if abs(r) > 0.0002 { transform = transform.rotated(by: r) }
        // 直接写屏幕像素位移，不让缩放矩阵把位移再放大一次。
        transform.tx = mx * size.width
        transform.ty = my * size.height
        return transform
    }
}

/// 取景框。预览层是**普通子层**，不再当 UIView 的 backing layer。
///
/// 这个改动是 300× 以上「画面只剩三分之一」的根治办法：backing layer 一旦带上
/// 非 1 的 transform，再写 `frame = bounds` 会被 UIKit 反解成 `bounds / scale`，
/// 画面缩成 1/1.6 并贴到左上角。子层则可以用 bounds + position 精确定位，
/// 放大只留在 transform 上，几何永远等于取景框本身。
final class PreviewUIView: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()
    /// 缓存上一次写入的旋转角：只要值没变就绝不重复写 AVFoundation。
    var appliedRotation: CGFloat = .nan
    var appliedPreviewScale: CGFloat = 1
    private var appliedMotion: CGPoint = .zero
    private var appliedRoll: CGFloat = 0
    /// 最近一次布局用的尺寸：SwiftUI 每次刷新都会调 updateUIView，只有尺寸真的变了才复位几何。
    private(set) var geometrySize: CGSize = .zero

    /// 实时 AI 超清望远的贴图，铺满整个取景框。
    private let enhanceLayer = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)
        enhanceLayer.opacity = 0
        enhanceLayer.masksToBounds = true
        enhanceLayer.contentsGravity = .resizeAspectFill
        enhanceLayer.cornerRadius = 0
        layer.addSublayer(enhanceLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        rebuildGeometry()
    }

    /// 预览层与贴图层的几何只在这里定，一律用 bounds + position。
    private func rebuildGeometry() {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        geometrySize = size
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let target = CGRect(origin: .zero, size: size)
        let transform = PreviewTransform.make(scale: appliedPreviewScale,
                                              motion: appliedMotion,
                                              roll: appliedRoll,
                                              size: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.setAffineTransform(.identity)
        previewLayer.bounds = target
        previewLayer.position = centre
        previewLayer.videoGravity = .resizeAspectFill
        enhanceLayer.setAffineTransform(.identity)
        enhanceLayer.bounds = target
        enhanceLayer.position = centre
        previewLayer.setAffineTransform(transform)
        enhanceLayer.setAffineTransform(transform)
        CATransaction.commit()
    }

    /// 从后台回到前台时补一次连接设置。
    ///
    /// session 停过再启，`AVCaptureVideoPreviewLayer.connection` 会被 AVFoundation 重建，
    /// 旧的旋转角不会自动带过来；同时 SwiftUI 那边因为缓存了 `appliedRotation` 不会重写。
    /// 用户报的"从别的 App 切回相机，画面要滑一下才恢复"就是这个连接没重新接上。
    /// 重连预览并恢复方向。
    ///
    /// 这里过去写死 90°，理由是"竖持手机时预览层要转 90°"。但用户横拍、或系统
    /// 按设备姿态调整之后，写死 90° 就会把画面硬转四分之一圈——用户报的
    /// "10 倍之后画面突然旋转 90°"正是这条：10× 触发实时超清与几何复位，走到这里。
    /// 现在角度由 RotationCoordinator（预览角度）给，拿不到才退到上一次的 appliedRotation，
    /// 最后才兜底 90°。
    func refreshPreviewConnection(angle: CGFloat? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refreshPreviewConnection(angle: angle) }
            return
        }
        let wanted = angle ?? (appliedRotation.isNaN ? 90 : appliedRotation)
        if let connection = previewLayer.connection,
           connection.isVideoRotationAngleSupported(wanted) {
            connection.videoRotationAngle = wanted
            appliedRotation = wanted
        } else if let connection = previewLayer.connection,
                  connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
            appliedRotation = 90
        }
        rebuildGeometry()
    }

    /// 会话重配置、换 input、实时超清挂/摘输出之后都由主线程调一次：
    /// 这些动作会让 AVFoundation 重排预览层，不复位就会留下错位的 geometry。
    /// 把取景框里的点换算成设备的归一化坐标（0…1，左上原点）。
    /// 预览层带着变焦/防抖的仿射变换，必须先逆变换回未放大的层坐标再交给 AVFoundation，
    /// 否则高倍率下点按对焦会偏到画面另一侧。
    func devicePoint(from viewPoint: CGPoint) -> CGPoint? {
        // 预览层的变换是用 `setAffineTransform` 写进去的纯 2D 仿射，读回来却是 CATransform3D。
        // 直接取 3D 矩阵没有 `inverted()`，所以按 Core Animation 的列主序还原成 CGAffineTransform
        // 再求逆：m11/m12/m21/m22 是线性部分，m41/m42 是平移。
        let t = previewLayer.transform
        let affine = CGAffineTransform(a: CGFloat(t.m11), b: CGFloat(t.m12),
                                       c: CGFloat(t.m21), d: CGFloat(t.m22),
                                       tx: CGFloat(t.m41), ty: CGFloat(t.m42))
        let inverse = affine.inverted()
        let layerPoint = viewPoint.applying(inverse)
        let point = previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
    }

    func resetPreviewGeometry() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.resetPreviewGeometry() }
            return
        }
        rebuildGeometry()
        // 几何复位会把两个层的变换清回 identity，但 `applyZoomScale` 有"没变就不重写"的早退，
        // 于是下一次调用会被判成"没变"直接返回，画面停在 1× 的原始几何上——
        // 这就是"从别的 App 切回来、画面停在滑动前、松手才恢复"的另一半原因。
        // 这里把缓存的已应用值打成哨兵，逼下一次真正写进去。
        appliedPreviewScale = -1
        appliedMotion = CGPoint(x: -1, y: -1)
        appliedRoll = -1
    }

    /// 由 CameraController 直接调用，不经过 SwiftUI。
    /// - Parameters:
    ///   - scale: 数字变焦放大倍数。
    ///   - motion: 极致防抖的反向偏移（归一化到取景框宽高）。
    ///   - roll: 反向微旋角（弧度）。
    func applyZoomScale(_ scale: CGFloat,
                        motion: CGPoint = .zero,
                        roll: CGFloat = 0,
                        maxScale: CGFloat = PreviewTransform.maxZoomScale,
                        motionLimit: CGFloat = PreviewTransform.motionLimit) {
        let clamped = min(maxScale, max(PreviewTransform.scaleRange.lowerBound, scale))
        let moved = abs(clamped - appliedPreviewScale) > 0.0005
            || abs(motion.x - appliedMotion.x) > 0.0005
            || abs(motion.y - appliedMotion.y) > 0.0005
            || abs(roll - appliedRoll) > 0.0004
        guard moved else { return }
        appliedPreviewScale = clamped
        appliedMotion = motion
        appliedRoll = roll
        guard bounds.size.width > 0, bounds.size.height > 0 else { return }
        let transform = PreviewTransform.make(scale: clamped, motion: motion, roll: roll, size: bounds.size,
                                             maxScale: maxScale, motionLimit: motionLimit)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.setAffineTransform(transform)
        enhanceLayer.setAffineTransform(transform)
        CATransaction.commit()
    }

    func showEnhanced(_ image: UIImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let cgImage = image?.cgImage {
            // 实时超清的增强图来自 CMSampleBuffer，方向是**传感器原始方向**（横），
            // 而预览层靠 connection 的 videoRotationAngle 自己转 90°。直接把未旋转的
            // 增强图铺到 enhanceLayer 上，就等于在原画面上盖了一张横版图——
            // 用户看到的"10× 以后画面突然转 90°"就是它：10× 是实时超清的开关门槛，
            // 按下快门时 wants=false 图被清掉，所以那一刻画面又"正常"，处理完再盖回来。
            let oriented = Self.oriented(cgImage, angle: appliedRotation)
            enhanceLayer.contents = oriented
            enhanceLayer.opacity = 1
        } else {
            enhanceLayer.contents = nil
            enhanceLayer.opacity = 0
        }
        CATransaction.commit()
    }

    /// 把增强图旋到与预览一致的朝向。GPU 上一次 90° 变换对小尺寸增强图很便宜，
    /// 而且只在实时超清出帧时才做（约 10 帧/秒），不影响拖动帧率。
    private static func oriented(_ image: CGImage, angle: CGFloat) -> CGImage {
        guard angle.isFinite else { return image }
        let normalized = ((Int(angle.rounded()) % 360) + 360) % 360
        guard normalized != 0 else { return image }
        let orientation: CGImagePropertyOrientation
        switch normalized {
        case 90: orientation = .right
        case 180: orientation = .down
        case 270: orientation = .left
        default: return image
        }
        let ci = CIImage(cgImage: image).oriented(orientation)
        let extent = ci.extent.integral
        guard let out = sharedContext.createCGImage(ci, from: extent) else { return image }
        return out
    }

    private static let sharedContext = CIContext(options: [.cacheIntermediates: false])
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
        if let connection = view.previewLayer.connection, connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
            view.appliedRotation = 90
        }
        onMake(view)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        // 只在取景框尺寸变化时复位，避免每次 SwiftUI 刷新都重写 CALayer。
        if uiView.bounds.size != uiView.geometrySize {
            uiView.resetPreviewGeometry()
        }
        if let connection = uiView.previewLayer.connection,
           uiView.appliedRotation.isNaN,
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
            uiView.appliedRotation = 90
        }
    }
}
