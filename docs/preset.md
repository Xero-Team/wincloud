# preset：声明式裁剪清单

本文是 [`README.md`](../README.md) 的展开：规则语义、`presets/base.yaml` 与两份 preset 的继承
关系、开关与套餐的写法、语言包与输入法的注入路径。流水线本身与产物用法仍在 README。

`presets/pro.yaml` 只描述意图，构建时逐条匹配镜像实际内容。每条规则的结果是
`removed` / `skipped` / `no-match` 之一，全部写进 `report/service.json` 与 Release 里的 `manifest.json`。

**命不中不会静默消失。** 一份到处 `no-match` 的 preset 说明介质布局变了，报告里会直接列出来。
`image.noMatchBudget` 把这件事从"看报告的人注意到"变成"构建自己会停"：每个 section 给一个上限，
超过就失败。规则是跨版本保留的，非零本身不是问题（2026-12-02 的 26300.9457 介质上
appx=10 / features=0 / capabilities=0），所以给的是预算而不是零。检查发生在提交镜像**之前**：
预算超了就不该再花十二分钟做 commit 和 recompress，产出一个马上被丢掉的 WIM。

**介质版本也是被钉住的。** Fido 的 `-Rel Latest` 每次拉最新镜像，而每次月度更新都可能让规则成片失效。
`image.supportedBuilds` 写这份 preset 复核过的 `Major.Minor.Build`（当前 `10.0.26300`），
`07-verify` 对不上就让构建失败，换介质时先看清楚新 build 上还剩哪些规则，再决定改 preset 还是抬预算。

**共享段只有一份。** 与介质无关的部分（`image` / `toggles` / `capabilities` / `languages` /
`registry` / `provision`）放在 `presets/base.yaml`，`pro.yaml` 与 `ltsc.yaml` 用 `extends: base.yaml`
继承，各自只写介质特有的 `appx` 与 `features`。合并由 `Read-Preset` 完成：映射逐键合并、列表与
标量整体替换，`extends` 不会留在合并结果里。改一处机器层面的设置，两条流水线同时生效。

```yaml
appx:
  - match: 'Microsoft.Bing*'          # 通配匹配
  - id: Microsoft.WindowsStore        # 精确匹配 DisplayName
    reason: 默认关闭；软件安装统一走包管理器

registry:                             # 离线 hive，开机前就已生效
  - hive: system
    key: 'ControlSet001\Control\Power'  # 离线 hive 里是 ControlSet001，不是 CurrentControlSet
    name: HibernateEnabled
    type: dword
    value: 0

provision:                            # 目标机首启执行（CI 不开机）
  winget:                             # 顺序有意义：PowerShell 必须最先
    - Microsoft.PowerShell
    - Microsoft.Coreutils
    - Git.Git
    - JanDeDobbeleer.OhMyPosh
    - id: Microsoft.Sysinternals.RAMMap   # 对象形式带安装选项
      scope: machine                      # SYSTEM 计划任务要能看到它
  offline: []                         # 空：安装全部走 winget
  commands:
    - 'powercfg /hibernate off'
    # 保留存储：DISM 的 /Set-ReservedStorageState 只能在线调，所以放在首启；脚本会等到
    # 服务栈空闲再关（首启整段都在收补丁，DISM 会以 0x800F0978 拒绝），再回读状态确认。
    - 'powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Windows\Setup\Provision\Disable-ReservedStorage.ps1"'
    - 'reagentc /disable || exit /b 0'
    - 'netsh advfirewall firewall set rule group="remote desktop" new enable=Yes'
  tasks:                              # 首启禁用，可逆（Enable-ScheduledTask）
    - '\Microsoft\Windows\Application Experience\ProgramDataUpdater'
    - '\Microsoft\Windows\Feedback\Siuf\DmClient'
  shell:
    defaultShell: pwsh
    ohMyPosh: { theme: jandedobbeleer.omp.json }
    git:
      init.defaultBranch: 'main'
      core.autocrlf: 'false'
      core.longpaths: 'true'
```

`winget` 每项可以是清单 id 字符串，也可以是带安装选项的对象。目前只用到 `scope`：
`Microsoft.Sysinternals.RAMMap` 必须 `machine`——按需回收任务是 SYSTEM 跑的，user scope 的可移植包
在那个上下文里没有 PATH、也不在 Program Files 下（实测 machine scope 落在
`C:\Program Files\Sysinternals\RAMMap64.exe`，正是 `memory.reclaim.target` 指的路径）。

`offline` 保留但默认为空：装软件统一走 winget。需要 winget 没有的东西时，每项要么给 `url`
（构建时下载），要么给 `path`（仓库内已提交的文件，如 `payload/xxx.exe`）。`sha256` 可选：指向不可变
发布（带日期的 tag）时钉住它；指向 `aka.ms` 这类滚动别名时不钉，构建会实测哈希并写进
`manifest.json` 与 `report/service.json`。

