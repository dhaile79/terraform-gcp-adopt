#!/usr/bin/env python3
"""
Terraform drift detector.
Runs terraform plan (managed drift) + Cloud Asset Inventory scan (rogue resources).
Emails via Mailgun if either check finds issues.
Exit codes: 0=clean, 1=error, 2=drift/rogue found (email sent).
"""

import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
from pathlib import Path

import requests

PROJECT_ID     = os.environ["PROJECT_ID"]
ALERT_EMAIL    = os.environ["ALERT_EMAIL"]
ALWAYS_NOTIFY  = os.environ.get("ALWAYS_NOTIFY", "false").lower() == "true"

# Mailgun — populated via Cloud Run env vars
MAILGUN_API_KEY  = os.environ.get("MAILGUN_API_KEY", "")
MAILGUN_DOMAIN   = os.environ.get("MAILGUN_DOMAIN", "")
MAILGUN_FROM     = os.environ.get("MAILGUN_FROM", f"Terraform Drift <noreply@{MAILGUN_DOMAIN}>")
# Use "eu" for EU Mailgun region, "us" (default) for US
MAILGUN_REGION   = os.environ.get("MAILGUN_REGION", "us")
MAILGUN_API_BASE = (
    "https://api.eu.mailgun.net/v3"
    if MAILGUN_REGION == "eu"
    else "https://api.mailgun.net/v3"
)

TF_DIR = Path(os.environ.get("TF_DIR", f"/app/projects/{PROJECT_ID}"))


# ── Terraform ─────────────────────────────────────────────────────────────────

def tf_init() -> None:
    r = subprocess.run(
        ["terraform", "init", "-input=false", "-no-color", "-reconfigure"],
        cwd=TF_DIR, capture_output=True, text=True
    )
    if r.returncode != 0:
        print(r.stdout, file=sys.stderr)
        print(r.stderr, file=sys.stderr)
        raise RuntimeError(f"terraform init failed:\n{r.stderr or r.stdout}")
    print("✓ terraform init")


def tf_plan() -> tuple[int, Path]:
    plan_bin = Path("/tmp/drift.tfplan")
    r = subprocess.run(
        [
            "terraform", "plan",
            f"-out={plan_bin}",
            "-detailed-exitcode",
            "-input=false",
            "-no-color",
            "-compact-warnings",
        ],
        cwd=TF_DIR, capture_output=True, text=True
    )
    if r.stdout:
        print(r.stdout)
    if r.stderr:
        print(r.stderr, file=sys.stderr)
    if r.returncode == 1:
        raise RuntimeError(f"terraform plan error:\n{r.stderr or r.stdout}")
    print(f"✓ terraform plan (exit {r.returncode})")
    return r.returncode, plan_bin


def parse_changes(plan_bin: Path) -> list[dict]:
    r = subprocess.run(
        ["terraform", "show", "-json", str(plan_bin)],
        cwd=TF_DIR, capture_output=True, text=True
    )
    data = json.loads(r.stdout)
    out = []
    for rc in data.get("resource_changes", []):
        actions = rc.get("change", {}).get("actions", [])
        if actions in [["no-op"], ["read"]]:
            continue
        change = rc.get("change", {})
        before = change.get("before") or {}
        after  = change.get("after")  or {}
        _skip = {"labels", "effective_labels", "terraform_labels", "id",
                 "self_link", "project", "etag", "update_time"}
        changed_attrs = []
        for k in sorted(set(list(before.keys()) + list(after.keys()))):
            if k in _skip:
                continue
            bv, av = before.get(k), after.get(k)
            if bv != av:
                def _fmt(v):
                    s = str(v)
                    return s if len(s) <= 40 else s[:37] + "..."
                changed_attrs.append({"attr": k, "before": _fmt(bv), "after": _fmt(av)})
        out.append({
            "address":       rc["address"],
            "actions":       actions,
            "changed_attrs": changed_attrs[:5],
        })
    return out


# ── Cloud Asset Inventory — rogue resource scan ───────────────────────────────

