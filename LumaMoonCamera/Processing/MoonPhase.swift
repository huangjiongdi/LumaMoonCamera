import Foundation
import CoreGraphics

/// 八个标准月相。北半球观察：亮面在右是「盈」（waxing），亮面在左是「亏」（waning）。
enum MoonPhase: Int, CaseIterable, Equatable, Sendable {
    case newMoon = 0
    case waxingCrescent
    case firstQuarter
    case waxingGibbous
    case fullMoon
    case waningGibbous
    case lastQuarter
    case waningCrescent

    var title: String {
        switch self {
        case .newMoon: return "新月"
        case .waxingCrescent: return "娥眉月"
        case .firstQuarter: return "上弦月"
        case .waxingGibbous: return "盈凸月"
        case .fullMoon: return "满月"
        case .waningGibbous: return "亏凸月"
        case .lastQuarter: return "下弦月"
        case .waningCrescent: return "残月"
        }
    }

    var isWaxing: Bool {
        switch self {
        case .waxingCrescent, .firstQuarter, .waxingGibbous: return true
        default: return false
        }
    }
}

/// 设置里的优先权：月面形状用哪一边说了算。
enum MoonPhasePriority: String, Codable, CaseIterable, Equatable, Sendable {
    /// 以实际拍到的圆形光源形状为准（识别结果可信时）。
    case captured
    /// 以当天真实月相为准（天文计算）。
    case calendar

    var title: String {
        switch self {
        case .captured: return "优先实际拍摄"
        case .calendar: return "优先当日月相"
        }
    }
}

/// 一次拍摄最终采用的月相，连同它是怎么定下来的。
struct MoonPhaseState: Equatable, Sendable {
    var phase: MoonPhase
    /// 亮面占整个圆盘的比例，0…1。
    var illuminatedFraction: Double
    var waxing: Bool
    /// 月龄（天），按朔望月推算。
    var ageDays: Double
    /// 识别置信度 0…1；日历来源恒为 1（天文算法本身是确定的）。
    var confidence: Double
    var source: Source

    enum Source: String, Equatable, Sendable {
        case captured
        case calendar
    }

    /// 给 UI / EXIF 用的说明。
    var summary: String {
        let percent = Int((illuminatedFraction * 100).rounded())
        switch source {
        case .captured:
            return "\(phase.title) · 亮面 \(percent)% · 实拍识别"
        case .calendar:
            return "\(phase.title) · 亮面 \(percent)% · 当日推算"
        }
    }
}

/// 月相的天文与几何计算。全部是闭式公式，没有随机、没有训练。
enum MoonPhaseMath {
    /// 平均朔望月（天）。
    static let synodicMonth: Double = 29.530588853
    /// 2000-01-06 18:14 UTC 的一次朔（新月）。
    static let referenceNewMoon = Date(timeIntervalSince1970: 947_182_440)

    static func ageDays(on date: Date) -> Double {
        let elapsed = date.timeIntervalSince(referenceNewMoon) / 86_400
        var age = elapsed.truncatingRemainder(dividingBy: synodicMonth)
        if age < 0 { age += synodicMonth }
        return age
    }

    /// 亮面比例：k = (1 - cos θ) / 2，θ = 2π · 月龄 / 朔望月。
    static func illuminatedFraction(ageDays age: Double) -> Double {
        let theta = 2 * Double.pi * (age / synodicMonth)
        return max(0, min(1, (1 - cos(theta)) / 2))
    }

    static func isWaxing(ageDays age: Double) -> Bool {
        age < synodicMonth / 2
    }

    /// 把亮面比例 + 盈亏方向映射到八相。
    static func phase(illuminatedFraction fraction: Double, waxing: Bool) -> MoonPhase {
        let f = max(0, min(1, fraction))
        if f < 0.05 { return .newMoon }
        if f > 0.95 { return .fullMoon }
        if f < 0.44 { return waxing ? .waxingCrescent : .waningCrescent }
        if f < 0.56 { return waxing ? .firstQuarter : .lastQuarter }
        return waxing ? .waxingGibbous : .waningGibbous
    }

    /// 单位圆内某点在这组相位下是否处于被照亮的半边。
    /// 亮面边界（明暗界线）在行 `dy` 上的横坐标是 cosθ·√(1-dy²)。
    static func isLit(dx: Double, dy: Double, illuminatedFraction fraction: Double, waxing: Bool) -> Bool {
        let f = max(0.002, min(0.998, fraction))
        let cosTheta = 1 - 2 * f
        let limit = cosTheta * max(0, 1 - dy * dy).squareRoot()
        return waxing ? dx > limit : dx < -limit
    }

    /// 当月、当日的天文月相。
    static func calendarState(on date: Date = Date()) -> MoonPhaseState {
        let age = ageDays(on: date)
        let fraction = illuminatedFraction(ageDays: age)
        let waxing = isWaxing(ageDays: age)
        return MoonPhaseState(phase: phase(illuminatedFraction: fraction, waxing: waxing),
                              illuminatedFraction: fraction,
                              waxing: waxing,
                              ageDays: age,
                              confidence: 1,
                              source: .calendar)
    }

