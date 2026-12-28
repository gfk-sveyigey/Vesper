# Vesper 仓库协作约定

## 开始工作

- 先运行 `git status -sb`，确认位于 `dev`。只在 `dev` 开发，不创建临时分支或直接修改 `main`。保护已有改动，不用重置或清理工作区来解决冲突。
- 从 [docs/index.md](docs/index.md) 找到当前主题，核对实际源码、工程和测试。`docs/archive/` 只解释历史，不是当前要求。
- 用户只要求排查或方案时不修改项目。只在明确要求时提交、推送或发起发布流程，不自动合并。

## 文档分工

- [README.md](README.md) 是唯一的用户指南。安装提示、功能用法、设置入口、常见问题和隐私说明直接写在首页，不另设分散的用户手册。
- `docs/` 面向开发者，说明实现、限制、构建和验证。新增专题同步更新索引；修改用户可见行为时也检查 README。仓库级 AI 协作规则集中维护在本文件。

## 修改与验证

- 遵守[架构边界](docs/engineering/architecture.md)和[开发准则](docs/engineering/contributing.md)。复用现有播放会话和来源服务；不要让视图自行创建播放引擎。
- 用户可见文案同步八种语言。新增 Swift 文件核对 Xcode target；依赖变更同步检查工程、依赖清单、打包和许可。避免提交临时脚本、凭据、个人日志和测试媒体。
- 行为变化更新对应专题和回归检查。执行 `git diff --check`、`python3 -m unittest discover -s BuildSupport/tests -q`，按改动补充[专项检查](docs/engineering/testing.md)。说明跳过或无法运行的验证；源码检查不等于构建和真机验证。
- 需要验证 CI 时按完整提交 SHA 匹配工作流。成功后核对工件并返回 `github.com` 网页链接；如果路径未触发工作流，明确说明，不引用上一版工件。仅更新 `VERSION` 时不主动触发构建，提交标题采用 `v<版本号>`。
