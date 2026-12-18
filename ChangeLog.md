# Changelog / 变更日志

本文件记录微信读书 KOReader 插件（K4 分支）各版本的重要变更，条目采用中英双语，聚焦用户可见的功能与 Bug 修复。
All notable changes are documented here in both Chinese and English, following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [v9.16] - 2026-12-16

### Fixed / 修复

- 修复关闭安全模式后整本 EPUB 下载失败：整本流式组装传入布尔存在集合，发布校验却按数值大小比较，触发 `attempt to compare boolean with number`；现在 OPF 校验同时接受数值大小与布尔存在值。
  Fix whole-book EPUB download failure after Safe mode is disabled: streamed assembly passes a boolean presence set while verification compared it as a number; OPF checks now accept both numeric sizes and boolean presence values.
- 修复 K4 FAT 文件系统上的凭据写入失败：chmod 成功但 stat 保留 755/777 时不再丢弃凭据，改为一次性告警并继续持久化；其他异常权限仍 fail-closed。
  Fix credential writes on K4's FAT-like filesystem: a successful chmod followed by 755/777 no longer drops the write; it logs once and persists, while other unexpected modes still fail closed.
- 大书架同步恢复：修复书架数量较大时刷新不完整的问题（客户端重定向处理配合书架刷新按批补齐）。
  Large bookshelf sync is restored: shelf refresh now completes correctly for large libraries (client redirect handling works together with batched shelf refresh).

- 章节上传 owner 正确释放；单章 EPUB 发布补齐 `toc.ncx` 并在引用缺失时直接失败（fail-closed），不再产出损坏包。
  Offline upload releases its owner correctly; single-chapter EPUB publishing now includes `toc.ncx` and fails closed on missing references instead of producing a broken package.

- Cookie 满 32 键上限时仍可更新已有键；网关类 API 增加有界限额；QR 节流令牌接受小数；凭据模式检查容忍 K4 统计口径差异。
  Updating an existing key still works at the 32-cookie cap; gateway APIs get bounded limits; QR pacing tokens accept decimals; credential mode checks tolerate K4 stat quirks.

- 请求节流改用延迟重排，不再把正常等待计入失败；服务端退避阶梯行为不变。
  Request pacing now defers rescheduling instead of counting normal waits as failures; the server backoff ladder is unchanged.

### Changed / 变更

- 移除休眠的 k4tls 传输后端（含 `libk4tls.so` 出包注入）：LuaSec 是唯一传输后端，出包管线相应精简，包体不再包含 Rust TLS 资产。
  The dormant k4tls transport backend (and its `libk4tls.so` package injection) is removed: LuaSec is the sole transport backend, and the release pipeline no longer fetches or ships Rust TLS assets.

- 二维码登录页移除风险告知文案（界面更简洁，安全行为不变）。
  The QR login page no longer shows the risk notice (cleaner UI, security behaviour unchanged).

- 发布工作流加固：验证与出包两个 job 固定构建同一 SHA，出包资产仅在完整测试门禁通过后发布。
  Release workflow hardening: the verify and build jobs now pin to one SHA, and assets are published only after the full test gates pass on that exact commit.

## [v9.15] - 2026-12-05

### Added / 新增

- 安全模式（设置子菜单，默认开启）：一键停用整本 EPUB 下载与章节自动预下载，单章下载不受影响；关闭后各下载设置恢复自身行为。
  New Safe mode toggle (Settings, on by default) disables whole-book EPUB download and automatic chapter prefetch; single-chapter downloads are unaffected, and turning it off restores each download setting's own behaviour.

- 请求节流（设置子菜单，默认开启）：同类请求之间保持小间隔并附毫秒级抖动；服务端明确推回的作用域自动冷却，并按 15/30/60/90 秒阶梯退避，成功后解除。
  New Request pacing toggle (Settings, on by default): same-kind requests keep a small jittered gap, and a scope the server pushes back on cools down with a 15/30/60/90-second backoff ladder that clears on success.

### Changed / 变更

- 阅读时间上报节奏调整为 60 秒基数加 0-1 秒随机抖动，单次上报窗口上限 60 秒（整数秒）；阅读位置不变时改发不含位置的心跳报文，服务端拒绝该报文后自动回退完整报文（登录态类拒绝不受影响）。
  Reading-time reports now fire on a 60-second base cadence with 0-1 s of additive jitter and a 60-second single-report window (integer seconds); an unchanged position sends a position-less heartbeat, with automatic fallback to the full payload when the server refuses it (login-shaped rejections keep heartbeats).

- 上报等写请求不再做传输层盲目重试：传输层失败视为「未确认」窗口，最多补发一次，同一窗口连续两次未确认则放弃（不重复记账、不重放），明确结果（成功/拒绝/续期等）重置追踪。上报状态页会提示未确认状态。
  Report writes are no longer blindly retried at the transport level: a transport failure marks the window unconfirmed, replayed at most once, and dropped without double-booking after two unconfirmed attempts; definite outcomes (accepted / rejected / renewed) reset the tracking. The report status page surfaces the unconfirmed state.

### Fixed / 修复

- 服务端按书致命错误码（-2003/-2008/-2030/-2040）现在会立即终止该书的下载任务与上报循环，并在状态页显示拒绝码；坏书不再拖住队列，换书后自动恢复。
  Per-book fatal server codes (-2003/-2008/-2030/-2040) now terminate that book's download job and report loop immediately and surface the code on the status page, so one rejected book no longer stalls the queue; opening another book recovers automatically.

### 补充 / Addendum（2026-12-05，随本条目补充，不单独发版 / folded into this entry, no separate release）

