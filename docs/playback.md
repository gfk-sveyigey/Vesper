# 播放架构

Vesper 直接链接 AetherEngine 7.87.0。PlaybackCore 管理资源打开、进度恢复和选轨；AetherDriver 适配 Aether 的原生和非原生播放路径。硬件和软件解码设置表达偏好，实际解码方式由片源和设备能力决定。

Emby 原流打开失败后，可尝试服务端重封装，再尝试 H.264/AAC 转码。转码 URL、时间轴偏移和原片时长由已授权的来源提供。本地和相册文件不会走这条回退路径。资源访问权限保留到解码器退出；预览和探测不会接管播放会话。

7.87.0 改善慢网跳转、TrueHD 音画同步和画中画恢复。Aether 负责选轨与解码，Vesper 根据 `subtitleCues` 绘制文字和位图。富文本使用纯文字内容，不复刻 ASS 特效。普通字幕按 `sourceTime` 匹配，播放期间下载的字幕按已校正的影片进度匹配。样式全局保存，延迟按来源与影片保存，正值延后。

软件画中画通过 `subtitleFrameOverlayProvider` 复用字幕时间轴和样式。原生 HLS 字幕轨、原生画中画与 AirPlay 由系统显示，不应用自绘延迟。播放后新增的在线字幕不一定有原生画中画可用的字幕轨。

Aether 的 FFmpegBuild 依赖仍使用动态 Framework。`BuildSupport/embed_playback_dependencies.py` 从 App 可执行文件和 Debug 动态库检查依赖并补齐打包，同时为未签名产物清理旧签名。版本见 [Dependencies.json](../Playback/Dependencies.json)，许可需按实际分发方式核查。

真机回归覆盖本地视频、Emby 原流和转码、进度跳转、选轨、软硬解切换、画中画及后台恢复。实际 HDR、Dolby Vision、音频输出和投屏能力以设备及片源测试为准。
