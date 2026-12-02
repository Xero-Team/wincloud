# wincloud

用 GitHub 托管的 Windows runner 自动裁剪 Windows 安装介质，产出可启动 ISO。

流水线不启动虚拟机。它做的是**离线服务（offline servicing）**：拆 ISO → 选出单个版本 → 用 DISM
挂载镜像移除预装应用、功能与注册表项 → 塞入无人值守应答文件和首启脚本 → 用 `oscdimg` 重新打包成
双启动 ISO。全部工作在一台标准 `windows-2025` runner 上 30 分钟内跑完。

## 为什么不用 Packer / dockurr

这两类方案都要求真实虚拟化。GitHub 托管的 Windows runner 不提供嵌套虚拟化（`actions/runner-images`
讨论 #9285 与 community 讨论 #160591 的结论一致），Hyper-V 不可用，QEMU 只能退回 TCG 纯软件模拟，
装完 Windows 需要十几个小时，超过单 job 上限。Linux runner 有 `/dev/kvm`，但那是另一条技术线。

而本项目要的产物是 `wim/iso`，本来就不需要开机 —— 离线 DISM 就能完成全部工作。

## 流水线

| 步骤 | 脚本 | 职责 |
| --- | --- | --- |
| 0 | `scripts/00-preflight.ps1` | 磁盘、7-Zip、架构检查，几分钟就能失败的不要留到最后 |
| 1 | `scripts/01-fetch-source.ps1` | 用 Fido 解析微软官方直链并下载，校验 ISO 9660 标识与哈希 |
| 2 | `scripts/02-expand-media.ps1` | 7-Zip 展开介质（不用 `Mount-DiskImage`，见下） |
| 3 | `scripts/03-select-edition.ps1` | 多版本 ESD 中取出目标版本，导出单版本 `install.wim` |
| 3b | `scripts/02b-fetch-fod.ps1` | 从"语言和可选功能"ISO 里取 cab，供第 4 步离线注入语言包（可选输入，见下） |
| 4 | `scripts/04-service-image.ps1` | 一个挂载会话内完成 Appx/功能/组件/语言包/注册表/载荷注入 |
| 5 | `scripts/05-inject-unattend.ps1` | 渲染 `autounattend.xml` 到介质根目录 |
| 6 | `scripts/06-pack-iso.ps1` | `oscdimg` 重建 BIOS+UEFI 双启动 ISO |
| 7 | `scripts/07-verify.ps1` | 只读回挂镜像逐条断言移除生效，产出 `manifest.json` 与 `report.md` |

### 几个刻意的选择

- **7-Zip 而不是 `Mount-DiskImage`**：挂载走 WMI 与虚拟磁盘服务，在临时 CI 主机上偶发失败且不给
  驱动盘符，多个安装器脚本都有此问题报告。7-Zip 直接读 UDF/ISO 9660，失败就是失败。
- **先裁到单版本再服务**：零售介质里所有版本共处一个 `install.esd`。只导出一个索引能省 3~4 GB，
  后续每次挂载、导出、打包的耗时都按比例下降。
- **一个挂载会话干完所有事**：每次 `Mount-WindowsImage` 要花几分钟，拆成多个脚本只是把时间翻倍。
- **`oscdimg` 从 ADK 取，不从符号服务器下载**：部分构建脚本从 `msdl.microsoft.com/download/symbols`
  拉 `oscdimg.exe`，那是个没有版本保证的调试符号通道。workflow 用 `choco install windows-adk-deploy`。
- **构建根目录固定在 `C:`**：runner 的 `D:` 盘将从 2026-11-30 起改用 ReFS（runner-images #15315），
  DISM 在那个卷上服务镜像没有把握。

## preset：声明式裁剪清单

完整说明见 [`docs/preset.md`](docs/preset.md)：规则语义与 `removed` / `skipped` / `no-match` 三态、
`presets/base.yaml` 与两份 preset 的继承关系、每条规则一个开关的组合玩法、语言包与输入法的注入路径。

## 首启阶段（`provision/FirstBoot.ps1`）

完整说明见 [`docs/first-boot.md`](docs/first-boot.md)：winget 的初始化顺序、工具集与 yazi 的
`file(1)` 接线、PowerToys / 内存 / 网络 / shell 各步骤，以及 DISM 与注册表层面的优化取舍和
隐私权限的总闸。