`commands` 每项可以是命令字符串，也可以是带重试字段的对象（`run` / `retries` / `retryDelaySeconds`）。
重试专门给"忙碌"导致的拒绝用，不该让整台机器停在 failure 上；但它只适合几十秒内会恢复的情况。
保留存储不是这种：首启整段都在收补丁，拒绝会一直持续到服务栈空闲，所以那一步是
`provision/Disable-ReservedStorage.ps1` 里的轮询（默认最多等 240 分钟），而不是固定次数的重试。
开关选择器仍按命令文本匹配，`command:*reagentc*` 对两种写法都有效。

appx 规则可以带 `firstBoot: true`。构建期删掉 provisioned 包并不约束 Windows Update：首启装更新版
inbox app 时，已删的包会以更高版本回来并重新注册（实测 Dev Home 从 `0.100.128.0` 变成 `0.2100.858.0`，
CrossDevice 从 `1.26062.105.0` 变成 `1.26102.73.0`）。标记后由 `provision/Remove-ReinstalledApps.ps1`
在首启末尾按同一规则再删一次，只处理被标记的几条，不做全量扫描。

`registry` 段支持四个 hive：`software`（`SYSTEM`→`SOFTWARE`）、`system`、`default`
（`System32\config\DEFAULT`，服务账号用的 `HKEY_USERS\.DEFAULT`）和 `user`
（`Users\Default\NTUSER.DAT`，**新用户配置模板**）。所有"新用户都该有"的设置必须写 `user`：
写进 `default` 也能成功、回读也一致，但交互用户永远不加载那个 hive，装完毫无效果。

## 每条规则一个开关，组合决定一套口味

preset 里的每一条——appx、可选功能、按需功能、注册表值、构建期删除的路径、首启 winget 项、
首启命令、首启计划任务——都是独立开关，逻辑在 `scripts/lib/Toggles.psm1`。`toggles` 段把开关组合成套餐：

```yaml
toggles:
  active: [vm-dev]                       # 本构建选哪些套餐
  profiles:                              # 套餐 = 组合的组合
    vm-dev: [deekos-safe, deekos-services, privacy-deny]
    vm-dev-max: [deekos-safe, deekos-services, deekos-balanced, privacy-deny, deekos-risky]
    stock-like: [keep-apps, keep-defender, keep-winre, keep-wallpapers, keep-crash-reporting]
  groups:
    deekos-services:  { enable: ['id:dsvc-*'] }
    deekos-balanced:  { enable: ['risk:balanced'] }
    deekos-risky:     { enable: ['risk:risky'] }
    privacy-deny:     { enable: ['registry:*\ConsentStore\*'] }
    keep-winre:      { disable: ['command:*reagentc*'] }
    keep-crash-reporting: { disable: ['id:dsvc-wersvc-off'] }
  disable: ['appx:Microsoft.WindowsStore']   # 最后一道单项覆盖
```

开关名有四种写法，规则本身不用改：`id:xyz`（规则自带 `id`）、`appx:<DisplayName 或通配>`、
`registry:<hive>/<key>\<值名>`、`path:` / `feature:` / `capability:` / `winget:` / `command:` / `offline:`。
通配符可用，`deekos-safe` 这类组合就是靠 `id:ds-*` 一次打开一批。

**`risk:<safe|balanced|risky>` 是唯一不来自规则身份的开关族**：它选中所有声明了该风险等级的规则，
所以"代价明确的那批"可以写成一行 `risk:risky`，而不是一份手工维护、会跟规则本身脱节的 id 清单。
写第 11 条高风险规则时只要写上 `risk: risky` 就自动进组。等级只有三档，含义指目标机的损失程度：
`safe` 没有用户可见损失，`balanced` 某个功能会停，`risky` 有人依赖的东西会停。

`deekos-balanced` 组就是 `enable: ['risk:balanced']`：搜索索引、安全中心、推送通知、蓝牙栈、移动宽带、
传感器、UPnP 发现、WPAD 自动代理、UWP 后台激活、系统 AI 模型与跨应用诊断那一批——它们都只省运行时开销，
不影响编译、包管理和远程访问，但用户看得见功能消失，所以默认不进 `vm-dev`，只在 `vm-dev-max` 里打开。

等级写错也会让构建失败。一个拼成 `risk: rsky` 的规则不进任何按风险选中的组，而且不会有任何
报错——和写错开关是同一种静默失败，所以规则上的 `risk:` 值和选择器里的等级都做白名单校验。

**规则可以带 `gain:` / `cost:` 两个字段。** 它们是把 preset 注释里那句"得到什么、失去什么"写成
结构化形式，随 `report/service.json` 与 Release 里的 `manifest.json` 一起走，产物自己带着代价，
而不是把代价留在仓库里。`07-verify` 会把带 `cost` 的规则汇成 `report.md` 的
「Changes with a stated cost」一张表，`status` 一列同时说明这条规则这次是生效了还是被开关关掉。

优先级从低到高：规则自己的 `enabled` → 各套餐里的组合（后写的覆盖先写的）→ `toggles.enable` →
`toggles.disable`。所以"默认关、由套餐打开""默认开、由套餐关掉"两种写法都成立，
`stock-like` 就是后者的例子：它把删包、关 Defender、去 WinRE、删壁纸的规则全部关掉，用来对比原版。

