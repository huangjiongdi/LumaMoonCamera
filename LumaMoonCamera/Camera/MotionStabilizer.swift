import CoreGraphics
import CoreMotion

/// 极致防抖：直接读手机姿态传感器，实时算出"这一瞬间手持抖了多少"，
/// 再给一个等量的反向偏移把它抵消掉。
///
/// 与 OIS / 设备 EIS 的区别：那两套是硬件和系统在曝光期里做的小幅补偿；
/// 这里是在**显示和成片环节**把已经发生的抖动量反过来抵消——
/// 预览里先反向平移/微旋再贴进取景框，成片再按快门瞬间的残余量反向校正一次。
/// 所以画面会慢一点（≤2 秒），换来的是"手抖几乎看不出来"。
final class MotionStabilizer {
    struct Sample: Equatable {
        /// 归一化偏移：1 表示一整屏宽（或高）。
        var offset: CGPoint = .zero
        /// 横滚角（弧度），用于微旋补偿。
        var roll: CGFloat = 0

        static let zero = Sample()
    }

    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        return queue
    }()

    /// 参考姿态：缓慢跟手（时间常数约 0.6 秒），于是"慢慢构图"不被抵消，只有快抖被抵消。
    private var reference: CMQuaternion?
    private var filtered = Sample()
    private(set) var sample = Sample()

    /// 单帧最大抵消幅度：超过画面 6% 就不是防抖，是把画面拖走。
    private let limit: CGFloat = 0.06
    private let smoothing: CGFloat = 0.30
    private let follow: CGFloat = 0.035

    var isRunning: Bool { manager.isDeviceMotionActive }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        reference = nil
        filtered = .zero
        sample = .zero
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.ingest(motion.attitude.quaternion)
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        reference = nil
        filtered = .zero
        sample = .zero
    }

    /// 快门瞬间取一份，交给后处理做"反向抵消对齐"。
    func snapshot() -> Sample { sample }

    private func ingest(_ now: CMQuaternion) {
        guard let reference else {
            self.reference = now
            return
        }
        // 相对旋转 = 参考的逆 × 当前；小角度下 yaw ≈ 2·z，pitch ≈ 2·x。
        let rel = multiply(inverse(reference), now)
        let yaw = 2 * rel.z
        let pitch = 2 * rel.x

        let target = CGPoint(x: CGFloat(-yaw), y: CGFloat(pitch))
        filtered.offset.x += (target.x - filtered.offset.x) * smoothing
        filtered.offset.y += (target.y - filtered.offset.y) * smoothing
        filtered.roll += ((CGFloat(yaw) * 0.6 - filtered.roll) * smoothing)

        sample.offset = CGPoint(x: clamp(filtered.offset.x), y: clamp(filtered.offset.y))
        sample.roll = min(0.03, max(-0.03, filtered.roll * 0.4))

        // 参考姿态缓慢跟手。
        self.reference = slerp(reference, now, follow)
    }

    private func clamp(_ value: CGFloat) -> CGFloat { min(limit, max(-limit, value)) }

    private func inverse(_ q: CMQuaternion) -> CMQuaternion {
        CMQuaternion(x: -q.x, y: -q.y, z: -q.z, w: q.w)
    }

    private func multiply(_ a: CMQuaternion, _ b: CMQuaternion) -> CMQuaternion {
        CMQuaternion(
            x: a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            y: a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            z: a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            w: a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z
        )
    }

    private func slerp(_ from: CMQuaternion, _ to: CMQuaternion, _ t: CGFloat) -> CMQuaternion {
        var dot = from.x * to.x + from.y * to.y + from.z * to.z + from.w * to.w
        var target = to
        if dot < 0 {
            dot = -dot
            target = CMQuaternion(x: -to.x, y: -to.y, z: -to.z, w: -to.w)
        }
        let k = CGFloat(t)
        return CMQuaternion(
            x: from.x + (target.x - from.x) * k,
            y: from.y + (target.y - from.y) * k,
            z: from.z + (target.z - from.z) * k,
            w: from.w + (target.w - from.w) * k
        )
    }
}
