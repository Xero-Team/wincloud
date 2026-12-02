# 首启阶段（`provision/FirstBoot.ps1`）

本文是 [`README.md`](../README.md) 的展开：首启各步骤的顺序与理由、winget 的初始化、工具集与
yazi 的 `file(1)` 接线、PowerToys / 内存 / 网络 / shell 的配置，以及 DISM 与注册表层面的优化
取舍和隐私权限的总闸。

CI 不开机，所以需要活系统的部分都在目标机首次登录时执行，日志写到 `C:\Windows\Logs\Provision.log`。

**winget 是初始化出来的，不是假设存在的。** 全新装好的机器上，App Installer 可能还在注册自己、
来源集合是空的、自带的 winget 版本比要解析的清单旧。脚本按顺序处理这三件事：轮询等待 `winget.exe`
出现（默认 10 分钟）、`source update`（失败则 `source reset --force` 重建）、升级
`Microsoft.AppInstaller`。然后写一份 `settings.json`（关遥测、关交互、`disableInstallNotes`、
来源自动更新间隔 5 分钟），键名取自 `aka.ms/winget-settings.schema.json`。

**安装全部走包管理器。** 首启不再下载任何安装包：VC++ 运行时、MSYS2、RAMMap 统统由 winget 装
（`Microsoft.VCRedist.2015+.x64`、`MSYS2.MSYS2`、`Microsoft.Sysinternals.RAMMap`）。这样做的好处是
版本跟着上游走、不用在仓库里维护哈希表；代价是首启必须联网，且 MSYS2 装的是 winget 清单的默认位置
（`C:\msys64`），不再是自定义 `--root`。安装器返回 `3010`/`1641` 视为成功（待重启）。MSYS2 装完是基础
包，`pacman -Syu` 之类的首次更新不在首启脚本里做——那一步会重写 core 包并要求重启 shell，放在装机阶段
容易半途中断。

仅存的非 winget 载荷是字体（`provision.fonts`）：Maple Mono NF 不在 winget 源里，它也不是"软件安装"而是
随镜像分发的资产。

**体积的最后一招是 Compact OS。** `compact.exe /CompactOS:always` 把系统二进制压成压缩文件并直接从压缩
文件运行，是微软 IoT 设备优化文档给出的在线开启方式；官方体量表里 x64 大约省 3.7 GB，而它自己写明
"运行 Compact OS 时 Windows Update 会按需替换或删除单个文件，以维持占用"，所以本机自己收补丁不受影响。
代价是读文件时多一次解压的 CPU 开销（SSD 上通常被更少的读放大抵消）。它只能在线做，因此放在首启
`commands`；`compact.exe /CompactOS:never` 可原样退回。同一步还删掉 `C:\Windows\Panther`
（Setup 自己的诊断日志，装完之后只剩排障用途）。

**计划任务在首启禁用，不在构建期删。** `Windows\System32\Tasks` 下是注册表式二进制文件，离线改等于手写
未公开格式；直接删文件又会让 Task Scheduler 每次枚举时报错。所以走 `Disable-ScheduledTask`，它可逆
（`Enable-ScheduledTask` 一键回来）。这一组是遥测与兼容性采集的定时器：兼容性评估器会周期性清点已安装
程序并上传，`ProgramDataUpdater` 维护那份清单，SIUF 的 `DmClient` 上传反馈场景，`Autochk\Proxy` 收集
启动卷信息，`AitAgent`/`KernelCeipTask`/`Sqm-Tasks`/`Device Information` 各自上报一类数据；另外几条是
"每个用户都跑、但本机不需要"的维护任务——WER 的 `QueueReporting`（WerSvc 已关，它只是空转）、维护窗口
里的 `WinSAT` 体验评分、`SdbinstMergeDbTask` 合并 shim 数据库、CloudExperienceHost 的登录预取、媒体库
索引重建。

最后一类任务的共同点是"驱动它的东西已经关了"：Defender 的四个任务在 `WinDefend` 关闭后只是空转，
WindowsAI 的 7 条（ClickToDo 的模型缓存、Recall 的初始化/策略配置）对应策略已经关掉，`PushToInstall`
的两条随服务一起停。

任务路径不靠记忆，对着 stock `SOFTWARE` 里的 `Schedule\TaskCache\Tree`（这张介质上是 419 条）逐条核对：
43 条路径全部存在。核对过程中修掉了两个凭经验写下的名字——`Application Experience\PcaPatchDbTask`
在这张介质里不存在（实际是 `SdbinstMergeDbTask`），云还原也不是 `CloudRestoreTask` 而是
`CloudRestore\Backup` 与 `CloudRestore\Restore` 两条。任务名随版本变动，首启时仍可能遇到不存在的名字，
那时会记一条 `skipped` 而不是让整次配置失败。

**.NET 运行时只装还在支持期内的版本。** 按 Microsoft 的支持策略（2026-11-10 更新），当前受支持的是
.NET 10（LTS，支持到 2028-11-14）和 .NET 11（STS），.NET 8 与 9 已于 2026-11-10 结束支持，因此不预装。
每个版本装两个：`Microsoft.DotNet.DesktopRuntime.N` 给 WinForms/WPF 程序，
`Microsoft.DotNet.AspNetCore.N` 给 Web 程序。两个安装器都自带基础的 `Microsoft.NETCore.App`，所以控制台
程序不需要再单独装 `Microsoft.DotNet.Runtime.N`。`tests/03` 会拦住把 8/9 重新加回清单的改动。

## 中断续跑、回滚快照与装后体检

首启是一长串会改机器的步骤，所以除了 `provision.done` 这个"全部成功"的标记，`FirstBoot.ps1` 还把每个
段落写进 `C:\Windows\Setup\Provision\provision-state.json`：`ok` 的段落在下一次运行时直接跳过，
`failed` 的段落重跑。这样一次 winget 网络超时不会让下一次运行重新卸一遍 Edge、重写一遍桌面注册表。
状态文件按段记录，不按条目记录：失败的段整段重跑，靠的是这些脚本本身幂等。

**改动前先落一份快照。** `provision/Save-RollbackState.ps1` 在第一个配置步骤之前运行，把首启将要改的
服务启动类型、计划任务状态和按用户注册表值写进 `C:\Windows\Setup\Provision\rollback\`，并附一份
`README.txt` 说明哪些能手工恢复、哪些只能重建镜像。构建期写进镜像的注册表（Defender 策略、服务
`Start=4`、删掉的 appx）不在这份快照里——它们的原始值在源介质里，不在已安装系统里。

**装完之后可以复查。** `provision/Test-Provision.ps1` 读 `provision.json` 并逐项回读机器：WU 服务与策略、
计划任务、按需功能服务、按用户注册表、winget 包、语言列表。它只读、可随时运行，任何一项漂移返回 1：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\Windows\Setup\Provision\Test-Provision.ps1
```

