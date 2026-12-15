# EarbudLab 内部 TestFlight

本工程提供免费的 iPhone 双耳预检、备份、成品包写入与重启复核。没有登录和支付。iPhone 端尚需实机验证蓝牙分段和换耳，网页实测不能代替手机验证。签名和分发由 GitHub 托管的 macOS 运行器完成，Windows 也可以发起。

[运行 TestFlight 工作流](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/actions/workflows/testflight.yml) · [配置 testflight 环境](https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/settings/environments) · [App Store Connect](https://appstoreconnect.apple.com/apps)

## 准备一次

本轮准备的是免费内部测试包。App 名称建议、SKU、Beta 描述、测试内容和隐私页见[可填写资料](BETA.md)。申请中无需提供账号或密钥。获批后先确认团队和协议，再创建 App ID 与后台记录。App Store 正式上架需另行准备可提交的构建。

Windows 上可在仓库根目录运行 `pwsh -File ios/scripts/check-testflight.ps1`，核对 main 当前提交的构建结果、分支限制及缺少的配置项。此命令只读 GitHub，不读取密钥内容，不访问 Apple。配置完成后加 `-RequireSigning` 可检查是否具备运行 validate 的前提。

1. 在 [Apple Developer](https://developer.apple.com/account/) 确认团队会员已生效，由账户持有人处理必要协议。注册显式 App ID，默认使用 `xyz.helious.earbudlab`。如已注册其他 ID，在 GitHub 仓库的 Actions **Variables** 设置 `IOS_BUNDLE_ID`。该变量是仓库级的，免签检查也要用到。
2. 在 App Store Connect 新建 iOS App，使用同一个 Bundle ID。可自行选择可用的应用名和 SKU，例如 `EarbudLab-Pro3-iOS`。现有项目版本为 `0.2.0`。新建记录不等于提交正式审核。
3. 准备 Apple Distribution 证书和对应私钥，导出带密码的 `.p12`。仅有从 Apple 下载的 `.cer` 不足以签名。创建同一团队、同一 App ID、同一张证书的 **App Store Connect** 分发描述文件，下载 `.mobileprovision`。不使用开发或 Ad Hoc 描述文件。
4. 在“用户和访问”中打开“集成”，申请 API 访问并创建 App Store Connect **团队密钥**。保管好只可下载一次的 `AuthKey_XXXXXXXXXX.p8`，同时记录 Key ID 和 Issuer ID。使用团队授权的最低可用角色，例如能读取 App 和构建、上传构建的 Developer。团队密钥作用于团队中的所有 App，应妥善保管。勿使用个人密钥、Apple 登录密码、推送服务密钥或短信验证码。
5. 签名文件放在仓库之外。六个值只放在 GitHub 对应仓库的 `testflight` 环境，分支规则仅允许 `main`。不要发送到聊天、写入工作流、放进 Git 或上传为构建附件。

| 环境 Secret | 来源 |
| --- | --- |
| `IOS_DISTRIBUTION_P12_BASE64` | 带私钥的 Apple Distribution P12，完整文件转 Base64 |
| `IOS_DISTRIBUTION_P12_PASSWORD` | P12 导出密码，使用原值 |
| `IOS_PROFILE_BASE64` | App Store Connect 描述文件，完整文件转 Base64 |
| `ASC_KEY_ID` | 团队 API Key ID，通常为文件名的 10 位标识 |
| `ASC_ISSUER_ID` | 团队 Issuer ID，UUID 格式 |
| `ASC_KEY_P8_BASE64` | 团队 P8，整个文件连同 PEM 首尾转 Base64 |

### Windows 可选配置工具

在仓库根目录打开 PowerShell 7，用已登录并有该仓库管理权限的 GitHub CLI 运行。替换示例路径和 Issuer ID。首次运行仅检查文件形态，不上传、不要求密码。

```powershell
$settings = @{
    P12      = 'C:\Signing\AppleDistribution.p12'
    Provision = 'C:\Signing\EarbudLab.mobileprovision'
    P8       = 'C:\Signing\AuthKey_XXXXXXXXXX.p8'
    IssuerId = '替换为你的团队 Issuer ID'
    BundleId = 'xyz.helious.earbudlab'
}
.\ios\scripts\configure-testflight.ps1 @settings
```

确认目标仓库、团队和 Bundle ID 后，显式运行以下命令。它会通过隐藏输入询问 P12 密码，经 GitHub CLI 的标准输入逐项写入或覆盖上述六项环境 Secret，并设置仓库变量 `IOS_BUNDLE_ID`。不会触发构建。若中断，确保六项配置来自同一套材料后再完整执行一次。

```powershell
.\ios\scripts\configure-testflight.ps1 @settings -Apply
```

## 运行工作流

签名、上传和查询只允许仓库所有者从主分支手动新建任务，禁止重跑旧签名任务。签名前核对提交、可写账户和部署分支。环境凭据会在签名任务启动时提供给运行器，公开访客无法直接读取。只在发布时配置，任务取用后移除，异常退出也要复查。仓库或工作流写权限发生变化时先重新审核。

打开上方工作流链接，点 **Run workflow**，选择 `main`。不传构建号时使用 GitHub 工作流运行编号。已有构建时，可手填一个未使用的更高编号。确认不同上传使用不同编号。

| 模式 | 行为 |
| --- | --- |
| `check` | 默认。测试协议、发布保护、Xcode 和 altool，免签归档真机 arm64，核对版本、图标、蓝牙说明和包内容。不会读取签名密钥或访问 Apple 账号。 |
| `validate` | 先完成 check。核对 Apple 应用记录、证书和描述文件，签名归档，导出内部测试 IPA，调用 Apple 验证服务。不会投递 TestFlight 构建。 |
| `upload` | 完成上述检查后，只投递一次。轮询同一应用、平台、版本及构建号最长 15 分钟。不会提交 App Store 正式审核或邀请外部测试员。 |
| `status` | 填入已经投递的构建号。用团队 API 密钥只读查询当前营销版本的该构建，无需 P12 或描述文件。不会重新上传。 |

建议先跑 `validate`，通过后再跑 `upload`。工作流只接受手动触发。普通 push、PR 与原有的免签工作流没有上传权限。公开日志不打印证书、密钥或完整 Apple 回执。公开附件只有不含密钥的 `testflight-check.json`。签名 IPA 不作为 GitHub 附件发布。

## 到底算不算成功

- `check` 成功表示工程可归档。`validate` 成功表示 Apple 验证通过。两者都不会让测试员看到新版本。
- 上传工具返回成功后还需要 Apple 处理。要求 `processingState=VALID`、`buildAudienceType=INTERNAL_ONLY`、未过期且内部状态为 `READY_FOR_BETA_TESTING` 或 `IN_BETA_TESTING`。处理时间长或回执丢失时先用 `status` 或到 App Store Connect 核实，不要直接重发。
- 如果状态为 `MISSING_EXPORT_COMPLIANCE`，由账户持有人在后台按实际情况处理。工作流不会代答加密合规问题或签署协议。
- 在 App Store Connect 的 TestFlight 内部测试里确认本人有 App 访问权限、组已包含该构建。如未启用自动分发，手动将构建加到组里。iPhone 用对应 Apple 账户接受邀请。内部专用包不能转成公开测试或正式发布包。
- 真机先打开示例报告，再测试系统已连接耳机的蓝牙权限和双耳读取。遇到异常请保留失败步骤和系统版本，不要公开设备地址、配对信息或备份。

## 维护

- 修改发布工具后运行 `python3 -m unittest discover -s ios/scripts/release -p 'test_*.py' -v`，再跑 `check`。本地凭据校验和 Apple 真正接受构建是两个不同的证据层次。
- 证书或描述文件失效时，先生成相互匹配的新材料，更新环境 Secret 后重新验证。工作流不自动创建、撤销或轮换 Apple 证书。
- [Apple 的 App 记录要求](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/)和[分发证书与描述文件说明](https://developer.apple.com/help/account/provisioning-profiles/create-an-app-store-provisioning-profile/)说明了准备步骤。[团队 API 密钥](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api)用于[上传构建](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds)和查询状态。[内部测试员文档](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers)说明了测试人员和组的关系。