以下补充取代上方的心跳默认值与未确认窗口处理说明。
The following supersedes the heartbeat default and unconfirmed-window handling described above.

- 「心跳报文省略位置」改为默认关闭（兼容性考虑，新配置键 `read_report.time_only_enabled`）；需要时可手动开启。开启后，若服务端拒绝某本书的心跳报文，插件按书记住该结果并在后续改发完整报文。菜单新增对应开关项。
  "Omit position in heartbeats" now defaults to off (for compatibility; new key `read_report.time_only_enabled`) and can be enabled manually. When enabled and the server refuses a book's heartbeat, the refusal is remembered per book and later reports fall back to the full payload. A matching menu toggle is added.

- 阅读时长上报调整为实时直发：移除离线账本与持久化队列，上报失败或结果未确认的时段直接丢弃，不再落盘、不再开机补发、不再重放；稳态上报节奏仅保留 60 秒基数 + 毫秒级抖动。升级加载配置时，旧版本持久化的上报状态会被安全清除，不影响其它设置与进度同步功能。
  Reading-time reporting is now real-time only: the offline ledger and persisted queue are removed, and a failed or unconfirmed report window is discarded outright (never written to disk, replayed on startup, or re-sent); the steady cadence is just the 60-second base plus jitter. Legacy persisted report state is safely cleared when the config is loaded on upgrade; other settings and progress sync are unaffected.

- 补充复核：零时长不发送；离线或熔断恢复重新计时，成功窗口不保留超额积压，异常结果也直接丢弃。续期仅用于后续窗口，不再重发当前窗口；HTTP 业务拒绝与传输故障分别处理，进入阅读时被拒绝则停止后续发送。心跳位置快照按书隔离，进度上传始终携带位置。
  Review follow-up: zero-duration ticks send nothing, offline/breaker recovery starts a new window, and neither capped overflow nor unknown outcomes are retained. Renewal only prepares future windows without resending the current one. HTTP business rejections are distinguished from transport failures, and rejected enter requests stop further sends. Heartbeat positions are book-scoped and progress uploads always include position.

- 加固：单次认证失败（-2012 / 续期过期）不再立即显示「需重新登录」；只有连续两次认证类失败才 latch 提示，期间失败窗口仍按既有策略丢弃，成功或非认证失败会重置确认计数。续期拒绝日志现在区分「没有 Set-Cookie」与「短 skey（含字符数）」，便于真机分辨瞬时抖动与真实会话失效。
  Hardening: a single auth-shaped failure (-2012 / expired renewal) no longer shows the "re-login required" hint immediately; the hint is latched only after two consecutive auth-shaped failures, while failed windows are still discarded, and a success or non-auth failure resets the confirmation streak. Renewal rejection logs now distinguish "no Set-Cookie header" from a short `wr_skey` (including its length), so device logs can tell a transient glitch from a truly dead session.

### 补充 / Addendum（2026-12-13，随 v9.15 条目补充，不单独发版 / folded into this entry, no separate release）

以下为 2026-12-13 审查报告的确认问题修复；版本仍为 v9.15，未出包。
The following fixes address confirmed findings in the 2026-12-13 audit report; the version stays v9.15 and no package was produced.

- 关闭文档时的进度上传改为独立快照任务：不再被关闭流程递增的代次取消，上传结果只写回原书记录，不会把新打开的书误标为已验证。
  Document-close progress upload now uses a detached snapshot: it is no longer cancelled by the generation bump during teardown, and its result only updates the original book, never marking a newly opened book verified.
- EPUB 组装前置校验加强：spool 资产路径规范化为相对路径；正文和图片读取失败或为空时直接失败，不再写入空内容；发布前校验必需文件与内容引用，损坏章节不会覆盖旧缓存。
  EPUB assembly is now fail-closed: spooled asset paths are normalized to canonical relative paths; missing/empty chapter bodies or assets abort publishing; required entries and references are checked before the atomic rename.
- 断点续传改为“验证通过后一次提交”：资产元数据缺失、非法或资产文件缺失的章节不会被当作已完成；章节选择按 UID 幂等，写元数据失败不会留下半提交状态。
  Resume now commits a chapter only after body and asset metadata fully validate; corrupt or missing asset metadata no longer yields a missing-images EPUB; chapter selection is UID-idempotent.
- 凭据与 Cookie：合并器与凭据文件共用一套名称/值白名单；辅助 Cookie 不再使整份凭据失效，关键 `wr_*` 值损坏仍整份拒绝；满 32 键时仍可更新已有键；回退写路径检查 chmod 与最终权限；登出会返回磁盘清除失败。
  Cookie and credential storage share one whitelist; auxiliary cookies no longer invalidate the whole credential file while malformed critical `wr_*` values still fail closed; updating an existing key works at the 32-key cap; fallback writes verify chmod and final mode; logout reports disk-clear failures.
- 生命周期：宿主注入的翻页避让与目录恢复回调现在真正保存在构造器中；30 秒内同书重开仍跳过远端拉取，但本地位置可用于阅读时长上报；手动后台上报使用进程级唯一 owner，新实例接管时取消旧定时器。
  Host-injected page-turn and catalog-recovery callbacks are retained by constructors; same-book reopen within 30s still skips the remote pull but supplies a local position for reporting; manual background reporting uses one process-wide owner and cancels the previous timer on takeover.
