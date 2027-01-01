# 架构与源码地图

[文档索引](../index.md) · [播放内核](../playback/core.md) · [界面与导航](navigation.md)

Vesper 用 SwiftUI 组织页面，UIKit 承接部分手势、菜单和渲染。应用管理媒体身份、访问权限、观看记录与播放意图，AetherEngine 是播放引擎。AVPlayer 是其中部分输出路径，不是另一套平行的播放业务。

## 从一次点击追踪到画面

```text
媒体 / 记录 / 搜索 → MediaItem + MediaSource
                         ↓
                   PlaybackSession ← PlayerScreen / 迷你播放器 / 系统控制
                         ├─ PlaybackResourceResolver → 本地访问 / 相册临时文件 / Emby 资源
                         ├─ PlaybackCore → AetherDriver → AetherEngine
                         │                   └─ 字幕画布 / 画中画输出
                         └─ 观看记录、Emby 会话、Trakt 上报
```

引擎快照沿反方向返回。`PlaybackSession` 协调用户操作和呈现，`PlaybackCore` 串行调度引擎工作。UI 不以按钮图标或播放意图推测实际缓冲、可跳转性或已选轨道。下一集预加载不是第二份前台播放状态。

## 从哪里开始改

| 要改的行为 | 入口与边界 |
| --- | --- |
| 启动、外部文件接收 | [App](../../Vesper/App) 和独立的 [ShareExtension](../../ShareExtension)。先区分系统交付、共享容器暂存和应用内保存 |
| 标签、搜索和迷你播放器 | [AppNavigationView](../../Vesper/Features/Navigation/AppNavigationView.swift) 组织页面；[顶部标题](../../Vesper/Infrastructure/Navigation/VesperImmersiveTitle.swift) 单独处理滚动几何 |
| 媒体浏览与详情 | [Media](../../Vesper/Features/Media) 管理列表、轮播、海报和详情；[Sources](../../Vesper/Features/Sources) 处理来源管理 |
| 来源能力和缓存 | [来源模型](../../Vesper/Infrastructure/Sources/Models/MediaModels.swift)、[契约](../../Vesper/Infrastructure/Sources/Contracts)、[实现](../../Vesper/Infrastructure/Sources/Adapters)与 [SourceLibrary](../../Vesper/Infrastructure/Sources/SourceLibrary.swift) |
| 播放交互与引擎 | [Features/Player](../../Vesper/Features/Player) 负责操作与反馈；[Infrastructure/Playback](../../Vesper/Infrastructure/Playback) 负责资源、状态、轨道、时间轴和记录 |
| 记录或外部同步 | [记录页面](../../Vesper/Features/History)、[本地记录](../../Vesper/Infrastructure/Playback/PlaybackRecordPersistence.swift)、[远端写入](../../Vesper/Infrastructure/Playback/PlaybackRecordCoordinator.swift)、[Trakt](../../Vesper/Infrastructure/Services/TraktAccountStore.swift) |
| 偏好与安全 | [设置](../../Vesper/Features/Settings)、[主题与语言](../../Vesper/Infrastructure/Theme)、[密码保护](../../Vesper/Infrastructure/Security)、[日志](../../Vesper/Infrastructure/Logging) |

## 维护边界

1. **先辨认媒体，再获取资源。** `MediaID` 包含来源配置 UUID、来源内 ID，Emby 还包含已核实服务器与账号派生的记录 namespace；本地和相册保持无 namespace。标题、海报和临时播放地址不是稳定身份。切换来源要忽略过期回调，缓存要隔离来源上下文。
2. **权限随资源释放。** 本地路径必须位于来源根目录内；相册可用网络下载原视频到临时文件。切换视频时先让旧读取器退出，再释放访问句柄和临时文件。
3. **区分请求与结果。** 取消旧任务之外，提交异步结果前仍需核对当前来源、影片和会话。换版本、切换解码器后不得复用旧播放器的轨道 ID。
4. **区分本机与外部责任。** 服务端转码只用于已授权的服务器来源。字幕、弹幕等第三方请求不能继承 Emby 认证头。参见[数据与隐私](../../README.md#数据与隐私)。
