<img src="panel/logo.svg" alt="Claude-WSL logo" width="96">

# Claude-WSL

在 Windows 上搭一个网络隔离的 Claude 工作环境。Claude Code、Claude Desktop 和浏览器运行在独立的 WSL 发行版里，所有流量只能从你指定的固定 IP 出去。出口 IP 不对时，网络会自动断开。

```text
Claude Code / 浏览器 → 只有回环的网络空间 → 出口守卫 → 订阅节点 → 固定 IP（最终出口）→ 网站
```

- **隔离**：程序所在的网络空间没有外网网卡，绕不过代理，也看不到 Windows 磁盘。
- **守卫**：每 5 秒从两个站点核对出口 IP，其中一个没响应时由第三个站点顶上。地址不符立即断网，凑不齐两个正确答复时先重试，距上次核验超过 12 秒仍不行就断网。电脑休眠或网络短暂中断后，连续三次核对正确会自动恢复。守卫本身停止后，内核也会在 12 秒内自动断网。
- **控制面板**：配置代理和固定 IP、查看状态、一键断网。

## 安装

全程不用命令行。你需要一台 x64 的 Windows 10 或 11 电脑、一个代理订阅链接（和 Clash Verge 用的一样），以及一个固定 IP。固定 IP 可以是单独买的 SOCKS5 或 HTTP 代理，也可以是订阅里的某个节点或策略组。