_TF_RESOURCE_FIELDS: dict[str, tuple[str, str]] = {
    "google_compute_instance":         ("compute_instance", "name"),
    "google_storage_bucket":           ("storage_bucket",   "name"),
    "google_bigquery_dataset":         ("bigquery_dataset", "dataset_id"),
    "google_compute_firewall":         ("compute_firewall", "name"),
    "google_cloudfunctions2_function": ("cf2_function",     "name"),
}

_CAI_TYPES: dict[str, tuple[str, callable, callable]] = {
    "compute.googleapis.com/Instance": (
        "compute_instance",
        lambda a: a.name.split("/")[-1],
        lambda a: (
            a.name.replace("//compute.googleapis.com/", "")
             .replace("projects/", "", 1)
             .replace("/zones/", "/")
             .replace("/instances/", "/")
        ),
    ),
    "storage.googleapis.com/Bucket": (
        "storage_bucket",
        lambda a: a.name.split("/")[-1],
        lambda a: a.name.split("/")[-1],
    ),
    "bigquery.googleapis.com/Dataset": (
        "bigquery_dataset",
        lambda a: a.name.split("/")[-1],
        lambda a: f"{PROJECT_ID}/{a.name.split('/')[-1]}",
    ),
    "compute.googleapis.com/Firewall": (
        "compute_firewall",
        lambda a: a.name.split("/")[-1],
        lambda a: f"{PROJECT_ID}/{a.name.split('/')[-1]}",
    ),
}


def _skip_resource(key: str, name: str) -> bool:
    if key == "compute_firewall":
        # Skip GKE-managed and k8s-managed firewall rules
        return (
            name.startswith("default-allow-") or
            name.startswith("k8s-") or
            name.startswith("gke-")
        )
    if key == "compute_instance":
        # Skip GKE node VMs — managed by cluster autoscaler, not TF
        return name.startswith("gke-")
    if key == "storage_bucket":
        return (
            name.startswith("gcf-v2-sources-") or
            name.startswith("gcf-sources-") or
            name.endswith(".appspot.com") or
            name.startswith("artifacts.") or
            name == f"as-{PROJECT_ID}-tfstate"
        )
    return False


def get_managed_resources(tf_dir: Path) -> dict[str, set[str]]:
    r = subprocess.run(
        ["terraform", "show", "-json"],
        cwd=tf_dir, capture_output=True, text=True
    )
    if not r.stdout.strip():
        return {}
    try:
        state = json.loads(r.stdout)
    except json.JSONDecodeError:
        return {}

    managed: dict[str, set[str]] = {}

    def _walk(module: dict) -> None:
        for res in module.get("resources", []):
            rtype = res.get("type", "")
            if rtype in _TF_RESOURCE_FIELDS:
                key, field = _TF_RESOURCE_FIELDS[rtype]
                val = res.get("values", {}).get(field)
                if val:
                    managed.setdefault(key, set()).add(val)
        for child in module.get("child_modules", []):
            _walk(child)

    if state.get("values"):
        _walk(state["values"].get("root_module", {}))

    print(f"✓ TF state parsed — managed resources: { {k: len(v) for k, v in managed.items()} }")
    return managed


def scan_unmanaged(project_id: str, managed: dict[str, set[str]]) -> list[dict]:
    try:
        from google.cloud import asset_v1
        client = asset_v1.AssetServiceClient()
    except Exception as e:
        print(f"WARNING: CAI client init failed — skipping rogue scan: {e}", file=sys.stderr)
        return []

    unmanaged: list[dict] = []

    for asset_type, (key, get_name, get_import_id) in _CAI_TYPES.items():
        try:
            response = client.search_all_resources(
                request={
                    "scope": f"projects/{project_id}",
                    "asset_types": [asset_type],
                }
            )
            for asset in response:
                try:
                    name = get_name(asset)
                    import_id = get_import_id(asset)
                except (IndexError, ValueError, AttributeError):
                    continue

                if _skip_resource(key, name):
                    continue

                if name not in managed.get(key, set()):
                    unmanaged.append({
                        "name":       name,
                        "asset_type": asset_type,
                        "key":        key,
                        "import_id":  import_id,
                    })
                    print(f"  ⚠️  UNMANAGED: {asset_type} / {name}")

        except Exception as e:
            print(f"WARNING: CAI scan failed for {asset_type}: {e}", file=sys.stderr)
            continue

    print(f"✓ CAI scan complete — unmanaged resources found: {len(unmanaged)}")
    return unmanaged


