# 清月相机 LumaMoonCamera

面向描述文件中登记的 iPhone 的原生 SwiftUI 相机。仅拍照，不录像；图像和模型均在设备本地处理，不上传照片。

## 功能

- 超级月亮 / 拍照 / 超级像素三模式，顶部按钮或左右滑动切换，切模式自动换该模式可用模型。
- 0.5×–300× 对数非线性变焦；按住变焦胶囊展开半圆轮盘，在弧线上滑动连续变焦，松手自动收起；档位轻震。
- 显示倍率与设备倍率在启动时校准一次：用 1.0× 实际接管的是哪颗镜头反推基准，1× 不会再用 0.5× 的画面，2× 也不会再用 1×。
- 硬件变焦范围之外的预览与成片同步中心裁切；极端裁切把前置裁切限制在 12×，避免把噪点放大成糊块。
- 12MP / 24MP / 48MP / 50MP / 64MP / 100MP 主界面一行可选；超级像素只保留 200MP 一档，并可切 0.5× / 1× / 5× 三颗原生镜头。
- 采集格式固定为变焦友好的约 12MP 档，高像素成片由超分母版上采样产出：变焦时不重配置 session，点高倍档位和 10× 以上不再卡死。
- 二十款可选择的 Core ML 超分模型（拍照 20、超级像素 10、超级月亮 10），128px 重叠分块推理、边缘像素延伸、非有限输出拦截，生成式模型在高倍失败时自动回退到保守模型。
- 月亮模式三帧拍摄、2048px 工作尺寸内 Vision 平移对齐与融合，流式解码三帧原图避免全尺寸内存峰值，独立使用 Real-ESRGAN 4×。
- 应用内相册页：左右滑动翻页、左上返回、消除反光 / AI 二次超清 / 微距增强各 10 档，按精细度排序并显示处理进度；处理完成的成片直接写进系统相册。
- 超级像素不再校验“原生镜头是否就位”，按下快门就拍，拍完立即跑超分。
- 闪光灯、曝光补偿、ISO、快门、白平衡、焦距位置、降噪、锐度、网格、水平仪、定时和 HEIF/JPEG。
- 提高内存上限 entitlement、分块写入、超分画布上限 48MP、内存/模型/编码失败提示与兼容增强降级。
- 相册写入失败时生成唯一应用备份文件，可在拍摄页导出，也可通过系统文件共享取回；写入系统相册成功后同时在应用内 `清月照片` 留一份。

## 真实能力边界

300× 是数码变焦，不是 300× 光学变焦。超分能改善边缘和可辨认度，但无法恢复传感器未记录的真实细节；光照、大气、手持抖动和对焦都会影响结果。应用不会生成虚假月面。100MP / 200MP 处理耗时较长，请保持应用在前台。

“不会闪退”无法仅靠云端构建对所有场景作绝对保证。云端已对二十款模型逐一执行真实单块和小高倍裁切推理，并检查默认模型多分块拼接；真机相机、连续拍摄、长时 200MP 热态、300× 和月亮实拍仍需在所登记 iPhone 上验收。

## GitHub Actions 构建

工作流 `.github/workflows/build-ipa.yml` 在 macOS 上安装转换依赖、下载官方权重、转换二十款 Core ML 模型、运行测试、签名并导出 IPA。

需要以下 Actions secrets：

- `BUILD_CERTIFICATE_BASE64`：p12 的 Base64。
- `BUILD_PROVISION_PROFILE_BASE64`：mobileprovision 的 Base64。
- `P12_PASSWORD`：p12 密码。
- `KEYCHAIN_PASSWORD`：临时构建钥匙串密码。

证书和描述文件不进入 Git 历史。构建成功后 IPA、`SHA256SUMS.txt` 和 `model-report.json` 直接发布到 `v1.3.0` Release，不使用中间 Actions artifacts。

## v1.3.0 修复清单

- 变焦交互回到按住展开半圆轮盘、弧线滑动、松手收起。
- 启动时用一次 1.0× 实拍观察校准设备基准，修掉“1× 实际用 0.5×、2× 实际用 1×”。
- 采集尺寸固定约 12MP，变焦与切模式不再改 `maxPhotoDimensions`；这是点高倍档位、10× 以上卡死的根因。
- 超级像素可用 0.5× / 1× / 5× 三颗镜头，200MP 由超分母版上采样。
- 去掉原生镜头校验与“目标原生镜头尚未就位”提示，直接拍摄后超分。
- 月亮模式进入闪退（虚拟多摄上锁焦 + 切采集格式）已修。
- 相册处理完成的照片直接写入系统相册。

## 已完成的云端验收

- 构建：<https://github.com/huangjiongdi/LumaMoonCamera/actions/runs/52748967509>。
- 发布：<https://github.com/huangjiongdi/LumaMoonCamera/releases/tag/v1.2.0>。
- 应用版本 1.2.0（Build 4）；编译与逻辑测试 0 失败，二十模型真实单块/小裁切推理、默认模型多分块拼接、色带顺序、极小裁切、月亮工作尺寸、0.5× 映射、变焦请求合并、高像素预算、EXIF 合并写出和备份文件恢复均通过。
- 精度策略：`SwinIR_Real_x2`、`SwinIR_Real_x4_GAN`、`SwinIR_Real_x4_PSNR`、`SwinIR_Classical_x4` 使用 FLOAT32 并关闭低精度累加，避免 Swin 注意力在 FP16 下输出 NaN；其余十六款使用 FLOAT16 走 Neural Engine。
- 模型替换记录：IMDN 权重无法被 coremltools 转换（`UnsupportedModelError`），已换成同门的 `SwinIR_Lightweight_x4`，仍是真实官方权重，不占用重复文件。
- Archive、Ad Hoc 导出、代码签名严格校验、应用标识与描述文件匹配、二十个 `.mlmodelc` 数量检查及 IPA ZIP 完整性检查均通过。
- IPA SHA-256：`4c41a98d1d960b19323b58b6f921866d9089c1bf4e3a4aaf7bc907bb82cd255c`，大小 426,016,759 字节。
- 安装需要相机权限与相册“仅添加照片”权限；描述文件和签名证书有效至 2027-01-08，实际可用性以 Apple 签名服务状态为准。

## 模型与许可以及复现

模型 ID、官方权重地址和 SHA-256 记录在构建产物 `model-report.json`；转换入口为 `Scripts/convert_models.py`。许可证位于 `LumaMoonCamera/Resources/Licenses`。更多来源见 `MODEL_SOURCES.md`。

```bash
python -m pip install -r Scripts/requirements.txt
python Scripts/convert_models.py
brew install xcodegen
xcodegen generate --spec project.yml
```
