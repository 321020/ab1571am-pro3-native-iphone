# AB1571AM Pro 3 原生 iPhone 功能复现材料

这份材料记录一副第三方 Pro 3 耳机的固件实验，并提供精确镜像校验、单字节补丁生成器、升级包生成器和 Android 辅助程序源码。样本构建为 `2026/10/12 15:44:12 GMT +08:00`，升级版本为 `V310.1.865.11`。

设备所有者已确认原生降噪／通透控制、耳机柄与系统状态同步可用。设备信息上报调整后，普通重连未恢复顶部卡片；在 iPhone 忽略设备并重新配对后，顶部图片、卡片和连接弹窗出现。

**已知未解决问题：充电仓电量通常只在取出耳机、配对时出现，其他时候大多不显示，与 Pro 2 不同。**不能把卡片出现等同于电量行为已经完整恢复。

## 主站默认版本

2026 年 12 月 14 日起，[主站](https://www.helious.xyz/pro3/)预选 **iPhone 原生控制弹窗版**，仍可手动选择此前的原生控制版和原版回退。弹窗版已在一副第三方 Pro 3 上刷写，重启后逐耳完整读回与成品载荷一致，机主确认 iPhone 出现弹窗。其他设备和配对环境的表现仍需验证。这里的旧单字节生成工具只对应此前的原生控制版，不能生成新的弹窗版。主站与 iOS 客户端使用相同的三份固定成品；本地实验工具单独说明。

## 使用入口

- [网页固件助手](https://www.helious.xyz/pro3/) · [Web v14 源码](web/README.md) · [排障与兼容性判断](web/DIAGNOSTICS.md) · [排障服务](web/server/README.md)
- [上一版 Web v13 下载与校验文件](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/releases/tag/web-diagnostics-v13)（网页和服务端源码，含合成测试，不含固件、用户资料或密钥）
- [iOS 耳机固件助手与真机验证说明](ios/README.md)（免费，TestFlight 内部测试）
- [内测录入资料](ios/BETA.md) · [隐私说明](ios/PRIVACY.md) · [支持与排查](ios/SUPPORT.md)
- [TestFlight 内测准备、签名和上传](ios/TESTFLIGHT.md) · [手动运行工作流](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/actions/workflows/testflight.yml)
- [完整刷写指南](docs/刷写指南.md)
- [已知问题与验证边界](docs/known-issues.md)
- [精确固件配置](profile.json)
- [参考资料与依赖说明](THIRD_PARTY_NOTICES.md)

**iPhone 用户**请从上方 iOS 入口开始。App 只从[项目网站](https://www.helious.xyz/pro3/)下载三份已核验的固定成品包之一。用户 ZIP 仅用于备份、核对设备与选择目标，App 不会从中修改或生成安装包。iPhone 诊断服务、换耳和安装仍待真机验证。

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
