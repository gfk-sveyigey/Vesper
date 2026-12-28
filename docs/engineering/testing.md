# 回归测试与验收

[文档索引](../index.md) · [构建与安装](build.md) · [开发准则](contributing.md)

这是验证方法，不是历次执行结果。以下命令均从仓库根目录运行。报告结果时分别写明通过、失败、跳过及缺少的环境。

## 选择检查层级

| 检查 | 能确认什么 | 不能确认什么 |
| --- | --- | --- |
| Python 测试发现 | 源码结构、工程配置、资源与部分可编译逻辑 | 不能仅凭字符串断言证明 UI 可用；没有 Swift 时部分测试会跳过 |
| 独立 Swift 检查 | 真实模型、解析器、文件系统或本地模拟服务器交互 | 不覆盖完整 iOS 应用运行和实际服务权限 |
| GitHub Actions 构建 | 工作流指定的工具链、编译、打包和产物检查 | 不自动代表下方全部测试已执行，也不能验证设备上的渲染、签名和播放 |
| 真机验证 | 手感、布局、后台、媒体解码及系统交互 | 只对记录的机型、系统、片源和场景有效 |

## 常用命令

```sh
git diff --check
python3 -m unittest discover -s BuildSupport/tests -q
# 需要查看跳过原因时，用 -v 代替 -q。只运行字幕相关用例：
python3 -m unittest discover -s BuildSupport/tests -p 'test_subtitle*.py' -v
```

有 `swiftc` 且允许本地回环监听时，可以单独运行 [Emby 模拟服务检查](../../BuildSupport/tests/run_emby_checks.py)，不需要私人服务器凭据：

```sh
python3 BuildSupport/tests/run_emby_checks.py
```

在有 Swift 工具链的 Mac 上验证本地文件系统。使用临时目录，包含越界、符号链接、重名冲突和递归删除用例：

```sh
swiftc -swift-version 6 -strict-concurrency=complete -parse-as-library \
  Vesper/Infrastructure/Theme/VesperLocalization.swift \
  Vesper/Infrastructure/Sources/LocalFileStore.swift \
  Tests/LocalFileStoreChecks.swift -o /tmp/vesper-local-file-checks
/tmp/vesper-local-file-checks
```

更多入口：[Python 测试目录](../../BuildSupport/tests)、[独立 Swift 检查与样本](../../Tests)。文件名不是执行证明；确认对应检查确实被调用。

## 真机回归清单

每次选择与改动相关的行。使用可分享的样本和测试账号。记录提交、设备、系统、来源、解码与输出路径、操作、预期和实际表现。

| 范围 | 操作与预期 |
| --- | --- |
| 来源与文件 | 本地和相册视频切换网格与列表，确认仅有进度条时缩略图底部显示渐变（网格 32 pt、列表 20 pt），清除进度后一起消失；拒绝或限制相册权限；快速切换来源再重启，确认最后选择有效。移动、重命名、删除临时样本，重名不覆盖，不能把目录移入自身 |
| 分享扩展 | 单个文件直接播放与保存分开验证；多选分享后核对数量，中断后清理暂存不能删除已保存文件 |
| 界面 | 横竖屏、大字号、减少动态效果和八语长标题。导航吸附冲突、轮播到详情、手势返回分别检查 |
| 播放 | 本地、Emby 原流和转码分别测试。拖动进度条中心与上下边缘，暂停时拖动不应意外恢复；连续跳转后画面、声音和时间一致 |
| 选轨 | 多版本、同语言不同音轨、字幕默认关闭、切换解码器；不能错选其他版本的轨道。耳机与扬声器分别验证 |
| 字幕与弹幕 | 测试重叠字幕、位图、在线 ZIP、多来源部分失败、停止与改词。核对正负延迟、样式预览滚动、弹幕导入失败保留原内容 |
| 后台与 PiP | 原生与软件路径分别执行[后台恢复场景](../playback/background.md)，核对字幕消失或重复、系统命令及前台恢复 |
| Emby 与 Trakt | 有下一集和无下一集的片尾行为、进度为零与缺失、手动标记未看、离线重试、账号切换后旧任务不能覆盖新数据 |
| 隐私 | 切换受保护来源，检查列表、搜索、后台快照和系统媒体信息；导出日志前确认无敏感凭据 |

## 文档变更

从 README 和索引逐级检查相对链接、源码路径、命令、语言键与对应测试。归档需保留入口和历史标识。纯文档修改不触发开发构建；文档与应用代码一起提交时按工作流的路径规则判断。