- 下载、缓存与传输：下载异常无条件收尾；缓存跨文件系统迁移分块复制并传播所有 IO/子目录错误，失败不切换索引；行内图片缓存只保存完整资产且写盘成功后才建立；真实 Client 抛出的 closed/reset 等瞬态错误继续 QR 轮询；写请求默认不重试，续期显式关闭重试；传输日志去除 URL 查询串。
  Download errors always clean up; cache migration uses chunked copy with full error propagation and never switches the index on failure; inline-image cache stores complete assets only after a successful write; real Client transport exceptions keep QR polling for transient errors; write requests no longer retry by default (renewal explicitly disabled); transport logs strip URL query strings.
- 工程与性能：文本/JSON 响应启用默认 mid-body 上限；缓存扫描修复作者和章节路径时纳入统一变更判定；SQLite 单行 JSON 损坏返回不完整而非部分结果；登录端点按 `login` scope 节流；报文构造器不修改调用方 options；发布 workflow 绑定同 SHA 测试、tag/版本/包内容验收并固定第三方 action SHA；Base64 解码的交换阶段改为字节表分块重建，输出保持不变。
  Default mid-body caps apply to text/JSON responses; cache scan includes author/chapter-path repairs in the shared change decision; SQLite returns incomplete on corrupt rows; login endpoints use the `login` pacing scope; payload builders no longer mutate caller options; release workflow requires same-SHA tests and validates tag/version/package contents with pinned action SHAs; Base64 swap staging uses byte tables with chunked rebuild and unchanged output.

- 发布验收补齐：关闭上传在进程内按账号+书籍单飞，EPUB 发布前独立解析 ZIP 中央目录并核对 OPF manifest/spine 引用，续传首批扫描纳入统一异常收尾，QR 轮询区分调度 tick 与实际请求并在 pacing 冷却期不发包。
  Release-gate closure: close uploads are process-wide single-flight per account+book; EPUB publishing parses the ZIP central directory independently and validates OPF manifest/spine references; the first resume-scan batch shares the guarded error path; QR polling separates timer ticks from HTTP requests and sends nothing during pacing cooldowns.
- 文本响应改为端点级预算（login/report/content/mp/default）；Base64 交换阶段在 LuaJIT 使用单个 FFI 缓冲区、纯 Lua 5.1 回退字节表。
  Text responses use endpoint-scaled budgets (login/report/content/mp/default); Base64 swap staging uses one FFI buffer on LuaJIT with a pure Lua 5.1 byte-table fallback.

### 补充 / Addendum（2026-12-14，随 v9.15 条目补充，不单独发版 / folded into this entry, no separate release）

- 请求节流的内联等待上限从 5 秒收敛为 1 秒：仅正常 same-scope 间隔仍内联等待，15/30/60/90/300 秒冷却一律延后，避免 KOReader UI 线程被节流阻塞。
  The pacing inline-sleep ceiling is reduced from 5s to 1s: only normal same-scope gaps sleep inline; 15/30/60/90/300s cooldowns are always deferred so the KOReader UI loop is not blocked.
- 主线彻底清理归档的 k4tls Lua 绑定：删除 `weread/lib/k4tls.lua` 与其 spec、module-map 项和 dev 直连依赖；完整实现归档到 `origin/k4tls-archived`。主线仅支持 LuaSec，旧 `WEREAD_TLS_BACKEND=k4tls` 会回退 LuaSec 并记录可检索原因；发布包门禁同时拒绝 k4tls Lua 绑定与原生库。
  Mainline removes the archived k4tls Lua binding, its spec, module-map entry and direct dev dependency; full implementation is preserved on `origin/k4tls-archived`. Mainline is LuaSec-only, legacy `WEREAD_TLS_BACKEND=k4tls` falls back with a searchable reason, and release gates reject both the Lua binding and native library.
- 阅读时长调参收口为单一 `TUNING` 表，审计编号集中到一处说明；`main.lua` 初始化拆为五个阶段函数并移除全局 `math.randomseed`，pacing 与设备 ID 改用模块内局部 PRNG。
  Read-report tuning values are consolidated into one `TUNING` table with audit references centralized; `main.lua` init is split into five stage functions, global `math.randomseed` is removed, and pacing/device IDs use module-local PRNGs.

### 补充 / Addendum（2026-12-15，随 v9.15 条目补充，不单独发版 / folded into this entry, no separate release）

- 修复大书架同步：`/shelf/sync` 的网关响应不再误用默认 4MiB 文本上限，改为仅该端点使用 16MiB mid-body 上限；K4 约 10k 本书的响应不会再在传输层被截断，书架可以正常更新。
  Fix large-shelf sync: `/shelf/sync` no longer inherits the generic 4MiB text ceiling; only that API gets a 16MiB mid-body limit so ~10k-book K4 shelves are not truncated before parsing.
- 书架缓存一致性：SQLite 写失败时不再写入“已同步”时间戳，下一轮打开会重试；错误响应不再被当作空书架落盘；Client 与 UI 双层校验 `books` 载荷。
  Shelf-cache integrity: a failed SQLite write no longer records a sync timestamp, error payloads are never cached as an empty shelf, and the `books` payload is validated in both Client and UI.

### 补充 / Addendum（2026-12-15，随 v9.15 条目补充，不单独发版 / folded into this entry, no separate release）

- 修复近期审查暴露的边界问题：QR pacing token 兼容三位小数；K4 凭据权限检查兼容前导零与无 stat 输出；离线关闭上传释放单飞 owner；单章 EPUB 补齐 toc.ncx 并对损坏正文 fail-closed；Cookie 满额不再阻断同一响应头后续已有键更新。
  Fix review findings: QR pacing tokens now accept three decimals; K4 credential mode checks accept leading zeros and missing stat output; offline close-upload releases its single-flight owner; single-chapter EPUBs include toc.ncx and fail closed on missing bodies; a full Cookie jar no longer blocks later existing-key updates in the same header.
