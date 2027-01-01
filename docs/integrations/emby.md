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

配置 UUID 不变；[SourceIdentity](../../Vesper/Infrastructure/Sources/SourceIdentity.swift) 用同一次认证的 public Id 和 User.Id 建立稳定数据 namespace。额外 ServerId 若出现且矛盾会拒绝保存。public ID 是现有认证上下文的一致性标识，不证明恶意服务器的真实性；线路信任策略不在此项修复内。缺失、空身份字段或空 token 拒绝替换旧来源。访客使用独立激活标识，允许浏览和播放，但不写个人记录或 Trakt。

数据 namespace 与凭据 revision / activation 分开。每次重新认证写不可变 Keychain 新槽，旧来源只能取得自己的精确槽；启动也只恢复 snapshot 指向且逐字段匹配的槽。旧版来源需要显式重认证，无匹配槽时停用认证请求，不按 UUID 找最近 token。旧槽保留用于恢复，不复制凭据到偏好或报告。

SourceSaveFence 捕获保存 attempt、配置 revision 与预期 activation；认证/线路发现返回后及同步提交前均检查。SourceBindingCommit 先准备候选槽，再发布单值 sources.snapshot.v2 并读回。写入报错但读回是完整候选时按成功提交处理；读回仍旧值则保留旧状态；无法判断时停用来源并提示恢复。UserDefaults 读回不是 fsync，也不构成跨 Keychain 事务。

provider、HTTP 发送/响应、记录提交、mutation、report/stop/transcode、Trakt 队列及播放器恢复/预载都携带原租约。重新认证会让所有旧租约失效，包括 A→B→A；取消只辅助释放资源。已经发送的请求只能持有旧凭据快照，结果不能发布到新身份。同身份播放先 checkpoint，提交后用新上下文显式重载；旧未发送的停止/清理请求跳过，服务端可能需要超时回收。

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