1. 下载 **[Claude-WSL 压缩包](https://github.com/Claude-WSL2/claude-wsl/archive/refs/heads/main.zip)**，解压到一个长期保留的文件夹。
2. 双击 **`Claude-WSL.cmd`**，操作界面会在一个独立窗口里打开。如果 Windows 提示“已保护你的电脑”，点“更多信息”，再点“仍要运行”。
3. 粘贴**订阅链接**，点“读取订阅”。策略组是在 Clash Verge 里自己加的，就改点“从 Clash Verge 导入”。
4. 把固定 IP 供应商给的信息粘贴到“快速填写”，核对最终出口 IP。
5. 勾选要安装的内容，点“**开始安装**”。中途会请求管理员权限，请点“是”。

其余自动完成：下载 Ubuntu、安装 Linux 环境、核验固定 IP、安装 Claude。装好后点“启动 Claude Code”，第一次使用需要登录。缺少 WSL 时，界面上会出现“自动安装 WSL”按钮。

界面打开后不用另外保留黑色窗口。关掉界面不影响正在运行的 Claude，但会中断还没完成的安装。窗口用 Windows 自带的 Microsoft WebView2 显示，缺少时会自动安装；装不上时，界面改在浏览器里打开。

安装时的下载先走 Windows 的“系统代理”，再试界面里填的节点，都不通才直接连接，中断后会接着下载。mihomo 要先下载好才能读取订阅，所以这一个文件只能走系统代理或直连。直连 GitHub 不通的话，请在开始前打开 Clash Verge 的“系统代理”。

## 更新

界面打开时会自动检查新版本，也可以点右上方的“检查更新”。

1. 点“**更新程序**”。界面会下载新版、替换程序文件并自动刷新。代理设置会保留，正在运行的 Claude 不受影响。
2. 界面提示时，再点“**更新 Linux 环境**”。这一步会关闭 Claude-WSL 里正在运行的程序，请先保存工作。

更新程序会在替换文件前检查新版的桌面、剪贴板和安装清单。如果提示不兼容，当前文件会保留。请记录提示中的目标版本和文件名，等待兼容版本发布后再试，无需重装 WSL。

从浏览器版本更新后，新窗口会自动打开，原来的网页可以关掉。

旧版没有这个按钮的，下载上面的压缩包，解压并**覆盖**原来的文件夹，双击 `Claude-WSL.cmd` 后点“更新”。解压到了新文件夹也没关系：打开新版，点“**沿用旧版设置**”，确认正常后再点“**卸载旧版**”。以后就能在界面里更新。

Ubuntu 安全补丁、Node.js、Firefox 和 Claude Desktop 点“**更新应用和系统补丁**”更新，结束后可以在“查看详细记录”里看到新旧版本。Claude Code 会自己更新。

想彻底重来，就点“删除并重新安装”。它会先备份项目、`~/ClipboardFiles`、Claude 登录状态、Git 和 SSH 设置，装好后自动恢复，其他文件会丢失。它还会关闭所有 WSL 程序，包括 Docker Desktop。备份在 `%LOCALAPPDATA%\Claude-WSL-Backup`，里面有登录信息，确认没问题后请自行删除。

安装中途失败或被关掉时，重新打开界面，点“**继续安装**”就会接着装。中断的安装里还没有个人文件，也可以直接“删除并重新安装”。

用 Git 克隆的，运行 `git pull` 后同样双击打开。

## Claude Desktop 免密启动

更新 Linux 环境并完全退出旧版 Claude Desktop 后，从控制面板或 Xfce 打开 Claude 默认不再弹出 **Unlock Keyring**。无需保存密钥环密码。已有的 GNOME 密钥环和其他应用的设置保持不变。首次切换可能需要重新登录 Claude 账号。

Claude Desktop 使用 Electron 的 `--password-store=basic`，本机保存的登录凭据不再受系统密钥环保护。请妥善保管 Linux 用户目录和个人备份，避免在共享账户中使用。

## Xfce 桌面和图标

在控制面板点“**Xfce 桌面**”后按需打开应用。要查看下载目录，点“文件与下载”。再次点“Xfce 桌面”会优先找回已有窗口。

新窗口按控制面板所在屏幕的可用区域计算大小，默认最大为 1440×900。位置由 WSLg 决定，避免 Windows 强制居中导致鼠标点击错位。已有窗口会保留原布局。如果拔掉显示器后窗口只剩一条边，再点一次“Xfce 桌面”可尝试最大化找回窗口。只有确认重启才会关闭失联的会话，请先保存工作。

控制面板会检查 Windows 桥接、运行中 Linux 的桌面文件和当前会话。提示文件不一致时，请确认使用的是预期的程序目录，保存工作后再更新 Linux 环境。若只是旧会话，先保存并重新打开桌面。发行版停止时不会为这项检查启动它。

首次安装桌面组件时提供“文件与下载”“终端与 Code”、Firefox 和 Claude 四个快捷方式。删除后，重开桌面或更新 Linux 环境都不会自动补回。用 Xfce 应用菜单或应用查找器打开“**恢复默认桌面图标**”，勾选缺失项或点“全选”，再点“恢复所选”。已有文件和自定义快捷方式会保留。

## Xfce 中英文输入

如果中文在高分屏上偏小，打开 Xfce 应用查找器，运行 `xfce4-appearance-settings`，在字体设置中调整 DPI。可尝试 96、120 或 144。切换显示器时程序会保留你的字体和面板设置。

在桌面内点一下输入框，按 **Ctrl + 空格** 在英文和中文拼音之间切换。试着输入 `nihao`，按空格选中“你好”。如果 Windows 拦截了快捷键，可试 **Ctrl + Shift + 空格**。默认按输入框分别记忆状态。

从桌面图标、应用菜单或终端打开文件和链接时，窗口会沿用当前桌面的输入环境。如果提示 Claude 或 Firefox 已在桌面外运行，请保存工作，完全退出控制面板单独打开的 Linux 版应用，再点“重试”。点“取消”可保留原窗口。

## Xfce 剪贴板

Windows 与 Xfce 可以双向复制文字和图片。单次复制失败时可重新复制。如果只有剪贴板连接中断，桌面会保留，程序会自动尝试重连。重连后从**下一次复制**开始同步，断线期间的内容需要重新复制。若提示同步已暂停，请保存工作后关闭并重开 Xfce。

自动重连需要 Windows 程序和 Linux 环境都更新到支持此功能的版本。请先保存工作再更新 Linux 环境，更新会关闭当前桌面。

直接在支持图片的应用中粘贴截图可得到图片。用控制面板的“粘贴截图或文件”会把文件保存到 `~/Downloads/Imports` 并尝试复制 Linux 路径。如果剪贴板被占用，导入窗口中仍会显示已保存的路径。

## 从 Xfce 复制文件到 Windows（试用）

先更新 Windows 程序和 Linux 环境，重新打开 Xfce 桌面。在桌面或桌面内的 Thunar 文件管理器中选中文件、文件夹或两者的组合，按 **Ctrl+C**。切到 Windows 资源管理器，打开目标文件夹，按 **Ctrl+V**。

- 剪贴板只保存文件路径。粘贴时，资源管理器通过 WSL 共享路径读取内容。完成前请保持 Claude-WSL 运行，不要改名、移动或删除原件。
- **粘贴到 Windows 时只复制**，即使在 Xfce 按了 Ctrl+X 也会保留 Linux 原件。在 Xfce 内粘贴仍按原来的复制或剪切操作执行。
- 每次最多选 4096 项，须位于 Linux 主目录（/home/claude）内。请避开符号链接、网络位置和 Windows 不支持的文件名。若所选项目无法同步，Windows 剪贴板可能仍是上一次的内容。文件夹内的同名冲突、长路径或读取失败由资源管理器提示。
- 启动前在 Windows 设置 `CLAUDE_NO_FILE_PASTE=1` 可停用双向文件粘贴，文字和图片仍可同步。

## 从 Windows 粘贴文件到 Linux（试用）

先更新 Windows 程序和 Linux 环境，再从启动器打开窗口。在资源管理器选中本地文件、文件夹或两者的组合，按 **Ctrl+C**，切到目标位置再粘贴。只复制到剪贴板不会传输文件。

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
- 在 Windows 11 26300、WSL 3.0.5 上用临时样本验证过资源管理器到 Xephyr 桌面、独立 Thunar 4.18.8、Firefox 162 本地页面和 Windows Terminal 中 Bash 提示符的移动。已在私有 tmux 3.4 会话验证 Bash 和 Claude Code 2.1.352 的输入，在已登录的 Claude Desktop 输入区确认了测试附件，在本机 mstsc 会话确认了 Thunar 当前目录的文件移动。以上检查不覆盖第三方应用上传或自定义快捷键。

## 找回 Xfce 窗口

再次点“Xfce 桌面”会尝试恢复已有窗口。启动期间请稍候。如果窗口一直没有出现，再点一次，启动器会在找不到可用窗口时询问是否重启当前 Xfce 会话。默认保留会话。确认重启会关闭桌面内的应用，未保存的工作可能丢失。其他 WSL 发行版不受影响。

如果桌面意外退出，可在 Windows 的 `outputs/trial-desktop-launch-*.log` 和 Linux 的 `/run/claude-workspace/input-method/trial-desktop/desktop.log` 中查找 `Xephyr exited unexpectedly`。其中 `before ready` 表示启动时失败，`after ready` 表示桌面就绪后中断。该行会记录 Xephyr 的退出码或终止信号。`Run exit code` 是启动器的退出码。

## 卸载

**只卸载旧版**：点“**卸载旧版**”。它只删除旧文件夹里的程序和代理设置，新版和 Linux 环境继续使用。清单内的程序文件会放进回收站，已识别的代理设置会永久删除。清单外的文件会保留。没有自动找到旧版时，把旧文件夹的位置粘贴进去就行。

**完整删除旧版**：在同一个窗口里勾选“**完整删除：连 Linux 环境一起删除**”。新版和旧版共用一个 Linux 环境，所以删除后，新版要重新点“**安装**”才能用，代理设置会保留。默认先备份个人文件，安装时自动恢复；没有备份的文件会永久丢失。

**全部卸载**：点“**卸载**”。它会先备份个人文件（可以不备份），再删除 Linux 环境、代理设置、防火墙规则和桌面快捷方式。最后关掉窗口，删除程序文件夹。备份会保留，以后重新安装时自动恢复；不需要的话，请自行删除 `%LOCALAPPDATA%\Claude-WSL-Backup`。

另外部署过远程 SSH 的，请先用管理员 PowerShell 运行 `Manage-Remote.ps1 -Action Uninstall`，见[主机说明](work/rebuild/host/README.md)。

## 组件

默认安装 `gui`。以后可以在界面里勾选添加，你在主目录里改过的配置会保留。

| 组件 | 内容 |
| --- | --- |
| `core` | 隔离网络、出口守卫、终端和 Claude Code。始终安装 |
| `gui` | Claude Desktop、Firefox、文件管理器、中文输入法 |
| `desktop` | 独立的 Xfce 桌面，可经 RDP 在本机或 Tailscale 远程使用 |
| `ssh` | 隔离环境内的 SSH 服务，供 Windows 上的 Cursor 或 T3 Code 接入 |
| `devtools` | C/C++ 编译器、make 和 pip。部分 npm、Python 包安装时需要 |
| `apps` | Cursor、Codex、ChatGPT、Devin、Chrome 的软件源和隔离启动器 |
| `android` | 把安卓模拟器或设备接入同一出口 |
| `devdata` | MySQL、Redis、MinIO 的启动脚本。程序文件只在离线发布包中 |

## 出错时

点“**生成诊断报告**”。界面打不开时，在程序文件夹里打开 PowerShell，运行 `.\Claude-WSL diagnose`。它会把安装进行到哪一步、网络、代理和守卫的状态、最近的报错收进一个文本文件，保存在“下载”文件夹并打开。装到一半、WSL 启动不了或没有管理员权限时也能用。

密码、订阅链接、节点、公网 IP、用户名和 Wi-Fi 名会自动去掉。文件只留在你的电脑上，发给别人之前请先看一遍。

## 命令行（可选）

界面能做的事也可以用命令完成，在 PowerShell 里运行 `.\Claude-WSL help` 查看。例如 `.\Claude-WSL code` 启动 Claude Code，`.\Claude-WSL maintenance` 打开经过固定出口的 root 终端。

### 日常使用

| 想做的事 | 命令 |
| --- | --- |
| 在某个项目里启动，或继续上次的对话 | `.\Claude-WSL code my-app`、`.\Claude-WSL code my-app --continue` |
| 把 Windows 上的项目放进 `projects` | `.\Claude-WSL import-project`。跳过 `node_modules` 等可重新生成的目录 |
| 把截图或复制的文件交给 Claude Code | `.\Claude-WSL paste`，再到 Claude Code 里粘贴路径 |
| 把项目导出成 ZIP | `.\Claude-WSL export my-app`，保存在 Windows 的“下载”文件夹 |
| 在 Windows 浏览器打开开发服务 | `.\Claude-WSL forward 5173`，再打开 `http://localhost:5173` |
| 断网时接回 tmux 里的任务 | `.\Claude-WSL offline` |
| 查看断网原因 | `.\Claude-WSL status`。Claude Code 的状态栏也会显示 |
| 安装系统软件包 | `.\Claude-WSL maintenance`，再运行 `apt-get install maven` |
| 清理以前导入的文件 | `.\Claude-WSL clean-imports` |

**导入 Git 工作树**时，如果项目根目录的 `.git` 文件指向外部仓库，导入只保留工作区文件，会跳过这个指针并提示。需要分支和历史时，先导入主仓库，再在 WSL 内用 `git worktree add` 创建工作树。未提交的改动需要另行复制。

`clean-imports` 只清理已经完成的导入批次。导出时如果无法读取项目中的目录，`export` 会报告路径并取消生成 ZIP。

**关掉窗口后让任务继续**：运行 `.\Claude-WSL shell`，用 `tmux new -s my-app` 开一个会话，在里面运行 `claude`。关掉窗口后，再打开 `shell` 运行 `tmux attach -t my-app` 就能接回来。“全部停止”和重启电脑仍会结束任务。

**断网时查看任务**：网络核验不通过时 `shell` 打不开。运行 `.\Claude-WSL offline`，同样可以用 `tmux attach` 接回、保存或停止已有的任务。它不会恢复网络。

**网络规则**：里面只有回环网卡，所有流量都走 `http://127.0.0.1:3128`。git、SSH、npm、Maven、Gradle 和 Node 的 `fetch` 已经设置好，不认代理的程序会提示“Network is unreachable”。开发服务在外面打不开也是隔离的结果，请用上面的 `forward`。

**时区**：默认是 UTC。要修改，在 `maintenance` 里运行 `echo Asia/Tokyo > /etc/claude-workspace/timezone`，新开的窗口生效。

手动断网后，保护不会自行解除。下载或更新应用期间也可以点“立即断网”，正在进行的下载会中断。点“恢复网络”，或启动任一程序，会重新核验并放行。

## 限制

- 所有 WSL 2 发行版共用一个网络。Claude-WSL 运行时，其他发行版（包括 Docker Desktop 的）也不能直接联网。在界面点“全部停止”后恢复；如果是被 `wsl --terminate` 等其他方式结束的，运行 `wsl --shutdown` 恢复。
- 发行版名 `Claude-WSL`、Linux 账户 `claude`（UID 1000）和端口 17897 是固定的。
- 单独购买的固定 IP 代理和手动填写的节点须用 IPv4 地址。订阅里的节点可以用域名。
- 订阅节点的域名由 Windows 直接向公共 DNS 查询，其他域名都在固定出口之后解析。
- 订阅每天更新一次，从 Clash Verge 导入的配置也会每天重新读取。更新失败时继续使用原来的节点。用“选择配置文件”导入的不会自动更新。
- 策略组保留原来的成员顺序和节点间的链式关系（`dialer-proxy`）。组里的“直连”会去掉，避免露出真实 IP。手动选择类（select）的组固定使用第一个成员。
- 不支持 ARM 和 WSL 镜像网络模式。
- 固定出口不能代替服务商的使用条款和地区限制。

## 目录

| 目录 | 内容 |
| --- | --- |
| `outputs/` | Windows 端脚本 |
| `panel/` | 控制面板。`panel/webview2/` 是微软的 WebView2 组件，用来显示窗口 |
| `runtime/` | 代理配置生成器。`runtime/proxy/` 存放本机凭据，不进入 Git |
| `work/linux/` | Linux 端文件 |
| `work/rebuild/guest/` | 组件清单和部署工具，见[说明](work/rebuild/guest/README.md) |
| `work/rebuild/` | 离线发布包，见[说明](work/rebuild/README.md)。远程桌面和远程 SSH 见[主机说明](work/rebuild/host/README.md) |
| `work/tests/` | 测试 |

## 测试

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

## 安全

不要提交访问令牌、SSH 私钥、订阅链接或真实出口地址。Claude、Anthropic、Cursor、OpenAI 等名称和商标归各自所有者，本项目与这些公司没有隶属关系。

本项目采用 [MIT 许可证](LICENSE)。
