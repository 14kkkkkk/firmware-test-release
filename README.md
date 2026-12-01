# Firmware Test 用户版 test-v0.2

在 Linux 测试服务器或 VS Code Remote-SSH 远端窗口使用。
安装 VS Code >=1.85、OpenCode CLI 并完成 provider 登录；本地需要 Python >=3.10、
Bash、OpenSSH、setsid、timeout，以及 sshpass 或 expect。

```bash
sha256sum -c SHA256SUMS
python3 -m venv firmware-agent-skills/.venv
firmware-agent-skills/.venv/bin/pip install -r firmware-agent-skills/requirements.txt
python3 scripts/release_user_setup.py configure --board-farm-url https://board-farm.example.com/sse
firmware-agent-skills/.venv/bin/python scripts/release_user_setup.py check
code --install-extension dist/firmware-test-agent-test-v0.2.vsix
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
安装包从独立仓库的 Releases 页面下载：VSIX 用于安装扩展，linux.tar.gz 包含完整测试工作区。
仓库 main 分支自动测试；推送 test-v* 或 v* tag 后，GitHub Actions 从源码运行完整离线回归、
编译插件、审计依赖并构建全新的安装包，全部通过才创建 Release。测试用户无需自行打包。
第三方依赖许可保留在 VSIX 内。
