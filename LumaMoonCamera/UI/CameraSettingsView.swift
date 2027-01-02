import Foundation
import SwiftUI

struct CameraSettingsView: View {
    @EnvironmentObject private var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @State private var backupCount = 0
    @State private var backupBytes = 0

    /// 当前档位的一句话说明（档位换了这里就换，不是固定文案）。
    private var currentStabilizationDetail: String {
        let level = camera.tuning.stabilizationLevel
        return "当前：\(level.title)，\(level.detail)。"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("记忆模式") {
                    Toggle("记忆上一次的全部设置", isOn: $camera.rememberSettings)
                        .onChange(of: camera.rememberSettings) { _ in
                            camera.persistSettings()
                        }
                    Text("开着：模式、像素档、四个模式各自的模型、曝光/白平衡/对焦、模型进度两条滑杆、降噪/边缘锐化/整体锐度三条强度、超长焦加强、锐化去噪、电子防抖、实时超清、闪光、九宫格、定时全部原样留到下次打开。关掉即停止记录，并清掉已经存下的那份。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(role: .destructive) {
                        camera.resetToDefaults()
                    } label: {
                        Label("恢复默认设置", systemImage: "arrow.counterclockwise")
                    }
                    Text("恢复默认会把上面所有项恢复成出厂值（拍照 24MP、超级像素 200MP、超级微距 48MP、Real-ESRGAN Compact 模型），并清空记忆。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("超分模型 · \(camera.mode.title) \(camera.mode.models.count) 款") {
                    // 不再用 Picker 菜单：菜单宽度固定，「真实度 ★★★★★ · 速度 ★★★☆☆」这类长标注
                    // 会被直接截断。改成进二级列表，一行两行都能完整读完。
                    NavigationLink {
                        ModelPickerList(mode: camera.mode, selection: $camera.selectedModel)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(camera.selectedModel.qualifiedName)
                                .font(.subheadline.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(camera.selectedModel.rankLine)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    }
                    Text("\(camera.selectedModel.family) · \(camera.selectedModel.scale)× 原生倍率")
                        .font(.caption)
                    Text(camera.selectedModel.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if camera.mode == .moon {
                        Text(camera.selectedModel.isGenerative ? "当前为生成式模型：环形山等细节属于模型推测，不是真实月面测量。需要保守结果可选择 Real-ESRNet。" : "当前为保守模型：较少生成纹理，但不会保证显现传感器未记录的细节。")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    }
                    Text("列表按「越精细越真实 → 越快」排序；三个模式分别记忆模型选择，一次只加载当前模型。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("模型进度") {
                    Slider(value: $camera.tuning.detailLevel, in: 0...1) {
                        Text("精细程度 \(Int(camera.tuning.detailLevel * 100))%")
                    }
                    Text("调分块重叠、分级锐化与二次细节增强。往精细拉接缝更少、细节更多，也更吃时间。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $camera.tuning.effortLevel, in: 0...1) {
                        Text("处理程度 \(Int(camera.tuning.effortLevel * 100))%")
                    }
                    Text("调工作画布预算与分块密度。往处理拉会保留更大工作尺寸，高倍率纹理更完整，耗时更长。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(ProcessingEffort.make(tuning: camera.tuning, displayZoom: camera.displayZoom).summaryLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("AI 超清 · 总开关") {
                    Toggle("启用 AI 超清", isOn: $camera.tuning.aiSuperResolutionEnabled)
                    Text("开（默认）：所有模式都按当前选择的模型做 AI 超清，再把结果放大到输出分辨率。关：整条超分链直接跳过，不跑任何模型、不做任何放大，保存的就是这一次实拍融合出来的传感器原图（12MP 档约 4032×3024），画质由硬件和光线决定，不再有模型推测出来的细节。这一项与月亮页的「AI 超清」互不覆盖：总开关关掉时，月亮合成图也不会再超清。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("锐化去噪 · 强度调节") {
                    Toggle("锐化去噪（降噪 → 边缘锐化 → AI 超清）", isOn: $camera.tuning.sharpDenoiseEnabled)
                    Slider(value: $camera.tuning.noiseReduction, in: 0...1) {
                        Text("降噪强度 \(Int(camera.tuning.noiseReduction * 100))%")
                    }
                    Slider(value: $camera.tuning.edgeSharpenLevel, in: 0...1) {
                        Text("边缘锐化（棱角）\(Int(camera.tuning.edgeSharpenLevel * 100))%")
                    }
                    Slider(value: $camera.tuning.sharpening, in: 0...1) {
                        Text("整体锐度 \(Int(camera.tuning.sharpening * 100))%")
                    }
                    Slider(value: $camera.tuning.detailMixLevel, in: 0...1) {
                        Text("细节回注 \(Int(camera.tuning.detailMixLevel * 100))%")
                    }
                    Toggle("超长焦自动加强（5× 以上）", isOn: $camera.tuning.highZoomEdgeBoost)
                    Text("四条滑条都是真实参数：降噪强度决定中值滤波与两轮亮度降噪的量；边缘锐化决定锐化强度与边缘掩膜的宽度，只锐化真有轮廓的地方，天空、墙面、虚化背景原样保留，所以能把棱角拉硬而不出现砂纸感；整体锐度是超分后的小半径收尾；细节回注是把真实像素的边缘高频混回超分结果的比例。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("出片顺序固定为：先降噪压掉会被 4 倍放大的彩噪，再用边缘掩膜把轮廓锐出棱角，然后跑 AI 超清，最后小半径收尾并把真实边缘混回去。默认每个模式都只拍一张，不做多帧合成；5 倍以上只是自动多叠一档降噪。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("超长焦平滑（30× 以上）") {
                    Toggle("30× 以上强降噪平滑", isOn: $camera.tuning.ultraTeleSmoothEnabled)
                    if camera.tuning.ultraTeleSmoothEnabled {
                        Slider(value: $camera.tuning.ultraTeleSmoothLevel, in: 0.3...1) {
                            Text("抹平强度 \(Int(camera.tuning.ultraTeleSmoothLevel * 100))%")
                        }
                    }
                    Text("30× 再往上，这颗镜头能给出的真实像素已经很少，数字变焦会把噪点放大成一粒粒芝麻，再被 4 倍超分一描边就是满屏颗粒，看起来像没超分。打开这一项，30× 以上分两步抹平：超清之前先中值滤波两遍、两轮亮度降噪、柔化到约 1.9 像素；超清之后再来一次按轮廓掩膜的混合，只把平坦区的颗粒糊掉，线条和轮廓保留原有锐度。同时压低这一档的锐化与真实细节回注，目标是跟 30× 一样干净；AI 逐块推理带来的块间亮度差也按源图拉平，横向色带和拼块感不会再出现。关掉就回到原来那套高倍率重锐化口径，颗粒会回来。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("变焦与镜头（新版）") {
                    Toggle("新版非线性变焦", isOn: Binding(
                        get: { camera.tuning.nonlinearZoomEnabled },
                        set: { camera.setNonlinearZoom($0) }
                    ))
                    Text("打开（默认）：整台相机接虚拟多摄，0.5×–300× 连续推近，跨 1×、5× 时镜头在系统内部交接，画面不断、不黑屏；跨镜头那一下用逐帧推进摊成 15–30 帧过渡。这一项和实验区的「旧版非线性变焦」互斥：打开它会自动关掉旧版，反之亦然。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("新版自适应镜头", isOn: Binding(
                        get: { camera.tuning.adaptiveLensEnabled },
                        set: { camera.setAdaptiveLens($0) }
                    ))
                    Text("打开：按对焦距离分远近三档挑该用哪颗镜头（贴脸时 1× 以上交给主摄，远景 0.65–0.9× 直接上长焦）；关掉：镜头只由倍率决定，不看距离。与实验区「旧版自适应镜头」互斥：打开它会自动关掉旧版。切换开关不重配会话、不黑屏。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("月面纹理（v11.3 起：纯黑底 + 一整轮满月）") {
                    Text("超级月亮不再识别月相，也不再往原画面上叠贴图。按下快门后直接新建一张纯黑画布，在正中画一整轮直径占短边 70% 的满月（四周留黑，不顶到画幅边缘）：路灯的高光溢出、天空渐变、传感器偏色全都不参与成片，所以月亮只有一个颜色、背景是纯黑。只要画面里有圆形光源就出月亮，圆灯、圆盘灯、天花板灯都算；连圆边都拟合不到（云遮、过曝、手抖糊成团）也照样按满月出图，不会退回原图交差。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("颜色统一：月面按中性灰白重写（RGB 三个通道同一个值），暗部不会再有蓝紫边、月海不会泛黄绿。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("环形山：标准档走单级偏柔的两级 unsharp（1.9/0.42 + 1.0/0.30，对比 1.08），超高清档压到 2.4/0.60 + 1.2/0.45、对比 1.16，再交给超分模型放大，但超分按“输出长边不超过母版 2 倍”封顶，不再往大像素硬拉。母版是内置月面纹理，属于模拟效果、不是这台设备的传感器记录，EXIF 里照实标了 library-full-disc-synthesis-not-sensor-data。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("拍摄方向") {
                    Toggle("识别拍摄方向 · 自动旋转照片", isOn: $camera.tuning.autoRotatePhotoEnabled)
                    Text("打开后每次按下快门前都会读一次设备的真实姿态（用系统的 RotationCoordinator，带地平线微倾斜补偿）：竖着拿存出来是竖幅，横着拿存出来是横幅，倒着拿也是正的。也就是说横拍的照片打开就是横的宽幅，竖拍的照片就是竖的高幅，而不是一律按竖的存。关掉后恢复原来的固定竖拍行为。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("App 内相册") {
                    Toggle("App 内相册保留成片", isOn: $camera.tuning.keepAlbumCopyEnabled)
                    Text(backupSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if backupCount > 0 {
                        Button(role: .destructive) {
                            _ = PhotoBackupStore.clearCameraBackups()
                            refreshBackupStats()
                        } label: {
                            Label("清空 App 内相册副本", systemImage: "trash")
                        }
                    }
                    Text("打开后每张成片会在 App 内留一份，存的是成片本身（和写进系统相册的是同一份字节，不是另存的相机原图），这样点左下角缩略图进图库，第一张就是刚拍的那张，也能直接在这里再超分。关掉后图库只显示系统相册写入失败时的兜底副本。清理只删这些副本，不影响系统相册里已经存好的照片。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("多帧合成（可选，默认关）") {
                    Toggle("多帧合成（连拍 5 帧配准平均）", isOn: $camera.tuning.multiFrameFusionEnabled)
                    Text("默认关闭：拍照、超级像素、超级微距都只拍一张，按下快门立刻出片，跟 v2.2 一样。只有打开这个开关，这三种模式才会连拍 5 帧做配准平均，噪点能再压一档，代价是每次多等约 1–2 秒，移动目标会留残影。超级月亮不受此开关影响，恒为三帧——那不是降噪手段，是圆形光源对齐算法本身需要多帧。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("高倍率防抖") {
                    Toggle("高倍率等待稳定（5× 以上）", isOn: $camera.tuning.highZoomEISEnabled)
                    Text("单帧模式下最怕按下快门那一瞬间硬件变焦还没停稳，那一帧的裁切窗口是错的，后面怎么超分都带位移模糊。打开后 5 倍以上会多等约 0.4 秒，总共最多 0.8 秒，等变焦和 OIS 停稳再拍。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("注意：拍照、超级像素、超级微距默认只拍一张（跟 v2.2 一致），噪点全部由先降噪、再边缘锐化、最后超清的链路解决；想再压一档噪点，去上面的「多帧合成（可选）」手动打开 5 帧连拍。超级月亮恒为三帧。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("手持防抖（5× 以上 · 五档）") {
                    Toggle("5× 以上抵消手持摇动",
                           isOn: $camera.tuning.extremeStabilizationEnabled)
                        .onChange(of: camera.tuning.extremeStabilizationEnabled) { _ in
                            camera.setExtremeStabilization(camera.tuning.extremeStabilizationEnabled)
                        }
                    Picker("防抖强度", selection: Binding(
                        get: { camera.tuning.stabilizationLevel },
                        set: { camera.setStabilizationLevel($0) }
                    )) {
                        ForEach(StabilizationLevel.allCases) { level in
                            Text(level.title).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(currentStabilizationDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("五档改的是同一套真实参数：姿态低通系数（0.22→0.58，越大抵得越及时）、单帧抵消上限（3%→11.5% 画面）、构图跟手速度（0.050→0.018，越小越锁构图）、亚像素死区（0.0016→0.0002，越小越敢动）、补偿增益（5× 时 0.35→1.35，200× 封 0.8→2.6）、补偿刷新率（30→60Hz）。换档立刻生效，不重启传感器、不黑屏。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("预览与成片用同一个增益：取景框里看到多稳，成片就是多稳。超级月亮模式例外——它要连拍三帧按圆心对齐，预览层被反向平移会让帧间位移变大，所以月亮只在 20× 以上才开传感器补偿。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("取景框") {
                    Toggle("右上角直方图", isOn: Binding(
                        get: { camera.tuning.showHistogram },
                        set: { camera.setHistogramEnabled($0) }
                    ))
                    Text("在取景框右上角画一条 32 档亮度直方图，每秒更新约 7 次。框的大小和位置固定，手机横过来时只有直方图内容旋转 90°，不会挪出取景框。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("实验性功能（旧版逻辑，不会覆盖新版）") {
                    Text("三项都是把某一处换回旧实现，其余两处保持新版。打开任何一项只影响它自己，关掉立刻回到新版。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("旧版防抖（1.0.1 式，实验性）", isOn: Binding(
                        get: { camera.tuning.legacyStabilization },
                        set: { camera.setLegacyStabilization($0) }
                    ))
                    Text("1.0.1 没有预览层反向推移，稳定全交给系统视频防抖（.auto），5× 以上反而更稳。打开：不推画面、不放大取景余量，只保留当前变焦倍数。这是「高倍率防抖不如 1.0.1」的直接解法。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("旧版自适应镜头（实验性）", isOn: Binding(
                        get: { camera.tuning.legacyAdaptiveLens },
                        set: { camera.setLegacyAdaptiveLens($0) }
                    ))
                    Text("新版：按对焦距离分近/常规/远三档挑物理镜头。旧版：只看倍率固定分段——0.5–0.9 超广角、1–4.9 主摄、5 以上长焦，与对焦距离无关。与上面「新版自适应镜头」互斥，打开会关掉新版。即时生效，不重配会话、不黑屏。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("旧版非线性变焦（实验性）", isOn: Binding(
                        get: { camera.tuning.legacyNonlinearZoom },
                        set: { camera.setLegacyNonlinearZoom($0) }
                    ))
                    Text("旧版：退出虚拟多摄，三颗物理镜头按倍率硬切，每颗镜头走自己最完整的链路，代价是跨镜头会断一下——这一项要重挂设备，切换的那一刻会有一次短黑屏。与上面「新版非线性变焦」互斥，打开会关掉新版。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                }

                Section("实时 AI 超清望远") {
                    Toggle("10× 以上显示实时超清胶囊", isOn: $camera.tuning.realtimeSuperResEnabled)
                    Text("放大到 10× 以上就出现取景框正上方的「AI 超清望远」胶囊。v10.1 起预览回到快速通道：整帧 Lanczos 放大 + 降噪 + 轻锐化，一帧只算一次，不跑神经网络，所以点开不会卡。真实模型只在成片与相册里跑。")
                    NavigationLink {
                        RealtimeModelList(selection: $camera.tuning.realtimeSuperResModelID)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("实时超清快速权重档位")
                            Text(SuperResolutionModelDefinition.realtimeModel(id: camera.tuning.realtimeSuperResModelID)?.displayName ?? "默认")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("这一档只记录偏好：预览不跑模型，避免掉帧卡死；成片超清按上面的主模型与强度设置执行。")
                }

                if camera.mode == .moon {
                    Section("月亮画质") {
                        Picker("输出像素", selection: Binding(
                            get: { camera.standardResolution },
                            set: { camera.standardResolution = camera.mode.clampResolution($0) }
                        )) {
                            ForEach(camera.mode.resolutions) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Text("超级月亮有 12MP / 24MP / 48MP 三档，但超分按「输出长边 ≤ 母版 2 倍」封顶：48MP 档实际长边约 6000px（约 1.5 倍），100MP 档会自动压到 64MP。月盘是内置母版画出来的，往上继续拉只是把同一张贴图铺得更开、更糊。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle("AI 超清（关＝直接黑底 + 内置月面，不放大）", isOn: Binding(
                            get: { camera.tuning.moonSuperResolution },
                            set: { camera.setMoonSuperResolution($0) }
                        ))
                    Text("关（默认）：黑底 + 内置满月直接铺在原图月亮或圆形光源的位置上，大小与位置都照原图，按拍摄分辨率出片，不放大、不二次锐化。开：合成图上继续跑 AI 超分（边长仍封顶 2 倍）。与「随机清晰度」互斥——开这个会自动关掉那个。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("月亮清晰度", selection: Binding(
                            get: { camera.tuning.moonClarity },
                            set: { camera.tuning.moonClarity = $0 }
                        )) {
                            ForEach(MoonClarity.allCases) { clarity in
                                Text(clarity.title).tag(clarity)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("三档用的是三张不同的内置月面母版，不是同一张图改滑杆。标准：柔和、颗粒轻，随手拍最自然；超高清：月海与环形山壁更密更硬；极清：辐射纹与环形山壁最密，最经得起放大看。当前：\(camera.tuning.moonClarity.title)——\(camera.tuning.moonClarity.detail)。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Picker("识别强度（白色光源）", selection: Binding(
                            get: { camera.tuning.moonRecognitionSensitivity },
                            set: { camera.tuning.moonRecognitionSensitivity = $0 }
                        )) {
                            ForEach(1...5, id: \.self) { level in
                                Text(level == 5 ? "5 超灵敏" : "\(level)").tag(level)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("只认白色（低饱和）的圆形光源，暖黄路灯、彩色灯带不算。五档改的是同一套判据的宽严：亮度门槛、允许色度、圆度与填充下限、白像素占比。1 档只认干净的白月；3 档默认；5 档超灵敏——偏灰、偏暗、被薄云压过的圆光源也能认出来。识别不到就按普通照片出片，不硬贴月亮。当前：\(camera.tuning.moonRecognitionSensitivity) 档。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Picker("生成方式", selection: Binding(
                            get: { camera.tuning.moonGenerationMode },
                            set: { camera.tuning.moonGenerationMode = $0 }
                        )) {
                            ForEach(MoonGenerationMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("识别后生成：先在原图里找圆形光源，把月亮画在光源真实位置（圆心和半径都照原图），并按对齐分校验——没对准就自动重来两次，两次都不齐才退成居中。直接生成：不找光源，直接出一幅居中的黑底满月。当前：\(camera.tuning.moonGenerationMode.title)——\(camera.tuning.moonGenerationMode.detail)。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle("每次随机白平衡 ±10", isOn: $camera.tuning.moonRandomWhiteBalance)
                        Text("打开后每次拍摄给整轮月亮一个 −10…+10 的色温偏移：负值偏冷（偏蓝）、正值偏暖（偏黄）。整盘一起偏，不会出现局部色差。关掉就是中性灰白。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle("随机清晰度（母版的 75%–200%）", isOn: Binding(
                            get: { camera.tuning.moonRandomClarity },
                            set: { camera.setMoonRandomClarity($0) }
                        ))
                        Text("关（默认）：固定 100%，母版原样，既不锐化也不软化。开：每张在 75%–200% 之间随机（压画质/提画质）。与「AI 超清」互斥——开这个会自动关掉那个。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("打开后每次成片的清晰度在母版 75%–200% 之间随机：低于 100% 先把母版做盒式软化（压画质），高于 100% 用 unsharp 加强细节与对比（提画质），锐化强度也跟着这一档缩放。关掉就是固定 200%。母版本身只有 1024，200% 是锐化与对比换来的观感，不是真多出像素。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section("曝光与对焦") {
                    Slider(value: Binding(get: { Double(camera.tuning.exposureBias) }, set: { camera.updateExposureBias(Float($0)) }), in: -4...4, step: 0.1) {
                        Text("曝光补偿")
                    } minimumValueLabel: { Text("-4") } maximumValueLabel: { Text("+4") }
                    Toggle("手动 ISO / 快门", isOn: $camera.tuning.manualExposureEnabled)
                    if camera.tuning.manualExposureEnabled {
                        Slider(value: Binding(get: { Double(camera.tuning.iso) }, set: { camera.tuning.iso = Float($0) }), in: 25...1600, step: 25) { Text("ISO \(Int(camera.tuning.iso))") }
                        Slider(value: $camera.tuning.shutterSeconds, in: 0.0005...0.5) { Text("快门 \(shutterLabel)") }
                    }
                    Toggle("手动白平衡", isOn: $camera.tuning.manualWhiteBalanceEnabled)
                    if camera.tuning.manualWhiteBalanceEnabled {
                        Slider(value: Binding(get: { Double(camera.tuning.whiteBalanceKelvin) }, set: { camera.tuning.whiteBalanceKelvin = Float($0) }), in: 2500...9000, step: 100) { Text("色温 \(Int(camera.tuning.whiteBalanceKelvin))K") }
                    }
                    Toggle("手动焦距位置", isOn: $camera.tuning.manualFocusEnabled)
                    if camera.tuning.manualFocusEnabled {
                        Slider(value: Binding(get: { Double(camera.tuning.focusPosition) }, set: { camera.tuning.focusPosition = Float($0) }), in: 0...1) { Text("焦距位置 \(String(format: "%.2f", camera.tuning.focusPosition))") }
                    }
                }

                Section("超分处理") {
                    Picker("保存格式", selection: $camera.tuning.jpegInsteadOfHEIF) {
                        Text("HEIF（较小）").tag(false)
                        Text("JPEG（兼容）").tag(true)
                    }
                    Text("锐化与降噪的强度都移到上面「锐化去噪 · 强度调节」里，这里只放保存格式，不再有重复滑杆。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("辅助") {
                    Toggle("九宫格", isOn: $camera.showGrid)
                    Picker("定时拍摄", selection: $camera.timerSeconds) {
                        ForEach([0, 2, 5, 10], id: \.self) { Text($0 == 0 ? "关闭" : "\($0) 秒").tag($0) }
                    }
                }

                Section("真实画质说明") {
                    Text("界面倍率是等效焦距：0.5× 走超广角原生，1× 走广角原生，5× 走 5× 长焦原生；倍率会按机型真实的镜头基准换算，不再出现“显示 1×、画面是 0.5×”。普通拍照超过 5× 后固定长焦基础并做软件裁切（成片裁切上限 12×，其余交给超分），200× 等于 5× 加 40× 裁切，不存在 200× 光学镜头。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("主界面像素行包含 12／24／48／50／64／100MP；超级像素（高像素）有 200MP 与 400MP 两档，镜头档位为 0.5×／1×／5×，以最大可用尺寸采集后超分再上采样到目标像素。400MP 画布约 1.6 GB，设备内存不足时会自动按 200MP 输出并在提示里写明；超过 16384 像素单边的成片超出 HEIF 单帧上限，会直接用 JPEG 保存。拍摄不再校验“目标原生镜头是否就位”，按下快门即拍，拍完直接超分。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("超级月亮锁定 5×，进入模式不再锁定对焦（虚拟多摄上强制锁焦会导致闪退），生成式模型会推测环形山纹理，推测内容会在界面和 EXIF 中标记。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("EXIF 拍摄信息") {
                    Text("保留原图的设备、镜头、时间、曝光、ISO、焦距及已有定位信息；更新超分后的像素尺寸与方向，并在 UserComment 写入模式、模型、原生倍率、裁切倍率、输出尺寸和融合帧数。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("拍摄参数")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { refreshBackupStats() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        camera.applyTuning()
                        dismiss()
                    }
                }
            }
        }
    }

    private var shutterLabel: String {
        camera.tuning.shutterSeconds < 1 ? "1/\(max(1, Int(1 / camera.tuning.shutterSeconds)))s" : "\(camera.tuning.shutterSeconds)s"
    }

    private var backupSummary: String {
        guard backupCount > 0 else {
            return "当前没有兜底副本：照片直接写进系统相册，App 沙盒里不额外占空间。"
        }
        return "当前有 \(backupCount) 张兜底副本，占用 \(formattedBytes(backupBytes))。"
    }

    private func formattedBytes(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    private func refreshBackupStats() {
        let stats = PhotoBackupStore.cameraBackupStats()
        backupCount = stats.count
        backupBytes = stats.bytes
    }
}

/// 模型二级列表：每行完整显示条目名、真实度、速度与用途，长文本自动换行，绝不截断。
struct ModelPickerList: View {
    let mode: CaptureMode
    @Binding var selection: SuperResolutionModelDefinition

    var body: some View {
        List {
            // 六个模式分组：组标题写"模式 · 轻重度"，组内按"先速度、后效果"排，
            // 每行下面写清楚速度与效果，选中后立刻作用于这个模式的处理链路。
            ForEach(ModelLane.allCases) { lane in
                let items = mode.models.filter { $0.lane == lane }
                if !items.isEmpty {
                    Section {
                        ForEach(items.sorted(by: { lhs, rhs in
                            if lhs.speedRank != rhs.speedRank { return lhs.speedRank > rhs.speedRank }
                            return lhs.detailRank > rhs.detailRank
                        })) { model in
                            Button {
                                selection = model
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(model.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text("速度 \(model.speedLabel) \(model.speedStars) · 效果 真实度 \(model.detailStars)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text("\(model.summary) · \(model.scale)× 原生倍率")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: model.id == selection.id ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(model.id == selection.id ? Color.accentColor : Color.secondary)
                                        .padding(.top, 2)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text(lane.headline)
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("\(mode.title) 模型")
        .navigationBarTitleDisplayMode(.inline)
    }
}


/// 实时超清可选的 10 款快速模型。名字全部来自真实权重目录，没有占位项。
struct RealtimeModelList: View {
    @Binding var selection: String

    var body: some View {
        List {
            ForEach(SuperResolutionModelDefinition.realtimeModels) { model in
                Button {
                    selection = model.id
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.displayName)
                                .font(.subheadline.weight(.semibold))
                            Text(model.summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("速度 \(model.speedRank)/5 · 细节 \(model.detailRank)/5 · \(model.family)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if SuperResolutionModelDefinition.realtimeModel(id: selection)?.id == model.id {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.yellow)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.plain)
        .navigationTitle("实时超清模型")
        .navigationBarTitleDisplayMode(.inline)
    }
}
