#!/usr/bin/env python3
"""
Safety gate: reads `terraform show -json tfplan.bin` from stdin.
Exits 1 (blocking apply) if any resource has a delete action.
Called by Makefile before every apply.
"""
import json
import sys

data = json.load(sys.stdin)

destroys = [
    c["address"]
    for c in data.get("resource_changes", [])
    if "delete" in c.get("change", {}).get("actions", [])
]

if destroys:
    print("", file=sys.stderr)
    print("❌  APPLY BLOCKED — plan contains destroy actions:", file=sys.stderr)
    for r in destroys:
        print(f"   ✗  {r}", file=sys.stderr)
    print("", file=sys.stderr)
    print("To allow deletion (requires PR + senior approval):", file=sys.stderr)
    print("  1. Remove `prevent_destroy = true` from the resource lifecycle block", file=sys.stderr)
    print("  2. Get PR reviewed and merged", file=sys.stderr)
    print("  3. Re-run: make apply PROJECT=<name>", file=sys.stderr)
    sys.exit(1)

print("✓  No destroy actions — safe to apply")
sys.exit(0)