这就是构建期 `07-verify` 的在线对应物：构建证明镜像里有什么，体检证明机器上还剩下什么。

## 系统默认 shell、提示符与 git（`provision/Configure-Shell.ps1`）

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

**`which` 不在 coreutils 里。** GNU coreutils 从来没有这个工具（Debian 把它放在 debianutils），
uutils 的实现同样没有，所以装完 coreutils 后 `which git` 依然报"无法识别"。脚本因此在
`C:\Program Files\wincloud\bin` 生成一个两行的 `which.cmd`（`@echo off` + `where %*`）并把这个目录
追加到机器 PATH：对 `which` 这个问题来说 `where.exe` 就是同一个答案。

**oh-my-posh** 写进**当前用户**的 pwsh profile：`Documents\PowerShell\profile.ps1`。块用
`# >>> wincloud oh-my-posh >>>` 标记包围，重复执行只会替换掉自己那块（文件里别人的内容保留），
不会叠加。里面有 `[Environment]::UserInteractive` 守卫，非交互会话不会加载提示符。

不写 `$PSHOME\profile.ps1` 是有实测依据的：首启跑在 Windows PowerShell 5.1 里，5.1 的
AllUsersAllHosts 在 `Restricted` 策略下加载，每次开 Windows PowerShell 都先刷一行
`profile.ps1 cannot be loaded because running scripts is disabled on this system`
（2026.11.30.21 实测），而 pwsh 7 根本不读那个文件；pwsh 7 自己的 AllUsersAllHosts 又在 MSIX
包目录里，写入被拒（实测 `Access to the path ... is denied`）。所以只有按用户的 profile 真的
会加载。老镜像在 5.1 的那个文件里留下的同名块会被就地清掉，文件只剩这个块时直接删除。

主题位置按打包方式不同而不同：MSI/zip 版会设 `POSH_THEMES_PATH`、主题就在二进制旁边，而 winget 现在
装的是 MSIX 包，**不设任何环境变量**，主题在 `C:\Program Files\WindowsApps\ohmyposh.cli_*\themes` 里，
二进制只是 WindowsApps 下的别名。脚本依次试 `POSH_THEMES_PATH`、二进制相邻目录、`Program Files\oh-my-posh\themes`，
最后用 `Get-AppxPackage ohmyposh.cli` 的 `InstallLocation` 定位（实测命中
`...\ohmyposh.cli_33.4.1.0_x64__*/themes/jandedobbeleer.omp.json`）。一个都没找到时不给 `--config`，
让 oh-my-posh 用它自带的同名默认主题，而不是让整个 shell 步骤失败。

> 主题里的 Powerline 字形需要 Nerd Font 才能正常显示，字体不在本流水线安装范围内。

**git 基线**写进 `git config --system`（`C:\Program Files\Git\etc\gitconfig`），对所有用户生效。
用户身份（`user.name` / `user.email`）刻意不设 —— 那是每个人的东西，不是系统默认值。

## 远程访问与提权（`provision/Configure-Access.ps1`）

在 shell 步骤之前执行：服务端装好才会创建 `HKLM\SOFTWARE\OpenSSH`，而 `DefaultShell`
就写在这个键下。

| 项 | 做法 |
| --- | --- |
| SSH | winget 装 `Microsoft.OpenSSH.Preview`（machine scope），脚本注册 `sshd`/`ssh-agent` 服务、生成主机密钥；客户端仍用镜像自带的 `OpenSSH.Client` 能力 |
| RDP | preset 里 `fDenyTSConnections=0` + NLA，显式建 3389 入站规则 |
| sudo | `sudo config --enable <mode>`（Win11 24H2+ 才存在，缺失时记一行跳过而不是失败） |

**服务端不再走按需功能。** `Add-WindowsCapability OpenSSH.Server~~~~0.0.1.0` 在这张介质上返回
`0x800f0950`（`CBS_E_NO_OPTIONAL_CONTENT_FOUND_FOR_BUILD`，见 `C:\Windows\Logs\CBS\CBS.log`）：
build 26100.9457 没有对应的 FoD 载荷，Windows Update 的 UOS 搜索也返回 0 条。改走 Win32-OpenSSH 的
MSI 后，装的是普通文件而不是可选组件，服务注册、主机密钥（`ssh-keygen -A`）和最小
`%ProgramData%\ssh\sshd_config` 都由脚本补齐。

**防火墙规则按端口建，不按 `netsh` 的分组名。** 内置分组名是本地化的，中文系统上
`netsh advfirewall firewall set rule group="remote desktop"` 一条都匹配不到，静默失效。

**sudo 用官方接口而非手写注册表值。** 官方文档给的是 `sudo config --enable forceNewWindow|disableInput|normal`，
所以脚本调用它、再回读 `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo` 的 `Enabled` 记进日志，
值到模式的映射留给微软。默认 `normal`（同窗口内联，和 Linux 行为一致）；微软明确提示它和
`disableInput` 存在风险，多用户或对外暴露的机器应改成 `disableInput` / `forceNewWindow`。

## 系统字体（Maple Mono NF）

分两段执行，因为两头都需要：

1. **构建时**（`04-service-image.ps1`）：下载 `MapleMono-NF.zip`，校验官方发布的 SHA256，解压后按
   `weights` 挑出需要的 TTF（默认 Regular/Medium/SemiBold/Bold/Italic/BoldItalic 六个），连同 21 MB 的
   原始 zip 一起不进镜像——只把挑出来的字体文件和 OFL 许可证一起嵌进去。
2. **首启**（`Configure-Shell.ps1`）：用 `Shell.Application` 的 `CopyHere` 装进系统字体目录（这一步会
   自动完成注册），等注册表里出现该文件名为止；超时则退回"复制文件 + 写注册表值"，下次启动生效。
   然后把 Terminal 的 `profiles.defaults.font.face` 和 conhost 的 `HKCU\Console\FaceName` 指向该字体族。

`face` 的值必须是 TTF `name` 表里的 family 字段。这个仓库里的 `Maple Mono NF` 是从
`MapleMono-NF-Regular.ttf` 的 name 表实际读出来的，不是猜的——写错一个字符 Terminal 就会静默回退到默认字体。

## CLI 工具与 yazi（`provision.winget` + `Configure-Shell.ps1`）