    /// 由实拍识别结果构造一个状态（置信度不足时调用方仍可退回日历）。
    static func capturedState(illuminatedFraction fraction: Double,
                              waxing: Bool,
                              confidence: Double,
                              on date: Date = Date()) -> MoonPhaseState {
        MoonPhaseState(phase: phase(illuminatedFraction: fraction, waxing: waxing),
                       illuminatedFraction: fraction,
                       waxing: waxing,
                       ageDays: ageDays(on: date),
                       confidence: max(0, min(1, confidence)),
                       source: .captured)
    }
}

/// 从实际画面里读月相：只看这颗圆盘内部，统计亮面占比与亮面偏心方向。
///
/// 这是解析算法，不是训练出来的网络：它依赖的是「亮面比例 = 圆盘内亮像素占比」这条几何事实，
/// 因此在清晰、未被云遮挡的圆形光源上很稳；被啃掉一块或严重过曝时会降置信度而不是瞎猜。
enum MoonPhaseDetector {
    struct Observation {
        var phase: MoonPhase
        var illuminatedFraction: Double
        var waxing: Bool
        var confidence: Double
    }

    /// 盘内亮度对比低于这个值就当没有可判读的相位（整块过曝或整块全黑）。
    static let minimumContrast: Double = 0.18
    /// 低于这个置信度就不要用它覆盖日历结果。
    static let usableConfidence: Double = 0.45

    static func observe(image: CGImage, disc: MoonDisc) -> Observation? {
        let size = 160
        guard disc.radius >= 6,
              let context = CGContext(data: nil, width: size, height: size,
                                      bitsPerComponent: 8, bytesPerRow: size,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = context.data else { return nil }

        let side = disc.radius * 2 * 1.06
        let box = CGRect(x: disc.center.x - side / 2, y: disc.center.y - side / 2,
                         width: side, height: side)
        guard box.width >= 4 else { return nil }
        // 把 disc 周围这一小块等比映射到 160×160：原点按 box 左上（图像坐标原点在左下）平移。
        let scale = CGFloat(size) / box.width
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: -box.minX * scale,
                                       y: -box.minY * scale,
                                       width: CGFloat(image.width) * scale,
                                       height: CGFloat(image.height) * scale))

        let values = pixels.bindMemory(to: UInt8.self, capacity: size * size)
        let center = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
        let radius = CGFloat(size) / 2 * 0.94

        var histogram = [Int](repeating: 0, count: 256)
        var inside = 0
        for y in 0..<size {
            for x in 0..<size {
                let dx = CGFloat(x) + 0.5 - center.x
                let dy = CGFloat(y) + 0.5 - center.y
                guard dx * dx + dy * dy <= radius * radius else { continue }
                inside += 1
                histogram[Int(values[y * size + x])] += 1
            }
        }
        guard inside > 200 else { return nil }

        func percentile(_ p: Double) -> Double {
            let target = Int(Double(inside) * p)
            var running = 0
            for value in 0..<256 {
                running += histogram[value]
                if running >= target { return Double(value) }
            }
            return 255
        }
        let high = percentile(0.90)
        let low = percentile(0.10)
        guard high > 8 else { return nil }
        let contrast = (high - low) / max(1, high)
        guard contrast >= minimumContrast else { return nil }

        // 亮部阈值取高亮分位的 42%：既避开月海暗斑，又不把地照算成亮面。
        let threshold = max(12, high * 0.42)
        var litCount = 0
        var litXSum: Double = 0
        for y in 0..<size {
            for x in 0..<size {
                let dx = CGFloat(x) + 0.5 - center.x
                let dy = CGFloat(y) + 0.5 - center.y
                guard dx * dx + dy * dy <= radius * radius else { continue }
                if Double(values[y * size + x]) >= threshold {
                    litCount += 1
                    litXSum += Double(x) + 0.5
                }
            }
        }
        guard litCount > 0 else { return nil }
        let countedFraction = min(1, Double(litCount) / Double(inside))
        let litCenterX = litXSum / Double(litCount)
        let normalisedShift = (litCenterX - Double(center.x)) / Double(radius)

