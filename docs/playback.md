# 播放架构

Vesper 直接链接 AetherEngine 7.86.0。PlaybackCore 管理资源打开、进度恢复和选轨；AetherDriver 适配 Aether 的原生和非原生播放路径。硬件和软件解码设置表达偏好，实际解码方式由片源和设备能力决定。

Emby 原流打开失败后，可尝试服务端重封装，再尝试 H.264/AAC 转码。转码 URL、时间轴偏移和原片时长由已授权的来源提供。本地和相册文件不会走这条回退路径。资源访问权限保留到解码器退出；预览和探测不会接管播放会话。

本次从 7.78.0 升级到 7.86.0：上游修复了远程 HLS 音频 tap 从直播列表最旧分段开始、导致实时字幕落后并错标时间的问题（7.83.0）；还包含 seek/resume 时间轴、慢网恢复和 PiP 路径修复。Vesper 当前使用音频 tap 做本机实时识别，因此这些上游改动与现有字幕及进度跳转直接相关。Vesper 没有启用 7.86.0 新增的跨条目 PiP session 或可选音频/画质能力，避免改变现有产品行为。

Aether 的 FFmpegBuild 依赖仍使用动态 Framework。`BuildSupport/embed_playback_dependencies.py` 从 App 可执行文件和 Debug 动态库检查依赖并补齐打包，同时为未签名产物清理旧签名。版本见 [Dependencies.json](../Playback/Dependencies.json)，许可需按实际分发方式核查。

真机回归覆盖本地视频、Emby 原流和转码、进度跳转、选轨、软硬解切换、画中画及后台恢复。实际 HDR、Dolby Vision、音频输出和投屏能力以设备及片源测试为准。
