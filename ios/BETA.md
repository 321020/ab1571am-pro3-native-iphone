# 耳机固件助手 · TestFlight 内测资料

用于 0.2.0 的 App Store Connect 录入。这里是待填写的资料，未代表任何开发者账户创建 App 或提交审核。

## 新建 App

| 字段 | 建议值 |
|---|---|
| 平台 | iOS |
| 名称 | EarbudLab 耳机固件助手 |
| 首选语言 | 简体中文 |
| Bundle ID | `xyz.helious.earbudlab` |
| SKU | `EARBUDLAB-PRO3-IOS` |
| 版本 | `0.2.0` |
| 设备 | iPhone，最低 iOS 16.0 |
| 收费 | 免费，无登录、内购和订阅 |
| 反馈邮箱 | 由账号持有人填写实际可收到邮件的地址 |
| 隐私政策 | [耳机固件助手隐私说明](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/blob/main/ios/PRIVACY.md) |
| 支持 | [使用与排查](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/blob/main/ios/SUPPORT.md) |

名称与 Bundle ID 可用性以账号获批后的注册结果为准。若已有同一个 App 记录，应沿用其 Bundle ID 和 SKU。名称有冲突时可改为“EarbudLab 双耳工具”。若更改 Bundle ID，应同步 GitHub 的 `IOS_BUNDLE_ID`，重新生成匹配的分发描述文件。

## Beta 版 App 描述

耳机固件助手帮助第三方 Pro 3 用户查看两耳电量、主控版本和安装状态，分别保存双耳完整备份，并按设备兼容性更新或恢复主控。只接受通过校验的固定成品包。检测和备份无需账号，写入和安装分别由你确认。

本次是 iPhone 内测版。蓝牙音频连接成功后，设备仍可能不提供可用的诊断通道。App 不适用于原装 AirPods，与 Apple 及耳机制造商没有隶属关系。

## 测试内容

1. 无耳机时先打开使用指南和示例报告。两者都不应请求蓝牙权限。
2. 在 iPhone 设置中连接两耳。回到 App 点“连接耳机”，确认授权、列出设备、双耳识别和电量显示。
3. 首轮真机测试建议只做检测和备份。把 ZIP 存到“我的 iPhone”，检查能否重新载入。不要发送备份文件。
4. 仅在有备用样机并了解失败风险时测试写入。保持双耳电量充足，暂停播放，结束通话，保持前台。写入后单独确认安装，重启后重新连接复核。如果结果不明确，只做复核，不要重复提交。
5. 反馈 iPhone 型号、iOS 版本、App 构建号、失败步骤和错误文字。请遮盖设备名称、蓝牙地址、序列号和个人信息。

## 供内部测试负责人核对

- 版本名不等于安装结果。两个成品包可能有相同的版本号，复核还需要实际主控校验值和两耳完成状态。
- 使用系统 HTTPS，使用 CryptoKit 计算 SHA-256 完整性摘要。没有自建加密通信协议。由账户持有人按实际软件、固件和分发地区完成 Apple 出口合规问答。
- 诊断报告和 ZIP 由用户决定是否导出。ZIP 含敏感的设备数据，不收集原始备份进行反馈。
- 请按 [Apple 的测试信息说明](https://developer.apple.com/help/app-store-connect/test-a-beta-version/provide-test-information/) 填写 Beta 描述和反馈邮箱，再按[内部测试员说明](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/)分配构建。内部专用构建不用于外部测试或正式销售。
