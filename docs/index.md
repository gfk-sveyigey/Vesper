# Vesper 文档

[返回项目首页](../README.md) · [构建与安装](engineering/build.md) · [回归测试](engineering/testing.md)

面向用户的安装提示、使用说明、常见问题和隐私说明统一维护在 [README](../README.md)。这里记录工程实现、开发约定和验证方法，不代表所有设备、片源和第三方服务都已验证。旧方案见[历史资料](archive/index.md)。

## 播放系统

| 文档 | 负责范围 |
| --- | --- |
| [播放内核](playback/core.md) | 从媒体到会话、选轨、音频、转码回退和资源释放 |
| [控制层与手势](playback/controls.md) | 触摸区域、拖动时间轴、预览、菜单呈现 |
| [后台与画中画](playback/background.md) | 原生与软件输出、前台恢复、系统媒体控制 |
| [字幕显示与同步](playback/subtitles.md) | 文字与位图、时间轴、样式、横竖屏及画中画字号 |
| [字幕搜索](playback/subtitle-search.md) | 来源配置、请求分流、筛选、下载与解压 |
| [弹幕](playback/danmaku.md) | XML、网络服务、排布与过滤 |

## 媒体服务与记录

| 文档 | 负责范围 |
| --- | --- |
| [Emby 接入](integrations/emby.md) | 登录、内容访问、播放协商、会话上报 |
| [Emby 详情与媒体版本](integrations/emby-details.md) | 详情字段、媒体版本、音轨和字幕映射 |
| [片头片尾](integrations/skip-markers.md) | 数据库选择、标记校验、跳过和预加载 |
| [记录、续播与 Trakt](integrations/trakt.md) | 本地状态、进度优先级、观看状态和外部账号 |

## 工程与协作

| 文档 | 负责范围 |
| --- | --- |
| [架构与源码地图](engineering/architecture.md) | 模块职责、数据流和生命周期 |
| [界面与导航](engineering/navigation.md) | 产品体验、媒体页、顶部模糊、双向吸附和转场 |
| [开发准则](engineering/contributing.md) | Swift、国际化、日志、代码审查和文档维护 |
| [构建与安装](engineering/build.md) | 工具链、签名、分享扩展、CI、工件和发布 |
| [依赖与许可](engineering/dependencies.md) | 包版本的来源、动态库、升级检查 |
| [回归测试](engineering/testing.md) | 可运行的检查、工具要求与真机验证清单 |
| [AI 协作说明](../AGENTS.md) | 自动化助手进入仓库时的操作约定 |

## 文档怎么维护

- 每条规则只指定一个主文档。README 讲怎么做，技术页讲为什么、代码位置和限制；其他地方用相对链接引用。
- 当前行为与计划分开写。没有可核实结论时写明验证方法，不要把待测项写成已通过。历史资料不随代码同步更新。
- 变更公开行为时，在同一次修改中更新对应主题。移动文档后检查首页、索引和正文的相对链接，路径大小写必须与 Git 一致。
- 版本号看 `VERSION`，依赖看工程与清单，构建触发条件看工作流。发现不一致先核查实现，不从归档复制旧结论。
