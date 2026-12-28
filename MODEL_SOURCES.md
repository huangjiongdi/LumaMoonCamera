# 模型来源

构建脚本只从以下官方项目或官方 Release 下载权重；不把第三方重新打包的模型当作官方模型。

| 应用内模型 | 官方来源 |
|---|---|
| RFDN | https://github.com/njulj/RFDN |
| Real-ESRGAN Compact / RRDB / Real-ESRNet | https://github.com/xinntao/Real-ESRGAN |
| SwinIR Lightweight / Real | https://github.com/JingyunLiang/SwinIR |
| Swin2SR | https://github.com/mv-lab/swin2sr |
| BSRNet / BSRGAN | https://github.com/cszn/KAIR || Swift-SRGAN | https://github.com/Koushik0901/Swift-SRGAN |

架构加载使用 https://github.com/chaiNNer-org/spandrel ；Core ML 转换使用 Apple coremltools。

各模型文件是独立训练的 checkpoint。部分模型共享网络架构家族，但不是把同一个文件改名重复打包。精确 URL 与哈希见 `Scripts/convert_models.py` 和构建报告。
