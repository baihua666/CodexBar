# 本地自动激活交付记录

当前为本地修改，未提交或推送。数据库结构无变更，无需同步数据库；无需发布 Flywheel 服务。

## 使用入口

构建产物：`CodexBar.app`。菜单栏 → Settings → Providers → Codex → Codex 自动激活。

选择参与的账号后，可分别使用“立即查询（只读）”和“立即检查并激活”。“每小时唤醒这台 Mac”需要系统批准后台服务。

## 验证状态

- 自动激活专项报告 20 项通过（19 项执行、1 项真实测试默认跳过）；加入语言检查后 54 项通过，加入架构门禁后 61 项通过。
- 全量回归覆盖 1,250 个测试选择项，按 48 个选择项分成 38 组：前 28 组通过后，修复架构锚点问题；复用仓库执行器续跑第 29–38 组全部通过。不是一次连续无失败的 `make test`；最初发现的意大利语回退文案和行号锚点问题均已修复并回归。
- 真实查询 → 单次极简消息 → 真实回读通过：周额度 99% 已用，无五小时窗口。`message_completed=true`、`countdown_advanced=false`；当前窗口已经启动，未验证真实重置后的激活。
- 最终代码已重新打包，签名校验与进程启动通过。
- `make check` 通过，2,471 个 Swift 文件无 lint 问题；`git diff --check` 通过。
- 打包后的 LaunchDaemon plist 校验和辅助程序签名校验通过；无管理员权限运行辅助程序时正常拒绝，未登记唤醒事件。
- 辅助服务尚未获系统批准；物理睡眠唤醒尚未验收。
- UI 自动化读取菜单栏 App 超时（-10005），不能把进程存在当成 UI 验收通过。
- 实际发送验证发现并修复了临时指令路径的 JSON/TOML 转义差异；成功验证后未再重复发送。
- 本地临时验证日志：`/tmp/codexbar-warmup-{live,final-tests,localization-tests,gate-tests,full-tests,remaining-tests,check,package}.log`。

## 本次修改文件

| 文件 | 改动 |
|---|---|
| `Scripts/com.steipete.codexbar.hourly-wake.plist` | 由 SMAppService 管理的独立后台唤醒服务。 |
| `Sources/CodexBar/CodexHourlyWakeService.swift` | 辅助服务注册、审批状态、取消及下次唤醒显示。 |
| `Sources/CodexBar/CodexWarmupCoordinator.swift` | 多账号定时查询、唤醒响应、确认、原子保存发送意图、回读及日志。 |
| `Sources/CodexBar/PreferencesCodexWarmupSection.swift` | 账号开关、只读验证、立即激活、唤醒服务开关及状态。 |
| `Sources/CodexBarCore/CodexWarmupClient.swift` | 复用 CLI 查询和本地账号凭据；隔离工作区，发送无工具极简消息。 |
| `Sources/CodexBarCore/CodexWarmupPolicy.swift` | 按真实窗口判断激活、提前重置、去重、未知结果恢复及倒计时确认。 |
| `Sources/CodexBarWakeHelper/main.swift` | 仅处理电源事件的管理员辅助程序，不读取 Token。 |
| `Sources/CodexBarWakeSupport/HourlyWakeSchedule.swift` | 登记未来三个整点唤醒，取消时只处理自身事件。 |
| `Tests/CodexBarTests/CodexWarmupCoordinatorTests.swift` | 只读查询、不确定发送、账号移除、状态持久化和隔离测试。 |
| `Tests/CodexBarTests/CodexWarmupCredentialTests.swift` | 工作区不匹配和凭据缺失时禁止降级到其它账号。 |
| `Tests/CodexBarTests/CodexWarmupLiveTests.swift` | 显式开启的真实账号查询/单次消息验证；普通回归跳过。 |
| `Tests/CodexBarTests/CodexWarmupTests.swift` | 窗口策略、只有周额度的账号、去重、消息完成判断和唤醒计划测试。 |
| `Tests/CodexBarTests/ProviderArchitectureGatekeeperTests.swift` | 对齐两个被插入代码文件的既有行号锚点；不放宽架构规则。 |
| [docs/codex-auto-activation.md](../docs/codex-auto-activation.md) | 使用方式、运行限制、状态文件和验证方法。 |
| `Package.swift` | 登记唤醒辅助程序、共享电源模块和测试依赖。 |
| `Scripts/package_app.sh` | 打包并签名辅助程序，嵌入 LaunchDaemon 配置。 |
| `Sources/CodexBar/CodexbarApp.swift` | 在 App 启动时接入自动激活调度。 |
| `Sources/CodexBar/PreferencesProvidersPane.swift` | 把自动激活设置接入现有 Codex 设置页。 |
| `Sources/CodexBar/Resources/ar.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/ca.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/de.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/en.lproj/Localizable.strings` | 自动激活设置英文文案。 |
| `Sources/CodexBar/Resources/es.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/fa.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/fr.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/gl.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/id.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/it.lproj/Localizable.strings` | 自动激活设置意大利语文案，满足完整翻译回归。 |
| `Sources/CodexBar/Resources/ja.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/ko.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/nl.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/pl.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/pt-BR.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/ru.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/sv.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/th.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/tr.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/uk.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/vi.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/Resources/zh-Hans.lproj/Localizable.strings` | 自动激活设置中文文案。 |
| `Sources/CodexBar/Resources/zh-Hant.lproj/Localizable.strings` | 新增设置项保留英文回退文案，满足现有完整语言键检查。 |
| `Sources/CodexBar/UsageStore.swift` | 复用同一个自动激活协调器。 |
| [docs/codex-auto-activation-validation.md](codex-auto-activation-validation.md) | 本次验证状态与逐文件 Review 清单。 |
