---
name: board-farm-resource
description: Downstream Board Farm reserve, status, and release lifecycle contract.
---

# Board Farm Resource

## When To Use

Use this downstream contract when confirmed runtime artifacts require Board Farm
preview, reserve, status, or release operations.

## Responsibility

`board-farm-resource` owns direct CLI resource lifecycle semantics for Board
Farm. It is a downstream contract for `firmware-test-orchestrator` and runtime
skills, not a standalone global router.

## Artifact Inputs

- Confirmed workflow route from `firmware-test-orchestrator`.
- Selector derived only from the current confirmed request and current preview;
  controller binding is returned by Board Farm reserve.
- Stable `requester_id` for the session.
- Reservation token, place name, and release request artifact.

## Hard Safety Gates

- Use direct CLI calls to `scripts/board-farm-mcp.py`.
- Require every preview/reserve selector to contain exactly one explicit
  `transport_type`: `raspberry_pi` or `bmc`.
- When the current request does not constrain transport, preview each candidate
  transport separately, then reserve with the transport whose preview returned
  an available place; the Board Farm reserve result's `transport_type` is
  authoritative. Transport requires no user confirmation; never default from
  history, archived inventory, place names, profiles, or examples.
- Apply the selected workflow's DUT capability gate before reserve. An idle
  preview result proves resource availability, not test executability.
- Preserve `requester_id` across reserve, status, and release.
- Prefer token-based release to avoid releasing the wrong board.
- Check status when release state is unclear.
- Require DUT safe shutdown before successful release reporting.

## Forbidden Actions

- Do not release a resource as successful after safe shutdown failure.
- Do not use selector-only release when it may match multiple boards.
- Do not skip Board Farm reserve for hardware workflows that require it.
- Do not reserve a previewed place when its adapter lacks a required workflow
  capability; report the missing capabilities and remain blocked before reserve.

## Verification

Run contract checks with:

```bash
rg -n "direct cli|requester_id|reserve|status|release|token|safe shutdown" .claude/skills/board-farm-resource
```