**匹配不到的开关直接报错。** 写完 `deekos-bogus` 而匹配不到任何规则时构建失败，而不是静默地什么
都不做——这正是本仓库拒绝的失败模式。每次构建还会写 `report/toggles.json`：一共多少开关、
哪些开、哪些关、每个开关是被哪一行（规则本身 / 哪个组的哪条选通器）定的。

## 语言包、输入法与手写识别

语言体验包是**按需功能（Features on Demand）**：不在零售介质里，要靠“语言和可选功能”那张 ISO，
或者靠 Windows Update 客户端在线拉。本仓库两条路都留着：

```yaml
languages:
  default: en-US                                  # 显示语言仍是英文
  capabilities: ['Language.Basic*', 'Language.Handwriting*']
  installOnline: true                             # 镜像里没有就让首启去 WU 装
  install:
    - locale: zh-CN
      capabilities: ['Language.Basic*', 'Language.Handwriting*', 'Language.Fonts.Hans*']
    - locale: ja-JP
      capabilities: ['Language.Basic*', 'Language.Handwriting*', 'Language.Fonts.Jpan*']
    - locale: ko-KR
      capabilities: ['Language.Basic*', 'Language.Handwriting*', 'Language.Fonts.Kore*']
    - locale: fr-FR
      capabilities: ['Language.Basic*']           # 拉丁字母的字体是核心组件，没有独立字体包
    - locale: de-DE
      capabilities: ['Language.Basic*']
    - locale: ru-RU
      capabilities: ['Language.Basic*', 'Language.Handwriting*']
```

**构建期（可选，镜像自包含）。** 配了仓库变量 `FOD_ISO_URL`（可选 `FOD_ISO_SHA256`）时，
`02b-fetch-fod.ps1` 只解出 preset 里列到的 locale 的 cab（整张盘 5 GB，按语言筛完是几百 MB），
`04-service-image.ps1` 再用 `DISM /Add-Capability /Source:<该目录> /LimitAccess` 装进镜像。
`-LimitAccess` 是刻意的：没有它，缺文件时 DISM 会安静地改去连 Windows Update。

**首启（默认路径，需要联网）。** 那张 ISO 不在公开下载页，所以更常见的情况是没有它。DISM 只在
**在线镜像**上才会回退到 Windows Update（`/Image:` 挂载的离线镜像不会），因此在线补装只能发生在
目标机上：`provision/Configure-Languages.ps1` 逐个 locale 找出还缺的能力，
`Add-WindowsCapability -Online`（不带 `-Source`）让 Windows Update 客户端下载，装完回读状态。
代价是首启要多花几十分钟、必须联网，而且**依赖 Windows Update 开着**——这正是
`windows-update-on` 组合默认生效的原因。把 `languages.installOnline` 设为 `false` 就变成只校验。

**IME 和手写识别都在能力包里，不需要单独配。** 每个语言的能力按 locale 后缀（`~~~zh-CN~`）从系统里
发现，再按该 locale 的模式筛——微软拼音、日语 IME、韩语 IME 随 `Language.Basic` 一起进来，手写识别在
`Language.Handwriting` 里。字体能力是按文字脚本按名的（`Language.Fonts.Hans~~~und-HANS~0.0.1.0`），
名字里没有能填 locale 的位置，所以这类模式只按名字匹配、不被 locale 过滤，并且只能在用到它的 locale
下逐个写出来。实测 2026.11.29 的镜像（build 26100.9457）上能力列表一共 424 条：

| 能力族 | 实测状态 |
| --- | --- |
| `Language.Basic~~~<locale>~0.0.1.0` | 六个 locale 全部 `Installed`（IME 已在镜像里） |
| `Language.OCR~~~<locale>~0.0.1.0` | 六个全部 `Installed` |
| `Language.Handwriting~~~<locale>~0.0.1.0` | 只有 en-US 是 `Installed`；zh-CN 是 `Staged`，其余 `NotPresent` |
| `Language.Fonts.Hans/Jpan/Kore~~~und-*~0.0.1.0` | 三个也是 `Installed` |
| `Language.Fonts.Cyrl` / `Latn` | **不存在**：西里尔与拉丁字体是核心组件，没有独立能力 |

所以首启真正要装的是手写识别。实测 `Add-WindowsCapability -Online -Name
Language.Handwriting~~~ja-JP~0.0.1.0`（装机状态下，`NotPresent`）返回成功，状态从 `NotPresent` 走到
`InstallPending`，说明这条路径在这张介质上确实拿得到载荷——它和 `OpenSSH.Server` 不同，后者在 CBS
日志里是 `CBS_E_NO_OPTIONAL_CONTENT_FOUND_FOR_BUILD`。`InstallPending` 计为成功，否则一次成功的安装
会被记成失败。

两条路都没有成功时不会假装成功：`04` 在构建期把每个能力记进 `report/service.json` 的 `languages`
（`skipped` 带原因），首启那份记进 `C:\Windows\Logs\Provision.log` 并把语言步骤记为失败。
最后 `Set-WinUserLanguageList` 把 `default` 排在第一位、`Set-WinUILanguageOverride` 钉住显示语言。

