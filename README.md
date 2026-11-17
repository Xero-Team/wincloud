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
| 4 | `scripts/04-service-image.ps1` | 一个挂载会话内完成 Appx/功能/组件/注册表/载荷注入 |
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

`presets/pro.yaml` 只描述意图，构建时逐条匹配镜像实际内容。每条规则的结果是
`removed` / `skipped` / `no-match` 之一，全部写进 `report/service.json` 与 Release 里的 `manifest.json`。

**命不中不会静默消失。** 一份到处 `no-match` 的 preset 说明介质布局变了，报告里会直接列出来。

```yaml
appx:
  - match: 'Microsoft.Bing*'          # 通配匹配
  - id: Microsoft.WindowsStore        # 精确匹配 DisplayName
    enabled: false                    # 关闭，理由写进 reason
    reason: 移除后没有 GUI 应用商店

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
  offline:                            # 构建时下载并写进镜像，首启安装不需要联网
    - name: vcredist-x64
      url: https://aka.ms/vc14/vc_redist.x64.exe
      file: vc_redist.x64.exe
      args: ['/install', '/quiet', '/norestart']
  commands:
    - 'netsh advfirewall firewall set rule group="remote desktop" new enable=Yes'
  shell:
    defaultShell: pwsh
    ohMyPosh: { theme: jandedobbeleer.omp.json }
    git:
      init.defaultBranch: 'main'
      core.autocrlf: 'false'
      core.longpaths: 'true'
```

`offline` 每项要么给 `url`（构建时下载），要么给 `path`（仓库内已提交的文件，如 `payload/xxx.exe`）。
`sha256` 可选：指向不可变发布（带日期的 tag）时钉住它；指向 `aka.ms` 这类滚动别名时不钉，
构建会实测哈希并写进 `manifest.json` 与 `report/service.json`。

`registry` 段支持 `software` / `system` / `default` 三个 hive；`default` 是新用户配置模板，
适合放"所有新用户都该有"的 Explorer 设置。

## 首启阶段（`provision/FirstBoot.ps1`）

CI 不开机，所以需要活系统的部分都在目标机首次登录时执行，日志写到 `C:\Windows\Logs\Provision.log`。

**winget 是初始化出来的，不是假设存在的。** 全新装好的机器上，App Installer 可能还在注册自己、
来源集合是空的、自带的 winget 版本比要解析的清单旧。脚本按顺序处理这三件事：轮询等待 `winget.exe`
出现（默认 10 分钟）、`source update`（失败则 `source reset --force` 重建）、升级
`Microsoft.AppInstaller`。然后写一份 `settings.json`（关遥测、关交互、`disableInstallNotes`、
来源自动更新间隔 5 分钟），键名取自 `aka.ms/winget-settings.schema.json`。

目前的默认清单里有两个离线安装包：

| 载荷 | 来源 | 静默参数 | 哈希 |
| --- | --- | --- | --- |
| `vc_redist.x64.exe` | `aka.ms/vc14` 滚动别名 | `/install /quiet /norestart` | 构建时实测 |
| `msys2-x86_64-20260927.exe` | msys2-installer 带日期 tag | `in --confirm-command --accept-messages --root C:/msys64` | `416d506c…` |

两者都是 85 MB 和 19 MB 级别，会一起进镜像，构建产物体积和构建时长相应增加。安装器返回
`3010`/`1641` 视为成功（待重启）。MSYS2 装完是基础包，`pacman -Syu` 之类的首次更新不在首启脚本里
做——那一步会重写 core 包并要求重启 shell，放在装机阶段容易半途中断。

### 系统默认 shell、提示符与 git（`provision/Configure-Shell.ps1`）

在 winget 装完之后、`commands` 之前执行，因为要用到刚装好的 pwsh / coreutils / oh-my-posh / git。

**“默认 shell”在 Windows 上不是一个开关**，所以四处都设置：

| 位置 | 作用 |
| --- | --- |
| 机器级 `PATH` | `pwsh` 在任何进程里都能解析到 |
| `App Paths\pwsh.exe` | Win+R、`start pwsh`、其他程序按名调用 |
| `HKLM\SOFTWARE\OpenSSH\DefaultShell` | 远程 SSH 登录直接进 pwsh（仅在启用了 OpenSSH 时设置） |
| Windows Terminal `defaultProfile` | 新开标签页默认 pwsh |

