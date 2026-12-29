import SwiftUI

struct CameraSettingsView: View {
    @EnvironmentObject private var camera: CameraController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("超分模型") {
                    if camera.mode == .moon {
                        Text("Real-ESRNet · 非生成式真实超分 · 4×")
                        Text("超级月亮独立固定此模型，减少虚构月面纹理。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("模型", selection: $camera.selectedModel) {
                            ForEach(SuperResolutionModelDefinition.all) { model in
                                Text(model.displayName).tag(model)
                            }
                        }
                        .pickerStyle(.menu)
                        Text("\(camera.selectedModel.family) · \(camera.selectedModel.scale)× 原生倍率")
                            .font(.caption)
                        Text(camera.selectedModel.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("一次只加载所需模型；大模型处理高像素照片需要更长时间。")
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
                    Text("0.5×、1×、5× 等光学范围由系统相机切换；2× 与高倍率主要依赖裁切。200× 是数码变焦，超分可改善边缘与可辨认度，但不能恢复传感器没有记录到的真实细节。月亮模式不生成虚假月面。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("100MP／200MP 固定主摄 1×、最高 48MP 采集；处理期间请保持应用在前台并连接散热良好的环境。")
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
