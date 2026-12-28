# 播放内核

[文档索引](../index.md) · [架构](../engineering/architecture.md) · [Emby](../integrations/emby.md)

## 一次播放的生命周期

| 阶段 | 负责人 | 注意事项 |
| --- | --- | --- |
| 用户选择媒体 | [PlaybackSession](../../Vesper/Infrastructure/Playback/PlaybackSession.swift) | 管理当前项、队列、倍速、解码偏好、续播和呈现；显式位置优先于自动续播 |
| 获取可用资源 | [PlaybackResourceResolver](../../Vesper/Infrastructure/Playback/PlaybackResourceResolver.swift) | 本地检查路径和访问权限，相册导出到临时文件，Emby 获取已授权资源和请求头 |
| 切换与加载 | [PlaybackCore](../../Vesper/Infrastructure/Playback/PlaybackCore.swift) | 以会话代次隔离旧任务，协调关闭、加载、跳转、选轨恢复及有界回退 |
| 绑定和解码 | [AetherDriver](../../Vesper/Infrastructure/Playback/AetherDriver.swift) | 设置解码偏好、音频处理、外部字幕和缓存，绑定 Aether 输出层，读取实际轨道和引擎状态 |
| 播放中 | [驱动模型](../../Vesper/Infrastructure/Playback/PlaybackDriverModels.swift) | 快照区分加载、播放、暂停、结束和失败。进度用媒体时间，预览请求不能接管主播放会话 |
| 换片或关闭 | `PlaybackSession`、`PlaybackCore`、`AetherDriver` | 取消旧操作，处理观看记录、结束报告和转码清理。等旧读取器退出后再释放资源，清除临时字幕 |

## 解码、声音与选轨

设置里的硬件偏好对应引擎自动选择，软件偏好请求软件路径。应分别记录用户偏好、实际解码和视频输出路径。例如播放本地 MP4 时出现本机回环 HLS 地址，不代表访问了外部服务器，也不代表 Emby 正在转码。

音轨由用户或来源默认值选择。「耳机空间音效」通过 `AudioShaping(binaural:)` 传给引擎；它不是耳机输出声道、硬件能力或每个片源最终效果的保证。音轨丢失时先检查所选版本的媒体流，再核对实际选轨与输出设备。

`PlaybackTrackIntent` 保存选择意图，`PlaybackTrackRestoration` 等待新轨道表并尝试匹配。自动选轨、明确关闭字幕、已选择某条轨道是三种不同意图。切换解码器时，使用语言、名称、编码和顺序等线索，不能把 Emby 索引或旧轨道 ID 直接交给新播放器。恢复中与恢复失败应有不同反馈。

## 原片时间与转码时间

Emby 资源可能从原片中间开始。举例：若转码起点为 600 秒，引擎播放了 15 秒，界面和观看记录应使用原片第 615 秒。请求第 620 秒的预览对应当前流第 20 秒。请求第 580 秒不能给当前流传负时间，需要重新请求覆盖该位置的服务端资源。

排查进度和字幕错位时同时检查 `timelineOffset`、原片时长、引擎 `sourceTime` 与字幕来源。不要把同一个偏移加两次。细节见[控制层](controls.md)、[字幕时间轴](subtitles.md)和[后台恢复](background.md)。
