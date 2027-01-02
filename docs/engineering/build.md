# 构建、签名与发布

[文档索引](../index.md) · [依赖与许可](dependencies.md) · [回归测试](testing.md)

## 准备工程

项目面向 iPhone，部署目标 iOS 26.0。**部署目标不是 Xcode 版本。** 当前两个工作流使用 `xcode-27`，验证 Xcode 27 和 Apple Swift 6.3 或更高；工程语言模式是 Swift 6，严格并发检查为 `complete`。以[工程文件](../../Vesper.xcodeproj/project.pbxproj)和工作流为准。

在安装了对应工具链的 Mac 上，从仓库根目录运行。第一次解析依赖需要网络。

```sh
xcodebuild -version
xcrun swift --version
xcodebuild -resolvePackageDependencies \
  -project Vesper.xcodeproj -scheme Vesper -derivedDataPath build/DerivedData
xcodebuild -project Vesper.xcodeproj -scheme Vesper \
  -sdk iphoneos -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData -onlyUsePackageVersionsFromResolvedFile \
  -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

上述命令生成 `build/DerivedData/Build/Products/Debug-iphoneos/Vesper.app`，不是可直接安装的 IPA。也可打开 `Vesper.xcodeproj`，选择共享的 `Vesper` scheme，在 Xcode 中为主应用和扩展配置团队、标识和签名后运行。

## 分享扩展与签名

- 未签名 IPA 不指定默认 App Group。签名时，主 App `com.aholic.vesper` 和扩展 `com.aholic.vesper.Share` 必须由同一团队签名，并签入同一个已授权的 App Group。不要让签名工具移除 `PlugIns/VesperShare.appex`。
- 未指定 Group ID 时，Vesper 会从主 App 和扩展的嵌入式 XML 签名权限中选取字典序最前的共同组，再向 iOS 请求容器。两边使用同一规则，不会各自尝试不同的组。没有可读的共同组，或选中的容器无法访问时，可在签名前将已授权的 Group ID 写入两个包各自 `Info.plist` 的 `VesperAppGroupIdentifier`。
- 直接用 Xcode 签名时，可设置 `VESPER_APP_GROUP` 为已授权的 Group ID，并设置 `VESPER_APP_GROUP_ENTITLEMENTS=Vesper/App/VesperAppGroup.entitlements`。

重新签名后用多选分享测试两端实际访问同一容器。工作流检查包内配置不等于设备已授权。分享失败时对照[文件接收说明](../../README.md#媒体来源和文件)和 [SharedVideoInbox](../../ShareExtension/SharedVideoInbox.swift)。

## 两条工作流

| 工作流 | 触发 | 输出 |
| --- | --- | --- |
| [Build (dev)](../../.github/workflows/build-dev.yml) | 推送到 `dev` 且命中路径过滤，或手动触发 | Debug 未签名 IPA，工件 `Vesper-<版本>-dev<运行号>`，保留 14 天 |
| [Build & Release](../../.github/workflows/build-and-release.yml) | 目标为 `main` 的 PR 关闭且已合并 | Release 未签名 IPA、SHA256 和以 PR 正文为基础的发布说明；相同标签已存在时跳过发布 |

开发构建只匹配 `Vesper/**`、`ShareExtension/**`、`Playback/**`、`BuildSupport/**`、`Tests/**`、`Vesper.xcodeproj/**` 和根目录 `Info.plist`。仅修改文档、工作流或 `VERSION` 不会触发推送构建。混合提交只要命中任一路径就会触发。同一分支新构建可能取消旧构建。

版本从根目录 [VERSION](../../VERSION) 读取，文件不加 `v`。发布工作流检查版本格式后生成 `v<版本>` 标签。构建号来自工作流运行号，不是 Git 提交数。

## 怎么确认拿到正确的 IPA

1. 在 Actions 中找到匹配分支和完整提交 SHA 的运行。排队、取消、编译失败和工件过期是不同情况。
2. 确认运行成功，检查打包、产物检查和上传步骤，以及工件名称、大小和有效期。不要用最近一次成功替代目标提交。
3. 分享网页链接时使用 `https://github.com/gfk-sveyigey/Vesper/actions/runs/<run_id>/artifacts/<artifact_id>`。运行号、运行 ID 和工件 ID 是三个不同的值。