**coreutils 不被强行塞进 PowerShell 的别名表。** 上游文档明确写了：用 PowerShell 别名包装会破坏二进制流
（`xargs`、`find` 之类的管道），因此脚本只做三件事——找到 `coreutils.exe`、把它所在目录（以及 `shims`
子目录，如果存在）**追加**到机器 PATH 末尾、跑一次 `--version` 验证。追加而不是前置，是为了不让
coreutils 的 `sort` / `whoami` 盖掉 System32 里的同名工具，影响别的程序。

**oh-my-posh** 写进 `$PSHOME\profile.ps1`（AllUsersAllHosts，所有用户所有宿主都生效）。块用
`# >>> wincloud oh-my-posh >>>` 标记包围，重复执行只替换自己，不会叠加。里面有
`[Environment]::UserInteractive` 守卫，非交互会话不会加载提示符。主题从
`POSH_THEMES_PATH`（MSI 会设置）或 `C:\Program Files\oh-my-posh\themes` 里找。

> 主题里的 Powerline 字形需要 Nerd Font 才能正常显示，字体不在本流水线安装范围内。

**git 基线**写进 `git config --system`（`C:\Program Files\Git\etc\gitconfig`），对所有用户生效。
用户身份（`user.name` / `user.email`）刻意不设 —— 那是每个人的东西，不是系统默认值。

### 远程访问与提权（`provision/Configure-Access.ps1`）

在 shell 步骤之前执行：OpenSSH Server 装好才会创建 `HKLM\SOFTWARE\OpenSSH`，而 `DefaultShell`
就写在这个键下。

| 项 | 做法 |
| --- | --- |
| SSH | `Add-WindowsCapability OpenSSH.Server~~~~0.0.1.0` + Client，`sshd`/`ssh-agent` 设为 Automatic 并拉起 |
| RDP | preset 里 `fDenyTSConnections=0` + NLA，显式建 3389 入站规则 |
| sudo | `sudo config --enable <mode>`（Win11 24H2+ 才存在，缺失时记一行跳过而不是失败） |

**防火墙规则按端口建，不按 `netsh` 的分组名。** 内置分组名是本地化的，中文系统上
`netsh advfirewall firewall set rule group="remote desktop"` 一条都匹配不到，静默失效。

**sudo 用官方接口而非手写注册表值。** 官方文档给的是 `sudo config --enable forceNewWindow|disableInput|normal`，
所以脚本调用它、再回读 `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo` 的 `Enabled` 记进日志，
值到模式的映射留给微软。默认 `normal`（同窗口内联，和 Linux 行为一致）；微软明确提示它和
`disableInput` 存在风险，多用户或对外暴露的机器应改成 `disableInput` / `forceNewWindow`。

### 系统字体（Maple Mono NF）

分两段执行，因为两头都需要：

1. **构建时**（`04-service-image.ps1`）：下载 `MapleMono-NF.zip`，校验官方发布的 SHA256，解压后按
   `weights` 挑出需要的 TTF（默认 Regular/Medium/SemiBold/Bold/Italic/BoldItalic 六个），连同 21 MB 的
   原始 zip 一起不进镜像——只把挑出来的字体文件和 OFL 许可证一起嵌进去。
2. **首启**（`Configure-Shell.ps1`）：用 `Shell.Application` 的 `CopyHere` 装进系统字体目录（这一步会
   自动完成注册），等注册表里出现该文件名为止；超时则退回"复制文件 + 写注册表值"，下次启动生效。
   然后把 Terminal 的 `profiles.defaults.font.face` 和 conhost 的 `HKCU\Console\FaceName` 指向该字体族。

`face` 的值必须是 TTF `name` 表里的 family 字段。这个仓库里的 `Maple Mono NF` 是从
`MapleMono-NF-Regular.ttf` 的 name 表实际读出来的，不是猜的——写错一个字符 Terminal 就会静默回退到默认字体。

### PowerToys（`provision/Configure-PowerToys.ps1`）

走 PowerToys 官方自带的 **DSC 接口**（`PowerToys.DSC.exe set --resource 'settings' --module <模块>`），
不手写 `settings.json`。手写那个文件的方案在 schema 变动时会静默失效，而 DSC 是微软自己维护的入口，
且只更新与目标状态不同的属性。

开的值按"日用/开发真用得上的"挑：AlwaysOnTop、FancyZones、PowerRename、PowerToys Run（内部名
`PowerLauncher`）、Text Extractor（`PowerOCR`）、ColorPicker、FileLocksmith、Hosts、
EnvironmentVariables、RegistryPreview、Peek、AdvancedPaste、FindMyMouse、KeyboardManager、
ShortcutGuide、ImageResizer。

