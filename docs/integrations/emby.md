# Emby 接入

[文档索引](../index.md) · [媒体版本](emby-details.md) · [片头片尾](skip-markers.md) · [观看记录](trakt.md)

## 来源与线路表单

添加和编辑来源的页面标题均为「Emby」，共用 `EmbyInputRow`。中文标签列默认宽 40 pt，名称、备注分组上下各留 2 pt。检查名称、备注、用户、密码与线路各字段输入起点对齐，空白时显示完整提示；名称、备注行保持紧凑且垂直居中，中间保留贯穿整行的分割线；字号达到 XX Large 时改为上下排列。回归时检查多行备注、保留登录凭据的提示、端口数字键盘右上角收起按钮。

## 连接和浏览

1. [来源编辑器](../../Vesper/Features/Sources/EmbySourceEditor.swift) 收集地址、账号和连接选项。[EmbyAccountStore](../../Vesper/Infrastructure/Sources/EmbyAccountStore.swift) 负责认证、保存账号和按来源取得客户端。
2. [EmbyAPIClient](../../Vesper/Infrastructure/Sources/EmbyAPIClient.swift) 负责请求与响应，排查反向代理时核对地址的路径前缀。不要把已认证请求拼成完整字符串写入日志。
3. [EmbyIntegration](../../Vesper/Infrastructure/Sources/EmbyIntegration.swift) 的 `EmbyRepository` 将服务数据映射为媒体、剧集、详情、图片和播放资源。页面优先通过[服务契约](../../Vesper/Infrastructure/Sources/Contracts)访问，而不是自己拼接服务器 URL。
4. 图片请求区分海报、缩略图、头像和标志。图片缓存命中不代表播放地址仍然有效。更换账号或来源后应确认搜索、图片和播放结果没有串库。

## 从详情到播放

`detailSnapshot` 提供详情数据；`playbackResource` 根据当前条目、版本和起播位置取得播放资源。`MediaID`、版本的 `MediaSourceId` 和本次 `PlaySessionId` 作用不同。换版本后要重新确认可用音轨、字幕、时长和外部字幕地址。

原流打不开时，[PlaybackCore](../../Vesper/Infrastructure/Playback/PlaybackCore.swift) 的 `openServerFallback` 最多尝试两轮服务端回退：先请求重封装，再请求 H.264/AAC 转码。需要来源提供转码能力；取消、鉴权失败或网络错误等情况可能提前停止。远端不安全 HTTP 地址和无效时间轴会被拒绝。参见[原片与转码时间](../playback/core.md)。

## 会话上报和结束

[EmbyPlaybackSession](../../Vesper/Infrastructure/Playback/EmbyPlaybackSession.swift) 在就绪后报告 `playing`，暂停或倍速改变、达到上报间隔（10 秒）时发送 `progress`，跳转另有 `didSeek`。`finish` 幂等，按顺序处理停止报告与相关转码会话清理。不要在视图消失时不加判断地结束会话，画中画和迷你播放器可能继续播放。

## 定位故障

| 现象 | 优先核对 |
| --- | --- |
| 连接成功但媒体页为空 | 当前选中的来源、账号可见库、目录查询和取消时序 |
| 详情正常但播放失败 | 所选版本、播放协商、URL 有效期、请求头和回退错误 |
| 转码后字幕或续播错位 | 原片时长、当前流起点、实际跳转结果，避免重复应用偏移 |
| 换集后服务器仍显示旧播放 | 旧会话是否结束、停止报告和转码清理顺序 |

本地模拟服务的运行方式见[回归测试](../engineering/testing.md)。真实服务器、代理、权限和网络中断需要独立验证。