# ── Email formatting ───────────────────────────────────────────────────────────

ACTION_STYLE = {
    "create":  ("🟢", "#48bb78", "Will be CREATED"),
    "delete":  ("🔴", "#fc8181", "Will be DESTROYED  ⚠️"),
    "update":  ("🟡", "#f6e05e", "Configuration DRIFTED"),
    "replace": ("🔴", "#fc8181", "Will be REPLACED (destroy + recreate)"),
}

_ASSET_LABEL = {
    "compute_instance": "Compute Instance",
    "storage_bucket":   "Storage Bucket",
    "bigquery_dataset": "BigQuery Dataset",
    "compute_firewall": "Firewall Rule",
    "cf2_function":     "Cloud Function v2",
}

_TF_TYPE_FOR_KEY = {
    "compute_instance": "google_compute_instance",
    "storage_bucket":   "google_storage_bucket",
    "bigquery_dataset": "google_bigquery_dataset",
    "compute_firewall": "google_compute_firewall",
    "cf2_function":     "google_cloudfunctions2_function",
}


def _action_meta(actions: list[str]) -> tuple[str, str, str]:
    key = actions[0] if len(actions) == 1 else "replace"
    return ACTION_STYLE.get(key, ("⚪", "#a0aec0", ", ".join(actions)))


def _managed_rows(changes: list[dict]) -> str:
    rows = ""
    for c in changes:
        emoji, color, label = _action_meta(c["actions"])
        addr = c["address"]
        if "module." in addr and ".google_" in addr:
            module_path = addr.rsplit(".google_", 1)[0]
            res_suffix  = "google_" + addr.rsplit(".google_", 1)[1]
            res_type    = res_suffix.split(".")[0]
            res_name    = res_suffix.split(".")[-1]
        else:
            module_path = "(root)"
            res_type    = addr.split(".")[0]
            res_name    = addr.split(".")[-1]

        attrs_line = ""
        if c.get("changed_attrs"):
            attr_rows = "".join(
                f'<div style="margin-top:2px;">'
                f'<code style="color:#fbd38d;">{a["attr"]}</code>'
                f'<span style="color:#718096;"> &nbsp;'
                f'<span style="color:#fc8181;">{a["before"]}</span>'
                f' → '
                f'<span style="color:#68d391;">{a["after"]}</span>'
                f'</span></div>'
                for a in c["changed_attrs"]
            )
            attrs_line = (
                f'<div style="font-size:11px;margin-left:26px;margin-top:4px;">{attr_rows}</div>'
            )

        import_hint = ""
        if "create" in c["actions"] or "delete" in c["actions"]:
            import_hint = (
                f'<div style="color:#68d391;font-size:11px;margin-left:26px;margin-top:4px;">'
                f'→ make import PROJECT={PROJECT_ID} RESOURCE=&quot;{addr}&quot; ID=&lt;gcp-id&gt;</div>'
            )

        rows += f"""
        <tr>
          <td style="padding:14px 0; border-bottom:1px solid #2d3748;">
            <div>
              <span style="font-size:15px;">{emoji}</span>
              <code style="color:#90cdf4;margin-left:8px;font-size:13px;font-weight:bold;">{res_type}.{res_name}</code>
              <span style="color:{color};font-size:11px;margin-left:8px;background:{color}22;padding:2px 6px;border-radius:3px;">{label}</span>
            </div>
            <div style="color:#718096;font-size:11px;margin-left:26px;margin-top:3px;">
              Module: <span style="color:#a0aec0;">{module_path}</span>
            </div>
            {attrs_line}
            {import_hint}
          </td>
        </tr>"""
    return rows