        // v11.1：明暗界线拟合。
        //
        // 上版只数亮像素、再看亮面重心偏左还是偏右，遇到月海暗斑、边缘过曝、
        // 薄云都会把比例读偏。真实月相的亮暗分界是一条余弦曲线
        // x = cosθ·√(1-dy²)，所以逐行找"亮→暗"的最大梯度点，
        // 再用最小二乘拟出 cosθ，比数像素准得多，残差还能直接当置信度。
        var samples: [(s: Double, x: Double)] = []
        // 亮在右还是亮在左，用界线两侧的亮度**方向**投票决定：
        // 从暗到亮（正梯度）说明右边亮 = 盈；从亮到暗（负梯度）说明左边亮 = 亏。
        // 上版只找负梯度，遇到盈月（右边亮）就一路找到圆盘右边缘的暗降上，
        // 把界线读成 x=+r，cosθ=1，亮面比例直接读成 0——方向搞反，整个相位都错。
        var litRightVotes = 0
        var litLeftVotes = 0
        let gradientFloor = max(6, (high - low) * 0.10)
        for y in 1..<(size - 1) {
            let dy = (Double(y) + 0.5 - Double(center.y)) / Double(radius)
            guard abs(dy) < 0.94 else { continue }
            let half = Double(radius) * (1 - dy * dy).squareRoot()
            let xStart = Int((Double(center.x) - half).rounded())
            let xEnd = Int((Double(center.x) + half).rounded())
            // 内缩 3px：圆盘自身的边缘（亮盘 → 黑底）也是一个巨大梯度，
            // 不排除就会把"盘边"当成"明暗界线"。
            guard xEnd - xStart > 8 else { continue }
            var bestGradient = 0.0
            var bestX = -1
            for x in (xStart + 3)..<(xEnd - 2) {
                let gradient = Double(values[y * size + x]) - Double(values[y * size + x - 1])
                if abs(gradient) > abs(bestGradient) {
                    bestGradient = gradient
                    bestX = x
                }
            }
            guard bestX > 0, abs(bestGradient) >= gradientFloor else { continue }
            if bestGradient > 0 { litRightVotes += 1 } else { litLeftVotes += 1 }
            samples.append((s: (1 - dy * dy).squareRoot(),
                            x: (Double(bestX) + 0.5 - Double(center.x)) / Double(radius)))
        }

        // 满月/新月没有可拟合的界线，直接按"整盘发光/几乎不发光"判定，别让标签退化成日历。
        if countedFraction >= 0.94 {
            return Observation(phase: .fullMoon, illuminatedFraction: 1, waxing: true, confidence: 0.85)
        }
        if countedFraction <= 0.04 {
            return Observation(phase: .newMoon, illuminatedFraction: 0, waxing: true, confidence: 0.70)
        }

        var fraction = countedFraction
        var waxing: Bool
        if samples.count >= 8 {
            // A = cosθ; 亮面比例 = (1 - cosθ) / 2
            let denominator = samples.reduce(0.0) { $0 + $1.s * $1.s }
            let cosine = denominator > 1e-6
                ? samples.reduce(0.0) { $0 + $1.x * $1.s } / denominator
                : 0
            let clamped = max(-0.999, min(0.999, cosine))
            // 界线位置 x_edge = ±cosθ·√(1-dy²)：盈月取 +cosθ，亏月取 -cosθ。
            // 所以拟合出的 A 在有符号意义上就是 ±cosθ，比例要按方向取：
            // 盈 → (1 - A)/2，亏 → (1 + A)/2。只按 (1-A)/2 算，亏月会把 0.24 读成 0.76。
            let waxingByVote = litRightVotes >= litLeftVotes
            let fittedFraction = waxingByVote
                ? max(0, min(1, (1 - clamped) / 2))
                : max(0, min(1, (1 + clamped) / 2))
            let residual = (samples.reduce(0.0) { partial, sample in
                let diff = sample.x - clamped * sample.s
                return partial + diff * diff
            } / Double(samples.count)).squareRoot()
            waxing = waxingByVote
            // 两套证据一致才给高置信：不一致时折中并降权，绝不硬猜。
            let agreement = abs(fittedFraction - countedFraction)
            let fitQuality = max(0, 1 - residual * 2.4)
            let coverage = min(1, Double(samples.count) / 26)
            let base = 0.30 + 0.70 * fitQuality * coverage
            let confidence = agreement <= 0.12 ? min(1, base + 0.15) : base * 0.55
            if agreement <= 0.12 { fraction = fittedFraction } else { fraction = (fittedFraction + countedFraction) / 2 }
            return Observation(phase: MoonPhaseMath.phase(illuminatedFraction: fraction, waxing: waxing),
                               illuminatedFraction: fraction,
                               waxing: waxing,
                               confidence: max(0, min(1, confidence)))
        }

        // 拟合不出界线（满月、新月、或整盘过曝）：退回"亮面占比 + 重心偏心"。
        if abs(normalisedShift) >= 0.06 {
            waxing = normalisedShift > 0
        } else if countedFraction >= 0.94 || countedFraction <= 0.06 {
            // 满月、新月没有可用的偏心信息，交给调用方按日历定盈亏方向。
            return nil
        } else {
            return nil
        }

        let separation = min(1, abs(normalisedShift) * 2.6)
        let confidence = min(1, max(0, 0.4 * contrast + 0.6 * separation))
        return Observation(phase: MoonPhaseMath.phase(illuminatedFraction: fraction, waxing: waxing),
                           illuminatedFraction: fraction,
                           waxing: waxing,
                           confidence: confidence)
    }
}
