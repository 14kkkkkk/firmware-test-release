# CA slave-delay sweep procedure

`firmware-test-orchestrator` routes CA slave-delay sweeps to this existing procedure package; there is no separate `ca-slave-delay-sweep` skill. Execute only through `scripts/firmware-test-task.sh`, after the normal Board Farm confirmation and selected-transport gate.

## Hardware-specific side effect

When flash retries are enabled, the Raspberry Pi adapter can cycle EM100PRO USB VBUS before a retry. VBUS cycling is disabled by default; set `DUT_CONTROL_FLASH_VBUS_CYCLE=1` only after verifying that the allocated Pi has the GPIO42 / alternate function `a2` wiring and calibration. The switch also interrupts any CH340 adapter on the same rail.

The source workload loop writes its snapshots on the DUT. Its current loop uses a workload subshell and a liveness probe; inspect the exact procedure parameters and the fake-transport tests before using it against a real board.

## Tests

Run `python3 -m unittest discover -s tests -v`. The test suite uses a fake DUT control script and temporary files; it does not require a board.

---

## Source procedure usage reference


## 目标

在 D3000 DDR4 + Raspberry Pi 通道上，按固定步进遍历 `ca_slave_delay`，
每次启动在 `set_ca_slave_delay[0x220]:` 提示符输入当前目标值，
登录后运行 `memtester`，并按结果记录 pass/fail。

每个值默认执行 `rounds_per_value` 轮（`--rounds-per-value`，默认 1；本测试用 3）
独立重启测试：每轮都重新烧录/冷启动、注入当前值、运行负载并判定。
**该值仅当全部轮次都 pass 时才最终 pass**；否则最终 fail。

## 入口

统一通过公共 runner 执行：

```bash
DUT_CONTROL_LOG_SERIAL_SENDS=1 \
WORKDIR_LOCAL="$PWD/d3000/run-log/$(date -u +%Y%m%d-%H%M%S)" \
bash scripts/firmware-test-task.sh \
  --firmware firmware/D3000_20261118-ca_slave_delay.bin \
  --config <place.json> \
  --allow-boff-power-cycle \
  --serial-max-wait 20 \
  --procedure procedures/ca-slave-delay-sweep/procedure.json \
  --param start=0x100 --param end=0x300 --param step=0x10 \
  --param rounds_per_value=3 \
  --param reflash_before_each=1 \
  --param bootstrap_value=0x220 \
  --param 'test_command=cd /opt/pttp/memtester-4.3.0 && ./run.sh 8 900' \
  --param monitor_interval_seconds=900 \
  --param probe_response_timeout_seconds=10 \
  --param ps_heartbeat_grace_seconds=120 \
  --param exec_timeout_seconds=604800 \
  --param failure_marker=FAILURE
```

## 逐值重烧模式

当需要“每个值冷启动前都重新烧录一次固件”时，传入：

```bash
--param reflash_before_each=1
# 固件路径默认取 runner 的 --firmware（导出为 FIRMWARE_TEST_FIRMWARE）；
# 如需覆盖可再加 --param reflash_firmware=<path>
```

该模式下每个值的流程为：

1. 串口 safe poweroff；卡死/无响应时授权 `boff`；
2. 重新烧录固件并校验 `Verify: PASS`；
3. 授权 `boff` 后从断电状态冷启动；
4. 匹配 `set_ca_slave_delay[0x220]:` 注入当前值并登录；
5. 运行 memtester，按 pass/fail 记录后进入下一个值。

烧录失败/未检测到 `Verify: PASS` 时，只有显式设置
`DUT_CONTROL_FLASH_VBUS_CYCLE=1` 才会先对 EM100PRO 做一次真实 USB VBUS 断电
重枚举再重试（最多 3 次）；默认不切换 VBUS。启用前必须确认当前 Raspberry Pi
的 GPIO42 / `a2` 接线与校准。连续 3 次仍失败才中止扫描并等待人工介入。烧录
成功但启动/登录失败则记录该值 fail 并继续下一个值。未传
`reflash_before_each=1` 时保持原有“不重烧、仅冷重启”模式。

## 烧录失败重试与 EM100PRO 复位

- 每次烧录失败（命令执行失败或未出现 `Verify: PASS`）最多尝试 3 次，3 次
  仍失败即停止扫描并通知人工介入（记为 error，整轮扫描中止）。只有显式设置
  `DUT_CONTROL_FLASH_VBUS_CYCLE=1` 才会在每次重试前调用
  `scripts/raspi-usb-vbus-cycle.sh cycle`：Raspberry Pi 通过 `USB_VBUS_EN/GPIO42`
  **真正切断再恢复** EM100PRO 所在 USB 口的 VBUS，使 EM100PRO 重新枚举。默认
  不执行 VBUS 复位；启用前确认当前 Pi 的接线与校准。`uhubctl -a off` 在本机
  并不真正断电，`em100 -v` 会持续 `Verify: FAIL`，故适用该硬件时需用此脚本。
  详见 `docs/raspi-usb-vbus-cycle.md`。