def _unmanaged_rows(unmanaged: list[dict]) -> str:
    rows = ""
    for u in unmanaged:
        resource_label = _ASSET_LABEL.get(u["key"], u["asset_type"].split("/")[-1])
        tf_type  = _TF_TYPE_FOR_KEY.get(u["key"], u["key"])
        tf_name  = u["name"].replace("-", "_")
        tf_addr  = f"{tf_type}.{tf_name}"
        rows += f"""
        <tr>
          <td style="padding:14px 0; border-bottom:1px solid #2d3748;">
            <div>
              <span style="font-size:15px;">⚠️</span>
              <code style="color:#fbd38d;margin-left:8px;font-size:13px;font-weight:bold;">{u['name']}</code>
              <span style="color:#ed8936;font-size:11px;margin-left:8px;background:#ed893622;padding:2px 6px;border-radius:3px;">NOT IN TERRAFORM STATE</span>
            </div>
            <div style="color:#718096;font-size:11px;margin-left:26px;margin-top:3px;">
              Type: <span style="color:#a0aec0;">{resource_label}</span>
            </div>
            <div style="color:#68d391;font-size:11px;margin-left:26px;margin-top:4px;">
              → make import PROJECT={PROJECT_ID} RESOURCE=&quot;{tf_addr}&quot; ID=&quot;{u['import_id']}&quot;
            </div>
            <div style="color:#4a5568;font-size:10px;margin-left:26px;margin-top:2px;">
              ⚠ Adjust RESOURCE to match your module path before running
            </div>
          </td>
        </tr>"""
    return rows


def build_html(
    project_id: str,
    changes: list[dict],
    unmanaged: list[dict],
    now: datetime,
) -> tuple[str, str]:
    ts = now.strftime("%Y-%m-%d %H:%M UTC")
    n_drift     = len(changes)
    n_unmanaged = len(unmanaged)
    total       = n_drift + n_unmanaged

    has_del   = any("delete" in c["actions"] for c in changes)
    has_rogue = n_unmanaged > 0
    hdr_col   = "#e53e3e" if (has_del or has_rogue) else "#d69e2e"
    subject_emoji = "🔴" if (has_del or has_rogue) else "🟡"

    parts = []
    if n_drift:
        parts.append(f"{n_drift} drifted")
    if n_unmanaged:
        parts.append(f"{n_unmanaged} unmanaged")
    subject = f"{subject_emoji} Terraform Drift — {project_id} [{', '.join(parts)}]"

    managed_section = ""
    if changes:
        managed_section = f"""
    <div style="padding:0 24px 4px;">
      <div style="color:#8b949e;font-size:11px;text-transform:uppercase;letter-spacing:1px;margin-bottom:4px;">
        Managed drift ({n_drift})
      </div>
      <table style="width:100%;border-collapse:collapse;">
        {_managed_rows(changes)}
      </table>
    </div>"""

    unmanaged_section = ""
    if unmanaged:
        unmanaged_section = f"""
    <div style="margin:0 24px;border-top:1px solid #30363d;"></div>
    <div style="padding:4px 24px 4px;">
      <div style="color:#8b949e;font-size:11px;text-transform:uppercase;letter-spacing:1px;margin:12px 0 4px 0;">
        Unmanaged resources — not in Terraform state ({n_unmanaged})
      </div>
      <table style="width:100%;border-collapse:collapse;">
        {_unmanaged_rows(unmanaged)}
      </table>
    </div>"""

    html = f"""<!DOCTYPE html>
<html>
<body style="margin:0;padding:24px;background:#0d1117;font-family:'Courier New',monospace;color:#e2e8f0;">
  <div style="max-width:640px;margin:0 auto;background:#161b22;border-radius:8px;
              border:1px solid #30363d;overflow:hidden;">

    <div style="background:{hdr_col};padding:14px 24px;display:flex;align-items:center;">
      <span style="font-size:20px;">📊</span>
      <span style="font-size:17px;font-weight:bold;margin-left:10px;color:#fff;">
        Terraform Drift Report
      </span>
    </div>

    <div style="padding:20px 24px 12px;">
      <table style="width:100%;border-collapse:collapse;font-size:13px;">
        <tr>
          <td style="color:#8b949e;padding:3px 0;width:160px;">Project</td>
          <td style="color:#58a6ff;font-weight:bold;">{project_id}</td>
        </tr>
        <tr>
          <td style="color:#8b949e;padding:3px 0;">Detected at</td>
          <td style="color:#e2e8f0;">{ts}</td>
        </tr>
        <tr>
          <td style="color:#8b949e;padding:3px 0;">Total issues</td>
          <td style="color:{hdr_col};font-weight:bold;">{total}</td>
        </tr>
      </table>
    </div>

    <div style="margin:0 24px;border-top:1px solid #30363d;"></div>

    {managed_section}
    {unmanaged_section}

    <div style="margin:12px 24px;border-top:1px solid #30363d;"></div>

    <div style="padding:0 24px 20px;">
      {f'''<div style="background:#0d1117;border-radius:6px;padding:14px;
                  border-left:3px solid #238636;font-size:12px;margin-bottom:10px;">
        <div style="color:#3fb950;font-weight:bold;margin-bottom:6px;">① Fix managed drift</div>
        <div style="color:#e2e8f0;">make plan  PROJECT={project_id}</div>
        <div style="color:#e2e8f0;">make apply PROJECT={project_id}</div>
      </div>''' if changes else ''}
      {f'''<div style="background:#0d1117;border-radius:6px;padding:14px;
                  border-left:3px solid #d69e2e;font-size:12px;">
        <div style="color:#f6e05e;font-weight:bold;margin-bottom:6px;">② Handle unmanaged resources</div>
        <div style="color:#a0aec0;">Import (bring under Terraform control):</div>
        <div style="color:#e2e8f0;margin-left:8px;">make import PROJECT={project_id} RESOURCE="..." ID="..."</div>
        <div style="color:#a0aec0;margin-top:6px;">Delete (if unauthorized):</div>
        <div style="color:#e2e8f0;margin-left:8px;">gcloud &lt;resource-type&gt; delete &lt;name&gt; --project={project_id}</div>
      </div>''' if unmanaged else ''}
      <div style="margin-top:16px;color:#484f58;font-size:11px;">
        Drift Detector v2.0 &nbsp;·&nbsp; GCP Terraform Adopt &nbsp;·&nbsp;
        <span style="color:#58a6ff;">terraform-gcp-adopt</span>
      </div>
    </div>

  </div>
</body>
</html>"""

    return subject, html


