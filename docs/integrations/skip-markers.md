# 片头片尾与下一集预加载

[文档索引](../index.md) · [Emby 接入](emby.md) · [记录与续播](trakt.md)

以下是 Vesper 客户端的请求和处理规则，不是外部数据库的可用性承诺。配置入口为「Emby 设置」，实现见[数据库设置](../../Vesper/Features/Settings/EmbySkipDatabasesView.swift)、[标记解析与查询](../../Vesper/Infrastructure/Sources/Adapters/Emby/EmbySkipMarkers.swift)和 [PlaybackSession](../../Vesper/Infrastructure/Playback/PlaybackSession.swift)。

## 查谁、按什么顺序查

仅在 Emby 来源、时长有效且至少启用一项跳过功能时查询。电影使用自身标识；单集使用**所属剧集**的外部标识加季号、集号，不能拿单集 IMDb 编号代替剧集编号。请求使用独立的临时网络会话，数据库地址要求 HTTPS，不携带 Emby 认证头。

| 格式 | 客户端请求 | 解析 |
| --- | --- | --- |
| IntroDB | `GET /segments`，使用 `imdb_id`；电影加 `is_movie=true`，剧集加 `season` 和 `episode` | `intro` 和 `outro`，时间字段单位为毫秒 |
| TheIntroDB | `GET /v4/media`，优先 TVDb、其次 TMDb、再 IMDb，附 `duration_ms` 和适用的季集信息 | `intro` 和 `credits`，支持多段片头 |

按启用顺序查询，取第一个有有效片头或片尾的结果，不跨库拼接。失败、缺失或无效结果继续向后查。相同请求共用进行中的任务；命中和未命中都缓存 600 秒。缓存键含来源、媒体、版本、时长和数据库配置；达到 100 个键后在写入前清空。

## 播放时的判断

- 合并重叠的有效片头区间。处于播放状态、没有加载或跳转、且可定位时，进入区间就跳到末尾；同一轮播放不会反复强制跳过同一段。
- 启用片尾跳过且到达有效片尾时，优先播放队列下一项。没有下一项但可定位时，跳到 `max(0, 总时长 − 1 秒)`。两者都不可用时不执行。跳片尾会影响已看记录。
- 正片预加载开启时，按 `max(0, 总时长 − 片头总长 − 片尾时长) × 比例 + 片头总长` 计算，并限制在总时长内。关闭或缺失的区间按零计；等待标记查询结束再决定触发点。

示例：总长 600 秒，片头 60 秒，片尾 50 秒，比例 80%。按正片计算为 452 秒；不扣除片头片尾时为 480 秒。达到触发点不代表必然预加载，还需满足队列及缓存条件。
