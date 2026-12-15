# AB1571AM Pro 3 原生 iPhone 功能复现材料

## 当前入口 · Helious Studio

[主站](https://www.helious.xyz/pro3/)与 iOS 1.11.0（12）默认使用本站部署的 [AirReps Studio](https://github.com/airpodsreplicas/airreps-studio/tree/e482bed65e122eca2c1f2f9c7d2f7b606fcc23a0)。感谢 AirReps 公开项目源码。[上游许可](studio/AIRREPS-LICENSE)和[第三方声明](https://www.helious.xyz/pro3/NOTICE.txt)保留在项目和网站中。可先用[模拟耳机](https://www.helious.xyz/pro3/?demo=tb)查看操作界面。

- iPhone 版沿用 EarbudLab 的应用标识，支持 iOS 16 及以上，通过 Core Bluetooth 连接低功耗蓝牙设备，无需另装浏览器。依赖经典蓝牙串口的型号仍需电脑。应用内置本次构建核对过的页面和固件目录，网站后续更新不会自动替换应用内的文件。
- 如果上次升级已提交但还没复核，网站和 iOS 都保留原来的核验入口。请先检查双耳的实际状态，避免重复提交。旧版网页可从 [R1](https://www.helious.xyz/pro3/r1.html) 打开。
- 下文的三份固定固件、原版回退、实机记录及旧版说明仅对应早期 Pro 3 项目。Studio 的目录项、模拟演示和旧版成功记录，都不能证明当前包在每个硬件批次上已经实测通过。

### 在 Mac 上验证 iOS 构建

在干净的检出目录中选择 Xcode 27.2，按下面的顺序运行。第一次构建需要网络。脚本会核对[原始资源](studio/assets.json)与[应用内资源](studio/mobile-assets.json)的 SHA-256。若文件发生变化，请先复核上游提交和网站版本。此流程不需要签名凭据。

```sh
git clone --no-checkout https://github.com/airpodsreplicas/airreps-studio.git community
git -C community checkout --detach e482bed65e122eca2c1f2f9c7d2f7b606fcc23a0
python3 -B studio/bundle.py
bash ios/scripts/build-mac.sh
```

## 早期 Pro 3 实验记录

这份材料记录一副第三方 Pro 3 耳机的固件实验，并提供精确镜像校验、单字节补丁生成器、升级包生成器和 Android 辅助程序源码。样本构建为 `2026/10/12 15:44:12 GMT +08:00`，升级版本为 `V310.1.865.11`。

设备所有者已确认原生降噪／通透控制、耳机柄与系统状态同步可用。设备信息上报调整后，普通重连未恢复顶部卡片；在 iPhone 忽略设备并重新配对后，顶部图片、卡片和连接弹窗出现。

**已知未解决问题：充电仓电量通常只在取出耳机、配对时出现，其他时候大多不显示，与 Pro 2 不同。**不能把卡片出现等同于电量行为已经完整恢复。

## 旧版 R1 默认版本

2026 年 12 月 14 日发布的 [R1 页面](https://www.helious.xyz/pro3/r1.html)预选 **iPhone 原生控制弹窗版**，仍可手动选择此前的原生控制版和原版回退。弹窗版已在一副第三方 Pro 3 上刷写，重启后逐耳完整读回与成品载荷一致，机主确认 iPhone 出现弹窗。其他设备和配对环境的表现仍需验证。这里的旧单字节生成工具只对应此前的原生控制版，不能生成新的弹窗版。当时的网页与 iOS 客户端使用相同的三份固定成品。本地实验工具单独说明。

## 旧版材料与排障入口

- [R1 网页固件助手](https://www.helious.xyz/pro3/r1.html) · [Web v14 源码](web/README.md) · [排障与兼容性判断](web/DIAGNOSTICS.md) · [排障服务](web/server/README.md)
- [上一版 Web v13 下载与校验文件](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/releases/tag/web-diagnostics-v13)（网页和服务端源码，含合成测试，不含固件、用户资料或密钥）
- [旧版 iOS 耳机固件助手与真机验证说明](ios/README.md)（免费，TestFlight 内部测试）
- [内测录入资料](ios/BETA.md) · [隐私说明](ios/PRIVACY.md) · [支持与排查](ios/SUPPORT.md)
- [TestFlight 内测准备、签名和上传](ios/TESTFLIGHT.md) · [手动运行工作流](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/actions/workflows/testflight.yml)
- [完整刷写指南](docs/刷写指南.md)
- [已知问题与验证边界](docs/known-issues.md)
- [精确固件配置](profile.json)
- [参考资料与依赖说明](THIRD_PARTY_NOTICES.md)

**旧版 iPhone 固件助手**只从[项目网站](https://www.helious.xyz/pro3/)下载三份已核验的固定成品包之一。用户 ZIP 仅用于备份、核对设备与选择目标，App 不会从中修改或生成安装包。iPhone 诊断服务、换耳和安装仍待真机验证。

## 早期 Android 实验复现

以下内容属于独立的历史实验工具链。公开源码包不包含原始或修改后的完整固件、双耳完整备份、设备标识、配对数据、厂商 SDK 二进制文件，或绑定私人蓝牙地址的 APK。历史离线工具需要使用自己的完整备份。

只有精确哈希匹配的镜像才被工具接受。同芯片、同外壳、相同版本文字都不能代替这个检查。不要删除校验，也不要使用另一副耳机的备份。

## 内容

| 路径 | 用途 |
| --- | --- |
| `tools/firmware_tool.py` | 离线核对双耳备份并生成升级包与原版 MCU 回退包 |
| `tools/phone_file.py` | 以二进制方式导出备份和传入升级包，避免文本转码 |
| `tools/fetch_sdk.py` | 获取并核对指定版本的参考库 |
| `tools/build_helpers.py` | 构建绑定自己耳机地址的辅助程序，不安装、不连接设备 |
| `source/readonly` | 只读识别、备份和实际 MCU 哈希查询 |
| `source/fota` | 双耳检查、暂存、独立哈希核对和单次提交 |
| `source/metadata` | 仅调整本构建设备信息上报标志，保留缓存相邻字节 |

本次硬件流程在 Windows、一加 Android 13 与 iPhone 上完成。转交源码包含新增目标绑定和 MCU 哈希检查，已通过构建和离线校验，没有对工作中的耳机做重复刷写。实机回退、断电恢复、跨设备适用性和长期稳定性没有得到验证。

## 快速离线检查

```powershell
python .\tools\firmware_tool.py check .\own\connected.bin
```

完整生成与刷写必须按指南执行，先保存自己两耳的完整备份和各自清单，再生成候选包。未知镜像应停止分析，不能使用本工具强制刷写。
