# AniShelf · 番匣 v1.1

部署下限 iOS 18.0，Swift 6 完整并发检查；唯一的外部 Swift 包为 SwiftSoup 2.15.0。展开态以 7.6 英寸 Duo 为优先验证设备，不按物理屏幕尺寸做分支。`WindowGroup` 为每个窗口保留独立选择状态，`NavigationSplitView` 随可用空间折叠。

## 搜索、播放与下载

- 默认启用 giriGiriLove 与量子资源。量子的 `lzm3u8` 为直接播放，`liangzi` 仅在外部浏览器打开。量子使用公开接口，不需要登录；旧版等待量子登录或验证的直链任务会在冷启动时重新排队。使用者应确认对所访问的内容有相应权限。
- 量子 API、图片、媒体探测和播放分片请求使用与其他来源隔离的直连配置；HLS 离线任务使用独立的后台会话。内置播放用临时 IPv4 回环监听器服务同源、无密钥的 HLS 清单，未放宽外部 HTTP 限制。设备以外无法访问回环地址，量子直连模式下不支持把视频地址交给 AirPlay 接收端。
- 直连配置不更改设备 VPN、DNS、系统网络策略或外部浏览器。若 VPN 全局接管，请在「设置 → 源站与规则管理 → 量子资源 → 直连域名」复制精确域名列表，在 VPN 客户端中分流。量子更换图片或播放域名时，需要先独立核验，再更新 `Sources/Lzi/LziSource.swift` 的对应集合；不要放开任意外域。
- 播放时单指横向拖动预览目标位置，松手跳转；横拖后上下移至出现取消提示再松手即取消。竖向起手仍为亮度或音量。默认仅在 Wi-Fi 下下载，可在设置中更改。
- 次元方舟与 AGE 可选启用，使用公开搜索和站内分集页，网页线路不提供离线下载。樱花是未配置的模板。

## 本地检查

在仓库根目录运行，Windows 使用 Python 3.9 或更高版本，无需 pip：

```powershell
python -I -B tools/check.py
python -I -B -m unittest discover -s tools/tests
```

`--channel Duo` 在构建前检查源配置；配合 `--built-plist <AniShelf.app/Info.plist>` 时还会检查产物的 `DTSDKName`，要求真机 SDK ≥ 27.1。支持 Xcode 生成的二进制 plist。检查器只检查离线文件，不解析 DNS、不判定站点是否仍然可用；实际 HTTP 客户端必须重新验证目标、重定向、解析地址和凭证作用域。

## macOS 生成与构建

```sh
brew install xcodegen
xcodegen generate
open AniShelf.xcodeproj
```

在根目录生成工程。`preGenCommand` 用 Python 3 标准库生成 1024×1024 RGB 图标，仅在图标不存在时写入。工程、图标及构建产物不入库。共享 Scheme 为 `AniShelf`、`AniShelf-Compat`、`AniShelf-Duo`；Scheme 选择本身不设置 Swift 编译条件，Duo 构建显式传 `DUO_CONDITION=DUO_SDK`，Compat 留空。示例：

```sh
xcodebuild -project AniShelf.xcodeproj -scheme AniShelf-Duo -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData \
  DUO_CONDITION=DUO_SDK ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
python3 -I -B tools/check.py --channel Duo \
  --built-plist build/DerivedData/Build/Products/Release-iphoneos/AniShelf.app/Info.plist
```

## Wave 1–3 集成约定

- `Domain/Models` 是同一应用模块内的值契约；`Domain/Contracts` 是实现入口，`Domain/Events` 和 `Domain/Errors` 约定消息与错误。跨隔离域只传 `Sendable` 值，播放控制隔离在 `@MainActor`。不要把持久化实体、WebView、播放器对象或裸凭证写进事件。
- 来源、作品、线路和分集共同确定集标识；链接刷新不改变身份。`SessionScope` 按来源、origin、账号分区。并发认证失败按 generation 合并刷新。搜索按 `queryID` 分流，单源失败用状态事件报告；传输事件按 `jobID` 归属，下载完成与入库一起提交。
- `AppDelegate` 持有应用级 `CompositionRoot`。Wave 3 后由 I00 装配真实协调器和 `SourceRegistry`。后台事件方法应等系统事件交付和持久化完成后再返回，完成回调由 AppDelegate 在主线程调用一次。
- 在 `project.yml` 已声明的可选目录添加 Swift 文件后重新运行 XcodeGen 即可。`Diagnostics` 内的实现必须用 `#if DEBUG` 防护。Wave 0 的 XCTest 在 `Domain/Tests`，只进入单元测试包；后续测试放 `Tests/` 和 `UITests/`。
- `AnimeAliases.json` 采用“主标题 → 别名数组”，同组名称双向等价。`yinghua_template` 使用保留的 `example.org`，启用前需替换地址和白名单并核实解析配置。规则文件按文件名从应用 Bundle 读取。

## GitHub Actions

在装有 `gh` 的 Windows 上，提交并推送后可运行 `./tools/build-ipa.ps1 -Channel Duo`。脚本先比对当前分支和 FBKmai/AniShelf 远端的提交，再手动触发 `ios.yml`、等待结果，成功后下载到 `artifacts/<渠道>/build-<运行号>/` 并复验 SHA-256。可选 `-Channel Both` 构建两个渠道，或加 `-CheckOnly` 仅检查环境而不触发构建。若 GitHub 因计费限制拒绝启动，需先由账户持有人处理后再运行。公开仓库的标准 GitHub 托管运行器不扣私有仓库的分钟数；大型运行器仍可能产生费用。脚本不会更改仓库可见性、计费或签名配置。

- `ios.yml`：推送 main 默认构建 Compat（变量 `IOS_PUSH_DUO=true` 时同时构建 Duo），手动可选单渠道，PR 只在托管 Compat 运行。Duo 需要预置标签为 `xcode-27` 的隔离 macOS runner，当前选中的 Xcode 和 iPhoneOS SDK 均 ≥ 27.1，并有 ≥ 27.1 的 iPhone 模拟器（优先 Duo）。Compat 使用 `macos-26`，需要 Xcode ≥ 16、SDK 和模拟器 ≥ 18。两个渠道均需 Python 3.9+ 和 Homebrew。工作流不会自动把 Duo 降级成 Compat。
- 验证顺序为静态检查、Python 单测、生成工程、模拟器 XCTest、真机 arm64 Release、内置 plist 与 IPA 结构检查、生成并复验 SHA-256。下载 Artifact 解压后可执行 `shasum -a 256 -c AniShelf-Duo-Unsigned.ipa.sha256`。未签名包不能直接安装。
- `ios-signed.yml`：仅从受保护的 main 手动触发，使用 `ios-signing` Environment。仓库管理员须先配置分支保护、Environment 审批人和仅允许 main 部署的规则。签名使用独占、一次性 runner，避免与不受信任任务共用工作区或钥匙串。仅面向已登记设备的 Ad Hoc（`release-testing`）导出，不上传 App Store。
- 在该 Environment 设置变量 `IOS_TEAM_ID`、`IOS_BUNDLE_ID` 和 Secrets `IOS_CERTIFICATE_BASE64`（含私钥的 Apple Distribution P12）、`IOS_CERTIFICATE_PASSWORD`、`IOS_PROFILE_BASE64`（对应显式 App ID 的 Ad Hoc 描述文件）。工作流按模板生成临时导出配置，验证签名后仅上传 IPA 与校验文件；`always()` 恢复钥匙串搜索列表并移除临时凭据。不要将证书、描述文件或真实导出配置提交到仓库。