- pacing defer 不再被计为失败：新增共享解析 helper；阅读上报保留窗口并短延期，下载步骤按服务端要求重排并设上限；网关 API 按接口设置响应上限（shelf/chapterinfo 16MiB、stats/search 8MiB、book info/progress 更低），release workflow 两个 job 固定到同一 SHA。
  Pacing defers are no longer counted as failures: a shared parser keeps read-report windows and reschedules download steps with a bounded retry; gateway APIs get per-endpoint response ceilings (shelf/chapterinfo 16MiB, stats/search 8MiB, lower for info/progress), and both release jobs are pinned to the verified SHA.

### 补充 / Addendum（2026-12-16，随 v9.15 条目补充，不单独发版 / folded into this entry, no separate release）

- 修复安全模式分章缓存的详情展示：书籍详情现在把任何有效缓存（整本 EPUB 或章节 EPUB）识别为“已缓存”，可从“打开缓存书籍”进入首个有效缓存；章节下载完成后会原地刷新书籍详情菜单。
  Fix safe-mode partial-cache display: book details now treat any valid cache (whole-book or chapter EPUB) as cached, open the first valid cached file, and refresh the detail menu after chapter downloads complete.
- 整本缓存优先：整本 EPUB 与分章缓存共存时，目录标记、章节打开/跳转、云端进度跳章均优先使用整本 EPUB，并按目录索引跳转到目标章节，避免切到未单独下载的章节。清除本书/全部缓存会显式删除 `cached_full_book`、`cached_file` 与所有 `cached_chapters` 记录路径，同时保留缓存根目录安全校验。
  Whole-book cache priority: when both cache types exist, chapter markers, open/jump flows and cloud-progress jumps use the full EPUB and jump by catalog index. Cache clearing explicitly removes `cached_full_book`, legacy `cached_file` and every `cached_chapters` path while retaining root-path safety checks.

### 补充 / Addendum（2026-12-17，随 v9.15 条目补充，不单独发版 / folded into this entry, no separate release）

- 修复阅读中偶发“登录已过期”假阳性：`succ=1` 但完全无 Set-Cookie 的 K4 瞬态续期响应归为 stale，不再计为认证失败；短 wr_skey、HTTP 401/403 与明确 invalid session 仍判真过期。续期成功会清除认证确认计数并解除过期状态，中文提示改为“登录状态异常，请检查网络或重新扫码”。
  Fix intermittent false "login expired" hints: K4's transient `succ=1` renewal response with no Set-Cookie is now stale instead of expired; stub wr_skey, HTTP 401/403 and explicit invalid-session responses remain true expiry. Successful renewals clear the auth strike and latch, and Chinese UI wording now asks users to check the network or rescan instead of asserting expiry.
- 重启后若持久化页脚异常提示仍在，首次成功上报会触发恢复清理；保留真正过期提示跨重启显示，避免把旧状态当作当前会话结论。
  A persisted footer hint after restart is cleared by the first accepted report, while a genuinely expired session hint remains visible across restart instead of being treated as proof about the new session.

## [v9.14] - 2026-12-02

### Fixed / 修复