参考 [msew11/My-Win](https://github.com/msew11/My-Win) 的终端部分，只取命令行工具那一层：
yazi（TUI 文件管理器）与它文档里列的依赖。**窗口管理器（GlazeWM）与状态栏（YASB）不装**——
那两样会替换桌面的交互方式，而本项目的产物是"装好就能用的虚拟机"，不是一套个人窗口布局。

| 包 | 作用 |
| --- | --- |
| `sxyazi.yazi` | 文件管理器本体，含 `ya` 命令行 |
| `sharkdp.fd` / `BurntSushi.ripgrep.MSVC` | 按文件名 / 按内容搜索 |
| `junegunn.fzf` / `ajeetdsouza.zoxide` | 子目录跳转与历史目录跳转 |
| `JesseDuffield.lazygit` | yazi 的 lazygit 集成调用的外部程序 |
| `Gyan.FFmpeg` / `shinchiro.mpv` | 视频缩略图 / 媒体播放 |

**`file(1)` 是唯一需要单独接线的东西。** yazi 靠它判断 MIME 类型（Multipurpose Internet Mail
Extensions），而 yazi 的 Windows 文档只推荐一个来源：Git for Windows 自带的
`C:\Program Files\Git\usr\bin\file.exe`（能正确处理 Unicode 文件名）。首启的 shell 步骤把这个路径
写进**机器级 `YAZI_FILE_ONE`**，写后回读、再跑一次 `--version`——因为 `file.exe` 依赖同目录的
libmagic，路径对但文件搬错了照样起不来。

**刻意不把 Git 的 `usr\bin` 加进 PATH。** 那个目录带整套 MSYS 工具链，加进去会改变每个进程里
无限定名命令的解析顺序；`YAZI_FILE_ONE` 是 yazi 官方给这个问题的入口，影响面只有一个程序。
测试里有一条断言专门防止顺手改成 PATH。

字体沿用已有的 `Maple Mono NF`（本身就是 Nerd Font），所以 yazi 与 oh-my-posh 的图标字形直接可用，
不新增字体。`7zip.7zip` 也早就在清单里，压缩包预览不需要额外处理。

**yazi 的配置文件不随镜像分发**：用它的默认配置。参考仓库那套 theme/keymap/插件是实现个人观的
东西，且配置格式随 yazi 版本变化——镜像里放一份就等于长期维护它。

## 工具集：命令行日常工具

yazi 那一组是"给文件管理器用的依赖"，不是"人会用到的命令"。后者单独一组，选型参考
[Omarchy](https://github.com/omacom/omarchy) 的基线清单——Arch 发行版里它把下面这批直接列进
默认安装，而不是留给用户自己找。这里只取满足两个条件的：**有 winget 清单**，且**不替换 Windows
已有的命令**。

| 包 | 作用 |
| --- | --- |
| `sharkdp.bat` | 带语法高亮的 `cat`，与 `less` 共存 |
| `eza-community.eza` | `ls` 的替代，带图标、git 状态、树形视图 |
| `aristocratos.btop4win` | 进程与资源监视 |
| `jqlang.jq` / `MikeFarah.yq` | JSON / YAML 查询 |
| `dbrgn.tealdeer` | `tldr`，命令示例速查 |
| `charmbracelet.glow` | 终端里渲染 Markdown |
| `dandavison.delta` | git diff 分页器，由 git 配置显式调用 |
| `Fastfetch-cli.Fastfetch` | 系统信息概览 |
| `yt-dlp.yt-dlp` | 媒体下载 |

Omarchy 清单里刻意没搬过来的三样，理由写在清单注释里，测试也钉住了它们不许被"顺手补全"：

- `starship` 与 `oh-my-posh` 是同一件事，提示符已由 `provision.shell` 接管；
- `tmux` 在 Windows 上没有可用的上游构建，终端复用交给 Windows Terminal 的标签页；
- `nvim` 是个人编辑器偏好，镜像里的编辑器是 VSCode，vim 配置不该由镜像维护。

这些包与 yazi 那组一样是用户范围的清单安装，shim 落在
`%LOCALAPPDATA%\Microsoft\WinGet\Links`。首启失败会写进 `Provision.log` 并把整次配置标成失败
（完成标记不写），不会静默跳过——`tests/03` 断言每个 ID 都还在清单里。

## PowerToys（`provision/Configure-PowerToys.ps1`）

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

DSC 的位置跟安装范围有关：winget 的 PowerToys 清单给的是 `PowerToysUserSetup`（按用户安装），
`PowerToys.DSC.exe` 落在 `%LOCALAPPDATA%\PowerToys`，不在 `Program Files` 下。只查 `Program Files`
会得到"PowerToys.DSC.exe not found; settings left untouched"——实测首版镜像就是这样，所有开关都没写进去。
所以路径列表同时包含两处，并回落到一次递归搜索。

## 内存（`provision/Configure-Memory.ps1`）

**分页文件**三档，默认 `adaptive`：按目标机实际内存算 `initial = min(8192, max(2048, RAM/8))`、
`max = min(16384, max(4096, RAM))`。这样同一个 ISO 在 8 GB 和 32 GB 的机器上都合理。
固定范围的理由不是"性能玄学"，而是 VM 的磁盘是精简置备的：让系统按需扩分页文件会造成不可预测的
分配和扩展期间的停顿。

> 注意：分页文件上限小于物理内存时，Windows 写不出完整内存转储。脚本不碰崩溃转储设置，只在日志里说明。

**RAMMap 按需回收**：Sysinternals 的 RAMMap 由计划任务每 15 分钟调起，但**只有可用物理内存低于 10%
才真正执行**（`-Ew -Es -Em -Et`）。无脑定时清 standby list 是把文件缓存扔掉，下一次读盘全部回落到磁盘，
结果更慢。日志记录执行前后的可用内存和 RAMMap 退出码，所以"静默空转"是可发现的。

RAMMap 由 winget 以 `scope: machine` 安装，落在 `C:\Program Files\Sysinternals\RAMMap64.exe`——计划任务
以 SYSTEM 运行，user scope 的可移植包在那个上下文里既不在 PATH 也不在 Program Files 下。

这是给宿主机内存吃紧时的兜底手段，不是常规调优项，preset 里 `memory.reclaim.enabled` 可以整体关掉。

## DISM 层面的镜像优化

改动镜像本身，在挂载会话里做，配置在 preset 的 `image:` 段：

| 操作 | 依据 | 代价 |
| --- | --- | --- |
| `/Cleanup-Image /AnalyzeComponentStore` | 先量化可回收量，输出到日志 | 无 |
| `/Cleanup-Image /StartComponentCleanup /ResetBase` | 删除被取代的更新组件 | 之后无法卸载已安装更新（镜像本来就一次性） |
| 服务完重新 `/Export-Image` | 官方文档：*"修改镜像会留下额外资源文件，导出会去掉不再引用的部分"* | 几分钟 + 一次全量读写 |
| `/Optimize-Image /Boot` | 官方文档：减少首次启动的在线配置时间，且应是应用到设备前对镜像的最后一个操作 | 无 |
| 删除 `Windows\Web\Wallpaper`、`\4K`、`\Screen` | 纯色桌面不需要壁纸素材 | 无壁纸可换（可另行放回） |
| 删除 `ProgramData\Microsoft\Windows Defender` | 实测 211.9 MB，是独立的数据目录而非 WinSxS 硬链接投影 | 无（`keep-defender` 套餐会关掉这条） |
| ~~删除 `Winre.wim`~~ | **不可在构建期做**：Setup 的 SafeOS 阶段要从 `install.wim` 提取它，删了就 `0x80070003` 装不上 | 改为首启 `reagentc /disable` + 删文件，见下 |

`/Optimize-Image /Boot` 放在卸载镜像前的最后一步，就是按文档要求"最后一个操作"来的。

## 主题：深色 + 纯黑桌面

主题写进 `user` hive（`C:\Users\Default\NTUSER.DAT`），桌面则钉死到一张构建期生成的纯黑 PNG：

| 设置 | 键 |
| --- | --- |
| 应用深色 | `Themes\Personalize\AppsUseLightTheme=0` |
| 系统深色 | `Themes\Personalize\SystemUsesLightTheme=0` |
| 纯黑桌面 | `Control Panel\Colors\Background='0 0 0'` |
| 桌面壁纸文件 | `Control Panel\Desktop\WallPaper='C:\Windows\Setup\Provision\payload\wincloud-black.png'` |
| 填充方式 | `WallpaperStyle='10'`（填充）、`TileWallpaper='0'` |
| 关桌面 Spotlight | 策略 `CloudContent\DisableSpotlightCollectionOnDesktop=1` |
| 不显示锁屏 | 策略 `Personalization\NoLockScreen=1` |

只设背景色不够：Windows 11 默认桌面走 Spotlight 收藏集，首次登录后会把用户的 `WallPaper`
改成 `SystemApps\...\DesktopSpotlight\Assets\Images\image_2.jpg`。实测装机后 HKCU 就是这个值，
配着浅色主题和小组件——三者都来自"设置写对了文件、但写错了 hive"。所以现在有三层：
删掉壁纸素材、把用户的 `WallPaper` 指到随镜像分发的纯黑图、再用策略关掉桌面 Spotlight。

壁纸落在首启 payload 里而不是 `Windows\Web`：那里的 ACL 只允许 TrustedInstaller 写，
构建期新建文件要额外接管权限，收益只是路径好看。

## 移除 Edge、装 WebView2 与 Thorium

Edge 不是 DISM 能离线摘掉的组件——它由自己的 `setup.exe` 安装，唯一规范的做法是驱动同一个
`setup.exe` 卸载。所以用 [he3als/EdgeRemover](https://github.com/he3als/EdgeRemover) 的发布脚本
（`v1.9.5`，不可变 tag，因此钉住 sha256），构建时下载进 payload，首启由
`provision/Remove-Edge.ps1` 执行官方参数：

```
-UninstallEdge -RemoveEdgeData -NonInteractive
```

`-NonInteractive` 会让 EdgeRemover 自己调用 `exit`，所以它跑在子 PowerShell 进程里，
否则会把调用它的脚本一起结束。`Remove-Edge.ps1` 先校验 payload 哈希，跑完再检查
`msedge.exe` 是否真的消失，两步都写进 `Provision.log`。

**WebView2 运行时不是 Edge 的一部分**，单独由 winget 安装（`Microsoft.EdgeWebView2Runtime`）；
浏览器换成 Thorium（`Alex313031.Thorium`，Chromium 分支）。两者都在 `provision.winget` 里，
顺序上运行时先装。

## 预装 DeskBox（桌面整理）

[Tianyu199509/DeskBox](https://github.com/Tianyu199509/DeskBox) 是 WinUI 3 的桌面整理工具，
托盘常驻，把桌面文件收进格子。它走 winget（清单是 Inno，同时提供 user/machine 两种安装范围），
preset 里钉的是 `scope: machine`：

- **为什么是 machine**：user 范围装出来的程序只出现在跑首启的那个管理员账户里，其他账户连开始菜单
  都没有。它的数据与安装范围无关，始终在各账户自己的 `%LOCALAPPDATA%\DeskBox\data` 下。
- **安装参数不在 preset 里手写**：winget 对 machine 范围用的就是清单里的 `/ALLUSERS`
  （`Tianyu199509.DeskBox` 的 installer 段同时有 `/CURRENTUSER` 与 `/ALLUSERS` 两条）。
- **不额外预装运行时**：当前发布是 Native AOT 且自带运行时——安装器在 `DeskBoxBundledRuntime`
  分支下直接跳过 .NET 10 与 Windows App Runtime 2.7 的外部下载。这一点读的是安装器源码与 CHANGELOG，
  **没有在真机上验证过**；如果首启日志里出现 DeskBox 依赖下载或启动失败，把
  `Microsoft.WindowsAppRuntime.2` 加进 winget 列表即可（它安装的框架包名正是 DeskBox 检测的
  `Microsoft.WindowsAppRuntime.2`，版本 2.7.0）。

**配置到哪一步为止**：只装，不预置 `settings.json`。它的配置是**按用户**的文件
（`%LOCALAPPDATA%\DeskBox\data\settings.json`，自带 `SchemaVersion` 迁移），而且首次运行的
引导（onboarding）决定桌面文件怎么托管——预置这份文件等于把 schema 钉死、还跳过了决定布局的那一步。
它的默认值已经是"跟随系统"（主题、语言、强调色都是 `System`），自动启动默认开启并由程序在首次运行时
自己注册按用户起步的计划任务，所以镜像不需要替它做任何事。这与 PowerToys 不同：PowerToys 有官方 DSC
接口，DeskBox 没有命令行配置接口，手写它的 JSON 正是本仓库对 PowerToys 明确拒绝过的做法。

单项关闭：`toggles.disable: ['winget:Tianyu199509.DeskBox']`。

## 卸载 OneDrive

OneDrive 在零售版里**不是 appx**：`Get-AppxPackage *OneDrive*` 为空，真正的安装器是
`C:\Windows\System32\OneDriveSetup.exe`（89 MB），它在首次登录时按用户装到
`%LOCALAPPDATA%\Microsoft\OneDrive`。所以 appx 段删不掉它——原来的 `match: 'Microsoft.OneDrive*'`
永远 `no-match`，程序照装不误。现在分两层：

- 构建期：`registry` 段写 `Policies\Microsoft\Windows\OneDrive\DisableFileSyncNGSC=1`，同步引擎与
  "设置 OneDrive" 提示都不会启动。
- 首启：`provision/Remove-OneDrive.ps1` 依次做三件事——跑 `OneDriveSetup.exe /uninstall`
  （厂商卸载器，唯一会清 HKCR/HKLM 注册项的方式）、按路径杀掉从 OneDrive 目录里跑的所有进程
  （26.x 拆成 `OneDrive.exe`、`OneDrive.Sync.Service.exe`、`OneDriveWidgetHost.exe`，按名字匹配会漏）、
  再 `takeown` + `icacls` 后删掉残留目录与 System32/SysWOW64 下的安装器。

删安装器是关键一步：没有它，下次登录、Store 渠道更新或就地升级都会把 OneDrive 装回来。

删不掉的（2026.11.30.21 实测是 `FileSyncShell64.dll`，被资源管理器加载的同步外壳扩展占着）
写进 `PendingFileRenameOperations`，由 Session Manager 在下次开机时删掉。这个值是一串**成对的**
字符串：`\??\<路径>` 后面跟一个空串表示"删掉它"。写的时候必须按对拷贝已有条目——曾经用
`if ($existing)` 过滤，把别的组件排好的删除对里的空串丢掉，整个列表错位一格，开机时那对变成
"重命名"，残留原样留了下来。目录也可以这样删，但必须排在文件之后、由深到浅，最后才是根目录
（`-Recurse` 不会返回根，而根正是 `...\Microsoft\OneDrive` 本身，父目录 `Microsoft` 要留着）。

## 关闭 Microsoft Store

`appx` 段默认移除 `Microsoft.WindowsStore`（`id` 精确匹配 DisplayName），配合"软件安装统一走 winget"
的约定：镜像里没有 GUI 商店，装东西写进 `provision.winget` 或用 `winget install`。需要商店时把那一条
`enabled` 改 `false` 重建。

## 保留但给了开关的 appx

有几组包体积不小、却和保留的应用绑在一起，所以默认不动，只留 `enabled: false` 的开关（数值是 stock
`install.wim` 里 `Program Files/WindowsApps` 的实测体积）：

| 规则 | 体积 | 为什么默认保留 |
| --- | --- | --- |
| `Microsoft.*VideoExtension*` | 21.7 MB（VP9/HEVC/AVC/AV1/MPEG-2） | 只影响走 Media Foundation 的应用；Photos/媒体播放器要用 |
| `Microsoft.WebMediaExtensions*` | 4.9 MB | 包名里没有 `VideoExtension`，通配匹配不到，所以单列一条 |
| `Microsoft.WindowsAppRuntime.1.8*` | 100.1 MB | `Microsoft.Paint` 的 `AppxManifest.xml` 声明了这条依赖，删了 Paint 打不开 |
| `Microsoft.WindowsAppRuntime.2*` | 103.6 MB | 记事本与截图工具的 `AppxManifest.xml` 声明了这条依赖 |
| `Microsoft.HEIFImageExtension*` / `Microsoft.RawImageExtension*` | 14.1 / 3.2 MB | 打开 iPhone 照片与相机 RAW 要用 |
| `Microsoft.WindowsCamera*` | 22.6 MB | 摄像头能力已在 `ConsentStore` 层拒绝，但保留扫码/拍照的可能 |
| `Microsoft.ApplicationCompatibilityEnhancements*` | 2.8 MB | 只有 `DisableEngine=1` 时才没有宿主 |

## 关掉 Defender 与 WinRE，以及 TCP 调优

这些项在通用场景下是安全债或性能玄学，本项目**按"虚拟机里的图形化办公/软件测试镜像"这个定位**明确开启。
代价写在这里，回滚方式也写在这里——preset 里每一项改回去都是几行的事，但**已经装好的机器不会自动恢复**。

**Windows Update 是例外：首启期间开着，首启结束永久关闭。** 目标机要补的语言包（镜像里没有按需功能，见上）
和被 WU 重新注册的 appx 都要等首启期间 WU 交付完，所以 `wuauserv`/`UsoSvc`/`WaaSMedicSvc` 与 AU 策略
在镜像里是**启用**的：`toggles.groups.windows-update-on` 把 `wu-noauto`、`wu-auoptions`、
`wu-service-off`、`wu-uso-off`、`wu-waasmedic-off` 五条关掉。首启的最后一步
`provision/Disable-WindowsUpdate.ps1` 在线把服务（`wuauserv`、`UsoSvc`、`WaaSMedicSvc`，以及负责
传递优化的 `DoSvc`）、AU/UX 策略和 `WindowsUpdate` / `UpdateOrchestrator` / `WaaSMedic` /
`InstallService` 四类计划任务一起关掉并逐项回读，任何入口还能走通就以非零退出码结束，所以装好之后
机器不再收补丁。`NoAutoRebootWithLoggedOnUsers` 只在首启期间有意义，一并关掉。
要保留 WU（例如拿这台机器做补丁测试），把 `stock-like` 套餐里 `keep-windows-update` 的
`windowsUpdate:disableAtEnd` 去掉，或直接把 `provision.windowsUpdate.enabled` 改成 `false`。
`windows-update-on` 从 `toggles.profiles.vm-dev` 里删掉则是另一件事：那会在**构建期**就关掉 WU，
首启的语言包步骤会因为拿不到源而失败。

| 项 | 开启位置 | 得到的 | 失去的 | 回滚 |
| --- | --- | --- | --- | --- |
| WinRE 移除 | `provision.commands` 里的 `reagentc /disable`（首启执行） | 约 500 MB、更短的首次启动 | "重置此电脑"、自动修复、启动修复全部不可用 | 去掉那条 command 重建镜像。已装机器**无法**恢复，只能重装 |
| 保留存储关闭 | `provision.commands` 里的 `Disable-ReservedStorage.ps1`（首启执行，等到服务栈空闲才调 DISM） | 目标盘上约 7 GB 的保留空间还给用户 | 更新下载没有预留缓冲；不过首启结束后 WU 已永久关闭，这个缓冲本来也不再使用 | 去掉那条 command，或在线执行 `DISM /Online /Set-ReservedStorageState /State:Enabled` |
| Defender 关闭 | `registry` 段 8 条策略 + 9 个服务 `Start=4` + 删 `ProgramData\Microsoft\Windows Defender` | 实时扫描的 CPU/IO 开销归零，测试大型安装包快很多 | 没有实时防护、没有按访问扫描、没有云保护。**下载的测试样本可以直接执行** | 删掉那 18 条并重建；已装机器需要手工改回策略与服务并重启 |
| VBS/HVCI 关闭（`vm-dev-max` 才有） | `drisk-vbs-off` / `drisk-hvci-off` / `drisk-lsacfg-off`，由 `deekos-risky` 打开 | 去掉 HVCI/HVPT 的嵌套虚拟化开销（独立基准约 5%，重 CPU 负载最高 17%）；宿主同时开 VBS 时 VMware Workstation 的嵌套虚拟化退化问题一并消失 | 失去内存完整性、凭据保护与内核级代码完整性；物理机被物理接触时少一层防线。`hypervisorlaunchtype` 不动，WSL2/Hyper-V 不受影响 | 把三条 `enabled` 改回 `false` 重建，或在已装机器上改回 `EnableVirtualizationBasedSecurity=1` / HVCI `Enabled=1` / `LsaCfgFlags=2` 后重启 |

服务层用 `Start=4`（禁用）而不是 `Start=3`（手动），是因为离线改在服务**第一次启动之前**就生效，
此时 Defender 的防篡改保护还没有拦阻能力；在已运行的机器上做同样的事会被它改回去。

**Windows 防火墙（`Mpssvc`）保持开启**。Defender 与防火墙是两件事，关掉防火墙会让 RDP/SSH 暴露面不受控，
而防火墙对性能没有可测影响。`tests/07-hardening` 里有一条断言专门防止顺手关掉它。

TCP 调优只做三个方向，都在 `provision.network`，由 `provision/Configure-Network.ps1` 在首启执行：

| 项 | 机制 | 代价 |
| --- | --- | --- |
| `timestamps=disabled` | 每段省 12 字节头部 | 失去 RTTM 测量；本项目不依赖它 |
| `heuristics=disabled` | 微软服务器调优文档里的接收窗口选项 | 极少数高丢包链路可能略差 |
| 逐网卡 `TcpAckFrequency=1` / `TCPNoDelay=1` | 关 Nagle，RDP 输入与办公套件点击立即出包 | 包数变多、单包变小 |
| 逐网卡 `NetbiosOptions=2` | 关 NetBIOS over TCP/IP，不再有名称广播与旧式解析 | 依赖 NetBIOS 的共享发现失效；SMB 走 445 端口不受影响 |

Nagle 与 NetBIOS 都是**每接口**设置，而接口 GUID 只有在机器启动后才存在，所以它们写在首启脚本里
而不是镜像注册表里。脚本枚举 `Get-NetAdapter` 得到的适配器，逐个写 GUID 键，并在日志里回读实际值——
"设置了但没生效"因此是可发现的，而不是靠相信 exit code。

两条键路径不是同一个：TCP 栈用 `Services\Tcpip\Parameters\Interfaces\<GUID>`，而 NetBT 用
`Services\NetBT\Parameters\Interfaces\Tcpip_<GUID>`——`Tcpip_` 前缀漏掉就是写进一个没人读的键，
写入照样返回成功。全局的那半个故事（`EnableLMHOSTS=0`）没有接口维度，所以留在 preset 的
`registry` 段里构建期就生效。

`autotuninglevel=disabled` 仍然拒绝：关掉窗口自动调节在高延迟链路上通常更慢，与"改善 RDP 手感"的目标相反。
`tests/07-hardening` 断言 preset 里不存在这个键。

## 系统级优化的取舍
只落有明确机制支撑的项，都在 preset 的 `registry` 段里，每条都有注释：

| 项 | 机制 |
| --- | --- |
| `SvcHostSplitThresholdInKB=0` | 关掉 svchost 按内存阈值拆分（默认 3.5 GB），52 个自动服务宿主合并回 20 组；代价是失去服务间故障隔离与按服务归因 |
| `LongPathsEnabled=1` | 解除 260 字符路径限制，git/npm/pip 都受益 |
| `HiberbootEnabled=0` | 关快速启动，"关机"就是关机；VM 状态可复现 |
| `DODownloadMode=0` | 关传递优化 P2P，单机没有对等节点 |
| Compact OS（首启 `compact.exe /CompactOS:always`） | 系统二进制以压缩形式存放并直接运行，官方体量表 x64 约省 3.7 GB；WU 会按需替换单个文件以维持占用，`/CompactOS:never` 可退回 |
| `Spooler Start=4`（`vm-dev-max`） | 关打印后台处理：PrintNightmare 系列漏洞（CVE-2021-34527 等）全落在这一个服务上；代价是 **Microsoft Print to PDF 也失效** |
| `WMPNetworkSvc Start=4` | 关 Windows Media Player 的 UPnP 媒体库发布；播放器已随 appx 段移除，且 `SSDPSRV`/`upnphost` 也关着 |
| `EnableLMHOSTS=0`（NetBT） | 关老式 LMHOSTS 文件解析；逐接口的 NetBIOS 开关在首启，见上 |
| `EnableMulticast=0`（LLMNR） | 关掉 224.0.0.252 的链路本地多播查询；CISA CM0053、CIS Win11 18.6.4.4 与微软 ADMX_DnsClient 都要求关，去掉一条投毒/凭据中继入口 |
| `fAllowToGetHelp=0` | 关远程协助（msra）；与 RDP、Quick Assist 独立，不影响远程桌面 |
| `NetworkThrottlingIndex=0xFFFFFFFF` | 关 MMCSS 网络限流（多媒体播放时非多媒体流量被限到 10 包/毫秒）；只影响播放期间的吞吐 |
| `PowerThrottlingOff=1` | 关后台 CPU 降频，避免拖慢构建 |
| `AllowGameDVR=0` | 关游戏栏录制，避免 Win+G 误触 |
| `NtfsDisable8dot3NameCreation=1`（`vm-dev-max`） | 不再生成 8.3 短名，目录项更小、小文件创建与枚举更快；代价是只认短名的 16 位程序找不到路径 |
| `LetAppsRunInBackground=2`（`vm-dev-max`） | 策略层强制拒绝 UWP 后台激活；前台使用不受影响 |
| `LetAppsAccessSystemAIModels=2`（`vm-dev-max`） | 应用不能用系统的文字/图像生成模型（`AppPrivacy.admx`，2 = 强制拒绝）；代价是生成式编辑类应用直接报错 |
| `LetAppsGetDiagnosticInfo=2`（`vm-dev-max`） | 应用读不到其它应用的诊断信息（同一条 `AppPrivacy.admx`） |
| `DisableAIDataAnalysis=1` | 关闭 Recall 的截图索引与本地 AI 分析（`Policies\Microsoft\Windows\WindowsAI`） |
| `DisableClickToDo=1` | 关 Click to Do 的屏幕内容识别；与 Recall 是两套策略，只有这条能关掉热键入口 |
| `EnableWindowsBackup=0` | 关 Windows 备份（26H2 起默认自动开启并把配置同步到微软账号）；`Policies\Microsoft\Windows\SettingSync` 下的策略值 |
| `EnableSmartScreen=0`（`vm-dev-max`） | 关 SmartScreen 的应用与文件信誉拦截；代价是下载的安装包不再有阻断层，只在 `vm-dev-max` 打开 |
| `NoInstrumentation=1` | 关开始菜单的程序启动统计（ADMX "Turn off user tracking"），少一份每次启动都要写的使用记录 |
| `NoRecentDocsHistory=1` | 关最近打开文档历史（ADMX，class Both 写机器层即覆盖所有用户） |
| `DisallowAnimations=1` | 关窗口最小化/最大化动画（DWM.admx 的 User+Machine 两条策略），RDP 下少一轮重绘 |
| `DisableEngine=1`（`vm-dev-max`） | 关应用程序兼容引擎（shim 查询与 `AppCompatFlags` 层）；代价是依赖 shim 的老安装包可能行为异常 |
| `NoDriveTypeAutoRun=255` | 关所有驱动器类型的自动运行（ADMX 枚举 255 = 全关，181 只关 CD）；U 盘/ISO 不再执行 `autorun.inf`，也不再插入即扫描 |
| `AllowCrossDeviceClipboard=0` | 关云剪贴板的跨设备同步，Win+V 只留在本机 |
| `AllowWindowsInkWorkspace=0` | 关 Windows Ink 工作区入口（本机没有笔） |
| `NoLockScreenCamera=1` | 关锁屏相机入口；摄像头能力本身已在 `ConsentStore` 层拒绝 |
| `DisableWindowsSpotlightOnSettings=1` | 关设置应用里的"Windows 使用技巧"推荐位（ADMX 里是 User 类） |
| `EnableFirstLogonAnimation=0` | 关首次登录的"正在为你准备"动画，装完直接进桌面 |
| `ExcludeWUDriversInQualityUpdate=1`（`vm-dev-max`） | 质量更新不再夹带驱动；虚拟机的驱动来自宿主，代价是真机缺驱动时要自己装 |
| `Sense Start=4` | Defender for Endpoint 的接入服务；Defender 平台整体关闭后它没有数据源 |
| `NoLockScreenSlideshow=1` | 锁屏幻灯片不再读图片目录（锁屏本身已跳过） |
| `DisableAutomaticRestartSignOn=1` | 补丁重启后停在登录界面，不再用上次凭据自动登录 |
| `DisableWindowsSpotlightOnActionCenter=1` | 操作中心的"Windows 使用技巧"推荐位（ADMX 里是 User 类） |
| `AllowRecallEnablement=0` | 阻止 Recall 被打开（与 `DisableAIDataAnalysis` 分开：那条停分析，这条停快照采集） |
| `AllowOnlineTips=0` | 关设置应用里的联机帮助入口 |
| `AllowMessageSync=0` | 关短信的跨设备同步 |
| `DisableThumbsDBOnNetworkFolders=1` | 网络共享目录不再生成 `thumbs.db`（ADMX 里是 User 类） |
| `DisableSettingSync=2` | 关设置同步本身（`SettingSync.admx` 里这条策略的 enabledValue 就是 2，不是 1）；本机没有跨设备账号 |
| `DisableWindowsSpotlightWindowsWelcomeExperience=1` | 关更新后的"Windows 欢迎体验"（ADML 原文：会拉起一个介绍新功能的窗口，通常会打开 Edge）；ADMX 里是 User 类 |
| `DisableGetStarted=1` / `DisableCopilotPinScreen=1` | 关"入门"应用推广位与锁屏 Copilot 图钉（都在 `CloudContent.admx`，Machine 类） |
| `DisableFileExplorerPrelaunch=1` | 登录时不再预建资源管理器窗口（`Explorer.admx`，22H2 起）；代价是首次打开"此电脑"略慢 |
| `DisableGraphRecentItems=1` | 资源管理器主页不再向云端请求文件元数据（Recent/Shared/Favorites 那批）；同一条 `Explorer.admx` |
| `NoSystraySystemPromotion=1` | 新通知图标不再自动"上提"到任务栏（`Taskbar.admx`，User 类）；手工显示/隐藏仍可用 |
| `NoBalloonFeatureAdvertisements=1` | 不弹"有个新功能"的推广气泡（`Taskbar.admx`，User 类）；应用自己的通知不受影响 |
| `PreventDeviceMetadataFromNetwork=1` | 设备元数据不再联网下载（`DeviceSetup.admx`，Machine 类）；挡的是随元数据下发的配套应用，不是驱动；代价是设备管理器可能只显示通用图标 |
| `HideRecommendedPersonalizedSites=1` | 开始菜单"推荐"区只去掉按 Edge 浏览记录推的站点（`StartMenu.admx`，class=Both，22H2 起）；最近打开的文件/应用不动 |
| `NoPinningStoreToTaskbar=1` | 不允许把 Store 应用钉到任务栏，OOBE/更新也钉不回来（`Taskbar.admx`，User 类）；Store 已随 appx 段移除 |
| `EnableOrganizationalMessages=0` | 关管理端组织消息通道（`CloudContent.admx`，User 类，Win11 NOSERVER）；本机不纳管 Intune，这条只减一条内容入口 |
| `FDResPub`/`fdPHost`/`NcdAutoSetup Start=4`（`vm-dev-max`） | 网络发现剩下的两环与 WSD 设备自动安装。`SSDPSRV`/`upnphost` 已关，这三条只把本机从"网络"里摘掉、不再自动装网络打印机 |
| IoT 清单里 25 个 "OK to disable" 服务（默认组） | ICS/ALG、设备配对、便携设备枚举、生物识别、相机帧服务器、WPS、DirectAccess 状态、拓扑图、iSCSI、qWAVE、NetBIOS 名称解析、旧版备份引擎、蜂窝校时、企业应用管理、ActiveX 安装器、组策略软件分发、BranchCache、静态图像事件、存储空间管理、EAS 加密宿主、空间感知模拟、FD 资源发布、FD 提供程序宿主、网络设备自动安装——这些都是触发启动，关掉省的是每次设备事件的一次拉起；同表标 "Don't disable" 的一律不碰，`tests/07` 有负向断言 |
| 同表另外 10 个 "OK to disable" 服务（`vm-dev-max`） | NFC/SE 支付、动态锁聚合、eSIM 配置、传感器方向、脱机文件、RPC 定位器、IPv4/IPv6 转换、Wi-Fi Direct 连接管理、AppX 部署、Store 安装服务。代价是使用者看得见的（`AppXSVC` 一关，winget 装 MSIX 与 `Add-AppxPackage` 就失败），所以只进 balanced 组 |
| 休眠 / 遥测 / 消费级推荐 | 见上面 `registry` 段 |
| `TaskbarDa/TaskbarMn/ShowCopilotButton=0` | 关小组件、聊天、Copilot 按钮——不用的入口不占任务栏 |
| `LaunchTo=1` | 资源管理器开"此电脑"而不是"主页/推荐" |
| `ShowSyncProviderNotifications=0` | 关 OneDrive 广告式提示 |
| `MouseSpeed/MouseThreshold*=0` | 关指针精度增强，RDP 下手感明显更好 |
| 搜索策略 `DisableWebSearch=1` | 本地搜索结果不再混入必应网页结果 |
| 搜索亮点策略 `EnableDynamicContentInWSB=0` | 搜索框和搜索主页不再显示节日图/推荐内容 |
| `DisableSearchBoxSuggestions=1` | 资源管理器搜索框不显示历史推荐、也不记录输入 |
| `BingSearchEnabled=0` / `IsDynamicSearchBoxEnabled=0` | 入口层再关一次必应结果与"显示搜索亮点"开关 |
| `AllowSearchToUseLocation=0` | 搜索与服务不再把位置带进查询（`Search.admx`，Machine 类）；与 ConsentStore 的 `location=Deny` 是两层 |
| `PreventRemoteQueries=1` | 别的机器不能远程查询本机索引（`Search.admx`，Machine 类）；单机 VM 没有共享索引的用法 |
| `Start_IrisRecommendations=0` | 开始菜单"推荐"区不再显示技巧/新应用/推广 |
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
| 删 `Windows\Help`、`Windows\Speech` | 这两处的实体文件都在 `WinSxS` 里有硬链接投影（`Windows/Help/mui/0409/*.chm` → `WinSxS/amd64_microsoft-windows-m..ents-mdac.resources_*`，`credits.txt` → `WinSxS/amd64_microsoft-windows-help-credits.resources_*`，`Speech/Engines/SR/en-US/l1033.ngr` → `WinSxS/amd64_microsoft-windows-speechrecognizer-en-us_*`），删投影副本省不到 WIM 字节，只会让 `DISM /RestoreHealth` 的组件来源缺文件 |
| 删 `Program Files\Windows Defender*` | 逐文件比对过：`Program Files/Windows Defender` 300.4 MB / 183 文件与 `Program Files/Windows Defender Advanced Threat Protection` 253.6 MB / 127 文件，**每一条**都能在 `WinSxS` 里找到同大小同名的副本，删掉省不到 WIM 字节。所以 `keep-defender` 只删 `ProgramData\Microsoft\Windows Defender`（211.8 MB，那里是平台更新留下的定义库，不是投影） |
| `DisablePagingExecutive` / `LargeSystemCache` | 客户端桌面系统上无收益或有副作用 |
| `SystemResponsiveness=0`（MMCSS） | 微软 MMCSS 文档写明小于 10 的值被夹回 20，也就是默认值——写 0 与不写完全等价，注册表编辑器照样显示 0，所以这个"优化"看起来生效了 |
| `Win32PrioritySeparation=0x26`（38） | 客户端默认值 `2` 已经是"短、可变、前台 3:1"，`0x26` 只是把同一策略显式写出来；Windows Internals 的 0x26 与默认 2 对应同一组 quantum 表 |
| MMCSS `Tasks\Games` 的 `GPU Priority` | 微软自己的参考页写着这个值 "not yet used"，且 MMCSS 只调度 CPU 线程，不调度 GPU |
| 整条关掉自动维护（`\Microsoft\Windows\Maintenance\*`） | 自动维护窗口同时承担 WU 补丁安装、磁盘碎片整理/TRIM、Defender 特征更新等编排队列；整条关掉会让补丁安装与维护任务失去调度者。本仓库只摘掉 `WinSAT`（体验评分重算）这一条 |
| `bcdedit /timeout 0` | 单系统机器本来就直接引导，超时值不参与启动耗时；在双系统或需要进恢复环境时反而是坑 |
| 按"服务清单"整组关掉 `DsmSvc`/`AppReadiness`/`DoSvc`/`Wcmsvc`/`WinRM`/`SENS`/`BFE` | 微软同一份 IoT 服务清单对这几个标的是 "Don't disable"：驱动自动安装、首次登录的应用准备、传递优化、网络选择、远程管理、事件订阅、防火墙策略各自依赖它们。本仓库只从 "OK to disable" 那一栏取 |

Defender 的关闭属于上面「按定位明确开启」的那一类，不在这里——
但它的代价和回滚方式在上面那张表里，不是悄悄消失的默认值。Windows Update 反过来：默认开着，
因为补丁和首启的语言包都依赖它。

## 隐私权限：按能力关总闸（`ConsentStore`）

不是按应用授权，而是按**能力**：写 `CapabilityAccessManager\ConsentStore\<能力>\Value = Deny`，
之后任何应用读摄像头、麦克风、位置、联系人、聊天记录、邮件、日程、拨号、无线电改开关，拿到的都是
`Deny`。九个能力各两条规则：`hive: software`（机器默认）与 `hive: user`（`NTUSER.DAT` 新用户模板）。

两层都要写的理由是 OOBE：用户层已有值时以用户层为准，而 OOBE 会给部分能力写出 `Allow`。`04` 本来
就会把 `user` hive 的规则在首启再写一遍到活的 HKCU（主题那批就是靠这个纠正 Windows 首次登录的
覆盖），所以这里直接复用了同一条机制，没有新增代码路径。

规则默认关闭，由 `toggles.groups.privacy-deny` 的一条通配选择器 `registry:*\ConsentStore\*` 打开，
`vm-dev` 与 `vm-dev-max` 都包含它。要单独放开某一项，用 `report/toggles.json` 里那条完整的
`registry:` 选择器放进 `toggles.disable` 即可。

代价是明确的：需要摄像头的视频会议、需要麦克风的语音输入在这台机器上不工作，除非把对应能力改回
`Allow`。这与"关掉 Defender"是同一类取舍——按"图形化办公/软件测试镜像"这个定位做的决定，而不是
默认值。

**没有做的**：剪贴板历史、诊断数据查看器、通知监听（`userNotificationListener`）、账户信息
（`userAccountInformation`）这几项没有一并拒绝。它们的机制同样成立，但拒绝后影响的是开始菜单、
系统设置本身的提示行为，属于"看不到收益、只看到变化"的那一类。

