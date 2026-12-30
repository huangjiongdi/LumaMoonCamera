# 模型来源与许可证

构建脚本从以下官方项目或官方 Release 下载二十个独立训练权重，不把同一文件改名重复打包。普通拍照可选 20 款，超级像素和超级月亮各使用基础 10 款；相册的二次超清与微距增强复用同一批真实权重并按精细度排序。精确 URL、文件 SHA-256 和转换结果写入构建产物 `model-report.json`。

| 应用内模型 | 原生倍率 | 官方来源 | 仓库许可证 |
|---|---:|---|---|
| RFDN_AIM | 4× | https://github.com/njulj/RFDN | MIT |
| BSRNet_x4 | 4× | https://github.com/cszn/KAIR | MIT |
| RealESRGAN_Compact | 4× | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| RealESRGAN_x4plus | 4× | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| RealESRNet_x4plus | 4× | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| SwinIR_Lightweight_x2 | 2× | https://github.com/JingyunLiang/SwinIR | Apache-2.0 |
| SwinIR_Lightweight_x4 | 4× | https://github.com/JingyunLiang/SwinIR | Apache-2.0 |
| SwinIR_Real_x2 | 2× | https://github.com/JingyunLiang/SwinIR | Apache-2.0 |
| Swin2SR_Lightweight_x2 | 2× | https://github.com/mv-lab/swin2sr | Apache-2.0 |
| BSRGANx2 | 2× | https://github.com/cszn/KAIR | MIT |
| SwiftSRGAN_x2 | 2× | https://github.com/Koushik0901/Swift-SRGAN | CC0-1.0 |
| RealESRGAN_x2plus | 2× | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| RealESRGAN_Anime6B_x4 | 4× | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| RealESRGeneral_WDN_x4 | 4× | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| SwinIR_Real_x4_GAN | 4× | https://github.com/JingyunLiang/SwinIR | Apache-2.0 |
| SwinIR_Real_x4_PSNR | 4× | https://github.com/JingyunLiang/SwinIR | Apache-2.0 |
| SwinIR_Classical_x4 | 4× | https://github.com/JingyunLiang/SwinIR | Apache-2.0 |
| Swin2SR_Classical_x4 | 4× | https://github.com/mv-lab/swin2sr | Apache-2.0 |
| Swin2SR_Realworld_x4 | 4× | https://github.com/mv-lab/swin2sr | Apache-2.0 |
| BSRGANx4 | 4× | https://github.com/cszn/KAIR | MIT |

架构加载使用 [Spandrel](https://github.com/chaiNNer-org/spandrel)（MIT），Core ML 转换使用 Apple `coremltools`。Swin 系列仅为固定的 128×128 输入预计算注意力掩码；转换脚本会用原模型输出做数值一致性检查，不改变权重或模型种类。

精度策略：`SwinIR_Real_x2`、`SwinIR_Real_x4_GAN`、`SwinIR_Real_x4_PSNR`、`SwinIR_Classical_x4` 以 FLOAT32 转换，并在设备上关闭低精度累加，避免 Swin 的注意力在 FP16 下溢出成 NaN；其余模型使用 FLOAT16 走 Neural Engine。

所有模型都在设备本地运行。超分可以改善边缘、压缩伪影和视觉可辨认度，但生成式模型可能产生推测纹理，不能把输出当作传感器真实记录。需要较少推测纹理时优先选择 BSRNet、Real-ESRNet 或兼容增强。
