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

配置 UUID 不变；[SourceIdentity](../../Vesper/Infrastructure/Sources/SourceIdentity.swift) 用同一次认证的 public Id 和 User.Id 建立稳定数据 namespace。额外 ServerId 若出现且矛盾会拒绝保存。public ID 是现有认证上下文的一致性标识，不证明恶意服务器的真实性，也不能代替线路授权。缺失、空身份字段或空 token 拒绝替换旧来源。访客使用独立激活标识，允许浏览和播放，但不写个人记录或 Trakt。

数据 namespace 与凭据 revision / activation 分开。每次重新认证写不可变 Keychain 新槽，旧来源只能取得自己的精确槽；启动也只恢复 snapshot 指向且逐字段匹配的槽。旧版来源需要显式重认证，无匹配槽时停用认证请求，不按 UUID 找最近 token。旧槽保留用于恢复，不复制凭据到偏好或报告。

SourceSaveFence 捕获保存 attempt、配置 revision 与预期 activation；认证/线路发现返回后及同步提交前均检查。SourceBindingCommit 先准备并核对候选槽，经 SourceSnapshotStorage 确认来源专用 prepared 意图后，才写 sources.snapshot.v2。写入报错但读回是完整候选时，确认 target 终态后仍可成功；读回逐字旧值时，确认本代 abortOld 后保留旧 active。无法判断或终态无法确认时停用来源并提示恢复。整个提交段不含 await；UserDefaults 读回不是 fsync，也不构成跨 Keychain 事务。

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

## 精确线路授权与切换

来源只持有一个已明确授权的 active endpoint。EmbyEndpoint 按协议、规范化主机、有效端口与服务前缀形成精确范围；不同代理前缀分别确认。配置地址不接受 query、fragment、userinfo、控制字符、点段或编码分隔符。私网 HTTP 通过 inet_pton 的实际 IPv4/IPv6 分类，不能根据 fc/fd 字符串或 .local 等后缀放行。当前尚无 HTTP hostname 实际连接绑定，合法 LAN hostname/localhost 兼容仍未完成；只拒绝这些地址不满足完整兼容目标，不能据此验收此切片。IPv6 zone 与 mapped IPv4 也尚不支持。

来源页和媒体页的线路菜单共用 EmbyEndpointAuthorizationSheet。用户确认精确地址和账号后，EmbyEndpointConsent 捕获当时 activation；单独开启的代理头只能来自本次输入。新登录只发送本次密码与该输入；空用户/空密码的「访客连接」是单独明确动作，密码失败不转访客。线路编辑与 ServerDomains 发现仅更新候选，同名刷新不改变 active、授权或 Keychain。

AccountStore 的两阶段切线先用无账号 token/UserId 的 PublicInfo 检查 serverID；匹配后才以捕获的精确槽 token 验原 User.Id。旧端点自定义头不随切线复制。PublicInfo 可使用用户单独允许的本次代理输入。失败保留旧 active；成功走 SourceBindingCommit 的槽准备、单值 snapshot 读回，之后才轮换 activation/credentialRevision 与发布，稳定 namespace 不变。guest 切线保留 guestID。每次再选候选均重新确认，本切片不保存多端点 grant 或自动切回。

SourceSaveFence 的进程内 lease 在真实客户端发送前、响应后和保存前检查；新尝试、编辑和删除使旧 ticket 失效，A→B→A 也不能复活。退役指拒绝新的应用请求准入，不能撤回已发送字节或 OS 已准入 I/O。健康检查只针对已授权的 active。可选发现移到登录可靠提交后，失败不会回滚成功登录。

授权页持有 EmbyAuthorizationOperation；工具栏关闭与 onDisappear 都同步废止该页独有的 attempt，再取消作业。consent 将该 attempt 作为保存 ticket 的父租约，贯穿 PublicInfo、Users/密码验证和提交，不能只依赖 Task 取消。旧页清理只废止其独有租约，不按 sourceID 取消后来的新验证。SwiftUI 的实际退出交互仍需 Apple 环境验证。

updateEmbyRoutes 和 refreshEmbyRoutes 与账号保存使用相同的 uncertain 处理：完整候选读回可成功；旧值读回为失败并保留旧 active；持续读失败或第三值使当前来源 context 与待验证 attempt 失效，同时阻止后续来源保存。正式 snapshot 写入前已有来源独立的 prepared 意图；unknown 不收束它，并尽力另写永久撤销标记，因此即使在判定 unknown 到写撤销标记之间终止，重启后完整可读的旧值或候选 snapshot 也不能直接恢复凭据。必须明确重新登录，用新 binding/精确槽及可靠保存的终态恢复。后续撤销标记不可写但 prepared 可确认时仍停用；所有隔离证据均无法确认时，提示仅当次停用，不能许诺跨重启撤销。