关掉的是一批常驻但不干活、或者会抢键位的：Awake、ZoomIt、MouseWithoutBorders、VideoConferenceMute、
MouseHighlighter、MouseJump、MousePointerCrosshairs、MeasureTool、CropAndLock、Workspaces、
MouseButtonLock。**没列出来的模块保持 PowerToys 出厂默认**，不做无谓干预。

通用设置：开机自启开、**不提权运行**（提权会让已提权窗口里的键位失效）、关自动下载更新（镜像要可复现，
更新走 winget）。

模块名对不上时不会静默失败：DSC 返回非零就再问一次 `PowerToys.DSC.exe modules`，把该版本不认识的
名字写进日志。

### 内存（`provision/Configure-Memory.ps1`）

**分页文件**三档，默认 `adaptive`：按目标机实际内存算 `initial = min(8192, max(2048, RAM/8))`、
`max = min(16384, max(4096, RAM))`。这样同一个 ISO 在 8 GB 和 32 GB 的机器上都合理。
固定范围的理由不是"性能玄学"，而是 VM 的磁盘是精简置备的：让系统按需扩分页文件会造成不可预测的
分配和扩展期间的停顿。

> 注意：分页文件上限小于物理内存时，Windows 写不出完整内存转储。脚本不碰崩溃转储设置，只在日志里说明。

**RAMMap 按需回收**：Sysinternals 的 RAMMap 由计划任务每 15 分钟调起，但**只有可用物理内存低于 10%
才真正执行**（`-Ew -Es -Em -Et`）。无脑定时清 standby list 是把文件缓存扔掉，下一次读盘全部回落到磁盘，
结果更慢。日志记录执行前后的可用内存和 RAMMap 退出码，所以"静默空转"是可发现的。

这是给宿主机内存吃紧时的兜底手段，不是常规调优项，preset 里 `memory.reclaim.enabled` 可以整体关掉。

### DISM 层面的镜像优化

改动镜像本身，在挂载会话里做，配置在 preset 的 `image:` 段：

| 操作 | 依据 | 代价 |
| --- | --- | --- |
| `/Cleanup-Image /AnalyzeComponentStore` | 先量化可回收量，输出到日志 | 无 |
| `/Cleanup-Image /StartComponentCleanup /ResetBase` | 删除被取代的更新组件 | 之后无法卸载已安装更新（镜像本来就一次性） |
| 服务完重新 `/Export-Image` | 官方文档：*"修改镜像会留下额外资源文件，导出会去掉不再引用的部分"* | 几分钟 + 一次全量读写 |
| `/Optimize-Image /Boot` | 官方文档：减少首次启动的在线配置时间，且应是应用到设备前对镜像的最后一个操作 | 无 |
| 删除 `Windows\Web\Wallpaper`、`\4K`、`\Screen` | 纯色桌面不需要壁纸素材 | 无壁纸可换（可另行放回） |
| ~~删除 `Winre.wim`~~ | **不可在构建期做**：Setup 的 SafeOS 阶段要从 `install.wim` 提取它，删了就 `0x80070003` 装不上 | 改为首启 `reagentc /disable` + 删文件，见下 |

`/Optimize-Image /Boot` 放在卸载镜像前的最后一步，就是按文档要求"最后一个操作"来的。

### 主题：深色 + 纯黑桌面

壁纸文件在构建阶段删掉，主题与背景色写进 `DEFAULT` hive（新用户配置模板），所以装完即生效：

| 设置 | 键 |
| --- | --- |
| 应用深色 | `Themes\Personalize\AppsUseLightTheme=0` |
| 系统深色 | `Themes\Personalize\SystemUsesLightTheme=0` |
| 纯黑桌面 | `Control Panel\Colors\Background='0 0 0'` |
| 不显示锁屏 | 策略 `Personalization\NoLockScreen=1` |

壁纸文件不在时 Windows 会回退到 `Background` 颜色，所以"删素材 + 设背景色"是配套的两件事，缺一个都会留下一个白色或旧图的桌面。

### 关掉 Defender、Windows Update、WinRE，以及 TCP 调优

这四项在通用场景下是安全债或性能玄学，本项目**按"虚拟机里的图形化办公/软件测试镜像"这个定位**明确开启。
代价写在这里，回滚方式也写在这里——preset 里每一项改回去都是几行的事，但**已经装好的机器不会自动恢复**。

