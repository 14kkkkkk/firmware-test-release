from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/lib"))

from einj_addr_map import (  # noqa: E402
    HEADERS,
    NS,
    parse_hardware_errors,
    write_sheet3,
)

LOG = """\
[ 12.3] [Hardware Error]: physical_address: 0x0000000080080000
[ 12.3] [Hardware Error]: physical_address_mask: 0xfffffffffffff000
[ 12.3] [Hardware Error]: node:0 card:2 module:0 rank:0 bank:0 bank_group:0
bank_address:0 device:0 row:1 column:0
[ 12.4] [Hardware Error]: physical_address: 0x0000000080080088
[ 12.4] [Hardware Error]: physical_address_mask: 0xfffffffffffff000
[ 12.4] [Hardware Error]: node:0 card:0 module:0 rank:0 bank:0 bank_group:2 bank_address:0 device:0 row:0 column:2
"""


class EinjAddressMapTests(unittest.TestCase):
    def test_parse_pairs_address_with_decoded_detail_across_line_wraps(self):
        parsed = parse_hardware_errors(LOG)
        rows = parsed["rows"]
        self.assertEqual(len(rows), 2)
        self.assertEqual(
            rows[0],
            {
                "sys_addr": "0x0000000080080000",
                "card": 2,
                "device": 0,
                "rank": 0,
                "bank_group": 0,
                "bank_address": 0,
                "row": 1,
                "column": 0,
            },
        )
        self.assertEqual(rows[1]["sys_addr"], "0x0000000080080088")
        self.assertEqual(rows[1]["bank_group"], 2)
        self.assertEqual(parsed["unpaired_details"], 0)

    def test_parse_deduplicates_console_and_dmesg_copies(self):
        parsed = parse_hardware_errors(LOG + LOG)
        self.assertEqual(len(parsed["rows"]), 2)
        self.assertEqual(parsed["duplicate_rows_removed"], 2)

    def test_parse_reports_unpaired_detail(self):
        parsed = parse_hardware_errors(
            "[Hardware Error]: node:0 card:1 module:0 rank:0 bank:0 bank_group:0 "
            "bank_address:0 device:0 row:0 column:0\n"
        )
        self.assertEqual(parsed["rows"], [])
        self.assertEqual(parsed["unpaired_details"], 1)

    def test_write_sheet3_replaces_only_sheet3_data(self):
        source = ROOT / "ddr_testfile/addr_map_get_results.xlsx"
        rows = parse_hardware_errors(LOG)["rows"]
        with tempfile.TemporaryDirectory() as directory:
            workbook = Path(directory) / "addr_map_get_results.xlsx"
            shutil.copyfile(source, workbook)
            with zipfile.ZipFile(source) as original:
                sheet1_before = original.read("xl/worksheets/sheet1.xml")

            write_sheet3(workbook, rows)

            with zipfile.ZipFile(workbook) as updated:
                sheet1_after = updated.read("xl/worksheets/sheet1.xml")
                sheet3 = updated.read("xl/worksheets/sheet3.xml")
            self.assertEqual(sheet1_before, sheet1_after)

        sheet_root = ET.fromstring(sheet3)
        dimension = sheet_root.find(f"{{{NS}}}dimension")
        self.assertIsNotNone(dimension)
        self.assertEqual(dimension.get("ref"), "A1:H3")

        sheet_rows = sheet_root.findall(f".//{{{NS}}}sheetData/{{{NS}}}row")
        self.assertEqual(len(sheet_rows), 3)
        header = [
            cell.find(f"{{{NS}}}is/{{{NS}}}t").text
            for cell in sheet_rows[0].findall(f"{{{NS}}}c")
        ]
        self.assertEqual(header, HEADERS)
        first_cell = sheet_rows[1].find(f"{{{NS}}}c")
        self.assertEqual(first_cell.find(f"{{{NS}}}is/{{{NS}}}t").text, "0x0000000080080000")

    def test_common_runner_executes_einj_package_with_fake_transport(self):
        script_text = (ROOT / "ddr_testfile/ddr-einj.sh").read_text(encoding="utf-8")
        addresses = re.findall(
            r"0x[0-9a-fA-F]+", script_text.split("for addr in")[1].split("; do")[0]
        )
        self.assertEqual(len(addresses), 112)

        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            config = temp_root / "place.json"
            config.write_text(
                json.dumps({"transport_type": "mock", "reservation_token": "token-einj"}),
                encoding="utf-8",
            )
            fake_log = temp_root / "fake-einj.log"
            fake_log.write_text(LOG + LOG, encoding="utf-8")
            actions = temp_root / "actions.log"
            fake_control = temp_root / "fake-control.sh"
            fake_control.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
action=$3
printf '%s\\n' "$action" >> "${FAKE_ACTIONS_LOG}"
case "$action" in
  capabilities)
    printf '%s\\n' '{"schema_version":1,"transport_type":"mock","capabilities":["firmware.flash","power.on_ready","power.safe_off","os.exec","file.push","file.pull","serial.interact"]}'
    ;;
  capability-gate)
    printf '%s\\n' '{"schema_version":1,"ok":true,"transport_type":"mock","required":[],"missing":[]}'
    ;;
  power-on|safe-poweroff|push)
    ;;
  exec)
    cat "${FAKE_EXEC_LOG}"
    ;;
  *)
    printf 'unexpected action: %s\\n' "$action" >&2
    exit 2
    ;;
esac
""",
                encoding="utf-8",
            )
            fake_control.chmod(0o700)
            fake_release = temp_root / "fake-release.sh"
            fake_release.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
printf 'release\\n' >> "${FAKE_ACTIONS_LOG}"
""",
                encoding="utf-8",
            )
            fake_release.chmod(0o700)
            workbook = temp_root / "addr_map_get_results.xlsx"
            shutil.copyfile(ROOT / "ddr_testfile/addr_map_get_results.xlsx", workbook)
            workdir = temp_root / "run"
            environment = os.environ.copy()
            environment.update(
                {
                    "FAKE_ACTIONS_LOG": str(actions),
                    "FAKE_EXEC_LOG": str(fake_log),
                    "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake_control),
                    "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(fake_release),
                    "WORKDIR_LOCAL": str(workdir),
                }
            )
            completed = subprocess.run(
                [
                    "bash",
                    str(ROOT / "scripts/firmware-test-task.sh"),
                    "--config",
                    str(config),
                    "--procedure",
                    str(ROOT / "procedures/einj-addr-map/procedure.json"),
                    "--param",
                    f"xlsx_path={workbook}",
                ],
                check=False,
                capture_output=True,
                text=True,
                env=environment,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)

            summary = json.loads((workdir / "procedure" / "summary.json").read_text(encoding="utf-8"))
            self.assertEqual(summary["status"], "passed")
            executed = actions.read_text(encoding="utf-8").splitlines()
            for action in ("capability-gate", "power-on", "push", "exec", "safe-poweroff", "release"):
                self.assertIn(action, executed)

            with zipfile.ZipFile(workbook) as updated:
                sheet_root = ET.fromstring(updated.read("xl/worksheets/sheet3.xml"))
            rows = sheet_root.findall(f".//{{{NS}}}sheetData/{{{NS}}}row")
            self.assertEqual(len(rows), 3)


if __name__ == "__main__":
    unittest.main()
