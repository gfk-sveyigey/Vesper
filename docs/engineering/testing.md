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

该入口依次编译并执行真实 Emby API client 与 repository/session 两阶段检查；第二阶段保留 Movie、Series、Episode 的已看/收藏请求及精确空载荷断言。HTTP 夹具回归 `python3 -m unittest discover -s BuildSupport/tests -p test_emby_http_fixture.py -v` 无需 Swift，实际通过回环 HTTP 检查空 POST 缺省或显式 `Content-Length: 0`，以及非空 JSON 载荷。Trakt 策略检查的模拟响应包含显式响应头，覆盖 `Retry-After` 的有效值、缺省、零和非法值，核对外层 scrobble 队列接收限流错误且内部不重放。

Emby 详情回归分别执行用户单条详情和无用户的带 Fields 列表详情；`AirDays`、`Studios`、`SeasonCount` 的选择字段断言位于列表请求，两个响应均验证内容映射。无用户检查使用有效 guest context，仍断言没有个人记录写权限。Trakt 夹具逐代轮换合成令牌，覆盖初始过期再遇连续 401 时，第二次刷新必须使用第一次保存的 refresh token，且一次 API 调用仅在 401 后重试一次，然后断开连接。

Emby 图片夹具分别实现默认路径和带索引路径，缺图返回明确 404；真实 repository 检查覆盖带 tag 的默认 Thumb、Thumb 缺失后回退 Primary、两图均缺失和默认 Primary 缺失后的索引回退。图片请求继续核对合成认证头、图片 Accept/UA 及 URL 不含 token。检查图片结果时先要求非空，再解码带场景名的测试标记，避免把 nil 替换为空字节后丢失诊断。两阶段结束还要求服务线程无异常、15 次用户操作、两条详情路径及完整 12 次图片请求顺序全部匹配，才输出 `EMBY_HTTP_CONTRACTS` 通过摘要；JSON 图片标记仅验证原始响应字节和选择策略，不表示 ImageIO/设备图片解码通过。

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

来源身份验收命令为 python3 -m unittest discover -s BuildSupport/tests -p test_source_identity.py -v。它直接编译应用使用的 SourceLibrary、EmbyAccountStore、EmbyRepository、身份、精确凭据槽、迁移/持久化、磁盘缓存、mutation、播放当前身份状态、Emby 上报会话和 Trakt 发送队列文件；夹具只替换存储、网络、设备/图像/引擎 I/O，不切片复制隔离算法。认证与 HTTP 屏障位于实际生产 transport await 内；图片清单屏障位于实际检查后、原子提交前。

使用独立 UserDefaults suite、临时缓存目录、内存槽及受控 continuation，25 组行为覆盖账号/服务器碰撞、特殊 key、生产重认证/昵称/线路连续、ABA、队列与迟到请求、guest、nil/0/clear、字幕延迟隔离、歧义设备证据、legacy 只读隐私、完整迁移输入故障与提交中断/重启。播放当前状态、迟到 metadata、预载与恢复的身份决策来自应用实际使用的 PlaybackIdentityState；引擎退休/加载仍由 PlaybackSession 负责。任一编译或断言失败，以及缺少 swiftc/Combine/CryptoKit，都会失败，不跳过关键检查。每组先输出 RUN，再输出 PASS 或 FAIL，非零退出保留完整 stdout/stderr。dev Actions 在依赖解析与 IPA 构建前运行完整 Python 测试发现，并保留该步骤原始日志工件；原有条件跳过如实记录。此 harness 不代替完整 UIKit/Aether 编排、iOS 视图、后台/PiP、实际服务器或设备播放验收。

每次选择与改动相关的行。使用可分享的样本和测试账号。记录提交、设备、系统、来源、解码与输出路径、操作、预期和实际表现。