def build_allclear_html(project_id: str, managed: dict, now: datetime) -> tuple[str, str]:
    ts = now.strftime("%Y-%m-%d %H:%M UTC")
    subject = f"✅ Terraform Clean — {project_id} [no drift]"
    total_resources = sum(managed.values())
    rows = "".join(
        f'<tr><td style="color:#8b949e;padding:3px 0;width:160px;">{k.replace("_"," ").title()}</td>'
        f'<td style="color:#3fb950;">{v}</td></tr>'
        for k, v in managed.items()
    )
    html = f"""<!DOCTYPE html>
<html>
<body style="margin:0;padding:24px;background:#0d1117;font-family:'Courier New',monospace;color:#e2e8f0;">
  <div style="max-width:640px;margin:0 auto;background:#161b22;border-radius:8px;
              border:1px solid #30363d;overflow:hidden;">
    <div style="background:#238636;padding:14px 24px;display:flex;align-items:center;">
      <span style="font-size:20px;">✅</span>
      <span style="font-size:17px;font-weight:bold;margin-left:10px;color:#fff;">
        Terraform Clean — No Drift
      </span>
    </div>
    <div style="padding:20px 24px;">
      <table style="width:100%;border-collapse:collapse;font-size:13px;">
        <tr><td style="color:#8b949e;padding:3px 0;width:160px;">Project</td>
            <td style="color:#58a6ff;font-weight:bold;">{project_id}</td></tr>
        <tr><td style="color:#8b949e;padding:3px 0;">Scanned at</td>
            <td style="color:#e2e8f0;">{ts}</td></tr>
        <tr><td style="color:#8b949e;padding:3px 0;">Total managed</td>
            <td style="color:#3fb950;font-weight:bold;">{total_resources} resources</td></tr>
      </table>
      <div style="margin-top:16px;border-top:1px solid #30363d;padding-top:16px;">
        <div style="color:#8b949e;font-size:11px;text-transform:uppercase;letter-spacing:1px;margin-bottom:8px;">
          Resources under Terraform control
        </div>
        <table style="width:100%;border-collapse:collapse;font-size:13px;">{rows}</table>
      </div>
      <div style="margin-top:20px;background:#0d1117;border-radius:6px;padding:12px;
                  border-left:3px solid #238636;font-size:12px;color:#3fb950;">
        All resources match configuration. No action required.
      </div>
    </div>
    <div style="padding:0 24px 16px;color:#484f58;font-size:11px;">
      Drift Detector v2.0 &nbsp;·&nbsp; GCP Terraform Adopt &nbsp;·&nbsp;
      <span style="color:#58a6ff;">terraform-gcp-adopt</span>
    </div>
  </div>
</body>
</html>"""
    return subject, html


