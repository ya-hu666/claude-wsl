# Claude-WSL 开发指南

组织仓库为 [Claude-WSL2/claude-wsl](https://github.com/Claude-WSL2/claude-wsl)，默认分支为 `main`。在仓库根目录执行以下命令。开始前用 `git status -sb` 和 `git diff` 识别已有改动，保留用户的工作。

## 优先复用

实现功能前，先查找仓库中已有的代码、脚本和依赖，再评估可用的开源项目和现成工具。优先复用或扩展已有方案。只有现有方案无法满足需求时，才自行实现缺少的部分，并简要说明原因。

## 新增功能前先评估

动手开发前，先明确要解决的问题，结合现有方案回答两个问题：

- **能否实现？** 核实关键依赖、平台限制、兼容性和安全约束。证据不足时，先查资料或做最小验证。
- **是否值得实现？** 比较相对现有方案的实际收益与开发、维护成本及引入的风险。

只要方案不可行或不值得实现，就直接反对，说明具体依据，停止该方案的开发。有更合适的替代方案时一并提出。两项评估均通过后再开发。

## 定位代码

- 从 `Claude-WSL.cmd` 跟踪 Windows 命令。直接编辑 `outputs/` 中的源脚本，安装逻辑在 `Setup.ps1`，更新逻辑在 `Update-Project.ps1`。增删或重命名程序文件时检查 `outputs/program-files.list`。
- 控制面板页面在 `panel/index.html`，服务端入口在 `panel/server.cjs`。代理配置从 `runtime/prepare-proxy.cjs` 开始追踪。
- Linux 源文件在 `work/linux/`。改变安装路径、权限或归属时同步检查 `work/rebuild/guest/files.json`，改变组件依赖时检查同目录的 `components.json`。详见 [部署说明](work/rebuild/guest/README.md)。
- Windows 脚本保持 Windows PowerShell 5.1 兼容，保留原文件编码和 BOM。遵循 `.gitattributes`，批处理文件用 CRLF，其他文本默认用 LF。用户可见的命令、限制或安装步骤变化时同步更新中文 [README](README.md)。

## 验证改动

按改动范围选择检查。用 `python work/tests/select-tests.py panel/server.cjs` 查看分支推送会触发的额外任务，将示例路径换成实际改动的仓库相对路径。该命令只选择测试，具体执行方式见 [CI 配置](.github/workflows/test.yml)。

| 改动范围 | 本地检查 |
| --- | --- |
| 面板 | `node --test work/tests/test-panel.cjs` |
| Windows 脚本语法 | `powershell.exe -NoProfile -File work/tests/Test-Syntax.ps1` |
| 诊断 | `pwsh -NoProfile -File work/tests/Test-Diagnose.ps1` |
| Linux 部署源 | `python -B work/rebuild/guest/deploy.py check-sources` |
| 项目导入（Linux） | `python3 work/tests/test-import.py` |

提交前运行 `git diff --check`，核对待提交文件。PR 和推送到 main 会触发全量 CI。按 README 的约定，合并前可在分支提交说明中加入 `[full]` 提前跑全量测试。

## 本机环境

- 实机调试默认不移动 Windows 鼠标、不抢焦点、不发送全局按键、不覆盖宿主剪贴板。面板优先用接口、自动化测试或无头浏览器。Xfce 优先运行 `python work/tests/debug-xfce.py`，自定义点击和截图参考 `work/tests/xfce-probe.sh`。后台测试失败时不要自动切换到前台。确实需要操作用户桌面时，先说明范围并征得同意。

- `runtime/proxy/` 含本机凭据。日志、测试夹具和提交中都不要包含真实订阅链接、令牌、私钥或出口地址。
- 网络隔离会影响共享网络的其他 WSL 2 发行版和 Docker Desktop。保留出口检查，避免在代理失败时回退到直连。
- `work/tests/Test-Windows.ps1` 会改动系统，仅在一次性机器上运行。涉及系统代理、重装、卸载或关闭全部 WSL 实例的操作，先核实目标环境和影响范围。

## 代码提交与合并规范

完成仓库文件变更后，应主动执行以下流程，无需等待用户额外确认。

1. 基于最新的 `main` 分支创建独立的功能分支或修复分支。
2. 完成相关测试与代码检查，确保变更符合项目规范。
3. 仅提交本次任务涉及的文件，使用清晰、规范的提交信息。
4. 将分支推送至远程仓库，并主动创建以 `main` 为目标分支的 Pull Request（PR）。
5. PR 应包含变更摘要、修改原因、影响范围及测试结果。
6. 持续跟踪 CI 检查状态，主动修复由本次变更引起的检查失败和合并冲突。
7. 满足仓库分支保护规则后，由 GitHub 自动合并，确认合并成功后再结束任务。

禁止直接向 `main` 分支推送代码，禁止绕过分支保护规则或降低测试标准。

若本次任务未产生实际文件变更，则无需创建提交或 PR。
