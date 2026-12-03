# Firmware Test 用户版 test-v0.4

第一次 clone 后，运行一键安装脚本。脚本显示已安装版本、最新稳定插件 tag 和发布 tag，校验安装包后安装更新。`--status` 只查看状态。插件版本独立更新，Skill 版本在插件侧栏选择。

```bash
git clone https://github.com/14kkkkkk/firmware-test-release.git
cd firmware-test-release
python3 scripts/install_plugin.py
```

在目标 VS Code 窗口的终端操作。Remote-SSH 用户在远端窗口运行，插件和 Skill 缓存位于对应远端扩展主机。本快照构建的插件源 tag 为 `v2.1.0`，安装时以公开仓最新稳定 Release 为准。

首次配置需要 VS Code >=1.85、已登录 provider 的 OpenCode CLI、Git、Python >=3.10、Bash、OpenSSH、setsid、timeout，以及 sshpass 或 expect。

```bash
python3 -m venv firmware-agent-skills/.venv
firmware-agent-skills/.venv/bin/pip install -r firmware-agent-skills/requirements.txt
python3 scripts/release_user_setup.py configure --board-farm-url https://board-farm.example.com/sse
firmware-agent-skills/.venv/bin/python scripts/release_user_setup.py check
```

用管理员提供的地址替换示例 MCP 地址。配置脚本生成一致的执行和资源释放配置。打开本仓目录后点击插件侧栏的 Skill 版本，选择适合测试的 tag。列表显示源提交、日期、流程和缓存状态。首次选择需要联网，缓存版本可离线使用。

测试结束并确认资源释放后，点击“回退”恢复上次的 Skill，或选择其他 tag。切换成功后开启新会话，需要重新生成并确认测试方案。固件、凭据、原有输入和历史结果保存在原工作区。缓存中的 `inputs/` 可访问原工作区，每个版本的 `tmp/` 和 `ret/` 分别保留结果，“结果目录”按钮打开该版本的终端。

插件启动和每 6 小时检查最新稳定 Release，空闲时安装并提示重新加载。点击插件版本可手动检查。离线时保留上次检查记录和当前缓存版本。工作区版本选择会在插件更新和重启后恢复。

请自行提供固件、拓扑和参数。EINJ 的 `xlsx_path` 必须指向自己的 sheet3 工作簿。DDR 默认附带 stream-test.elf，需在 DUT 上核实架构兼容性。树莓派或控制服务器还需具备所选流程要求的串口、刷写和传输工具。

先生成方案，经确认后申请板卡和操作硬件。停止后核对关机与资源释放结果。结果目录中的 `skill-version.json` 和 `run-context.json` 记录 Skill 来源及插件版本。当前构建通过离线模拟验证，实际硬件验收需要使用者在目标环境完成。

`RELEASE.json` 记录来源与构建验证，`SHA256SUMS` 覆盖发布文件。Skill 的公开 tag 为 `skill-vX.Y.Z`，其中 `skill-version.json` 记录源仓 tag 和提交。开发与使用流程如下。

```mermaid
flowchart TB
    subgraph dev["开发者"]
        D["修改 Skill，运行离线测试"] --> T["在 Skill 源仓推送 vX.Y.Z tag"]
        T --> C["CI 导出白名单文件并校验，发布 skill-vX.Y.Z"]
        P["修改插件并更新插件版本号"] --> B["父仓锁定提交，构建发布仓快照"]
        B --> R["发布仓 CI 测试并构建 VSIX，创建稳定 Release"]
    end
    subgraph user["测试用户"]
        U["首次 clone 发布仓并配置环境"] --> I["运行一键安装脚本，安装最新稳定插件"]
        I --> V["插件中选择 Skill tag"]
        V --> K["准备并校验版本缓存，创建新会话"]
        K --> A["生成方案，确认后测试"]
        A --> E["结束测试并确认资源释放"]
        E --> Q{"是否兼容测试用例"}
        Q -->|是| A
        Q -->|否| O["点击回退或选择旧 Skill tag"]
        O --> K
        A --> F["结果记录 Skill tag、提交和插件版本"]
        R --> L["插件空闲时检查并安装更新，提示重新加载"]
        L --> A
    end
    C --> V
```
