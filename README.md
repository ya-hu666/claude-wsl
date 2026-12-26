<img src="panel/logo.svg" alt="Claude-WSL logo" width="96">

# Claude-WSL

在 Windows 上用独立的 WSL 2 发行版运行 Claude Code、Claude Desktop 和 Firefox。你指定一个固定的公网 IPv4，Claude-WSL 持续核对实际出口。检测到地址不符时，立即切断工作环境的网络。

**[下载 Windows x64 压缩包](https://github.com/Claude-WSL2/claude-wsl/archive/refs/heads/main.zip)** · [安装](#安装) · [让 AI 协助安装](#让-ai-协助安装) · [日常使用](#日常使用) · [出错时](#出错时) · [更新](#更新) · [卸载](#卸载) · [网络限制](#网络隔离与限制)

> [!IMPORTANT]
> Claude-WSL 运行时，共享网络的其他 WSL 2 发行版和 Docker Desktop 也会失去直连能力。需要恢复时，先保存 Claude-WSL 里的工作，再点“状态” → “全部停止”。关闭面板不会停止已启动的环境。

## 安装

准备一台 **x64 Windows 10 或 11** 电脑和一个**固定出口**。WSL 2 需要使用 NAT 模式，不支持 ARM 或镜像网络。如果只用 Claude Code，安装时可取消勾选“图形界面”。

| 你已有的线路 | 在“代理设置”里怎么填 |
| --- | --- |
| 可直接连接的 SOCKS5 或 HTTP 固定 IP 代理 | 订阅留空。选“我单独买了固定 IP 代理”，用“快速填写”粘贴供应商信息，核对类型和端口 |
| 需要先经过其他节点才能连上固定 IP 代理 | 先粘贴链接并点“读取订阅”，或展开“没有订阅？手动填写节点”，再填写单独购买的固定 IP 代理 |
| 订阅里的节点或策略组本身提供固定出口 | 读取订阅后选“订阅里的节点或策略组就是固定 IP”，再选对应节点或组。组内所有线路必须共用同一个出口 IPv4 |

1. **打开面板。** 将压缩包解压到长期保留的文件夹，双击 `Claude-WSL.cmd`。缺少 WSL 时点“自动安装 WSL”，按提示重启电脑后重新打开面板。若需“改为 NAT 模式”，先保存所有 WSL 和 Docker 任务，这一步会关闭所有 WSL 实例。
2. **选择线路。** 点“开始设置”，根据上表填写“代理设置”。如果在 Clash Verge 里自建了策略组，点“从 Clash Verge 导入”。
3. **确认最终出口 IP。** 填写目标网站应当看到的公网 IPv4。代理服务器的连接地址和出口地址可能不同，请向供应商核实。
4. **选择安装内容。** 点“下一步：选择安装内容”。默认包含 Claude Code 和图形应用，需要完整桌面时再勾选“Xfce 桌面”。点“开始安装”，按提示确认管理员权限。安装完成前请保持面板打开。
5. **验证安装。** 等待应用安装完成，在“状态”页确认显示 **固定 IP 已生效**，再点“启动 Claude Code”。首次使用按提示登录，能进入交互界面即可开始工作。

<details>
<summary>首次启动与安装下载会使用哪些网络？</summary>

控制面板使用 WebView2。缺少 Node.js 或 WebView2 时，启动器会尝试自动下载。WebView2 无法安装时，面板会尝试在浏览器里打开。

下载 Ubuntu 等安装文件时，程序会尝试可用的代理（包括系统代理、环境变量指定的代理或面板中的节点），失败后可能直连。下载中断后支持续传。读取订阅前需要先下载 mihomo，这一步还不能使用订阅里的节点。如果无法直连 GitHub，可在启动前打开 Clash Verge 的系统代理。

装好 Linux 环境后，程序会核验固定出口，再安装 Claude 等应用。[运行时的网络规则](#网络隔离与限制)也适用于这些应用。

</details>

## 让 AI 协助安装

把下面这段话发给能操作本机 Windows 的 AI 助手。订阅链接、代理密码和登录信息只在本机界面填写。

```text
请帮我在 Windows 上安装 Claude-WSL（https://github.com/Claude-WSL2/claude-wsl）。
优先使用已有的程序目录。找不到时，下载仓库的 main 分支压缩包并解压到长期保留的目录。
在程序目录用 PowerShell 运行 .\Claude-WSL.cmd check，区分“缺少”和“待办”。
如果发现已有安装或未完成的安装，请先报告状态并保留现有文件。
说明对其他 WSL 和 Docker 的影响，再用 .\Claude-WSL.cmd panel 打开控制面板。
由我填写代理和出口、选择组件、确认提权并登录。不要读取或展示 runtime/proxy 下的凭据。
未经我确认，不要改系统代理或 WSL 网络模式、关闭全部 WSL、重装或卸载。
等我完成安装后，用 .\Claude-WSL.cmd status 核验网络，回复时隐藏 IP。
只有显示“网络正常”才算通过，不能只看退出码。
请让我确认 Claude Code 能进入交互界面。分别报告网络和应用状态，未验证时说明原因。
```

- `check` 只检查环境。首次安装时，mihomo、防火墙规则、发行版和代理配置显示“待办”属于正常情况。缺少 Node.js 时可先打开面板，让启动器尝试下载。
- `panel` 和 `setup` 都只打开控制面板。命令返回后，仍需在面板完成安装。
- `status` 显示“网络正常”才表示出口核验通过。“未运行”也可能返回退出码 0。应用能否启动需要另行确认。

## 日常使用

在“状态”页启动应用和管理项目。习惯用 PowerShell 的用户可以直接查看[命令行](#命令行)。

| 想做什么 | 操作 |
| --- | --- |
| 在 Claude Code 里处理 Windows 项目 | 点“导入项目”，选择项目文件夹。导入的是 Linux 副本，修改不会自动写回 Windows |
| 把项目带回 Windows | 点“导出项目”，将 ZIP 保存到 Windows 的“下载”文件夹 |
| 把截图或文件交给 Claude Code | 点“粘贴截图或文件”，再到 Claude Code 中粘贴 Linux 路径。也可用[文件粘贴快捷键](#双向复制文件) |
| 使用完整桌面 | 安装 [Xfce 桌面组件](#组件)后点“Xfce 桌面”。参见[桌面与输入](#桌面与输入) |
| 暂时断开网络 | 点“立即断网”。手动断网后不会自动恢复，点“恢复网络”或启动应用会重新核验出口 |
| 结束本次使用 | 保存工作后点“全部停止”。这会关闭 Claude-WSL 内的所有程序，包括 tmux 任务 |

## 出错时

| 现象 | 下一步 |
| --- | --- |
| 安装中断或误关面板 | 重新打开面板，核对设置后点“继续安装”。无需先删除环境 |
| Linux 已装好，固定 IP 核验失败 | 检查线路和“最终出口 IP”，确认后点“保存并应用”。不要把陌生的检测地址直接填成预期出口 |
| 固定 IP 已生效，应用没有装完 | 在“安装内容”页点“重新安装应用” |
| 休眠唤醒后显示“正在重新核验” | 等待自动复核。持续失败时查看“状态”页的断网原因，再点“恢复网络” |
| Xfce 窗口找不到或意外退出 | 先[找回 Xfce 窗口](#找回-xfce-窗口)，确认重启前保存工作 |

仍未解决时，点“维护” → “**生成诊断报告**”。面板打不开时，在程序文件夹里打开 PowerShell，运行 `.\Claude-WSL.cmd diagnose`。即使安装中断、WSL 无法启动或没有管理员权限，也可以收集诊断信息。

报告包含安装进度、网络、代理、出口守卫状态和近期错误，保存在 Windows 的“下载”文件夹，完成后自动打开。程序会过滤密码、订阅链接、节点、公网 IP、用户名和 Wi-Fi 名。报告不会自动上传，分享前请再检查一遍。

## 更新

1. **更新程序。** 面板打开时会自动检查版本，也可以点“检查更新”。点“更新程序”后，面板会替换 Windows 程序文件并刷新，保留代理设置和正在运行的 Claude。用 Git 克隆的用户请在仓库里运行 `git pull`，再双击 `Claude-WSL.cmd`。
2. **更新 Linux 环境。** 面板提示时再执行。这会关闭 Claude-WSL 里的程序，请先保存工作。需要添加组件时，在“安装内容”中勾选后点“更新”。
3. **更新应用和系统补丁。** 在“维护”页更新 Ubuntu 安全补丁、Node.js、Firefox 和 Claude Desktop，在“查看详细记录”中对比版本。Claude Code 会自行更新。

如果程序提示新版文件不兼容，当前文件会保留。请记下目标版本和文件名，等待兼容版本发布后再试，无需重装 WSL。

<details>
<summary>旧版没有更新按钮，或已解压到新目录</summary>

下载新版压缩包并解压覆盖原文件夹，双击 `Claude-WSL.cmd` 后点“更新”。如果解压到了新文件夹，请在新版面板点“沿用旧版设置”，确认可用后再点“卸载旧版”。从浏览器版更新后，新窗口会自动打开，可以关闭原网页。

</details>

## 重装与备份

安装中断请先试“继续安装”。确实需要清空环境时，在“维护”页点“删除并重新安装”。重装会执行 `wsl --shutdown`，请先保存所有 WSL 和 Docker Desktop 任务。

> [!WARNING]
> 自动备份只包含 `/home/claude` 下的 `projects`、`ClipboardFiles`、`.claude`、`.claude.json`、`.gitconfig` 和 `.ssh`。下载目录、桌面、数据库和其他未备份的数据会永久丢失，请先另存。

个人备份保存在 `%LOCALAPPDATA%\Claude-WSL-Backup`，重装后会自动恢复。备份可能包含登录信息和 SSH 私钥，请妥善保管，确认恢复成功后再按需删除。

## 卸载

如果部署过远程 SSH，请先按[主机说明](work/rebuild/host/README.md)在管理员 PowerShell 中运行 `Manage-Remote.ps1 -Action Uninstall`。

| 在“维护”页选择 | 会删除什么 | 会保留什么 |
| --- | --- | --- |
| 卸载旧版 | 旧目录中清单内的程序文件移到回收站，已识别的代理设置永久删除 | 新版、共用的 Linux 环境及旧目录中清单外的文件 |
| 卸载旧版并勾选“完整删除：连 Linux 环境一起删除” | 同时删除新旧版本共用的 Linux 环境 | 新版程序及其代理设置。要继续使用需重新安装 Linux 环境 |
| 卸载 | Linux 环境、代理设置、防火墙规则和桌面快捷方式 | 个人备份。关闭窗口后可自行删除程序文件夹 |

找不到旧版时，可以手动填写旧文件夹的位置。涉及删除 Linux 环境的选项默认先[备份个人文件](#重装与备份)，请先核对备份范围。

## 组件

默认勾选基础环境和图形界面。选择 Xfce 桌面会同时安装图形界面。以后也可以[添加组件](#更新)，主目录里改过的配置会保留。

| 组件 | 内容 |
| --- | --- |
| `core` | 隔离网络、出口守卫、终端和 Claude Code。始终安装 |
| `gui` | Claude Desktop、Firefox、文件管理器、中文输入法 |
| `desktop` | 独立的 Xfce 桌面，可经 RDP 在本机或 Tailscale 远程使用 |
| `ssh` | 隔离环境内的 SSH 服务，供 Windows 上的 Cursor 或 T3 Code 接入 |
| `devtools` | C/C++ 编译器、make 和 pip。部分 npm、Python 包安装时需要 |
| `apps` | Cursor、Codex、ChatGPT、Devin、Chrome 的隔离启动器，应用本身需另装 |
| `android` | 把安卓模拟器或设备接入同一出口 |
| `devdata` | MySQL、Redis、MinIO 的启动脚本。程序文件只在离线发布包中 |

## 桌面与输入

### Claude Desktop 免密启动

更新 Linux 环境并完全退出旧版 Claude Desktop 后，从控制面板或 Xfce 打开 Claude 默认不再弹出 **Unlock Keyring**。无需保存密钥环密码。已有的 GNOME 密钥环和其他应用的设置保持不变。首次切换可能需要重新登录 Claude 账号。

Claude Desktop 使用 Electron 的 `--password-store=basic`，本机保存的登录凭据不再受系统密钥环保护。请妥善保管 Linux 用户目录和个人备份，避免在共享账户中使用。

### Xfce 桌面和图标

在控制面板点“**Xfce 桌面**”后按需打开应用。要查看下载目录，点“文件与下载”。

新窗口按控制面板所在屏幕的可用区域计算大小，默认最大为 1440×900。位置由 WSLg 决定，避免 Windows 强制居中导致鼠标点击错位。已有窗口会保留原布局。如果拔掉显示器后窗口只剩一条边，再点一次“Xfce 桌面”可尝试最大化找回窗口。

控制面板会检查 Windows 桥接、运行中 Linux 的桌面文件和当前会话。提示文件不一致时，请确认使用的是预期的程序目录，保存工作后再更新 Linux 环境。若只是旧会话，先保存并重新打开桌面。发行版停止时不会为这项检查启动它。

首次安装桌面组件时提供“文件与下载”“终端与 Code”、Firefox 和 Claude 四个快捷方式。删除后，重开桌面或更新 Linux 环境都不会自动补回。用 Xfce 应用菜单或应用查找器打开“**恢复默认桌面图标**”，勾选缺失项或点“全选”，再点“恢复所选”。已有文件和自定义快捷方式会保留。

### 找回 Xfce 窗口

再次点“Xfce 桌面”会尝试恢复已有窗口。启动期间请稍候。如果窗口一直没有出现，再点一次，启动器会在找不到可用窗口时询问是否重启当前 Xfce 会话。默认保留会话。确认重启会关闭桌面内的应用，未保存的工作可能丢失。其他 WSL 发行版不受影响。

如果桌面意外退出，可在 Windows 的 `outputs/trial-desktop-launch-*.log` 和 Linux 的 `/run/claude-workspace/input-method/trial-desktop/desktop.log` 中查找 `Xephyr exited unexpectedly`。其中 `before ready` 表示启动时失败，`after ready` 表示桌面就绪后中断。该行会记录 Xephyr 的退出码或终止信号。`Run exit code` 是启动器的退出码。

### Xfce 中英文输入

如果中文在高分屏上偏小，打开 Xfce 应用查找器，运行 `xfce4-appearance-settings`，在字体设置中调整 DPI。可尝试 96、120 或 144。切换显示器时程序会保留你的字体和面板设置。

在桌面内点一下输入框，按 **Ctrl + 空格** 在英文和中文拼音之间切换。试着输入 `nihao`，按空格选中“你好”。如果 Windows 拦截了快捷键，可试 **Ctrl + Shift + 空格**。默认按输入框分别记忆状态。

从桌面图标、应用菜单或终端打开文件和链接时，窗口会沿用当前桌面的输入环境。如果提示 Claude 或 Firefox 已在桌面外运行，请保存工作，完全退出控制面板单独打开的 Linux 版应用，再点“重试”。点“取消”可保留原窗口。

### Xfce 剪贴板

Windows 与 Xfce 可以双向复制文字和图片。单次复制失败时可重新复制。如果只有剪贴板连接中断，桌面会保留，程序会自动尝试重连。重连后从**下一次复制**开始同步，断线期间的内容需要重新复制。若提示同步已暂停，请保存工作后关闭并重开 Xfce。

自动重连需要 Windows 程序和 Linux 环境都更新到支持此功能的版本。请先保存工作再更新 Linux 环境，更新会关闭当前桌面。

直接在支持图片的应用中粘贴截图可得到图片。用控制面板的“粘贴截图或文件”会把文件保存到 `~/Downloads/Imports` 并尝试复制 Linux 路径。如果剪贴板被占用，导入窗口中仍会显示已保存的路径。

## 双向复制文件

文件粘贴功能仍在试用。先更新 Windows 程序和 Linux 环境，再重新打开 Xfce 或独立窗口。建议先用 **Ctrl+C** 复制。**从 Windows 剪切到 Linux 可能移走原件**，从 Xfce 粘贴到 Windows 则始终复制。

### 从 Xfce 复制文件到 Windows（试用）

在桌面或桌面内的 Thunar 文件管理器中选中文件、文件夹或两者的组合，按 **Ctrl+C**。切到 Windows 资源管理器，打开目标文件夹，按 **Ctrl+V**。

- 剪贴板只保存文件路径。粘贴时，资源管理器通过 WSL 共享路径读取内容。完成前请保持 Claude-WSL 运行，不要改名、移动或删除原件。
- **粘贴到 Windows 时只复制**，即使在 Xfce 按了 Ctrl+X 也会保留 Linux 原件。在 Xfce 内粘贴仍按原来的复制或剪切操作执行。
- 每次最多选 4096 项，须位于 Linux 主目录（/home/claude）内。请避开符号链接、网络位置和 Windows 不支持的文件名。若所选项目无法同步，Windows 剪贴板可能仍是上一次的内容。文件夹内的同名冲突、长路径或读取失败由资源管理器提示。
- 启动前在 Windows 设置 `CLAUDE_NO_FILE_PASTE=1` 可停用双向文件粘贴，文字和图片仍可同步。

### 从 Windows 粘贴文件到 Linux（试用）

在资源管理器选中本地文件、文件夹或两者的组合，按 **Ctrl+C**，切到目标位置再粘贴。只复制到剪贴板不会传输文件。

| 目标 | 快捷键 | 结果 |
| --- | --- | --- |
| Xfce 桌面空白处 | Ctrl+V | 放到 `~/Desktop` |
| Thunar 文件管理器 | Ctrl+V | 放到当前标签页的实际目录。会短暂选中地址栏，改变 Linux 的鼠标中键选区。仅支持主目录内可验证的本地目录 |
| 项目启动的 Bash、Claude Code 交互提示符 | Ctrl+Shift+V，独立终端也可用 Ctrl+V | 在光标处插入 Linux 路径，不发送回车 |
| 支持粘贴文件列表的图形应用 | Ctrl+V | 提供 Linux 文件列表。是否添加附件、接受文件夹或完成上传，请在应用内核对 |

备用键为 **Ctrl+Alt+V**。快捷键只在检测到文件列表并匹配前台窗口时尝试注册，若与系统或应用冲突可能无效。传输期间请保持焦点，较大任务可单击托盘图标取消。取消或失败时可能已有部分文件保存，重试前请检查目标目录。同名文件会保留两份，如 `报告 (2).pdf`。

- 终端和附件的复制文件存放在 `~/Downloads/Imports/<批次>/`，清理导入记录会删除这些文件。剪切到这两类位置会保存到 `~/ClipboardFiles/<批次>/`，纳入个人文件备份。桌面及自行选择的目录按原备份范围处理，重装前请另存未备份的文件。
- **Ctrl+X 会移动文件**。如需始终保留 Windows 原件，请用 Ctrl+C，或在启动前设置 `CLAUDE_FILE_PASTE_MOVE=0`。整批落盘、读回校验、交付和来源复查通过后，由资源管理器处理原件。应用请求文件列表不代表上传成功。结果不明时核对两端，程序不会重放删除。
- 不支持网络路径、链接、未下载的占位文件。加密文件和带附加数据流的文件请使用复制。输入状态、窗口标题或会话无法确认时，请使用面板“粘贴截图或文件”或 `Claude-WSL.cmd paste`。旧导入命令保持原有行为。
- 交互终端使用独立的 tmux 会话，标题和滚动行为可能变化。带参数的命令、第三方终端、自定义提示符或无法识别的输入界面可能无法使用快捷键。启动前在 Windows 设置 `CLAUDE_NO_FILE_PASTE=1` 可停用新增监听和独立终端包装。

<details>
<summary>文件粘贴的实机验证范围</summary>

在 Windows 11 26300、WSL 3.0.5 上用临时样本验证过资源管理器到 Xephyr 桌面、独立 Thunar 4.18.8、Firefox 162 本地页面和 Windows Terminal 中 Bash 提示符的移动。已在私有 tmux 3.4 会话验证 Bash 和 Claude Code 2.1.352 的输入，在已登录的 Claude Desktop 输入区确认了测试附件，在本机 mstsc 会话确认了 Thunar 当前目录的文件移动。以上检查不覆盖第三方应用上传或自定义快捷键。

</details>

## 命令行

在程序文件夹打开 PowerShell，运行 `.\Claude-WSL.cmd help` 查看全部命令。

| 想做的事 | 命令 |
| --- | --- |
| 启动 Claude Code、Claude Desktop 或 Xfce | `.\Claude-WSL code`、`.\Claude-WSL desktop`、`.\Claude-WSL trial` |
| 在某个项目里启动，或继续上次的对话 | `.\Claude-WSL code my-app`、`.\Claude-WSL code my-app --continue` |
| 把 Windows 上的项目放进 `projects` | `.\Claude-WSL import-project`。跳过 `node_modules` 等可重新生成的目录 |
| 把截图或复制的文件交给 Claude Code | `.\Claude-WSL paste`，再到 Claude Code 里粘贴路径 |
| 把项目导出成 ZIP | `.\Claude-WSL export my-app`，保存在 Windows 的“下载”文件夹 |
| 在 Windows 浏览器打开开发服务 | `.\Claude-WSL forward 5173`，再打开 `http://localhost:5173` |
| 断网时接回 tmux 里的任务 | `.\Claude-WSL offline` |
| 查看断网原因 | `.\Claude-WSL status`。Claude Code 的状态栏也会显示 |
| 在隔离环境的 root 终端安装软件包 | `.\Claude-WSL maintenance`，再运行 `apt-get install maven` |
| 清理以前导入的文件 | `.\Claude-WSL clean-imports` |

**导入 Git 工作树**时，如果项目根目录的 `.git` 文件指向外部仓库，导入只保留工作区文件，会跳过这个指针并提示。需要分支和历史时，先导入主仓库，再在 WSL 内用 `git worktree add` 创建工作树。未提交的改动需要另行复制。

`clean-imports` 只清理已经完成的导入批次。导出时如果无法读取项目中的目录，`export` 会报告路径并取消生成 ZIP。

要让任务在关掉窗口后继续，运行 `.\Claude-WSL shell`，用 `tmux new -s my-app` 开一个会话，在里面运行 `claude`。关掉窗口后，再打开 `shell` 运行 `tmux attach -t my-app` 就能接回来。“全部停止”和重启电脑仍会结束任务。

网络核验不通过时 `shell` 打不开。运行 `.\Claude-WSL offline`，同样可以用 `tmux attach` 接回、保存或停止已有的任务。它不会恢复网络。

## 网络隔离与限制

```text
Claude Code / Claude Desktop / Firefox → 出口守卫 → 可选的中转节点 → 固定出口 → 网站
```

工作环境里的应用看不到 Windows 磁盘，所在网络空间只有回环网卡。联网使用代理 `http://127.0.0.1:3128`。git、SSH、npm、Maven、Gradle 和 Node 的 `fetch` 已经设置好，不认代理的程序会提示“Network is unreachable”。开发服务在外面打不开也是隔离的结果，请用[命令行](#命令行)中的 `forward`。

出口守卫每 5 秒从两个站点核对出口 IP，其中一个没响应时由第三个站点顶上。地址不符立即断网，凑不齐两个正确答复时先重试，距上次核验超过 12 秒仍不行就断网。电脑休眠或网络短暂中断后，连续三次核对正确会自动恢复。守卫本身停止后，内核也会在 12 秒内自动断网。

- 所有 WSL 2 发行版共用一个网络。Claude-WSL 运行时，其他发行版（包括 Docker Desktop 的）也不能直接联网。在界面点“全部停止”后恢复。如果此前用 `wsl --terminate` 等方式结束了发行版，请先保存所有 WSL 和 Docker 任务，再运行 `wsl --shutdown` 恢复。
- 发行版名 `Claude-WSL`、Linux 账户 `claude`（UID 1000）和端口 17897 是固定的。
- 单独购买的固定 IP 代理和手动填写的节点须用 IPv4 地址。订阅里的节点可以用域名。
- 订阅节点的域名由 Windows 直接向公共 DNS 查询，其他域名都在固定出口之后解析。
- 订阅每天更新一次，从 Clash Verge 导入的配置也会每天重新读取。更新失败时继续使用原来的节点。用“选择配置文件”导入的不会自动更新。
- 策略组保留原来的成员顺序和节点间的链式关系（`dialer-proxy`）。组里的“直连”会去掉，避免露出真实 IP。手动选择类（select）的组固定使用第一个成员。
- 策略组可通过 `use` 引用订阅中内嵌的节点提供器（`type: inline`）。这些前置节点不会单独参与自动选线。外部 HTTP 和文件提供器不会被加载。
- 固定出口不能代替服务商的使用条款和地区限制。

默认时区为 UTC。要修改，在 `maintenance` 里运行 `echo Asia/Tokyo > /etc/claude-workspace/timezone`，新开的窗口生效。

## 开发与测试

<details>
<summary>仓库目录</summary>

| 目录 | 内容 |
| --- | --- |
| `outputs/` | Windows 端脚本 |
| `panel/` | 控制面板。`panel/webview2/` 是微软的 WebView2 组件，用来显示窗口 |
| `runtime/` | 代理配置生成器。`runtime/proxy/` 存放本机凭据，不进入 Git |
| `work/linux/` | Linux 端文件 |
| `work/rebuild/guest/` | 组件清单和部署工具，见[说明](work/rebuild/guest/README.md) |
| `work/rebuild/` | 离线发布包，见[说明](work/rebuild/README.md)。远程桌面和远程 SSH 见[主机说明](work/rebuild/host/README.md) |
| `work/tests/` | 测试 |

</details>

<details>
<summary>本地测试与 CI</summary>

```sh
node --test work/tests/test-panel.cjs
node work/tests/test-mihomo.cjs /path/to/mihomo
python3 work/tests/test-import.py
python3 work/tests/test-clipboard-files.py
powershell.exe -NoProfile -STA -File work/tests/Test-ClipboardFiles.ps1
powershell.exe -NoProfile -STA -File work/tests/Test-ClipboardShell.ps1
pwsh -NoProfile -File work/tests/Test-Diagnose.ps1
docker run --rm --privileged -v "$PWD:/src:ro" ubuntu:24.04 bash /src/work/tests/guest-e2e.sh
work/tests/setup-resume.sh /path/to/ubuntu-24.04-wsl-amd64.wsl   # 安装中断后的继续和重装，需要 Docker 和 pwsh
```

在 Windows 上另外运行 `powershell.exe -NoProfile -File .\work\tests\Test-ProxyRestart.ps1` 和 `Test-Window.ps1`。GitHub Actions 还会在真实的 Windows 和 WSL 2 上运行 `Test-Windows.ps1`，覆盖安装、面板、隔离、导入、应用安装和更新。它会改动系统，只适合一次性机器。

为了省时间，推送到分支时只运行和改动有关的测试，由 `work/tests/select-tests.py` 决定。推送到 `main`、拉取请求、在 Actions 页面手动运行，或者提交说明里带有 `[full]` 时，运行全部测试。合并到 `main` 之前请先用 `[full]` 运行一次。

</details>

## 安全

不要提交访问令牌、SSH 私钥、订阅链接或真实出口地址。Claude、Anthropic、Cursor、OpenAI 等名称和商标归各自所有者，本项目与这些公司没有隶属关系。

本项目采用 [MIT 许可证](LICENSE)。
