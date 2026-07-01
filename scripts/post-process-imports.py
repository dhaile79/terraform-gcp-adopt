#!/usr/bin/env python3
"""
post-process-imports.py — adds lifecycle blocks to generated TF config.

Injects into every resource block:
  lifecycle {
    prevent_destroy = true
    ignore_changes  = all
  }

This makes bulk-adopted resources safe: TF will never plan to destroy them,
and attribute drift (GCP auto-labels, metadata changes, etc.) won't cause noisy plans.

Usage:
  python3 scripts/post-process-imports.py projects/<project>/generated_imports.tf
"""

import re
import sys
from pathlib import Path

if len(sys.argv) < 2:
    print("Usage: python3 scripts/post-process-imports.py <generated_imports.tf>", file=sys.stderr)
    sys.exit(1)

path = Path(sys.argv[1])
if not path.exists():
    print(f"File not found: {path}", file=sys.stderr)
    sys.exit(1)

LIFECYCLE = """\n  lifecycle {\n    prevent_destroy = true\n    ignore_changes  = all\n  }\n"""

lines = path.read_text().splitlines(keepends=True)
out = []
depth = 0
in_resource = False
resource_start_depth = 0

for line in lines:
    opens  = line.count("{")
    closes = line.count("}")

    # Detect resource block start
    if re.match(r'^resource\s+"', line):
        in_resource = True
        resource_start_depth = depth

    if in_resource:
        # Before adding closes to depth, check if this line ends the resource block
        new_depth = depth + opens - closes
        if new_depth == resource_start_depth and closes > 0 and in_resource:
            # This line closes the resource block — inject lifecycle before it
            out.append(LIFECYCLE)
            in_resource = False

    out.append(line)
    depth = depth + opens - closes

result = "".join(out)
path.write_text(result)

# Count injections
count = result.count("prevent_destroy = true")
print(f"✓ Added lifecycle block to {count} resources in {path}")
print("  prevent_destroy = true  (TF will never plan to destroy these resources)")
print("  ignore_changes  = all   (attribute drift won't cause noisy plans)")
