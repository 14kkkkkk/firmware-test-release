---
name: vega
description: Downstream Vega result-only visualization contract for existing test artifacts.
---

# Vega

## When To Use

Use this downstream contract when `firmware-test-orchestrator` or a runtime skill
hands off existing results for visualization.

## Responsibility

`vega` owns result-only chart generation from existing artifacts. It creates
Vega-Lite or Vega specifications for provided data and never runs firmware,
hardware, Board Farm, or transport actions. It is a downstream contract.

## Artifact Inputs

- Existing result data or summary artifacts.
- Chart intent such as x axis, y metric, grouping, or comparison target.
- Optional runtime summary from DDR or auto reboot contracts.

## Hard Safety Gates

- Use existing results only.
- Do not invent missing runtime data.
- Keep result-only requests separate from hardware execution.
- Emit valid Vega-Lite or Vega JSON in fenced output.

## Forbidden Actions

- Do not flash, reboot, reserve Board Farm resources, or modify control binding artifacts.
- Do not fabricate metrics, logs, or sample rows.

## Verification

Run contract checks with:

```bash
rg -n "existing results|do not invent|result-only|vega-lite" .claude/skills/vega
```

## References

- `references/examples.md`
