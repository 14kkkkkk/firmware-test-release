# Firmware Test 用户版 test-v0.3

本工作区 tag 为 `test-v0.3`，配套插件仓 `14kkkkkk/firmware-test-plugin` 的 tag 为 `v2.0.0`（VS Code 扩展版本 `2.0.0`）。在目标 VS Code 窗口的终端操作，Remote-SSH 用户在远端窗口运行。

第一次使用时 clone 一次，已有 clone 从 `git fetch --tags` 开始。安装脚本会显示插件 tag 和已安装版本，校验仓内 VSIX，按需安装、升级或降级。只查看状态可加 `--status`。若过去手动安装过相同版本号的其他构建，可加 `--force` 重装。

```bash
git clone https://github.com/14kkkkkk/firmware-test-release.git
cd firmware-test-release
git fetch --tags
git tag --list 'test-v*' --sort=-v:refname
git switch --detach test-v0.3
python3 scripts/install_plugin.py
```

升级或回退时先结束当前测试并确认资源已释放，再切到目标 tag，运行同一安装命令。若插件已更换，按提示重新加载窗口。历史 tag `test-v0.2` 早于安装脚本，在仓库根目录执行以下命令，可使用新版脚本读取旧 tag 的配套信息并安装旧版插件。

```bash
git switch --detach test-v0.2
git show test-v0.3:scripts/install_plugin.py | python3 -
```

首次配置测试环境时执行下面的命令。
安装 VS Code >=1.85、OpenCode CLI 并完成 provider 登录；本地需要 Python >=3.10、
Bash、OpenSSH、setsid、timeout，以及 sshpass 或 expect。

```bash
sha256sum -c SHA256SUMS
python3 -m venv firmware-agent-skills/.venv
firmware-agent-skills/.venv/bin/pip install -r firmware-agent-skills/requirements.txt
python3 scripts/release_user_setup.py configure --board-farm-url https://board-farm.example.com/sse
firmware-agent-skills/.venv/bin/python scripts/release_user_setup.py check
```

将示例 MCP 地址替换为管理员提供的地址。配置脚本同时生成执行和资源释放配置；
两者均为本地文件，不提交。打开本仓目录，插件会识别 `firmware-agent-skills/`。
使用教程见 USER_GUIDE.zh-CN.md；硬件流程以 firmware-agent-skills/OPENCODE.md 为准。

请自行提供固件、当前拓扑和本次测试参数。未附带固件、凭据、历史测试数据或预确认文件。
EINJ 需要通过 `xlsx_path` 参数提供自己的 sheet3 工作簿；不含通用 xlsx Skill
或 LibreOffice 重算功能。DDR 默认附带 stream-test.elf 工作负载，架构兼容性须在 DUT 上核实。
树莓派/控制服务器还需按所选流程具备串口、刷写和传输工具；离线检查不验证远端条件。

先生成方案，经用户确认后才允许申请板卡和操作硬件。连接信息来自本次 Board Farm
reserve 响应。停止或清空后应核对关机和资源释放结果。实际硬件尚未在本版本验收。

RELEASE.json 记录源码提交和离线验证；SHA256SUMS 覆盖用户文件。
工作区 tag 和插件 tag 的对应关系记录在 RELEASE.json 的 plugin 字段。
仓库 main 分支自动测试；推送 test-v* 或 v* tag 后，GitHub Actions 从源码运行完整离线回归、
编译插件、审计依赖并构建全新的安装包，全部通过才创建 Release。测试用户无需自行打包。
第三方依赖许可保留在 VSIX 内。

```mermaid
flowchart TB
    subgraph dev["开发者"]
        D["合并插件或 Skill 改动"] --> P["插件变更时更新扩展版本，在插件仓推送对应的 vX.Y.Z"]
        P --> S["父仓锁定子仓提交，导出快照，同步到发布仓"]
        S --> T["CI 通过后推送工作区 tag，记录配套插件 tag"]
    end
    subgraph tester["测试用户"]
        C["首次 clone 发布仓"] --> F["git fetch --tags，选择适合用例的工作区 tag"]
        F --> W["git switch --detach 切到所选 tag"]
        W --> I["运行安装脚本，显示工作区 tag、插件 tag 和本机版本"]
        I --> Q{"插件版本匹配？"}
        Q -->|匹配| A["检查配置并生成测试方案"]
        Q -->|缺失或不匹配| B["脚本从仓内 VSIX 安装或降级插件，重新加载窗口"]
        B --> A
        A -->|支持用例| R["确认并运行，记录 tag 和结果"]
        A -->|不支持用例| O["选择上次可用的 tag"]
        R -->|执行中发现不兼容| E["结束测试，确认资源已释放"]
        E --> O --> W
    end
    T --> F
```
