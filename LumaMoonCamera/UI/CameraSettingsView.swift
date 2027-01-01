import Foundation
import SwiftUI

struct CameraSettingsView: View {
    @EnvironmentObject private var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @State private var backupCount = 0
    @State private var backupBytes = 0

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

                Section("变焦与镜头") {
                    Toggle("非线性变焦 · 开＝镜头丝滑交接", isOn: Binding(
                        get: { camera.tuning.nonlinearZoomEnabled },
                        set: { camera.setNonlinearZoom($0) }
                    ))
                    Text("关闭（默认）：0.5–0.9× 只锁超广角、1–4.9× 只锁主摄、5–300× 只锁长焦，跨段直接换镜头，切换是一下。打开：整台相机改接虚拟多摄像（三摄／双宽），从 0.5× 推到 300× 是连续的，跨镜头没有跳变。每次开或关都会重启会话并重新加载相机设备，画面会黑一下再回来。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("自适应镜头 · 开＝系统自动挑镜头", isOn: Binding(
                        get: { camera.tuning.adaptiveLensEnabled },
                        set: { camera.setAdaptiveLens($0) }
                    ))
                    Text("关闭（默认）：镜头只由倍率决定，不看距离。打开后按真实对焦距离分三档：贴得很近时 0.5–300× 全用超广角（长焦这个距离合不上焦）；常规距离 0.5–0.9× 超广角、1–300× 主摄；距离很远时 0.5–0.9× 长焦、1–4.9× 主摄、5–300× 长焦。可以和上面的非线性变焦一起开：两个都开就是又按距离挑镜头、交接又丝滑；只开自适应不开非线性，换镜头是直接切。切换开关会重新加载相机会话（约一秒，画面黑一下），不需要退出 App。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("月相与月面纹理") {
                    Picker("月面形状以谁为准", selection: $camera.tuning.moonPhasePriority) {
                        ForEach(MoonPhasePriority.allCases, id: \.self) { priority in
                            Text(priority.title).tag(priority)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("优先实际拍摄（默认）：先读实拍里那颗圆形光源的亮面比例与盈亏方向，置信度够就用它，不够才退回当天月相。优先当日月相：一律按天文计算（朔望月 29.53 天）定形状，适合拍路灯、室内圆灯这类并非月亮的圆形光源。无论哪种，成片都是内置月面贴图按该相位用几何明暗界线合成，是模拟效果，不是传感器记录的真实环形山。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("月亮模式左下角会常驻一个月相标签：实拍识别成功写「实拍识别」，失败或过曝写「当日推算」。v11.1 起识别改用明暗界线最小二乘拟合（逐行找亮暗分界再拟余弦曲线），不再数亮像素，月海暗斑和边缘过曝不会再把相位读偏。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("月相库覆盖 0–360° 全相位：内置满月母版 + 连续几何界线合成，任意日期、任意拍到的亮面比例都能对上精确相位，不存在缺档；成片后再叠一次环形山锐化，让月海与环形山的层次看得出来。")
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

                Section("极致防抖（传感器反向抵消）") {
                    Toggle("极致防抖 · 20× 以上抵消手持摇动",
                           isOn: $camera.tuning.extremeStabilizationEnabled)
                        .onChange(of: camera.tuning.extremeStabilizationEnabled) { _ in
                            camera.setExtremeStabilization(camera.tuning.extremeStabilizationEnabled)
                        }
                    Text("打开后，20× 以上会以每秒 60 次读取手机姿态传感器，实时算出这一瞬间手持摇动了多少，再给一个等量相反的平移和微旋把它抵消：取景框里先反向对齐再显示，成片再按快门瞬间的残余量补一次，所以看到的就是稳的。画面允许慢一点（处理上限 2 秒），换的是极致稳定。关掉就完全不读传感器、单帧快出。")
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
                        Text("超级月亮只出 12MP 与 24MP：三帧对齐、月面增强和长焦裁切都吃内存，再往上只是纯上采样，不会多出任何真实月面信息。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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
            ForEach(mode.models) { model in
                Button {
                    selection = model
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.qualifiedName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(model.rankLine)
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