- 封面 URL 归一化补 `/s_` token（port upstream cc100e0，PR #186）：小图封面源不再停留在低清 token，统一升级到 t9_；整本 EPUB 发布封面经同一 helper 同步受益。
  Cover URL normalization now also maps the `/s_` token to `/t9_` (ported from upstream cc100e0, PR #186); small cover sources no longer stay low-resolution, and the full-book EPUB published cover benefits through the same helper.

### Changed / 变更

- 位置映射全书分支由逐章线性扫描改为二分查找，并支持 `options.catalog` 预构建目录复用（port upstream 81e139a，#170）：`capture_local` 将章节目录缓存进 `document_context`，read-report tick 不再每 30 秒重建目录（上游同项改造实测 2290.7ms → 119.8ms）。
  The full-book branch of position mapping now binary-searches the nondecreasing cumulative word counts and accepts a prebuilt catalog via `options.catalog` (ported from upstream 81e139a, #170); `capture_local` caches the catalog in `document_context` so the per-tick read report stops rebuilding it (upstream measured 2290.7ms → 119.8ms for the same change).

## [v9.13] - 2026-11-15

### Added / 新增

- 扫码登录限时自动关闭：提示条如实显示「请在 5 分钟内扫码，超时将自动关闭」，到期静默关闭不弹窗；轮询超时 8s→3s（K4 菜单式交互下 UI 不冻结）。
  The QR login dialog auto-closes silently after 5 minutes; polling timeout reduced from 8s to 3s to eliminate UI freezes on K4.
- 下载器图片逐项写盘：每张图片下载成功后立即写入暂存目录，单章累计上限 64 MiB / 200 张（不再全量驻留内存）。
  Chapter images are written to the spool directory immediately after download; per-chapter cumulative limits (64 MiB / 200 images) prevent OOM.
- 下载前自动清理页缓存（Kindle 限定）：扩大下载前可用内存余量；download_perf 每行附 memfree_kb 供崩溃取证。
  Page cache is dropped at download start on Kindle devices; download_perf now records MemFree for post-crash forensics.

### Fixed / 修复

- 断点恢复后成功补下的章节不再被旧失败记录阻止发布整本 EPUB（D-01）。
  A chapter that failed in a previous session and succeeded on resume is properly cleared from the failed list, allowing the book to publish.
- 资产元数据写入失败时章节不再被标记为完成（D-04），避免恢复后生成缺图 EPUB。
  Asset metadata write failures now fail the chapter instead of marking it complete.
- 章节正文响应补硬性 8 MiB 大小限制（D-06）。
  Chapter shard responses now have a hard 8 MiB size cap.
- k4tls 从主线剔除：菜单 Rust TLS 条目删除、settings 恢复删除；LuaSec 为主线唯一传输后端。k4tls-archived 分支保留完整功能。
  k4tls removed from the mainline: menu entry and settings restore removed; LuaSec is the sole transport backend. Full k4tls code preserved in the k4tls-archived branch.
- main.lua init 的 pcall 防御修正（require 求值在 pcall 之前），standby_guard 缺失不再导致插件加载失败。
  Fixed init pcall defense: require evaluation now properly wrapped, preventing plugin load failure on missing standby_guard.
- 账号管理从设置移入主菜单账号子菜单（菜单简化，单一入口）。
  Account management items consolidated into the main menu account submenu, removed from Settings.


- 登录菜单项会话状态化显示：Cookie 过期显示「会话已过期 · 用户名」，重启后由持久 footer hint 快照兜底。
  The login item now reflects session state rather than credential presence alone, with a persisted footer-hint snapshot across restarts.
- 登录项长按清除账户：`hold_callback → confirmClearAccount`（ConfirmBox 二次确认）。
  A hold gesture on the login item routes to the existing confirmClearAccount dialog.

### Changed / 变更

- 2026-11-12 三仓审查后，`tools/check_version_sync.py` 同时校验 `README.md` 的版本字面量；`client.lua` 的 k4tls 注释与默认后端（`luasec`）对齐；`README.md` 三处版本更新为 v9.12。
  After the 2026-11-12 three-repo audit, the version gate also checks README.md, the k4tls comment matches the actual luasec default, and README quotes v9.12.

## [v9.12] - 2026-11-10

### Fixed / 修复

- 修复扫码登录底部按键提示条始终不显示的问题：`UIManager:show()` 不带刷新类型时 KOReader 会直接丢弃硬件刷新，提示条画进了缓冲区却从未上屏；现改为非闪烁刷新、只覆盖提示条区域。
  Fixed the bottom key-legend bar never appearing during QR login: `UIManager:show()` without a refresh type drops the e-ink refresh entirely, so the bar was painted into the framebuffer but never reached the panel; the legend strip is now refreshed explicitly with a non-flashing update.

## [v9.11] - 2026-11-10

### Fixed / 修复

- 修复弱网下扫码登录因连接关闭被误判为失败、会话被中断的问题；无 HTTP 状态的请求一律视为传输暂态，继续轮询到会话过期。
  Fixed QR login being aborted when a weak-network poll hits a closed socket; requests without an HTTP status now stay pending until the session expires.
- 二维码对话框改为延迟 0.2 秒渲染并加入会话守卫，避免 Kindle 首帧刷新导致二维码显示不完整。
  Deferred QR dialog rendering by 0.2s with session guards to prevent first-frame clipping on Kindle.

## [v9.10] - 2026-11-10

### Fixed / 修复

- 扫码登录提示改为底部锚定条，不再遮挡二维码；取消、超时、失败、完成路径统一关闭提示。  
  QR login hints now appear as a bottom-anchored bar instead of covering the QR code; the hint closes on every exit path (cancel, timeout, failure, completion).
- weread-only 模式下「设置」等菜单项恢复可选：收敛菜单改用与完整菜单同源的 TouchMenu，子菜单、勾选态与方向键导航一致。  
  In weread-only mode, menu entries such as Settings are selectable again: the compact menu now uses the same TouchMenu as the full menu, with working submenus, checkmarks and D-pad navigation.

## [v9.9] - 2026-11-10

### Fixed / 修复

- Cookie 续期不再在服务端确认失效会话却返回无效会话密钥时误报成功。  
  Cookie renewal no longer reports success when the server acknowledges a dead session but returns an invalid session key.
- 重新登录后自动清除页脚「登录已过期」提示并恢复阅读时长上报。  
  After a successful re-login, the "login expired" footer hint is cleared and reading-time reporting resumes automatically.
- 二维码登录无需扫码即可用 Back 取消、Menu 退出 KOReader。  
  QR login can be cancelled with Back or quit with Menu without scanning.
- 服务端返回重复 Set-Cookie 头时不再误判续期状态。  
  Renewal state is no longer misjudged when the server sends repeated Set-Cookie headers.

## [v9.8] - 2026-11-08

### Added / 新增

- 菜单回落显式记录错误；启动标记删除失败时下次启动自动重试。  
  In-app menu fallback now logs an explicit error; the launch marker is retried on the next start if removal failed.
- 新鲜度判定兼容时钟回拨；发布打包拒绝脏工作区或未打 tag 的提交。  
  Freshness checks handle backwards clock jumps; release packaging refuses dirty or untagged trees.

### Fixed / 修复

- 后台书架同步在已打开页面原地刷新，保持当前页码。  
  Background shelf sync refreshes the already-open shelf in place, keeping the current page.
- ReaderUI 重建后不再重复包裹关书回调。  
  Reader UI rebuilds no longer wrap the close handler twice.

## [v9.7] - 2026-11-08

### Added / 新增

- weread-only 菜单新增「Reading style」，直达字号、字体、行距与边距设置。  
  "Reading style" entry in the weread-only menu opens the native font, size, line spacing and margin settings directly.

## [v9.6] - 2026-11-08

### Fixed / 修复

- 书架刷新与下载完成后的指示器更新不再跳回第一页。  
  Shelf refresh and post-download indicator updates no longer jump back to the first page.

### Added / 新增

- 后台同步原地更新已打开的书单并保持翻页位置。  
  Background sync updates the open book list in place, preserving the page position.

## [v9.5] - 2026-11-08

### Added / 新增

- weread-only 菜单末尾新增「Exit KOReader」退出项。  
  "Exit KOReader" entry at the end of the weread-only menu.

## [v9.4] - 2026-11-08

### Fixed / 修复

- 未登录设备首次启动 weread-only 时直达二维码登录，不再卡在不可达的书架。  
  On a never-logged-in device, weread-only start opens QR login directly instead of an unreachable bookshelf.

## [v9.3] - 2026-11-08

### Added / 新增

- weread-only 模式下关书返回书架；Menu 键打开收敛的微信读书菜单。  
  Closing a book in weread-only mode returns to the bookshelf; the Menu key opens the compact WeRead menu.

## [v9.2] - 2026-11-08

### Added / 新增

- 书架分页懒加载，万本级大书架首次打开与翻页保持流畅。  
  Lazy, paged shelf loading keeps large libraries responsive on first open and while paging.

### Changed / 变更

- 同步成功后五分钟内跳过后台书架同步，减少等待与耗电。  
  Background shelf sync is skipped for five minutes after a successful sync, reducing waiting time and power use.

## [v9.1] - 2026-11-08

### Added / 新增

- weread-only 启动默认打开上一本微信读书书籍。  
  weread-only start reopens the last WeRead book by default.

### Changed / 变更

- 书架立即展示本地缓存并在后台静默同步；启动延迟缩短。  
  The shelf shows the local cache immediately and syncs online in the background; autostart delay shortened.

## [v9.0] - 2026-11-08

### Added / 新增

- 新增 weread-only 启动模式（配合 K4weread 扩展），一键进入仅微信读书与必要设置的会话，Home 键打开书架。  
  weread-only launch mode (with the K4weread extension): a single entry into a session containing WeRead and essential settings only, with Home opening the bookshelf.

## [v8.4] - 2026-10-31

### Fixed / 修复

- 回退 v8.3 的自定义 socket 创建（明文请求发往 HTTPS 端口致全部请求失败）；请勿使用 v8.3 包。  
  Reverted the custom socket creation from v8.3, which sent plain HTTP to the HTTPS port and made every request fail; use this package instead of v8.3.

## [v8.3] - 2026-10-27

### Fixed / 修复

- 切换账号时清除旧账号的水印与账本，避免旧账号离线时长以新账号身份上报。  
  Switching accounts clears the previous account's watermarks and ledgers, so offline reading time is never reported under the new account.

### Changed / 变更

- 上报、重试与补报间隔加入小幅随机抖动。  
  Reporting, retry and catch-up intervals now include a small random jitter.

## [v8.2] - 2026-10-26

### Added / 新增

- CI 增加版本号一致性门禁，发布包附 SHA-256 校验和。  
  Version consistency gate in CI and SHA-256 checksums for release packages.
- Wi-Fi 图标改为反映真实链路（射频开启、已关联、已获取地址），不支持的设备自动回退原生行为。  
  Wi-Fi status icon now reflects an actual link (radio on, associated, address assigned), falling back to the native behaviour on unsupported devices.

### Fixed / 修复

- 跳页百分比保留小数，不再因四舍五入跨到相邻页。  
  Jump-to-percent keeps decimals instead of rounding to a neighbouring page.
- 进度上传校验账号指纹，丢弃此前登录账号的结果。  
  Progress uploads verify the account fingerprint and discard results from a previously logged-in account.
- 换章 30 秒内重开时跳过陈旧的远端进度比较。  
  Reopening a chapter within 30 seconds skips a stale remote position comparison.
- 离线预检改为链路态快查，不再阻塞 UI 线程。  
  Offline prechecks use a fast link-state query instead of blocking the UI thread.

## [v8.1] - 2026-10-20

### Added / 新增

- 新增本地故障注入网关与真实传输回归测试（慢响应、断连、空响应、错误码）。  
  Local fault-injection gateway and real-transport regression tests for slow, dropped, empty and error responses.

### Fixed / 修复

- 传输失败向上层返回真实错误，不再显示为空 HTTP 状态。  
  Transport failures now surface the real error instead of a blank HTTP status.

## [v8.0] - 2026-10-20

### Added / 新增

- 新增模块覆盖映射门禁：新模块必须声明 spec 或豁免理由。  
  Module-to-spec coverage gate: new modules must declare a spec or a documented exemption.
- 凭据改存独立 0600 权限文件，启动时自动迁移旧设置中的 cookies。  
  Credentials are stored in a dedicated 0600-permission file; cookies in the old settings are migrated at startup.
- EPUB 发布前校验归档，截断或空包不再覆盖有效书籍。  
  EPUB archives are validated before publishing, so truncated or empty archives never replace a valid book.

### Fixed / 修复

- 图片下载限制大小并在每个重定向跳复验域名白名单。  
  Image downloads are size-limited and re-validate the domain allowlist on every redirect hop.
- 进度同步进行中相关菜单项置灰。  
  Menu entries are disabled while progress sync is running.

## [v7.6] - 2026-10-05

### Added / 新增

- 新增设备指纹，避免同账号多设备互相踢下线。  
  Device fingerprint to avoid signing out other devices on the same account.
- 未显式设置语言时跟随 KOReader 运行时界面语言。  
  UI language follows the KOReader runtime locale when no explicit setting exists.
- 新增上报状态单键入口与开书耗时打点。  
  Single-key access to the report status and startup timing instrumentation.

### Fixed / 修复

- 整本下载存在失败章节时不再发布，保留续传状态并自动重下半写入章节。  
  Incomplete whole-book downloads are no longer published; spool state is kept and half-written chapters are re-downloaded.
- 续传重建分批处理，长书不再卡住 UI。  
  Resume scanning is batched so long books no longer freeze the UI.
- 增加版本号与构建标识一致性校验。  
  Version and build identifier consistency checks.

## [v7.5] - 2026-10-05

### Fixed / 修复

- 跨分区移动不再谎报成功或把缓存路径改写为不存在的位置。  
  Cross-partition moves no longer report false success or rewrite cache paths to non-existent locations.
- 超长离线时长跨会话续排不再丢弃；下载完成仅在目录缺失时写入。  
  Long offline reading time is carried across sessions instead of being dropped; download completion only writes the catalogue when missing.
- EPUB 与设置文件改为临时文件 + 原子改名发布，断电不留半写文件。  
  EPUB and settings files are published via temporary file plus atomic rename, preventing half-written files after power loss.
- 请求总时限、上报 tick 预算与预取超时收敛，消除长时间 UI 冻结。  
  Request deadlines, reporting tick budget and prefetch timeouts are bounded, eliminating long UI freezes.
- 瞬态网络错误单次重试；会话失效终止下载任务并提示登录。  
  Transient network errors are retried once; expired sessions stop the whole download and prompt for login.
- 休眠只依据生命周期事件判定，睡眠时间不再计为阅读时长。  
  Sleep is detected only from lifecycle events, so suspend time is no longer counted as reading.
- 批量书架操作只持久化实际变更记录，大幅减少闪存写入。  
  Bulk shelf operations persist only changed records, drastically reducing flash writes.

## [v7.0.1] - 2026-09-29

### Added / 新增

- 章节内联图片增加域名白名单，阻止任意 URL 抓取。  
  Domain allowlist for inline chapter images, preventing arbitrary URL fetching.

### Fixed / 修复

- 缓存路径校验与删除使用同一规范化路径，堵住目录穿越绕过。  
  Cache path validation and deletion now use the same normalized path, closing a traversal bypass.
- 手动登录模板沙箱在 Lua 5.2+ 不再静默失效；无沙箱可用时拒绝导入。  
  Manual-login template sandbox no longer silently fails on Lua 5.2+; imports are refused when no sandbox is available.
- 异步进度上传不再提前复位在途状态。  
  Async progress uploads no longer reset their in-flight state prematurely.

## [v7.0] - 2026-09-19

### Added / 新增

- 章节目录优先使用官方免登录网关接口，web 会话过期不再影响目录获取。  
  Chapter catalogue prefers the official gateway endpoint, so an expired web session no longer blocks chapter listing.
- 本地阅读账本自动修剪过期的日键。  
  Local reading ledger prunes old daily entries.

### Fixed / 修复

- 修复空 OTP 参数导致的间歇性扫码登录失败。  
  Intermittent QR login failures caused by an empty OTP query parameter.
- 设置落盘失败隔离；页脚提示与 Wi-Fi 图标不再互相覆盖；HTTP 重试每轮重建请求体。  
  Settings flush failures are isolated; footer hints and the Wi-Fi icon no longer overwrite each other; HTTP retries rebuild the request body each attempt.

## [v6.5] - 2026-09-18

### Added / 新增

- 新增 IPv4 优先 DNS 与解析类错误单次重试（K4 无 IPv6 协议栈）。  
  IPv4-first DNS resolution with a single retry on resolution errors (K4 has no IPv6 stack).
- 会话过期时页脚常显提示与状态行提示。  
  Persistent footer hint and status line when the session expires.

### Fixed / 修复

- 连续失败后自动上报暂停，并在网络恢复、重登、重启或上报成功时恢复。  
  Automatic reporting pauses after repeated failures and resumes on network recovery, re-login, restart or a successful report.
- 进度拉取失败如实记录，不再伪装为「进度一致」。  
  Failed progress pulls are recorded as failures instead of a false "positions match".
- 进度拉取优先官方网关，避免 cookie 过期时的重复请求。  
  Progress pulls prefer the official gateway, avoiding duplicate requests when cookies have expired.

## [v6.0] - 2026-09-16

### Added / 新增

- 新增本地阅读时长账本与统计页对账卡。  
  Local reading-time ledger with an on-screen reconciliation card.
- 设置写入增加快照、校验与失败恢复；Cookie 续期四态分级；预取连续失败触发冷却。  
  Settings write snapshots with verification and recovery; cookie renewal distinguishes four outcomes; repeated prefetch failures trigger a cooldown.
- Wi-Fi 图标与页码共存，禁用时还原原页脚设置。  
  Wi-Fi status icon coexists with the page number and restores the original footer settings when disabled.
- 新增强制门户检测与设备身份诊断。  
  Captive-portal detection and device identity diagnostics.

### Changed / 变更

- 后台预取请求超时放宽，前台请求仍快速失败。  
  Background prefetch requests use a longer timeout; foreground requests still fail fast.

## [v5.7] - 2026-09-13

### Added / 新增

- 状态栏新增可选 Wi-Fi 连接图标（默认关闭）。  
  Optional Wi-Fi connectivity icon in the status bar (off by default).

## [v5.6] - 2026-09-05

### Fixed / 修复

- 脚注收集拒绝整章级候选与返回箭头定义；书籍样式表中的零字号规则不再导致全书空白。  
  Footnote collection rejects chapter-sized candidates and stray back-arrow definitions; zero font-size rules in book stylesheets no longer render books blank.
- 公众号图片流式落盘，附域名白名单与单图大小上限，降低内存峰值。  
  Article images stream to disk with a domain allowlist and a per-image size cap, reducing peak memory.

## [v5.5] - 2026-09-05

### Changed / 变更

- 书籍更新改为单记录写盘，消除菜单与翻页卡顿；请求头合并改为线性复杂度。  
  Book updates write a single record instead of the whole table, removing menu and paging stalls; headers merge in linear time.
- 弱网下上报间隔与请求超时自动收敛，恢复后自动还原。  
  Weak-network reporting intervals and request timeouts contract automatically and recover afterwards.

### Fixed / 修复

- 修复定时器泄漏、时钟回拨异常、多设备同步默认值与菜单状态滞留。  
  Timer leaks, clock-rollback anomalies, multi-device sync defaults and stale menu state.
- 日志脱敏、缓存路径白名单与 Cookie 头校验。  
  Log redaction, cache path allowlist and cookie header validation.

## [v5.0] - 2026-08-29

### Added / 新增

- 新增前台交互屏障（翻页优先）、脚注显示位置设置与目录缓存回退。  
  Foreground interaction barrier (paging takes priority over background downloads), footnote placement setting, catalogue cache fallback.

### Fixed / 修复

- 章节目录跳转支持四级兜底，旧缓存无需重新下载。  
  Chapter navigation now resolves the selected chapter (four-level fallback, existing cached books need no re-download).
- 修复重下后目录缺失、Back 需逐层关闭弹窗、网络未就绪时自动拉取静默失败。  
  Missing catalogue after re-download, Back needing to close stacked dialogs one by one, and silent auto-pull failures before the network is ready.

## [v4.5] - 2026-08-26

### Added / 新增

- 新增脚注显示位置设置（章节末尾 / 页面底部+章节末尾）。  
  Footnote placement setting (end of chapter / page bottom plus end of chapter).

### Fixed / 修复

- 弱网下减少上报写盘、错峰翻页与上报、收敛退避与超时；修复重下后的自动同步与章节跳转。  
  Weak-network reporting write volume, paging/report tick interleaving, retry backoff and timeouts; automatic sync and chapter jumps after re-download.

## [v4.0] - 2026-08

### Added / 新增

- 整本下载逐章流式落盘，峰值内存降至单章。  
  Whole-book downloads stream chapter by chapter to disk, with peak memory reduced to a single chapter.
- 新增断点续传（进度文件 + 续传/重下询问）。  
  Resume support with progress files and a resume/restart prompt.
- 新增 SQLite 离线索引与离线书架。  
  SQLite offline index and offline bookshelf.

### Fixed / 修复

- 章节下载失败自动重试一次；磁盘满时校验目录写入。  
  Chapter downloads retry once on transient failures; catalogue writes are validated when disk is full.

### Changed / 变更

- 阅读时长补报上限与节奏保守化，失败退避改为指数增长。  
  Reading-time catch-up limits and pacing are conservative, with exponential failure backoff.

## [v3.5] - 2026-08

### Fixed / 修复

- 离线阅读时长跨会话不再丢失或重复计算。  
  Offline reading time is no longer lost or double-counted across sessions.

### Added / 新增

- 新增清理旧版本遗留阅读时长积压的脚本（自动备份）。  
  Cleanup script for stale reading-time backlog accumulated by older versions (with automatic backup).

## [v3.0] - 2026-08

### Fixed / 修复

- 迁移失败不再清除章节目录；跨文件系统移动不再误删源文件；磁盘满时不再写出损坏元数据。  
  Failed migrations no longer erase chapter catalogues; cross-filesystem moves no longer delete sources prematurely; full disks no longer produce corrupt metadata.
- 修复孤儿控件、复选框状态不刷新、路径穿越与若干空值崩溃。  
  Orphaned widgets, stale checkbox states, path traversal and several nil-handling crashes.

### Changed / 变更

- MD5 常量硬编码，消除跨平台浮点精度差异。  
  MD5 constants are hardcoded to avoid cross-platform floating-point differences.

## [v2.5] - 2026-08

### Fixed / 修复

- 修复下载异常导致无法休眠、睡眠时间误报为阅读时长、进度同步死锁、离线时长丢失/串书/超上限上报及配置损坏。  
  Download failures no longer prevent sleep; suspend time is no longer reported as reading time; progress sync deadlocks, missing or dropped offline time, cross-book contamination, over-limit reports and corrupt settings are fixed.

### Changed / 变更

- 提升 base64 解码速度，缓存书架与目录读取，减少网络唤醒。  
  Faster base64 decoding, cached shelf and catalogue reads, and fewer network wake-ups.

### Security / 安全

- 登录模板沙箱、去 shell 化缓存清理、Cookie 仅限 HTTPS、日志脱敏与跨域凭据清理。  
  Sandboxed login templates, shell-free cache cleanup, HTTPS-only cookies, header/URL redaction and cross-origin credential stripping.

## [v2.0] - 2026-08

### Added / 新增

- K4 分支首个稳定版：全按键操作、快捷菜单、手动登录模板、离线时长上报与补报、按键驱动的阅读统计。  
  First stable K4 release: full keyboard operation, quick menu, manual login template, offline reading-time reporting with catch-up, keyboard-driven statistics.

### Removed / 移除

- 移除划线、想法、书评等触摸专属功能。  
  Touch-only features such as highlights, thoughts and book reviews.

## [v1.5] - 2026-08

### Changed / 变更

- 优化快捷菜单（ScreenKB+Down）的可用性。  
  Improved the quick menu (ScreenKB+Down) and its usability.

## [v1.0] - 2026-08

### Added / 新增

- 面向 Kindle 4 / Kindle 5 非触摸设备的初始适配，全按键导航。  
  Initial port for non-touch Kindle 4 / Kindle 5 devices with full key-driven navigation.
