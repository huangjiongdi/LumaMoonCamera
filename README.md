# 清月相机 LumaMoonCamera

面向描述文件中登记的 iPhone 的原生 SwiftUI 相机。仅拍照，不录像；图像和模型均在设备本地处理，不上传照片。

## 功能

- 超级月亮 / 拍照 / 超级像素三模式，顶部按钮或左右滑动切换。
- 0.5×–200× 对数非线性变焦，半圆变焦环与档位轻震。
- 硬件变焦范围之外的预览与成片同步中心裁切。
- 12MP / 24MP / 48MP；超级像素固定主摄 1×、最高 48MP 采集并输出 100MP / 200MP。
- 十款可选择的 Core ML 超分模型，单模型加载、128px 重叠分块推理。
- 月亮模式三帧拍摄、Vision 平移对齐、亮度融合、月面检测和裁切增强。
- 闪光灯、曝光补偿、ISO、快门、白平衡、焦距位置、降噪、锐度、网格、定时和 HEIF/JPEG。
- 提高内存上限 entitlement、分块写入、内存/模型/编码失败提示与兼容增强降级。

## 真实能力边界

200× 是数码变焦，不是 200× 光学变焦。超分能改善边缘和可辨认度，但无法恢复传感器未记录的真实细节；光照、大气、手持抖动和对焦都会影响结果。应用不会生成虚假月面。100MP / 200MP 处理耗时较长，请保持应用在前台。

“不会闪退”无法仅靠云端构建对所有场景作绝对保证。云端已对十款模型逐一执行真实单块推理，但真机相机、连续拍摄、长时 200MP 热态、200× 和月亮实拍仍需在所登记 iPhone 上验收。

## GitHub Actions 构建

工作流 `.github/workflows/build-ipa.yml` 在 macOS 上安装转换依赖、下载官方权重、转换十款 Core ML 模型、运行测试、签名并导出 IPA。

需要以下 Actions secrets：

- `BUILD_CERTIFICATE_BASE64`：p12 的 Base64。
- `BUILD_PROVISION_PROFILE_BASE64`：mobileprovision 的 Base64。
- `P12_PASSWORD`：p12 密码。
- `KEYCHAIN_PASSWORD`：临时构建钥匙串密码。

证书和描述文件不进入 Git 历史。构建成功后 IPA、`SHA256SUMS.txt` 和 `model-report.json` 直接发布到 `v1.0.0` Release，不使用中间 Actions artifacts。

## 已完成的云端验收

- 构建：<https://github.com/huangjiongdi/LumaMoonCamera/actions/runs/52511260448>。
- 发布：<https://github.com/huangjiongdi/LumaMoonCamera/releases/tag/v1.0.0>。
- 5 项测试 0 失败、0 跳过；其中一项对十款内置模型逐一执行真实单块推理并生成目标图像。
- Archive、Ad Hoc 导出、代码签名严格校验、应用标识与描述文件匹配、十个 `.mlmodelc` 数量检查及 IPA ZIP 完整性检查均通过。
- IPA SHA-256：`7e2dca28f2a87cf80edee4aaaae9e7a8d6100ba28ff0fac4b74c5b6860aa5718`。
- 安装需要相机权限与相册“仅添加照片”权限；描述文件和签名证书有效至 2027-01-08，实际可用性以 Apple 签名服务状态为准。

## 模型与许可以及复现

模型 ID、官方权重地址和 SHA-256 记录在构建产物 `model-report.json`；转换入口为 `Scripts/convert_models.py`。许可证位于 `LumaMoonCamera/Resources/Licenses`。更多来源见 `MODEL_SOURCES.md`。

```bash
python -m pip install -r Scripts/requirements.txt
python Scripts/convert_models.py
brew install xcodegen
xcodegen generate --spec project.yml
```