| 范围 | 操作与预期 |
| --- | --- |
| 来源与文件 | 本地和相册视频切换网格与列表，确认仅有进度条时缩略图底部显示渐变（网格 32 pt、列表 20 pt），清除进度后一起消失；拒绝或限制相册权限；快速切换来源再重启，确认最后选择有效。移动、重命名、删除临时样本，重名不覆盖，不能把目录移入自身 |
| 分享扩展 | 单个文件直接播放与保存分开验证；多选分享后核对数量，中断后清理暂存不能删除已保存文件 |
| 界面 | 横竖屏、大字号、减少动态效果和八语长标题。导航吸附冲突、轮播到详情、手势返回分别检查 |
| 播放 | 本地、Emby 原流和转码分别测试。拖动进度条中心与上下边缘，暂停时拖动不应意外恢复；连续跳转后画面、声音和时间一致 |
| 选轨 | 多版本、同语言不同音轨、字幕默认关闭、切换解码器；不能错选其他版本的轨道。耳机与扬声器分别验证 |
| 字幕与弹幕 | 测试重叠字幕、位图、在线 ZIP、多来源部分失败、停止与改词。核对正负延迟、样式预览滚动、弹幕导入失败保留原内容 |
| 外挂字幕记忆 | 本地、相册、Emby 各验证导入及在线下载后重开、切解码器、换片中取消恢复、改选与关闭、跨账号隔离。验证 7 天到期不续期、32 MiB 淘汰、清缓存不删原文件 |
| 后台与 PiP | 原生与软件路径分别执行[后台恢复场景](../playback/background.md)，核对字幕消失或重复、系统命令及前台恢复 |
| Emby 与 Trakt | 有下一集和无下一集的片尾行为、进度为零与缺失、手动标记未看、离线重试、账号切换后旧任务不能覆盖新数据 |
| 隐私 | 切换受保护来源，检查列表、搜索、后台快照和系统媒体信息；导出日志前确认无敏感凭据 |

## 文档变更

从 README 和索引逐级检查相对链接、源码路径、命令、语言键与对应测试。归档需保留入口和历史标识。纯文档修改不触发开发构建；文档与应用代码一起提交时按工作流的路径规则判断。

## 线路授权应用切片

同一 mandatory SourceIdentity runner 在原 25 组身份检查之后执行 9 组 ROUTE_AUTHORIZATION_BEHAVIORS，编译 Tests/EmbyRouteAuthorizationChecks.swift；这两组摘要分别计数。旧线路连续性夹具改为先保存候选、再走真实显式授权，原记录和退休断言保留。transport 在判断路径和模拟状态前无条件记录每条 URLRequest，不能用测试路由器代替生产拒绝。

`Tests/**` 的修改也触发 dev 构建，确保独立 Swift 检查的补修经过同一 mandatory runner。多来源故障钩子应修改实际选中的 `written` key；首来源 abort 的第三值不得误写次来源的意图记录，错误分类与逐来源冷恢复预期保持独立。故障前后及冷建记录保留逐源 head、完整 snapshot、精确槽原值和当时的来源准入状态，与未过滤请求账本按 fixture/source ID 关联。

九组依次覆盖精确 endpoint/IP 分类、恶意同名发现与迟到刷新、无许可零请求及两阶段合法同服、server/user 不匹配、迟到 PublicInfo、迟到 Users 与 ABA、槽/保存/未知结果与冷重建、旧 v2 原字节备份与单端点恢复、明确新登录失败及 HTTP guest。它们是生产 Foundation 链验证，不能代替 SwiftUI 设备操作、TLS/DNS 实连或 Aether 内部媒体请求验证。HTTP hostname 实际绑定、完整 redirect/handoff/TLS矩阵及设备播放仍为未验收范围。

发现组保留生产初始化、保存后的reload和合法刷新。IdentityIntegrationFixture在transport调用入口先同步记录不可变URLRequest及TaskLocal操作阶段，再记录接收顺序，不按许可过滤。测试等待初始Views/Resume的明确响应完成，再用continuation屏障让已准入的旧active Views在切线后到达；不靠sleep或关闭初始化。DISCOVERY_INTERLEAVING和IDENTITY_REQUEST输出合成请求ID、阶段、方法、URL/头/body及接收序号，证明旧的无归因时间窗口会包含合法在途I/O；生产发现的三个GET必须全部发往新active，且全量未过滤发送账本对两个恶意候选均为零尝试，原过期客户端和迟到发现提交断言继续保留。TaskLocal阶段只标测试操作来源。另由真实EmbyAPIClient在transport调用作用域内携带EmbyTransportCapture，字段取自其不可变operationContext或真实SourceSaveFence子lease：source/namespace/activation/credentialRevision、子lease ID、父授权attempt ID、保存ticket ID和purpose；无对应值时明确缺省。public/fresh probe的attempt-expected binding是先前捕获的预期身份，不冒称新账号已验证的binding。这些值不从接收时的library.current反推，也不是引擎跳次或OS socket证据。

