# Firmware Test Agent - test-v0.1

`test-v0.1` 是 Firmware Test Agent 的用户试用分支。插件在 VS Code 侧边栏中提供由 OpenCode 驱动的固件测试对话界面，并对板卡申请、固件烧录、上下电、重启和测试执行增加“先生成方案、确认后执行”的门禁。

第一次使用测试服务器和插件时，请阅读[《服务器连接与对话使用教程》](./USER_GUIDE.zh-CN.md)。教程包含 Remote-SSH 登录、OpenCode 连接、预设提示词和完整对话流程。

本分支提供可直接安装的 VSIX：

[下载 `dist/firmware-test-agent-test-v0.1.vsix`](./dist/firmware-test-agent-test-v0.1.vsix)

插件清单版本为 `2.0.0`；`test-v0.1` 是本次用户试用分支和安装包标签。

## 1. 安装前准备

直接安装 VSIX 只需要：

- VS Code 1.85.0 或更高版本
- OpenCode CLI
- 已在 OpenCode 中配置并认证可用的 AI provider

OpenCode 支持 Windows、macOS 和 Linux。可以使用 npm 安装当前稳定版：

```bash
npm install -g opencode-ai@latest
```

也可以按照 [OpenCode 官方文档](https://opencode.ai/docs/) 选择适合系统的安装方式。安装后先在终端完成检查和认证：

```bash
opencode --version
opencode auth login
opencode auth list
```

插件不会保存 provider 密钥，也不会代替 OpenCode 完成登录。如果 `opencode` 不在系统 `PATH` 中，请记住其绝对路径，安装插件后需要在 VS Code 设置中配置。

## 2. 安装插件

### 方式 A：直接安装 VSIX（推荐）

1. 从 `test-v0.1` 分支下载 `dist/firmware-test-agent-test-v0.1.vsix`。
2. 在 VS Code 中打开“扩展”视图。
3. 点击扩展视图右上角的 `...`，选择“从 VSIX 安装...”。
4. 选择下载的 VSIX，安装完成后重新加载 VS Code。

如果本机已经启用 VS Code 的 `code` 命令，也可以在终端安装：

```bash
code --install-extension dist/firmware-test-agent-test-v0.1.vsix --force
```

### 方式 B：从源码构建并安装

这种方式额外需要 Git、Node.js 20、npm 和 VS Code `code` 命令：

```bash
git clone --branch test-v0.1 --single-branch https://github.com/14kkkkkk/firmware-test-plugin.git
cd firmware-test-plugin
npm run install:local
```

该命令会依次安装锁定依赖、编译源码、生成 VSIX 并安装到本机 VS Code。

## 3. 准备测试工作区

请在 VS Code 中打开实际的固件测试工作区，而不是只打开插件源码目录。插件默认使用第一个工作区目录；如果该目录没有 Agent 配置，但其中的 `firmware-agent-skills/` 子目录有配置，插件会使用该子目录。

普通对话只需要可用的 OpenCode provider。涉及板卡、固件和自动化测试时，工作区还需要自行提供：

- 固件、测试脚本、拓扑文件及其他被提示词引用的输入文件
- `opencode.json` 或 `opencode.jsonc` 中配置的 MCP/工具
- 或兼容的 `.mcp.json`，其中包含 Board Farm 等硬件服务配置
- 能访问对应硬件、服务和文件的本机网络与权限

原生 `opencode.json`/`opencode.jsonc` 优先。只有不存在原生配置时，插件才会只读转换 `.mcp.json`；原文件不会被修改。凭据应通过环境变量或受控的本机配置提供，不要写入提示词或提交到仓库。

## 4. 第一次使用

1. 重新加载 VS Code。
2. 点击左侧活动栏中的 `Firmware Test Agent`，打开“智能体”视图。
3. 如果入口未显示，打开命令面板并执行 `Firmware Test Agent: 打开对话框`。
4. 输入任务并按 `Enter` 发送；使用 `Shift+Enter` 换行。
5. 输入 `@` 可以引用当前工作区中的固件、配置或测试文件。

示例：

```text
申请一块 d3000 板卡，使用 @firmware/d3000.bin 生成 DDR Stream 测试方案。
测试全部 node，串行执行，指标为 Triad，输出原始日志、JSON 汇总和图表。
```

## 5. 方案确认门禁

硬件执行请求不会立即操作设备，正常流程如下：

1. **方案阶段**：插件只允许读取和搜索工作区，禁止申请或释放板卡、烧录、上下电、重启、运行测试、修改文件和访问网络。
2. **方案待确认**：检查板卡、固件、测试范围、轮次、串并行方式、指标、产物和资源生命周期。
3. **修改方案**：直接发送修改意见，插件会生成一份新的完整方案，不会开始执行。
4. **确认执行**：回复 `确认执行`、`按此方案执行` 等明确确认语后才进入执行阶段。
5. **取消**：回复 `取消`、`取消执行`、`不执行` 或点击停止，不会执行待确认方案。

执行阶段会对确认方案所需的 OpenCode 权限请求自动进行“仅本次允许”。因此确认前必须认真检查方案，尤其是板卡、固件路径、命令、测试轮次和外部副作用；不要确认超出预期的方案。

## 6. 停止、清空与资源释放

- **停止**：中止当前 OpenCode 请求；如果插件已跟踪到板卡租约，会尝试释放资源。
- **清空**：中止任务、尝试释放资源、清除会话和待确认方案。
- 如果异常退出后看到“检测到上次运行的未释放资源”，请先恢复工作区和 MCP 服务，再点击停止尝试释放。

自动释放依赖工作区 `.mcp.json` 中可用的释放工具和有效资源标识。插件会优先寻找 `release_board_farm_resource`，也会识别常见的 release/cleanup/free/unreserve/return 工具。请始终在硬件平台侧复核资源是否真的释放成功。

## 7. 插件设置

在 VS Code 设置中搜索 `Firmware Test Agent`：

| 设置项 | 默认值 | 用途 |
| --- | --- | --- |
| `firmwareTestAgent.opencode.cliPath` | `opencode` | OpenCode CLI 命令或绝对路径 |
| `firmwareTestAgent.opencode.serverMode` | `managed` | 由插件管理服务，或连接 `external` 服务 |
| `firmwareTestAgent.opencode.serverUrl` | `http://127.0.0.1:4096` | external 模式的服务地址 |
| `firmwareTestAgent.opencode.model` | 空 | 可选模型，格式必须为 `provider/model` |
| `firmwareTestAgent.opencode.agent` | `build` | OpenCode 主 Agent 名称 |
| `firmwareTestAgent.opencode.permissionProfile` | `interactive` | 普通对话的权限策略 |
| `firmwareTestAgent.opencode.startupTimeout` | `15000` | 本地服务启动超时，单位毫秒 |
| `firmwareTestAgent.opencode.requestTimeout` | `2700000` | 单次请求超时，单位毫秒 |
| `firmwareTestAgent.ui.inputHeight` | `96` | 输入框高度，单位像素 |

当 CLI 不在 `PATH` 中时，可在用户设置 JSON 中填写绝对路径：

```json
{
  "firmwareTestAgent.opencode.cliPath": "/absolute/path/to/opencode"
}
```

Windows 路径示例：

```json
{
  "firmwareTestAgent.opencode.cliPath": "C:/Users/your-name/AppData/Roaming/npm/opencode.cmd"
}
```

默认 `managed` 模式会在 `127.0.0.1` 的动态端口启动并管理 OpenCode 服务。使用 external 模式时需要先自行启动服务：

```bash
opencode serve --hostname=127.0.0.1 --port=4096
```

然后把 `serverMode` 设置为 `external`。插件不会关闭外部服务。

## 8. 常见问题

### 找不到 OpenCode CLI

先在启动 VS Code 的同一环境中执行 `opencode --version`。如果终端可用但插件仍找不到，请配置 `firmwareTestAgent.opencode.cliPath` 的绝对路径并重新加载 VS Code。

### Provider 未认证或模型不可用

执行 `opencode auth list` 检查认证。`firmwareTestAgent.opencode.model` 留空时使用 OpenCode 配置；手动填写时必须使用 `provider/model` 格式。

### OpenCode 服务启动或健康检查失败

确认 CLI 路径正确，并适当增大 `startupTimeout`。使用 external 模式时，先访问或重启指定的 `serverUrl`，并确认本机防火墙允许回环连接。

### 请求超时

长时间硬件测试可增大 `requestTimeout`，最大支持 7200000 毫秒。超时后插件会尝试中止当前请求，但仍应在硬件平台侧检查任务和资源状态。

### 没有可用的板卡或 MCP 工具

这通常属于测试工作区或硬件服务配置问题。检查 `opencode.json`/`opencode.jsonc`/`.mcp.json`、相关环境变量、网络连通性和 Board Farm 服务状态。

### 输入模板保存在哪里

插件首次打开时会在当前工作区生成 `.vscode/firmware-test-agent-prompt-presets.json`。该文件可以按团队需要修改；它属于工作区配置，不包含在插件安装包中。

## 9. 升级与卸载

安装新的 VSIX 时重复“从 VSIX 安装...”即可。命令行升级可使用：

```bash
code --install-extension new-version.vsix --force
```

卸载可在 VS Code 扩展视图中完成，也可以执行：

```bash
code --uninstall-extension firmware-team.firmware-test-agent
```

卸载插件不会删除工作区中的 OpenCode/MCP 配置、固件、测试结果或 `.vscode/firmware-test-agent-prompt-presets.json`。

## 10. 安装包校验

下载后可核对仓库根目录 `SHA256SUMS` 中的 SHA-256：

```bash
sha256sum dist/firmware-test-agent-test-v0.1.vsix
```

Windows PowerShell：

```powershell
Get-FileHash .\dist\firmware-test-agent-test-v0.1.vsix -Algorithm SHA256
```
