import SwiftUI

struct CameraSettingsView: View {
    @EnvironmentObject private var camera: CameraController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("超分模型 · \(camera.mode.title) \(camera.mode.models.count) 款") {
                    Picker("模型", selection: $camera.selectedModel) {
                        ForEach(camera.mode.models) { model in
                            Text(model.displayName).tag(model)
                        }
                    }
                    .pickerStyle(.menu)
                    Text("\(camera.selectedModel.family) · \(camera.selectedModel.scale)× 原生倍率")
                        .font(.caption)
                    Text(camera.selectedModel.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if camera.mode == .moon {
                        Text(camera.selectedModel.isGenerative ? "当前为生成式模型：环形山等细节属于模型推测，不是真实月面测量。需要保守结果可选择 Real-ESRNet。" : "当前为保守模型：较少生成纹理，但不会保证显现传感器未记录的细节。")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    }
                    Text("三个模式分别记忆模型选择；一次只加载当前模型。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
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
                    Slider(value: $camera.tuning.sharpening, in: 0...1) { Text("细节锐度 \(Int(camera.tuning.sharpening * 100))%") }
                    Slider(value: $camera.tuning.noiseReduction, in: 0...1) { Text("降噪强度 \(Int(camera.tuning.noiseReduction * 100))%") }
                    Picker("保存格式", selection: $camera.tuning.jpegInsteadOfHEIF) {
                        Text("HEIF（较小）").tag(false)
                        Text("JPEG（兼容）").tag(true)
                    }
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
                    Text("主界面像素行包含 12／24／48／50／64／100MP；超级像素（高像素）只保留 200MP 一档，镜头档位为 0.5×／1×／5×，以最大可用尺寸采集后超分到 200MP。拍摄不再校验“目标原生镜头是否就位”，按下快门即拍，拍完直接超分。")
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
}