- 复位能力实现在 `scripts/raspi-common.sh` 的
  `raspi_usb_vbus_cycle_em100pro`，由 `scripts/raspi-flash-and-wait.sh` 与
  `scripts/poweron-pre-login-test.sh` 共用。因此 Raspberry Pi 固件烧录重试均可
  复用该能力，但仅在按硬件条件显式启用后生效；BMC 不使用此 Pi USB VBUS 方法。
- 复位脚本在首次需要时自动推送到 Pi 的固件目录（`REMOTE_FIRMWARE_DIR`）并
  执行；复位失败仅告警并继续原重试逻辑。
- VBUS 复位只会在烧录重试阶段启用，DUT 此时处于断电态；同路 CH340 串口可能
  短暂掉电并重新枚举。

## 关键参数

| 参数 | 默认值 | 说明 |
|---|---|---|
| `start` / `end` / `step` | `0x100` / `0x300` / `0x10` | 遍历范围，共 33 个值 |
| `bootstrap_value` | `0x220` | 仅用于烧录后进入测试阶段；每个目标值仍单独冷启动 |
| `test_command` | `cd /opt/pttp/memtester-4.3.0 && ./run.sh 8 900` | 每个值的 DUT 负载 |
| `monitor_interval_seconds` | `900` | 负载期间 ps 快照与串口回车探活间隔 |
| `probe_response_timeout_seconds` | `10` | 登录后发送回车后等待串口响应的窗口；无响应判异常卡死 |
| `ps_heartbeat_grace_seconds` | `120` | 超过 monitor_interval + 该宽限仍无新 ps 心跳即判卡死 |
| `exec_timeout_seconds` | `604800` | 负载阶段绝对兜底，不作为卡死判据 |
| `reflash_before_each` | `0` | `1` = 每个值/每一轮冷启动前重新烧录固件 |
| `reflash_firmware` | 空 | 逐值重烧的可选固件路径覆盖；为空时用 runner 导出的 `FIRMWARE_TEST_FIRMWARE` |
| `rounds_per_value` | `3` | 每个值的独立重启轮数；全部轮次 pass 才算该值 pass |

## 启动 / 登录 / 负载时序

- pre-ready 两个提示符、登录提示符、用户名/密码、`Welcome` 均使用
  **20s 无输出空闲判定**：每收到一段串口数据就重置 20s；没有总等待上限。
- 上电后到登录前，串口连续 20s 无任何内容即判定启动卡死。
- 启动到登录提示符可以持续任意久，只要串口持续有输出。
- `--serial-max-wait 20` 同时用于串口关机探测。
- 登录后由独立 ps 进程每 `--monitor-interval` 秒执行一次 `ps`；
  同时串口侧每 `--monitor-interval` 秒发送一次回车探活。
- 回车探活后 `--probe-response-timeout` 秒内串口无任何响应即判定异常卡死。
- 同时以 DUT 侧 `=== ps ... ===` 心跳作为权威存活判据：超过
  `--monitor-interval + --ps-heartbeat-grace` 秒没有新的 ps 心跳即判定
  异常卡死。这样即使内核持续打印 RCU stall / soft lockup 日志让串口
  “有响应”，也能正确识别 DUT 已卡死。
- 不再使用“连续 1800s 无输出”作为卡死判据。

> 注意：`monitor_interval_seconds=900` 时，若单次负载小于 900s
> （当前约 750–840s），负载会在第一次 ps / 回车探活前正常结束，
> `value-<值>-r<轮>.log` 中不会出现 ps 快照或探活记录。这属于正常完成，
> 不是卡死。若需要在负载期间观察 ps / 探活，应将该间隔调小
> （例如 300s），或延长负载时长。

## 电源恢复

- 传入 `--allow-boff-power-cycle` 后：
  - 烧录后的 bootstrap 前先执行授权 `boff`，再从串口监听状态 `bon` 上电；
  - 非重烧模式：每个值正常 cold reboot 使用串口 `safe poweroff` + `power-on`，**不再强制 `boff`**；
  - 逐值重烧模式：`prepare` 内部先 safe poweroff，再烧录，再授权 `boff` 冷启动；
  - 只有 safe poweroff 失败，或启动/登录卡死时，才使用授权 `boff` / `boff+bon` 恢复；
  - pre-flash 或最终 safe poweroff 失败时，也会执行授权 `boff` 硬下电，
    避免 DUT 卡在启动中导致烧录/释放无法继续。