sources.commitIntent.v1/<sourceUUID> 仅保留 version、来源、随机 operationID/predecessor、目标 snapshot commitID、prepared/target/abortOld 及无秘密的 binding、grant ID、规范 endpoint 引用，不存密码、token、代理头或 query，也不对整个 snapshot 派生授权摘要。冷建在 accounts.restore、reload、连接检查前同时核对意图及撤销标记；prepared、坏值、读失败或授权引用不匹配均阻止本来源自动恢复。终态按来源授权引用匹配，不把共享 snapshot.commitID 当所有来源的长期版本；后来其他来源的正常保存不会作废本源。意图始终以新终态替换，不删除 key；旧页 finally 只能使自己的 lease 失效。通用选择/图标/排序保存也先保护其仍 active 的 Emby 来源，已隔离来源的屏障保持原样。

冷恢复采用保守准入：缺意图、旧 nil revocation binding、缺 grant、应有 marker 缺失/损坏/不匹配，或无法可靠裁决代次时，保留来源、原字节、保护标记、个人记录及精确槽，停用网络并要求明确重新登录；nil 相等或槽存在不能证明从未隔离。正常来源需有匹配的终态、有效 binding/grant、非 nil 且匹配的 marker 和精确槽。明确登录完成本次 PublicInfo/密码验证后才确认现有 marker，或在缺失/损坏时写新 marker 并精确读回；读取失败不会当成缺失。普通保存和 token 切线不能补权。没有正常删除安全 key 的路径证据，也不承诺抵抗全部介质回滚。真实断电、任意指令间终止及 Apple 设备耐久性尚未实测。

prepared 的 accepted 仅记录该事务开始前已可可靠恢复的 old 引用；phase 仍阻止所有 prepared 冷恢复。新恢复若始于 prepared、坏值、缺记录或 marker 不匹配，则不继承 old 资格。snapshot 写失败且读回本次 exact old 时，abortOld 只能沿用这项资格，不能为已隔离来源新造授权；普通 active metadata 的确认 old 仍可保留原授权。旧版 prepared 中 accepted 缺失按无资格处理，未另建 schema。resolve 只接受当前完整匹配的本代 prepared，旧操作或 terminal 不能覆盖新代。终态写后确认读失败，当前进程仍退役并尝试撤销；后来冷建只有实际可靠可读的新 target 终态、授权引用/marker/精确槽全部匹配才能恢复该新授权，不能以完整 old snapshot 或无资格 abortOld 恢复旧权限。

移除 Emby 来源先退役当前 context 和待验证 attempt，再独立写入 sources.revocation.v1/<sourceUUID>，读回 version/sourceID/随机 revocationID 后才提交删除 snapshot。该标记永久保留，冷恢复要求 binding.revocationID 与标记相等；旧 grant 因不匹配不能自动恢复。snapshot 写前失败时来源、隐私标记、原始配置字节、个人记录和不可变精确槽均保留，来源停用并提示重试；明确重新登录可用新凭据槽绑定当前撤销标记，保持原 namespace。标记缺损或读取失败只阻止本来源恢复，不影响其他来源。正常移除也保留 Emby 个人记录与精确槽。

若连首条撤销标记都不能确认写入，移除返回失败、来源保留并在当前进程停用；提示用户退出前重试。此时重启可能恢复旧授权，不能承诺跨重启撤销。上述协议只沿用存储适配器读回保证，不承诺 fsync、抗外部篡改或任意存储丢失下的持久性，也不等于撤回已经发送的 I/O。

旧 v2 来源缺 routeAuthorization 或其他可靠安全记录时保留身份、精确槽、来源和记录，在「编辑来源」重新明确登录一个地址；不能用旧 token 切线补权，不会批量认领候选。SourceSnapshotStorage 第一次重写旧来源前把完整原 Data、原 key 和 SHA256 放到不可变 sources.routePolicy.original.v1，并读回确认；新 snapshot 用 routeMigrationDigest 引用。备份失败不提交；提交不明停用网络，原字节及孤儿槽保留用于恢复。它延续既有 UserDefaults 读回限制，不承诺 fsync 或跨 Keychain 事务。

应用 JSON 和有账号头的图片共用 client.data 的准入和精确范围；缓存 URL 不能授权，返回媒体认证 query 从捕获 token 重建，返回 RequiredHttpHeaders 仅接受 Accept/Range。应用 URLSession 禁共享 cookie/credential store，逐 task redirect 检查原前缀与退役，允许同范围 GET/HEAD，拒 POST 重放、跨范围与返回认证 query。现有外部无账号海报发送和部分下载入口尚需更完整 router 验证。

**剩余边界：** 资源根 URL 校验与应用请求门禁不覆盖 Aether 内部 redirect、HLS playlist/segment/key、重试、原生 AVPlayer/PiP 或 OS 请求。官方 8.1.0 升级没有提供全后端逐请求授权能力；未接自建补丁、custom IO 或播放代理。既有原流、HLS、PiP 路径保留。第二项整体仍未完成，不能以本切片或构建通过宣称这些路径安全验收通过。