def build_error_html(project_id: str, error: str, now: datetime) -> tuple[str, str]:
    ts = now.strftime("%Y-%m-%d %H:%M UTC")
    subject = f"❌ Terraform Plan Error — {project_id}"
    html = f"""<!DOCTYPE html>
<html>
<body style="margin:0;padding:24px;background:#0d1117;font-family:'Courier New',monospace;color:#e2e8f0;">
  <div style="max-width:620px;margin:0 auto;background:#161b22;border-radius:8px;
              border:1px solid #30363d;overflow:hidden;">
    <div style="background:#b91c1c;padding:14px 24px;">
      <span style="font-size:20px;">❌</span>
      <span style="font-size:17px;font-weight:bold;margin-left:10px;color:#fff;">Terraform Plan Error</span>
    </div>
    <div style="padding:20px 24px;">
      <table style="font-size:13px;border-collapse:collapse;">
        <tr><td style="color:#8b949e;width:120px;">Project</td><td style="color:#58a6ff;">{project_id}</td></tr>
        <tr><td style="color:#8b949e;">Time</td><td>{ts}</td></tr>
      </table>
      <div style="margin-top:16px;background:#0d1117;border-radius:6px;padding:14px;
                  border-left:3px solid #b91c1c;font-size:12px;color:#fca5a5;">
        <pre style="margin:0;white-space:pre-wrap;">{error[:2000]}</pre>
      </div>
    </div>
  </div>
</body>
</html>"""
    return subject, html


# ── Send via Mailgun ───────────────────────────────────────────────────────────

def send_email(subject: str, html: str) -> None:
    if not MAILGUN_API_KEY or not MAILGUN_DOMAIN:
        print(
            "WARNING: MAILGUN_API_KEY or MAILGUN_DOMAIN not set — skipping email",
            file=sys.stderr,
        )
        return

    resp = requests.post(
        f"{MAILGUN_API_BASE}/{MAILGUN_DOMAIN}/messages",
        auth=("api", MAILGUN_API_KEY),
        data={
            "from":    MAILGUN_FROM,
            "to":      ALERT_EMAIL,
            "subject": subject,
            "html":    html,
        },
        timeout=30,
    )
    resp.raise_for_status()
    print(f"✓ Email sent to {ALERT_EMAIL}: {subject}")


# ── Main ──────────────────────────────────────────────────────────────────────

def main() -> None:
    now = datetime.now(timezone.utc)
    print(f"[{now.isoformat()}] Drift detector v2 — project: {PROJECT_ID}")

    try:
        tf_init()
        plan_exit, plan_bin = tf_plan()
    except RuntimeError as e:
        subject, html = build_error_html(PROJECT_ID, str(e), now)
        send_email(subject, html)
        sys.exit(1)

    managed_changes: list[dict] = []
    if plan_exit == 2:
        managed_changes = parse_changes(plan_bin)
        for c in managed_changes:
            print(f"  {'|'.join(c['actions']):8s} {c['address']}")

    managed = get_managed_resources(TF_DIR)
    unmanaged = scan_unmanaged(PROJECT_ID, managed)

    if not managed_changes and not unmanaged:
        print("✓ All clear — no drift and no unmanaged resources")
        if ALWAYS_NOTIFY:
            subject, html = build_allclear_html(PROJECT_ID, {k: len(v) for k, v in managed.items()}, now)
            send_email(subject, html)
        sys.exit(0)

    subject, html = build_html(PROJECT_ID, managed_changes, unmanaged, now)
    send_email(subject, html)
    sys.exit(2)


if __name__ == "__main__":
    main()