同一 mandatory 入口随后执行独立计数的 8 组 REVIEW_REMEDIATION_BEHAVIORS：删除 snapshot 写前失败的持久撤销与冷恢复、首条意图/坏标记故障、正常删除重建与其他来源隔离、删除时 PublicInfo/Users/密码验证迟到、生产候选编辑及刷新两入口的完整候选/旧值/持续读失败/第三值矩阵、授权页作业在各验证阶段取消，以及旧页取消不影响新 attempt。测试直接调用 SourceLibrary、SourceRevocationStorage、EmbyAccountStore 和实际页面使用的 EmbyAuthorizationOperation；保留原 25+9 组全部断言。缺少 swiftc 时 mandatory 入口失败，8 组不得计通过或 skip。页面真实关闭和父页移除仍需 Apple UI 验证。

主授权、切线、候选编辑/刷新及通用 active 来源保存先确认 per-source prepared 意图，再写 snapshot，确认 target/abortOld 才收束。故障回归覆盖两个 metadata 生产入口：确认 old、确认 target、unknown 后恢复为本次 old/完整 candidate/更早完整第三值、坏值、持续读失败、意图写前/写后抛错/读失败/坏值、终态写前/写后抛错、后续 marker 不可写及所有屏障均无法确认。确认 old 仍保 active，写后抛错但完整 target/终态读回仍可成功；prepared 已确认时后续 marker 写失败不允许冷建复活。未确认任何屏障时保留诚实的当次停用边界，不把它计作持久撤销成功。

sourceCommitInterruptionChecks 从真实生产提交的 prepared 写后、snapshot 写后读回前、unknown 判定后 marker 写前、完整终态写后捕获合成存储字节与精确槽，以全新 accounts/library/cache 冷建。它覆盖这些有名边界的确定性切片，不能冒称任意进程终止或真实掉电实验。主保存、通用 persist、编辑和刷新分别执行该检查，组数仍为 25/9/8，不将子矩阵重复相加。

metadataPendingChecks 分别经 updateEmbyRoutes/refreshEmbyRoutes，保留旧页 PublicInfo 与新页 PublicInfo/Users/密码 POST 挂起，注入 metadata uncertain；不 cancel 当前挂起页也须因 fence/lease 退休拒绝迟到发送和提交。旧页取消/迟到 finally 在新的明确恢复作业仍挂起时释放，要求新作业不被取消、snapshot/槽不被覆盖，再确认新登录和冷恢复。这些是 metadata 回归，不能以 removalPendingChecks 的删除场景代替；实际 SwiftUI 关闭、父页移除仍须 Apple UI 证据。

assertQuarantined 直接驱动旧 client 的 token GET、包含合成密码 body/代理头/query 的 POST、冷建 client 获取、reload/连接检查及无密码保存，要求过滤前 transport 账本零新准入。接收侧可以完成退役前已经准入的 request ID，但不能出现新 ID；禁止用接收数量增加直接推断冷建重新准入，也不按 host 或 phase 过滤掉不合规发送。IDENTITY_ADMISSION_BOUNDARY/IDENTITY_COMMIT_CUT 是执行时证据；只定义代码或缺 Swift 不得写 PASS。原始账本的 TaskLocal phase 只标测试发起操作；实际client/lease捕获另外携带，尚无引擎parent-hop或OS socket全链关联。

HTTP fixture 在 parse_request 成功后、方法分派和任何路径判断前记录全部已解析 HTTP 方法，包括 DELETE 和未支持方法；账本含独立请求 ID、原始头/body、响应状态和 Location。Python 回环回归覆盖这些记账行为，原 Swift HTTP runner 的 15 动作、12 图片契约及越界拒绝断言继续保留。该账本没有观察 Swift activation 或引擎内部跳次，不能把本地请求 ID 当作生产身份关联证明。

依赖升级后 Actions 解析 Package.resolved，运行 BuildSupport/verify_playback_dependencies.py 核对完整官方 revision/包身份并保留证据。仍须核对最终 SHA 的 app 编译、实际嵌入和 IPA 本体 SHA256；声明组合或源码检查不能代替这些结果。


