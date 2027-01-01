# Emby 媒体详情与版本

[文档索引](../index.md) · [Emby 接入](emby.md) · [详情视图](../../Vesper/Features/Media/EmbySeriesDetailView.swift) · [版本匹配](../../Vesper/Infrastructure/Sources/Adapters/Emby/EmbyVersionMatcher.swift)

电影与单集统一使用 `MediaDetailView`。沿用剧集详情的介绍、类似作品、演职人员和链接区域；只有 Series 展示分集列表。单集使用视频缩略图，并显示所属剧集、季和集数。

## 详情字段与应用映射

依据 [Emby 用户条目详情 API](https://dev.emby.media/reference/RestAPI/UserLibraryService/getUsersByUseridItemsById.html) 的 `BaseItemDto`、`MediaSourceInfo` 和 `MediaStream` 定义：

- `MediaSources` 是媒体版本列表，每个版本有独立的 `Id` 和 `MediaStreams`。播放请求使用所选版本的 `MediaSourceId`。
- 文件信息显示文件名、容器、大小、总码率、时长、协议、MIME 类型、远程属性和直接播放／串流／转码能力；服务器未返回的字段不显示。
- 视频流显示编码、Profile、分辨率、宽高比、帧率、位深、动态范围及色彩信息。
- 音轨显示标题、语言、编码、声道布局、采样率、位深、码率和默认标记。
- 字幕显示标题、语言、编码、默认／强制／外置标记、传送方式及外置文件名。`IsHearingImpaired` 只表明听障辅助，显示 `SDH/CC`，不推断具体类型。
- `DefaultAudioStreamIndex`、`DefaultSubtitleStreamIndex` 为服务端默认索引，字幕索引 `-1` 表示关闭。详情页按剧集偏好、全局语言偏好的顺序重新匹配所选版本的轨道。

已认证账号走 `Users/{UserId}/Items/{Id}` 获取单个 `BaseItemDto`，不附加列表接口的 `Fields` 选择参数；无用户来源走 `Items?Ids=...&Limit=1&Fields=...` 并按 ID 核对列表中的条目。模拟服务器分别核对这两种请求，列表路径保留播出日期、工作室、季数等选择字段断言；不能将列表请求的参数要求套到用户单条详情。

详情页可在播放前选择音轨、字幕或关闭字幕，播放中仍可从播放器菜单切换。Emby 流索引不是 Aether 轨道 ID：播放核心按轨道类型内顺序、名称、语言和编码匹配实际轨道，切换软硬解码时沿用同一匹配规则。

## 剧集播放偏好

`SeriesPlaybackPreferences` 以来源及账户作用域和 `SeriesId` 的摘要为本机存储键。分集列表缺少父 ID 时使用请求中的剧集 ID，旧记录可从单集详情补齐。只在详情选择器和播放器显式操作时写入。版本保存 `EmbyVersionMatcher.Format`，轨道保存语言、简繁、标题摘要、编码和声道；不持久化文件路径、引擎轨道 ID 或跨集复用版本 ID。

详情页选轨和同片重建优先于自动匹配。冷启动复用播放标题的详情请求，预加载保留目标版本信息，接管时重新读取音轨、字幕及倍速。匹配并列或缺失时按全局规则回退，不写回结果。手动关闭字幕是独立偏好，不等于当前集无字幕。

## 真机回归场景

同剧选择日语、简中、1.5× 和多版本中的一个，分别验证预加载连播、未预加载跳集、跨季、重启和返回详情。穿插缺轨集后应恢复原选择。再验证关闭字幕、临时倍速、导入字幕、同名不同剧及不同账号之间互不影响。

需要在 Apple 工具链及可用 Emby 服务器上验证：电影和单集布局、多版本播放资源、同语言多音轨、内嵌／外置字幕、关闭字幕、默认索引为 -1，以及切换软硬解码后的轨道保留。服务器转码或 Aether 未暴露所选轨道时，无法保证该轨道可选。