首启会把每个段落写进 `provision-state.json`，中断后重跑只补失败的段落；改动前先把服务、计划任务和
按用户注册表值导出到 `rollback\`。装完之后用 `provision/Test-Provision.ps1` 回读机器，逐项报告漂移。

## 用法

手动触发：

```
Actions → build-image → Run workflow
```

参数全部透传给 Fido 与本地脚本，不写死版本：

| 输入 | 含义 | 默认 |
| --- | --- | --- |
| `version` | Fido `-Win` | `11` |
| `release` | Fido `-Rel`，`Latest` 或 `24H2` 之类 | `Latest` |
| `edition` | Fido `-Ed`，同时用于从 ESD 里选索引 | `Pro` |
| `language` | Fido `-Lang` | `English` |
| `preset` | `presets/` 下的 preset 名 | `pro` |
| `runner` | runner 标签 | `windows-2025` |
| `adminUser` | 无人值守创建的本地管理员 | `admin` |
| `componentCleanup` | 额外执行 `/ResetBase` | `false` |

另有每月 1 日的定时构建。Release tag 形如 `win11-25H2-2026.11.16.42`。

必需配置：

- secret `VM_ADMIN_PASSWORD` —— 无人值守安装的管理员密码。会以明文写进 ISO 内的应答文件，
  这是无人值守安装的固有属性；`manifest.json` 只记录渲染后文件的 SHA256。
- 可选 repository variable `SOURCE_ISO_URL` / `SOURCE_ISO_SHA256` —— 固定源 ISO，
  设置后跳过 Fido。这是唯一能做到「同一 commit 产出同一镜像」的路径。

### 取回产物

Release 里是 1900 MB 的 `7z` 分卷，一次构建出两份 ISO（无人值守 + 物理机），各切一套：

```bash
gh release download win11-25H2-2026.11.16.42 -p '*.7z.0*'
7z x Windows-Pro-Latest-English-pro.iso.7z.001                 # 虚拟机/无人值守
7z x Windows-Pro-Latest-English-pro-physical.iso.7z.001        # 物理机
sha256sum Windows-Pro-Latest-English-pro.iso   # 与 manifest.json 对照
```

### 物理机版本

同一份 `install.wim`，但**不带 `autounattend.xml`**：无人值守盘会自动清空磁盘 0 并建一个固定口令的
账号，那在虚拟机上正是想要的，在真机上则是灾难。所以物理机版本里的 Setup 自己问分区和账号。

分区不用猜：Setup 按它启动时用的固件给出对应的建议——UEFI 启动就是 GPT（EFI 系统分区 100 MB +
MSR 16 MB + Windows 占其余），legacy/BIOS 启动就是 MBR（多一个 500 MB 系统保留分区）。建议至少
64 GB，并且不要删自己没建的分区。这些提示同时写进介质根目录的 `install-notes.txt`。

优化载荷已经在 `install.wim` 里了，所以装完只需要一条命令（管理员 PowerShell）：

```powershell
C:\Windows\Setup\Provision\FirstBoot.ps1
```

它跑的就是 CI 不做的首启阶段：winget 装齐软件、卸 Edge、拦 OneDrive、应用注册表与桌面设置，
日志在 `C:\Windows\Logs\Provision.log`。装完系统后需要联网才有意义。

打包顺序是有约束的：`06-pack-iso.ps1 -Physical` 会把应答文件临时移出介质树、打完再放回去，
因为 `07-verify` 要按无人值守版的布局复查介质，而下一次打包也必须还能拿到它。`07-verify` 里
两条断言盯着这件事（物理机 ISO 存在、应答文件已复位）。

## Windows 11 Enterprise LTSC 2024

第二条流水线，`.github/workflows/build-image-ltsc.yml` + `presets/ltsc.yaml`。步骤与销售版那条一一对应，
差别只有四处，全部来自介质本身：

| 项 | 销售版 | LTSC |
| --- | --- | --- |
| 源 ISO | Fido 解析零售直链 | 固定 `LTSC_ISO_URL` + `LTSC_ISO_SHA256`（LTSC 不在下载连接器里，Fido 拿不到） |
| 版本 | `-Edition Pro` | `-Edition 'Enterprise LTSC'`（映像名里没有年份；评估版介质常写成 `… LTSC 2024`） |
| 安装密钥 | 模板里的零售通用密钥 | `LTSC_PRODUCT_KEY`：空 = 去掉 ProductKey（评估版介质自带授权），有值 = 替换（批量许可介质填 KMS 客户端密钥） |
| 触发 / tag | 手动 + 每月 1 日 / `win11-<release>-…` | 只有手动（微软不重发 LTSC 月度介质）/ `win11-ltsc2024-…` |

```bash
Actions → build-image-ltsc → Run workflow
gh release download win11-ltsc2024-2026.11.30.1 -p '*.7z.0*'
```

仓库变量：`LTSC_ISO_URL`（必需）、`LTSC_ISO_SHA256`（建议）、`LTSC_PRODUCT_KEY`（可选）。语言包复用
`FOD_ISO_URL`。

preset 与 `pro.yaml` 的关系是"机器层面的段相同，appx 与 features 按介质重写"：
两者的 `image` / `toggles` / `capabilities` / `languages` / `registry` / `provision` 都继承自
`presets/base.yaml`，各文件只剩自己那张介质的规则。消费级预装（Store、资讯、Xbox、Clipchamp、
小组件…）在 LTSC 上根本不随介质分发，照抄销售版的规则只会得到一片 `no-match`——而 `no-match`
那一栏是"介质布局变了"的警报。`tests/09-ltsc` 断言"合并后共享段一致"和"规则只覆盖 LTSC
真的带着的包"。

逐条的取舍、代价与微软官方文档出处见 [`docs/ltsc-2024.md`](docs/ltsc-2024.md)。

## 已知限制

- **CI 不做装后验证。** 流水线证明的是"镜像里确实没有这些包、载荷确实在镜像里"，不是"装完系统一切
  正常"。要闭环需要一台能跑虚拟化的自托管 runner。
- **无人值守会清空目标机第一块硬盘。** `assets/autounattend.xml` 对 DiskID 0 设了
  `WillWipeDisk`，并假设 UEFI + GPT 启动。装到别的引导方式是另一份应答文件——物理机版本就是
  不带应答文件的那一份，Setup 自己问分区。
- **首启脚本需要目标机能联网。** winget 安装、部分命令都要网络；离线安装包必须自带文件与哈希。
- **移除 Edge 默认关闭。** Windows Update 有把它装回来的社区反馈（本仓库未验证），且会影响部分组件
  的默认浏览器行为。需要就去 preset 里打开。首启期间 WU 仍然开着，所以这个风险只在首启那一小时里
  存在；首启结束 WU 被永久关闭，之后不会再被装回来。
- **Windows Update 会把部分 inbox app 装回。** 构建期删 provisioned 包不约束 WU：首启实测
  Dev Home 与 CrossDevice 以更高版本重新注册（preset 里这两条带 `firstBoot`，首启会再删一次）。
  首启结束后 WU 被 `Disable-WindowsUpdate.ps1` 永久关闭，之后的登录不会再触发同一路径；
  首启期间若还有漏网的，重跑一次 `Remove-ReinstalledApps.ps1` 即可。
- **没有 WinRE、没有实时防护。** 见 [`docs/first-boot.md`](docs/first-boot.md) 里「关掉 Defender 与 WinRE」那张表：出问题就重建镜像，
  不要指望机器自己修好。物理机版本只是拿掉了应答文件，镜像内容与虚拟机版完全相同。
- **语言包要联网。** 那张"语言和可选功能"ISO 不在公开下载页，所以默认由首启脚本从
  Windows Update 装着：需要网络、WU 开着，并且首启会多花几十分钟。配了 `FOD_ISO_URL`
  才会改成构建期注入，镜像才自包含。镜像本身带的只有各语言的 `Language.Basic`（IME）与
  `Language.OCR`；手写识别除 zh-CN 是 `Staged` 外都是 `NotPresent`，字体能力也没有 payload，
  这两类只能从 FoD 源或 Windows Update 取。
- **AppActions 在首启期间崩过一次，没有定论。** build 2026.11.29 的 Application 日志 00:52:30
  记了一条 `AppActions.exe` 未处理异常 `System.Runtime.InteropServices.COMException: The RPC
  server is unavailable. (0x800706BA)`，当时正在用 winget 装 .NET 11；因为 `WerSvc` 被关掉，
  WER 目录是空的、没有转储。`*Copilot*` 在这张介质上一条都没删到，所以不是删包引起的。
  要查就把 `keep-crash-reporting` 组打开再装一次，那是唯一能拿到转储的路径。

## 校验

改动不需要等 Windows runner 就能验证：

```bash
WINCLOUD_TEST_CACHE=/tmp pwsh -File tests/run-all.ps1
```

| 测试 | 检查什么 |
| --- | --- |
| `00-syntax` | 解析所有 `.ps1`/`.psm1` 与 YAML；preset 段完整性（`base.yaml` 必须是片段、每个 preset 继承后段齐全）；workflow 与 `FirstBoot` 引用的脚本是否真的存在；lint 配置存在且真的被 `validate.yml` 调用；两条流水线都写并上传 `SHA256SUMS` |
| `01-preset-parsing` | preset 各段能否被构建脚本正确取出、Appx 规则匹配语义、注册表 hive 分组、`extends` 的合并语义（映射合并/列表替换/`extends` 不残留）与循环、缺父文件的报错 |
| `02-payload-staging` | 载荷条目结构、文件名推导、`offline` 必须为空（安装走 winget）、winget 覆盖 VC++/MSYS2/RAMMap/DeskBox 与这两项的 `scope: machine` |
| `03-shell-config` | JSONC 剥离器（Terminal 的 settings.json 带注释）、git 键名带点的取值、winget 顺序（字符串与对象两种条目）、CLI 工具集与 yazi 的 `YAZI_FILE_ONE` 接线（且不改 PATH）、工具集清单存在且不与 shell 段重复 |
| `04-fonts-and-access` | 字体字重选择、family 名、SSH/防火墙/sudo 配置、Edge 与 OneDrive 卸载顺序在 access 之前 |
| `05-powertoys-and-memory` | PowerToys 开关分配与 DSC 载荷、分页文件公式在 4–64 GB 各档、RAMMap 的 machine scope 与阈值守卫 |
| `06-dism-and-theme` | `image:` 段三个开关、四条 removePaths（含 Defender 数据目录）、空 REG_SZ 守卫、Compact OS 与保留存储这两条只能在线做的命令（后者必须带重试）、被 WU 装回的 appx 规则带 `firstBoot` 且首启会再删、`prune < optimize < commit` 顺序 |
| `07-hardening` | Defender 的 8+10 条注册表项（含 `MDCoreSvc`、`webthreatdef*`、`Sense`）与 WU 的 6 条、`SvcHostSplitThresholdInKB=0`、LLMNR/WPAD/远程协助/MMCSS 限流四个网络项、Spooler 与 WMP 网络共享、SmartScreen 三条 `risk:balanced` 规则、Click to Do 与 Windows 备份两条策略关闭、`NoInstrumentation`/`NoRecentDocsHistory`/`DisallowAnimations`/`DisableEngine`、`NoDriveTypeAutoRun`/`AllowCrossDeviceClipboard`/`AllowWindowsInkWorkspace`/`NoLockScreenCamera`/`DisableWindowsSpotlightOnSettings`/`EnableFirstLogonAnimation`/`ExcludeWUDriversInQualityUpdate`/`NoLockScreenSlideshow`/`DisableAutomaticRestartSignOn`/`DisableWindowsSpotlightOnActionCenter`/`AllowRecallEnablement`/`AllowOnlineTips`/`AllowMessageSync`/`DisableThumbsDBOnNetworkFolders`/`DisableSettingSync=2`/`DisableWindowsSpotlightWindowsWelcomeExperience`/`DisableGetStarted`/`DisableCopilotPinScreen`/`DisableFileExplorerPrelaunch`/`DisableGraphRecentItems`/`NoSystraySystemPromotion`/`NoBalloonFeatureAdvertisements`/`PreventDeviceMetadataFromNetwork`/`HideRecommendedPersonalizedSites`/`NoPinningStoreToTaskbar`/`EnableOrganizationalMessages=0`/`AllowSearchToUseLocation=0`/`PreventRemoteQueries=1`/`LetAppsAccessSystemAIModels=2`/`LetAppsGetDiagnosticInfo=2` 并各带 `risk: balanced` 断言、IoT 清单里 25 个 OK-to-disable 服务在默认组置 4、另外 10 个在 balanced 组置 4 并各自断言 `risk: balanced`，14 个 "Don't disable" 服务一条都不能出现，文档标可关但本机用途需要的 11 个（BITS/Wcmsvc/wlidsvc/TokenBroker/ClipSVC/NcbService/LicenseManager/VSS/Netlogon/RasMan/PlugPlay）同样不许动、防火墙未被误关、TCP 调优键与拒绝项、逐接口 NetBIOS 的键名前缀与回读、`ConsentStore` 九个能力在两条 hive 上都是 `Deny`、`Configure-Network` 的网络顺序、计划任务块在 `commands` 之前且走 `Disable-ScheduledTask`、注册表回读解析与比对的真实行为；`07-verify` 重新加载提交后的 hive 并逐条复核，04 把 `hive/key/name/type/value` 记进 `service.json` 供它使用 |
| `08-toggles-and-languages` | 每条规则都是开关（含首启计划任务）、组合与套餐的门控方向（含 `stock-like` 反向）、`risk:risky` 与 `drisk-*` 选中同一批规则、`risk:balanced` 与 `dsb-*` 选中同一批规则且默认关、风险等级写错会被拒绝、`gain`/`cost` 直达开关报告、写错的开关会被拒绝、重名开关会被拒绝、任务名必须是完整路径、语言段的 locale/能力模式、物理机 ISO 的不带应答文件与应答文件复位 |
| `09-ltsc` | 两份 preset 合并后 image/toggles/capabilities/languages/registry/provision 一致（共享段来自 `base.yaml`）、appx 只列 LTSC 介质带着的两条（且不含消费级套件与 DISM 拒绝移除的 SecHealthUI）、没有 IE11 可选功能、开关解析器能解析整份 LTSC preset、LTSC workflow 用固定 URL 且不读 `SOURCE_ISO_URL`、没有定时构建、两条流水线共同的磁盘/ADK/双 ISO 约束、应答文件的三种密钥模式（模板值/替换/整段去掉） |
| `10-reinstalled-apps` | 用桩（stub）替换 Appx cmdlet 跑真实的 `Remove-ReinstalledApps.ps1`：注册包与 provisioned 包都被删除、重复执行是 no-op、被占用的部署会重试后成功、始终删不掉时返回非零并写进日志 |
| `11-windows-update` | 首启结束后永久关闭 WU 的开关默认开、`stock-like` 关、`keep-windows-update` 能关掉它；首启在 appx 回装步骤之后执行；脚本覆盖 4 个服务、AU/UX 策略与四类计划任务且回读退出码 |
| `12-first-boot-state` | `provision-state.json` 覆盖每个段落、回滚快照先于第一次改动、`Test-Provision.ps1` 回读服务/任务/注册表/winget/语言、两个脚本都被 `07-verify` 检查 |

`WINCLOUD_TEST_CACHE` 指向存有 `maple-nf.zip` 的目录时，会把 preset 里钉住的哈希与实际发布的资产比对；
不给就跳过那一条，不会误报失败。

`.github/workflows/validate.yml` 在每次 push/PR 上跑这套检查（`ubuntu-latest`，秒级完成），
所以"改完 preset 才在 Windows 上发现 YAML 合并成一行"这种问题不会走到烘焙流水线。

## 合规

微软许可不允许公开分发修改过的 Windows 介质。本仓库应当保持**私有**，产物只走私有 Release。
`Fido.ps1` 是 GPLv3，流水线在运行时从上游拉取并记录哈希，不提交进仓库，因此本仓库不继承其许可。

## 待补

安全基线大部分仍是空白：审计策略、凭据保护、AppLocker/WDAC、BitLocker、SMB 加固都不在 preset 里。
已经落地的只有隐私那一层（`ConsentStore` 九个能力一律 `Deny`，见 [`docs/first-boot.md`](docs/first-boot.md)）。
扩展点是现成的：需要开机前生效的进 preset 的 `registry` 段，需要在线阶段生效的进 `provision` 段的
`winget` / `offline` / `commands` / `tasks` / `network`。

计划任务（scheduled task）走的是首启 `Disable-ScheduledTask`，不是构建期改文件：任务定义在
`Windows\System32\Tasks\<路径>` 的 XML 里，同时 `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache`
有一份带安全描述符的副本，只改一边会被任务计划服务重建。在线禁用同时改两边，而且可逆。
构建期裁剪的那条路仍然没有验证过，不进流水线。
