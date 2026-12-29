# 界面与导航

[文档索引](../index.md) · [播放控制层](../playback/controls.md)

目标是让用户能认出当前媒体、知道自己在哪个来源、随时返回播放。浏览时让图片和标题承担识别任务；控制层和设置使用熟悉的系统组件。根页面强调沉浸式标题，二级页面保留导航栈的返回行为。

## 导航层级

- [AppSection](../../Vesper/Features/Navigation/AppSection.swift) 声明「媒体、来源、记录、设置」。[AppNavigationView](../../Vesper/Features/Navigation/AppNavigationView.swift) 另外提供系统搜索角色的 Tab。不要把搜索结果栈与媒体页共用一个返回路径。
- 迷你播放器使用 `tabViewBottomAccessory`，不是自绘悬浮窗；它与全屏播放器共享会话。系统画中画另见[后台与画中画](../playback/background.md)。
- [MediaView](../../Vesper/Features/Media/MediaView.swift) 按来源加载内容。顶部轮播的边缘镜像用于手动过渡，并非永久背景；[EmbyFeaturedCarousel](../../Vesper/Features/Media/EmbyFeaturedCarousel.swift) 在减少动态效果时关闭该镜像。验收时分别观察左右拖动和点入详情的转场。

## 标题怎样跟手

实现见 [VesperImmersiveTitle](../../Vesper/Infrastructure/Navigation/VesperImmersiveTitle.swift) 的 `MediaHeaderGeometry`、`VesperRootScrollView` 和 `VesperMediaStatusBarBlur`。参数由 `MediaLayoutSettings` 提供，调试覆盖值可以改变效果。

把标题行的收缩进度记为 `p`，0 为展开、1 为收缩。拖动时将滚动增量按标题行高度换算，约束在 0 到 1。已经收缩且页面仍在深处时，向回拖不会立即展开；回到顶部行程内才计入展开距离。

| 元素 | 随进度变化的量 |
| --- | --- |
| 标题与操作项 | 垂直位移为标题行高度乘 `p`，透明度为 `1 − 曲线(p)`，内容模糊另有曲线 |
| 顶部渐变区域 | 高度为状态栏安全区加上标题行剩余高度，即 `安全区 + 行高 × (1 − p)` |
| 模糊与叠色 | 顶端强度从最小值向最大值插值，再沿高度向底端强度过渡，使用 33 个采样点；叠色强度独立控制 |
| 标题背板 | 与状态栏渐变分开处理；收缩吸附时背板可以先消失，前景继续动画 |

## 松手后怎样决定吸附方向

`finishMediaHeaderScroll` 优先用系统预测的最终滚动偏移，没有预测值才用当前偏移。先推算落点进度，再决定吸附方向。松手时手指停在哪里，不能单独决定结果。

1. `p ≤ 展开阈值` 时可展开；`1 − p ≤ 收缩阈值` 时可收缩。
2. 只命中一个条件就选它。两个都命中且配置为方向优先时，按最近滚动方向选择：偏移增加则收缩，减少则展开。
3. 无方向、选择距离优先或两个条件都没命中时，选最近的端点；恰好一半时收缩。
4. 最后用页面总偏移校正，避免页面已经到顶而标题仍收缩，或越过行程却留下半截标题。

默认两个阈值都是 70%，冲突时方向优先，吸附时长 300 ms。例如预测进度为 40% 时两个条件同时成立，向上浏览与向下返回可以得到不同结果。调试时要同时记录预测偏移和方向。

回归入口：[几何测试](../../BuildSupport/tests/test_media_header_geometry.py)、[标签导航](../../BuildSupport/tests/test_tab_header_navigation.py)、[轮播底部模糊](../../BuildSupport/tests/test_carousel_shared_bottom_blur.py)。真机另测快速反向拖动、吸附中再次触摸、大字号和不同顶部安全区。

## 收起键盘

非搜索表单在页面级使用一次 `keyboardDismissToolbar()`，不在每个输入框或全局导航栈重复添加。本地文件命名和字幕延迟的系统弹窗改用 `alertKeyboardDismissToolbar`，仅在对应弹窗显示时为其输入框提供附件按钮。搜索页保留系统搜索键和取消行为。

真机回归：检查数字密码、Emby 线路端口、弹幕屏蔽词、API Key、文件重命名和字幕延迟。工具栏右侧只出现一个收起按钮；点击后输入保留，不触发提交、关闭弹窗或解锁。重新聚焦、切换输入框并返回搜索页，确认按钮没有重复或残留。