身份准入与接收时序检查要求区分四层：client许可检查、同步fake transport入口、fixture接收、真实OS提交。IDENTITY_REQUEST无条件保存完整合成method/URL/query/headers/body、fixtureID、生产capture和transportOrder；IDENTITY_CAUSALITY用同一个加锁序列记录transport_entry、已捕获的delivery hold、fixture_receive、真实didCommit退役回调及明确边界。TaskLocal仅传递真实已捕获值，不能凭phase或URL补造身份；fake transport入口不写作OS submit。所有fixture均保留失败前原始账本，缺字段写缺省。

线路第3组保留无许可/旧consent/敏感头/query的原断言，先等待合法初始化和切线后Views/Resume的明确响应完成，再以continuation将旧active已经进入transport的Views挂起到退役后接收。CONSENT_ADMISSION_INTERLEAVING要求该受控构造中接收总数确实增加，但transport未新增；随后独立显式调用退休client，必须抛stale且进入transport前拒绝。每条晚接收ID必须在边界前准入集合中；断言不按host/phase丢掉新发送。该构造只在实际执行输出后才算动态证据，不能倒推历史失败的唯一具体请求。

同类oracle按具体场景处理：legacy冷建、删除pending、授权页取消/lease失效等本应零接收的隔离窗口，先settledSave等待原初始化明确完成，仍保留原接收数量强断言，并加全量transport零新准入检查；不关闭reload或睡眠等待。无任何来源的新登录无consent继续要求接收及transport全空。原25中的单一受控HTTP gate、实际Trakt sender计数、指定IdentityProbe与图片inventory缓存调用计数不是任意后台接收总数，保留原断言。metadata四挂起阶段、prepared/终态/冷切片及unknown敏感准入回归继续独立注册在原25/9/8组，不能以取消或删除case替代metadata覆盖。

Q6 保守恢复回归位于原第23组，注册及摘要仍为25/9/8。conservativeRecoveryChecks 用真实保存后的字节/精确槽复制到全新 storage/accounts/library/cache，覆盖缺失/坏值/错 source/version/无 accepted/自前驱意图、prepared、缺失/坏值/不匹配 marker、旧 nil binding、有无 grant 及读故障；保留原字节、保护标记、个人记录及所有槽，直接驱动旧 token GET、密码 body/代理头/query POST、reload/health/无密码保存，要求全量 transport 零新准入。coldCredentialEvidenceChecks 经实际冷恢复覆盖精确槽缺失/读失败及 source、binding、grant ID、endpoint 错配；恢复再次失败后修复槽可用性也不能继承已隔离 old 的资格。recoveryStorageFaultChecks 区分认证失败、marker 读/写前/写后/第三值、槽、snapshot 和终态失败，不能用正常 active 来源的失败保 old 来替代隔离来源。旧v2恢复夹具改为明确密码登录，原 raw backup 失败/成功及候选零探测断言保留。

N02 isolatedRecoveryFailureChecks 复用真实主保存的 prepared-before-snapshot、snapshot-before-readback、unknown-before-quarantine-marker 切片；每片已有非nil匹配 marker，后续 marker 写失败以独立核验 intent 屏障。分别注入恢复 snapshot 写前/写后 exact old/完整第三值、abortOld 写前/确认读失败/第三值、target 写前/确认读失败/第三值，以及写后throw但完整 target/terminal 读回成功的正例。失败后全新冷建保持旧授权零新准入；持续 terminal 读失败仍阻止网络，故障解除后只有确实写入且可靠读回的新 target 可恢复，不能用 abortOld 补旧资格。sourceIntentResolutionChecks 覆盖部分多来源 prepare/target/abort 故障、确认读失败与第三值、捕获的旧 prepared/terminal resolve 及持久 A1→B→A3 冲突。上述是可执行定义；是否编译/执行须按对应SHA实际日志单列，不能以定义数量计PASS或把内存切片当真实掉电。

IDENTITY_RECOVERY_STORAGE 在实际执行时保全来源 snapshot/intent/marker 原 Data 的 Base64 及合成精确槽；测试网络账本仍先无条件记录再归因。该输出仅属于合成夹具，不接入真实用户 Keychain 或生产日志。
