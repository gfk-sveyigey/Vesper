# 观看记录、续播与 Trakt

[文档索引](../index.md) · [Emby 接入](emby.md) · [数据与隐私](../../README.md#数据与隐私)

## 三种状态要分开看

| 状态 | 含义 | 例子 |
| --- | --- | --- |
| 观看记录 | 最近看过什么、何时看过 | 同一媒体再次播放，更新记录并移到前面 |
| 续播位置 | 下次从哪一秒开始 | 服务器明确返回 0 时可以从头开始，不是缺失记录 |
| 已看状态 | 是否标记为已看 | 手动标记、播放达到阈值或跳过片尾会影响它，不能用暂停进度直接代替 |

[PlaybackRecordPersistence](../../Vesper/Infrastructure/Playback/PlaybackRecordPersistence.swift) 按来源 UUID 和媒体 ID 隔离本地数据。[PlaybackSession](../../Vesper/Infrastructure/Playback/PlaybackSession.swift) 的 `recordPlaybackHistory` 会检查来源、时长和当前位置。一般需播放超过 0.5 秒，达到 90% 或跳过片尾也可触发；手动标记未看另有保护逻辑。临时直接播放的外部文件不走普通来源的记录路径。

## 如何决定起播位置

1. 显式指定位置、重播和自动续播分开处理。关闭「按进度续播」或自动连播下一项时不自动恢复上次位置。手动打开本地文件时，已看标记不覆盖有效进度；来源保护只控制访问和信息展示。回归时分别用受保护和普通来源，完整看完后重看至中途，退出并重新进入来源，核对卡片进度和实际起播位置。
2. Emby 通过「播放进度优先级」排列可用来源，默认 **Trakt → 服务器 → 本地**。按顺序取第一条有效记录，不取数字最大的记录。Trakt 未连接或查询失败时继续尝试后续来源。
3. `EmbyProgressPriority.validPosition` 排除负数和非有限值。已知总时长时，距离结束不超过 `min(2 秒, 总时长 × 5%)` 的位置归零。此规则与 90% 的已看阈值不同。
4. Trakt 暂停进度是百分比，按当前媒体版本时长换算。电影、单集和整剧身份必须分开，使用整剧标识匹配单集时还要匹配季号、集号。

## 授权与同步

[TraktAccountStore](../../Vesper/Infrastructure/Services/TraktAccountStore.swift) 通过系统网页会话和 PKCE 授权，检查回调 `state`。开发配置使用 `vesper://trakt/callback`，注册端应与应用一致。连接状态表明本机有凭据，不等于每次服务请求都成功。令牌保存在 Keychain；断开后不要再提交旧账号回调。

播放事件上报、读取暂停进度、查询剧集观看状态、手动写入已看或未看、清除进度是不同操作。不要把其中一项成功描述成整库双向同步。[PlaybackRecordCoordinator](../../Vesper/Infrastructure/Playback/PlaybackRecordCoordinator.swift) 负责协调记录变更。排查重复写入时留意并发修改、令牌刷新和请求重试；服务端是否已接受的结果不明时，不要盲目重放新增历史请求。

联调使用测试账号，覆盖取消授权、过期刷新、网络失败、换集、手动标记和断开重连。先核对媒体和账号，再比较服务器、Trakt 与本地三份数据。不要在报告中贴出授权码、令牌或私有服务器地址。
