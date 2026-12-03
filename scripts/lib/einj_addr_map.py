#!/usr/bin/env python3
"""Parse EINJ Hardware Error decode lines and export them to workbook sheet3.

The EINJ runtime prints one logical record per ``[Hardware Error]:`` marker.
On a serial console those records can be wrapped across physical lines, so the
parser splits on the marker and flattens each segment before extracting values.

The workbook update intentionally uses only the standard library. It rewrites
``xl/worksheets/sheet3.xml`` in place and leaves every other workbook part
unchanged, which avoids an external ``openpyxl`` dependency.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Any
from xml.etree import ElementTree as ET

SHEET_NAME = "sheet3"
SHEET_PART = "xl/worksheets/sheet3.xml"
NS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
ET.register_namespace("", NS)

HEADERS = [
    "sys_addr",
    "card",
    "device",
    "rank",
    "bank_group",
    "bank_address",
    "row",
    "column",
]
NUMERIC_COLUMNS = ["card", "device", "rank", "bank_group", "bank_address", "row", "column"]

HARDWARE_ERROR_RE = re.compile(r"\[Hardware\s+Error\]:", re.IGNORECASE)
ADDRESS_RE = re.compile(r"physical_address:\s*(0x[0-9a-fA-F]+)", re.IGNORECASE)
KEY_VALUE_RE = re.compile(r"([a-z_]+):\s*(\d+)", re.IGNORECASE)


class EinjParseError(ValueError):
    """Raised when the raw log cannot produce usable rows."""


def _flatten(segment: str) -> str:
    return re.sub(r"\s+", " ", segment).strip()


def parse_hardware_errors(text: str) -> dict[str, Any]:
    """Return parsed rows plus diagnostic counts.

    Rows are ordered by appearance. Each detail record is paired with the most
    recent preceding ``physical_address`` value.
    """

    segments = HARDWARE_ERROR_RE.split(text)
    rows: list[dict[str, Any]] = []
    current_address: str | None = None
    unpaired_details = 0
    addresses_without_detail = 0

    for segment in segments[1:]:
        flat = _flatten(segment)
        address_match = ADDRESS_RE.search(flat)
        if address_match:
            if current_address is not None:
                addresses_without_detail += 1
            current_address = address_match.group(1).lower()
            continue

        if "card:" not in flat:
            continue

        values = {key.lower(): value for key, value in KEY_VALUE_RE.findall(flat)}
        if not all(column in values for column in NUMERIC_COLUMNS):
            continue

        if current_address is None:
            unpaired_details += 1
            continue

        row: dict[str, Any] = {"sys_addr": current_address}
        for column in NUMERIC_COLUMNS:
            row[column] = int(values[column])
        rows.append(row)
        current_address = None

    if current_address is not None:
        addresses_without_detail += 1

    # The errors are printed live to the serial console and then dumped again by
    # dmesg, so the same decoded record can appear twice in one raw log.
    seen: set[tuple[Any, ...]] = set()
    unique_rows: list[dict[str, Any]] = []
    duplicate_rows_removed = 0
    for row in rows:
        key = tuple([row["sys_addr"]] + [row[column] for column in NUMERIC_COLUMNS])
        if key in seen:
            duplicate_rows_removed += 1
            continue
        seen.add(key)
        unique_rows.append(row)

    return {
        "rows": unique_rows,
        "unpaired_details": unpaired_details,
        "addresses_without_detail": addresses_without_detail,
        "duplicate_rows_removed": duplicate_rows_removed,
    }


def _text_cell(column: str, row_number: int, value: str) -> ET.Element:
    cell = ET.Element(f"{{{NS}}}c", {"r": f"{column}{row_number}", "t": "inlineStr"})
    inline = ET.SubElement(cell, f"{{{NS}}}is")
    text = ET.SubElement(inline, f"{{{NS}}}t")
    text.text = value
    return cell


def _numeric_cell(column: str, row_number: int, value: int) -> ET.Element:
    cell = ET.Element(f"{{{NS}}}c", {"r": f"{column}{row_number}", "t": "n"})
    text = ET.SubElement(cell, f"{{{NS}}}v")
    text.text = str(value)
    return cell


def _column_letters(index: int) -> str:
    letters = ""
    while index > 0:
        index, remainder = divmod(index - 1, 26)
        letters = chr(ord("A") + remainder) + letters
    return letters


def build_sheet_xml(rows: list[dict[str, Any]]) -> bytes:
    worksheet = ET.Element(f"{{{NS}}}worksheet")
    ET.SubElement(worksheet, f"{{{NS}}}sheetPr")
    dimension = ET.SubElement(worksheet, f"{{{NS}}}dimension")
    dimension.set("ref", f"A1:{_column_letters(len(HEADERS))}{len(rows) + 1}")
    sheet_data = ET.SubElement(worksheet, f"{{{NS}}}sheetData")

    header_row = ET.SubElement(sheet_data, f"{{{NS}}}row", {"r": "1"})
    for index, header in enumerate(HEADERS, start=1):
        header_row.append(_text_cell(_column_letters(index), 1, header))

    for offset, row in enumerate(rows, start=2):
        row_element = ET.SubElement(sheet_data, f"{{{NS}}}row", {"r": str(offset)})
        row_element.append(_text_cell("A", offset, str(row["sys_addr"])))
        for index, column in enumerate(NUMERIC_COLUMNS, start=2):
            row_element.append(_numeric_cell(_column_letters(index), offset, int(row[column])))

    return ET.tostring(worksheet, encoding="utf-8", xml_declaration=False)


def write_sheet3(xlsx_path: str | Path, rows: list[dict[str, Any]]) -> Path:
    """Replace sheet3 data rows, preserving the header and every other sheet."""

    path = Path(xlsx_path)
    if not path.is_file():
        raise EinjParseError(f"workbook does not exist: {path}")

    sheet_xml = build_sheet_xml(rows)
    # Validate the generated XML before touching the workbook.
    ET.fromstring(sheet_xml)

    file_descriptor, temporary_name = tempfile.mkstemp(
        suffix=".xlsx", prefix=f".{path.name}.", dir=str(path.parent)
    )
    os.close(file_descriptor)
    temporary = Path(temporary_name)
    try:
        with zipfile.ZipFile(path, "r") as source, zipfile.ZipFile(
            temporary, "w", zipfile.ZIP_DEFLATED
        ) as target:
            written = False
            for item in source.infolist():
                data = source.read(item.filename)
                if item.filename == SHEET_PART:
                    data = sheet_xml
                    written = True
                target.writestr(item, data)
            if not written:
                raise EinjParseError(f"workbook is missing {SHEET_PART}: {path}")
        with zipfile.ZipFile(temporary, "r") as check:
            ET.fromstring(check.read(SHEET_PART))
        os.replace(temporary, path)
    except Exception:
        temporary.unlink(missing_ok=True)
        raise
    return path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", required=True, help="raw DUT console/dmesg log")
    parser.add_argument("--xlsx", required=True, help="target workbook path")
    parser.add_argument(
        "--expect",
        type=int,
        default=0,
        help="expected number of decoded rows; mismatches are reported",
    )
    args = parser.parse_args(argv)

    log_path = Path(args.log)
    try:
        text = log_path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        print(json.dumps({"ok": False, "reason": str(exc)}, ensure_ascii=False))
        return 1

    parsed = parse_hardware_errors(text)
    rows = parsed["rows"]
    if not rows:
        print(
            json.dumps(
                {
                    "ok": False,
                    "reason": "no [Hardware Error] decode rows found",
                    "log": str(log_path),
                    "unpaired_details": parsed["unpaired_details"],
                    "addresses_without_detail": parsed["addresses_without_detail"],
                    "duplicate_rows_removed": parsed["duplicate_rows_removed"],
                },
                ensure_ascii=False,
            )
        )
        return 1

    sys_addrs = [row["sys_addr"] for row in rows]
    duplicates = sorted({value for value in sys_addrs if sys_addrs.count(value) > 1})
    try:
        workbook = write_sheet3(args.xlsx, rows)
    except (OSError, EinjParseError, zipfile.BadZipFile, ET.ParseError) as exc:
        print(json.dumps({"ok": False, "reason": str(exc)}, ensure_ascii=False))
        return 1

    count_mismatch = args.expect > 0 and len(rows) != args.expect
    result = {
        "ok": True,
        "log": str(log_path),
        "xlsx": str(workbook),
        "sheet": SHEET_NAME,
        "rows": len(rows),
        "expected_rows": args.expect,
        "count_mismatch": count_mismatch,
        "duplicate_sys_addrs": duplicates,
        "unpaired_details": parsed["unpaired_details"],
        "addresses_without_detail": parsed["addresses_without_detail"],
        "duplicate_rows_removed": parsed["duplicate_rows_removed"],
    }
    print(json.dumps(result, ensure_ascii=False, indent=2))
    if count_mismatch:
        print(
            f"warning: parsed {len(rows)} rows, expected {args.expect}",
            file=sys.stderr,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