| 项 | 开启位置 | 得到的 | 失去的 | 回滚 |
| --- | --- | --- | --- | --- |
| WinRE 移除 | `provision.commands` 里的 `reagentc /disable`（首启执行） | 约 500 MB、更短的首次启动 | "重置此电脑"、自动修复、启动修复全部不可用 | 去掉那条 command 重建镜像。已装机器**无法**恢复，只能重装 |
| Defender 关闭 | `registry` 段 8 条策略 + 6 个服务 `Start=4` | 实时扫描的 CPU/IO 开销归零，测试大型安装包快很多 | 没有实时防护、没有按访问扫描、没有云保护。**下载的测试样本可以直接执行** | 删掉那 14 条并重建；已装机器需要手工改回策略与服务并重启 |
| Windows Update 关闭 | `registry` 段 3 条 AU 策略 + `wuauserv`/`UsoSvc`/`WaaSMedicSvc` `Start=4` | 不会在测试中途重启或抢带宽，环境在一段时间内固定不变 | 没有月度补丁、没有驱动更新，Store 与 Defender 定义也不再更新 | 同上：删条目并重建。想临时打补丁可手工 `Start=3` 启动服务再恢复 |

服务层用 `Start=4`（禁用）而不是 `Start=3`（手动），是因为离线改在服务**第一次启动之前**就生效，
此时 Defender 的防篡改保护还没有拦阻能力；在已运行的机器上做同样的事会被它改回去。

**Windows 防火墙（`Mpssvc`）保持开启**。Defender 与防火墙是两件事，关掉防火墙会让 RDP/SSH 暴露面不受控，
而防火墙对性能没有可测影响。`tests/07-hardening` 里有一条断言专门防止顺手关掉它。

TCP 调优只做三项，都在 `provision.network`，由 `provision/Configure-Network.ps1` 在首启执行：

| 项 | 机制 | 代价 |
| --- | --- | --- |
| `timestamps=disabled` | 每段省 12 字节头部 | 失去 RTTM 测量；本项目不依赖它 |
| `heuristics=disabled` | 微软服务器调优文档里的接收窗口选项 | 极少数高丢包链路可能略差 |
| 逐网卡 `TcpAckFrequency=1` / `TCPNoDelay=1` | 关 Nagle，RDP 输入与办公套件点击立即出包 | 包数变多、单包变小 |

Nagle 是**每接口**设置，而接口 GUID 只有在机器启动后才存在，所以它写在首启脚本里而不是镜像注册表里。
脚本枚举 `Get-NetAdapter` 得到的适配器，逐个写 GUID 键，并在日志里回读实际值——
"设置了但没生效"因此是可发现的，而不是靠相信 exit code。

`autotuninglevel=disabled` 仍然拒绝：关掉窗口自动调节在高延迟链路上通常更慢，与"改善 RDP 手感"的目标相反。
`tests/07-hardening` 断言 preset 里不存在这个键。

### 系统级优化的取舍
只落有明确机制支撑的项，都在 preset 的 `registry` 段里，每条都有注释：

| 项 | 机制 |
| --- | --- |
| `LongPathsEnabled=1` | 解除 260 字符路径限制，git/npm/pip 都受益 |
| `HiberbootEnabled=0` | 关快速启动，"关机"就是关机；VM 状态可复现 |
| `DODownloadMode=0` | 关传递优化 P2P，单机没有对等节点 |
| `PowerThrottlingOff=1` | 关后台 CPU 降频，避免拖慢构建 |
| `AllowGameDVR=0` | 关游戏栏录制，避免 Win+G 误触 |
| 休眠 / 遥测 / 消费级推荐 | 见上面 `registry` 段 |
| `TaskbarDa/TaskbarMn/ShowCopilotButton=0` | 关小组件、聊天、Copilot 按钮——不用的入口不占任务栏 |
| `LaunchTo=1` | 资源管理器开"此电脑"而不是"主页/推荐" |
| `ShowSyncProviderNotifications=0` | 关 OneDrive 广告式提示 |
| `MouseSpeed/MouseThreshold*=0` | 关指针精度增强，RDP 下手感明显更好 |
| 搜索策略 `DisableWebSearch=1` | 本地搜索结果不再混入必应网页结果 |
| `NoLockScreen=1` | 跳过锁屏，直接到登录 |
| `DontShowUI=1`（WER） | 崩溃不弹窗，但仍写事件日志 |

**刻意没做的**（这些在"开荒清单"里很常见，但没有依据或有害）：

| 常见做法 | 为什么不采用 |
| --- | --- |
| 关闭分页文件 | 部分程序（及内存映射）会直接失败；崩溃转储也没了 |
| 关闭内存压缩 | Windows 的内存压缩对已提交页面是净收益，关掉通常更容易触发换页 |
| 关闭 Windows 防火墙（`Mpssvc`） | 与 Defender 无关；关掉后 RDP/SSH 暴露面不受控，且没有可测的性能收益 |
| 无脑禁用"无用服务" | 多数服务是触发启动，禁了只省几 MB，却可能破坏依赖（如 WLAN/打印/更新） |
| `netsh int tcp set global autotuninglevel=disabled` | 关掉 TCP 窗口自动调节在高延迟链路上通常更慢，与"改善 RDP 手感"相反 |
| 注册表清理 / 服务"优化"脚本 | 没有可验证的收益，属于不可审计的破坏面 |
| `DisablePagingExecutive` / `LargeSystemCache` | 客户端桌面系统上无收益或有副作用 |