- 未授权时不会执行 `boff`，启动失败会按失败记录。
- 强制每个值都 `boff` 会让部分 DUT 在后续冷启动时 DXE IPL 失败；正常值不应触发硬下电。

## 结果与日志

每次运行使用独立目录（建议放在 `d3000/run-log/<时间戳>/`）：

```
<run_dir>/
  progress.jsonl / status.json / test.log / runner.out
  procedure/sweep/ca-slave-delay-<run_id>/
    attempts.jsonl                 # 每轮一条（含 round / status / reason / 耗时）
    summary.json                   # 每值聚合（pass_count / fail_count / rounds[] / 最终状态）
    value-<值>-r<轮>.log            # 该轮进 OS 后的负载输出、monitor start、test exit
    value-<值>-r<轮>-boot.log       # 该轮启动、一次注入、match/send、登录
    value-<值>-r<轮>-serial.log     # 该轮“上电/启动 + 登录后”合并串口
    value-<值>-r<轮>-interactions.json
    value-<值>-serial.log          # 该值所有轮次整合串口（带轮次分隔）
```

`value-<值>-serial.log` 汇总该值所有轮的“上电/启动 + 登录后”串口，按轮次分段；
`value-<值>-r<轮>-serial.log` 是该轮的整合串口。

`value-<值>-r<轮>-boot.log`、`value-<值>-r<轮>.log` 以及合并串口中，每条串口/输出
内容都带时间戳前缀 `[YYYY/MM/DD HH:MM:SS]: `（由 `scripts/serial-timestamp.py`
逐行添加），便于把每条串口内容关联到接收时刻。

`--log-sends`（通过 `DUT_CONTROL_LOG_SERIAL_SENDS=1` 启用）会在 boot log 中输出：

```
[serial-interaction] match step 0 at ...
[serial-interaction] send step 0: '0x100' at ...
```

每个值只在启动提示符出现时注入一次；`match` 与 `send` 时间戳一致，
表示提示符匹配后立即发送。
`send` 日志在 boot log 中出现的位置受 stdout/stderr 合并顺序影响，
不能单独用来判断发送早晚。

登录后的串口回车探活会写入 `value-<值>.log`：

```
[serial-idle-probe] sending Enter probe #1 after 900s
[serial-idle-probe] no serial response within 10s after Enter probe #1; treating DUT as hung
```

启动阶段卡死写入 `value-<值>-boot.log`，表现为登录串口 20s 无输出后
`serial login sequence idle timeout`。

## 串口时间戳与实时进度（通用框架能力）

以下两项由公共 runner + `scripts/lib/task-progress.sh` 提供，任何测试
procedure 都可直接复用，不需要自行实现：

- **串口时间戳**：公共 runner 对生命周期与测试阶段的串口/输出逐行加
  `[YYYY/MM/DD HH:MM:SS]:` 前缀；过滤器幂等（已带时间戳的行不会重复加）。
  本 procedure 自己的 `serial-timestamp.py` 管道继续兼容。
- **逐值/逐轮实时进度**：procedure 通过导出的 `FIRMWARE_TEST_PROGRESS_LIB`
  调用通用函数：
  - `fwtest_item_start <值> <序号> <总数>` / `fwtest_item_done <值> <状态> <pass> <fail> <error> <轮数> <耗时>`
  - `fwtest_round_start <值> <轮> <总轮>` / `fwtest_round_done <值> <轮> <状态> [原因] [耗时]`

  每次调用都会写 `progress.jsonl` / `status.json`，并立即打印一行带时间戳的
  人类可读进度，因此**每个值结束都会实时汇报**（pass/fail 次数、耗时）。
  非 bash procedure 也可直接打印
  `[FWPROGRESS] {"phase":"item","status":"fail","message":"..."}`，runner 会
  同样持久化并渲染。

## 判定

- **单轮 pass**：负载命令 rc=0 且输出无 `FAILURE`
- **单轮 fail**：`FAILURE`、非零 rc、启动/登录失败、登录后回车探活无响应、ps 心跳超时
- **单轮 error**：DUT control 参数/能力错误（2/64）或固件烧录失败，中止扫描
- **值最终 pass**：该值 `rounds_per_value` 轮全部 pass（pass_count=轮数、fail_count=0）
- **值最终 fail**：任一单轮 fail（或 error）
- 每轮结束都会下电重启进入该值下一轮；该值全部轮次完成后才进入下一个值。

## 测试

```bash
python3 -m unittest discover -s tests
```

覆盖：逐值 pass/fail、启动注入失败、boff+bon 恢复、20s 无输出空闲、
登录后回车探活无响应判 fail、发送先于日志流写出、send/match 日志、
interactions 持久化。
