# 依赖与许可

[文档索引](../index.md) · [构建与安装](build.md)

版本以 [Xcode 工程](../../Vesper.xcodeproj/project.pbxproj) 的 `XCRemoteSwiftPackageReference` 为准。[播放依赖清单](../../Playback/Dependencies.json) 只记录播放栈，不是全项目的 SwiftPM 锁文件。

| 组件 | 用途 | 修改时核对 |
| --- | --- | --- |
| AetherEngine | 播放、解码、选轨、输出层和字幕数据 | 版本、revision、[AetherDriver](../../Vesper/Infrastructure/Playback/AetherDriver.swift) 接口和回归样本 |
| FFmpegBuild | 播放栈的媒体处理及动态库 | 链接关系、架构、嵌入路径、签名和实际组件清单 |
| LibDovi | 播放栈的 Dolby Vision 相关依赖 | 与上游组合是否匹配；存在依赖不等于设备支持该输出 |
| ZIPFoundation | 在线字幕包读取与解压 | 工程版本、解压边界和校验；不属于播放依赖 JSON |

## 升级顺序

1. 先比对工程精确版本和上游接口，再更新工程与适用的清单。解析依赖后核对实际包版本，不能只改许可页面的版本字符串。
2. 检查[嵌入脚本](../../BuildSupport/embed_playback_dependencies.py)能解析应用可执行文件与 Debug 动态库依赖，检查最终包中的 Framework、资源和分享扩展，避免只验证编译。
3. 逐项核对[应用许可页](../../Vesper/Features/Settings/PlaybackLicensesView.swift)、[播放声明](../../Vesper/Resources/PlaybackNotices.txt)和对应许可文本。新增组件还应核对分发包中的实际内容；现有声明不是完整性保证。
4. 按[回归清单](testing.md)覆盖不同播放路径、跳转、字幕、画中画及后台恢复。区分“上游提供接口”“项目已调用”和“设备已验证”。

## 当前官方播放组合

工程固定 AetherEngine 8.1.0、FFmpegBuild-SPM 4.5.0（产品 AetherFFmpegBuild）和 LibDovi 2.4.0；完整官方 tag revision 记录在 Dependencies.json。FFmpegBuild-SPM 从官方 FFmpegBuild 4.5.0 release 下载带 checksum 的二进制，旧 FFmpegBuild 包身份不再留在工程依赖图。未启用 Aether 可选 traits；声明的可选包不等于实际嵌入。最终解析版本以同提交 Actions 的 Package.resolved 和构建日志为证。

嵌入脚本按 Mach-O 动态依赖递归查找 built products 与 SourcePackages/artifacts，不依赖旧 checkout 名；版本升级不要求修改算法。许可文本需与对应固定 revision 核同；原流、HLS、PiP 和后台行为仍需设备验证。8.1.0 本身不提供覆盖所有网络后端的应用逐请求授权回调，升级不代表线路信任事项整体完成。

test_playback_build.py 通过实际嵌入脚本的合成文件夹具覆盖 Built Products 和 SourcePackages/artifacts/ffmpegbuild-spm：device/simulator 分别取匹配 slice，排除 Catalyst 和另一平台，递归嵌入动态依赖；静态 libdovi.a 不要求 Dovi.framework。夹具替代 otool 输出，只验证路径选择和复制，不是实际 Mach-O、架构或 IPA 验收。FFmpegBuild 4.5.0 的 libzvbi 为 0.2.47；分发说明及合并 LGPL2.1 / ure.c MIT 文本以固定构建 revision 为依据。