Defender 与 Windows Update 的关闭属于上面「按定位明确开启」的那一类，不再列在这里——
但它们的代价和回滚方式在上面那张表里，不是悄悄消失的默认值。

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

Release 里是 1900 MB 的 `7z` 分卷：

```bash
gh release download win11-25H2-2026.11.16.42 -p '*.7z.0*'
7z x Windows-Pro-Latest-English-pro.iso.7z.001
sha256sum Windows-Pro-Latest-English-pro.iso   # 与 manifest.json 对照
```

## 已知限制

- **CI 不做装后验证。** 流水线证明的是"镜像里确实没有这些包、载荷确实在镜像里"，不是"装完系统一切
  正常"。要闭环需要一台能跑虚拟化的自托管 runner。
- **无人值守会清空目标机第一块硬盘。** `assets/autounattend.xml` 对 DiskID 0 设了
  `WillWipeDisk`，并假设 UEFI + GPT 启动。装到别的引导方式是另一份应答文件。
- **首启脚本需要目标机能联网。** winget 安装、部分命令都要网络；离线安装包必须自带文件与哈希。
- **移除 Edge 默认关闭。** Windows Update 有把它装回来的社区反馈（本仓库未验证），且会影响部分组件
  的默认浏览器行为。需要就去 preset 里打开。
- **没有 WinRE、没有补丁、没有实时防护。** 见上面「关掉 Defender、Windows Update、WinRE」那张表：
  出问题就重建镜像，不要指望机器自己修好。把这份 ISO 装到非虚拟机的机器上是误用。

## 校验

改动不需要等 Windows runner 就能验证：

```bash
WINCLOUD_TEST_CACHE=/tmp pwsh -File tests/run-all.ps1
```

| 测试 | 检查什么 |
| --- | --- |
| `00-syntax` | 解析所有 `.ps1`/`.psm1` 与 YAML；preset 段完整性；workflow 与 `FirstBoot` 引用的脚本是否真的存在 |
| `01-preset-parsing` | preset 各段能否被构建脚本正确取出、Appx 规则匹配语义、注册表 hive 分组 |
| `02-payload-staging` | 载荷条目结构、文件名推导、深色主题等注册表值的合法性 |
| `03-shell-config` | JSONC 剥离器（Terminal 的 settings.json 带注释）、git 键名带点的取值、winget 顺序 |
| `04-fonts-and-access` | 字体字重选择、family 名、SSH/防火墙/sudo 配置、access 必须在 shell 之前 |
| `05-powertoys-and-memory` | PowerToys 开关分配与 DSC 载荷、分页文件公式在 4–64 GB 各档、RAMMap 开关与阈值守卫 |
| `06-dism-and-theme` | `image:` 段三个开关、三条 removePaths、空 REG_SZ 守卫、`prune < optimize < commit` 顺序 |
| `07-hardening` | Defender/WU 的 14+6 条注册表项、防火墙未被误关、TCP 调优键与拒绝项、`Configure-Network` 的网络顺序、注册表回读解析与比对的真实行为 |

`WINCLOUD_TEST_CACHE` 指向存有 `msys2-installer.exe`、`maple-nf.zip` 的目录时，会把 preset 里钉住的
哈希与实际发布的资产比对；不给就跳过那两条，不会误报失败。

`.github/workflows/validate.yml` 在每次 push/PR 上跑这套检查（`ubuntu-latest`，秒级完成），
所以"改完 preset 才在 Windows 上发现 YAML 合并成一行"这种问题不会走到烘焙流水线。

## 合规

微软许可不允许公开分发修改过的 Windows 介质。本仓库应当保持**私有**，产物只走私有 Release。
`Fido.ps1` 是 GPLv3，流水线在运行时从上游拉取并记录哈希，不提交进仓库，因此本仓库不继承其许可。

## 待补

安全基线仍是空白：审计策略、凭据保护、AppLocker/WDAC、BitLocker、SMB 加固都不在 preset 里。
扩展点是现成的：需要开机前生效的进 preset 的 `registry` 段，需要在线阶段生效的进 `provision` 段的
`winget` / `offline` / `commands` / `network`。
