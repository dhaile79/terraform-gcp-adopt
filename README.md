# terraform-gcp-adopt

**Production-safe framework for bringing existing GCP infrastructure under Terraform control.**

Designed for teams with live GCP projects that were built outside Terraform — VMs, buckets, firewall rules, BigQuery datasets — and need to adopt them safely without ever destroying what's running.

> **Safe by design:** `prevent_destroy = true` on every imported resource. `make apply` runs a destroy-gate before any change reaches GCP. There is no `make destroy` target.

---

## Why this exists

Adopting Terraform on a live project is risky. The naive path — write resource blocks, run `terraform apply` — will destroy things that already exist. This repo solves that with:

- A bulk import workflow that scans GCP and generates safe resource config automatically
- A lifecycle guard (`prevent_destroy = true` + `ignore_changes = all`) injected into every imported resource
- A destroy-gate script that blocks `make apply` if the plan contains any delete action
- A drift detector that emails you when config and live infrastructure diverge

---

## Import workflow

![Import workflow](docs/images/make_import_new_project_flow.png)

1. `generate-imports.py` scans the live GCP project (VMs, buckets, BQ datasets, firewall rules)
2. `terraform plan -generate-config-out` reads the import blocks and generates HCL resource config by querying GCP
3. `post-process-imports.py` injects `prevent_destroy = true` and `ignore_changes = all` into every resource
4. `make apply` imports everything into state — zero destroys, zero modifications

---

## Plan / apply safety gate

![Plan/apply destroy gate](docs/images/make_plan_apply_destroy_gate.png)

Every `make plan` and `make apply`:

1. Backs up TF state to GCS before touching anything
2. Runs `terraform plan`
3. Passes the plan JSON through `check-no-destroy.py` — if any delete action is found, the process exits immediately and nothing is applied

---

## Drift detector

![Drift detector workflow](docs/images/drift_detector_workflow.png)

A Cloud Run Job runs on a schedule (default: every 6 hours). It:

1. Runs `terraform plan` against live GCP — catches managed resources that have drifted from config
2. Scans Cloud Asset Inventory — catches GCP resources that exist but are not in Terraform state at all
3. Emails a report via Mailgun:
   - 🔴 **Red** — drift or unmanaged resources found, with exact `make import` commands to fix
   - ✅ **Green** — heartbeat confirming everything is clean and the pipeline is alive

### Trigger on demand

Any engineer can trigger a drift check without waiting for the schedule:

```bash
# Option 1 — Makefile (waits for result)
make run-detector PROJECT=my-gcp-project

# Option 2 — gcloud
gcloud run jobs execute terraform-drift-detector \
  --project=my-gcp-project \
  --region=europe-west2

# Option 3 — HTTP (curl / Postman)
curl -s -X POST \
  "https://run.googleapis.com/v2/projects/my-gcp-project/locations/europe-west2/jobs/terraform-drift-detector:run" \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  -H "Content-Type: application/json" -d "{}"

# Option 4 — Force the Cloud Scheduler to fire now
gcloud scheduler jobs run trigger-drift-detector \
  --project=my-gcp-project \
  --location=europe-west2
```

---

## Repository structure

```
terraform-gcp-adopt/
├── Makefile                             ← All operations go through here
├── .gitignore                           ← Blocks credentials, state, *.tfvars.local
├── scripts/
│   ├── bootstrap-project.sh            ← One-time GCP setup (SA, state bucket, APIs)
│   ├── generate-imports.py             ← Scans GCP → writes TF 1.5+ import blocks
│   ├── post-process-imports.py         ← Injects prevent_destroy + ignore_changes
│   ├── check-no-destroy.py             ← Destroy-gate: blocks apply on any delete
│   └── drift-detector/
│       ├── detect.py                   ← tf plan + CAI scan + Mailgun email
│       ├── Dockerfile                  ← Cloud Run Job image (parameterised by PROJECT_ID)
│       └── requirements.txt
├── modules/
│   ├── observability/drift_detector/   ← Cloud Run Job + Cloud Scheduler + Artifact Registry
│   ├── storage/gcs/                    ← GCS bucket module
│   ├── storage/bigquery/               ← BigQuery dataset module
│   └── compute/vm/                     ← Compute instance module
└── projects/
    └── my-gcp-project/                 ← Template — copy and rename for each project
        ├── backend.tf                  ← GCS remote state
        ├── main.tf                     ← Module wiring
        ├── variables.tf
        ├── outputs.tf
        └── terraform.tfvars            ← Committed — no secrets
```

---

## Engineer onboarding (~30 min)

### Prerequisites

- `terraform` >= 1.9 — [install](https://developer.hashicorp.com/terraform/install)
- `gcloud` CLI — `gcloud auth application-default login`
- `bq` CLI (bundled with gcloud)
- Python 3.10+
- A Terraform service account key for the project (placed locally, never committed)

### Step 1 — Clone and place your SA key

```bash
git clone git@github.com:dhaile79/terraform-gcp-adopt.git
cd terraform-gcp-adopt

mkdir -p projects/my-gcp-project/credentials
cp ~/Downloads/terraform-sa-key.json \
   projects/my-gcp-project/credentials/terraform-sa-key.json
```

### Step 2 — Add sensitive vars (gitignored)

Create `projects/my-gcp-project/terraform.tfvars.local`:

```hcl
mailgun_api_key = "your-mailgun-api-key"
mailgun_domain  = "yourdomain.com"
mailgun_from    = "Terraform Drift <postmaster@yourdomain.com>"
```

### Step 3 — Init and verify

```bash
make init PROJECT=my-gcp-project
make plan PROJECT=my-gcp-project
# Expected: No changes. Your infrastructure matches the configuration.
```

Stop here unless you have changes to deploy.

---

## Adopting a new GCP project

### Step 1 — Bootstrap GCP prerequisites

Creates the GCS state bucket, Terraform service account, and enables required APIs. Idempotent — safe to re-run.

```bash
bash scripts/bootstrap-project.sh my-gcp-project
```

### Step 2 — Create project scaffold

```bash
cp -r projects/my-gcp-project projects/new-project-id
# Edit backend.tf and terraform.tfvars — update project_id, region, bucket name
```

### Step 3 — Init

```bash
make init PROJECT=new-project-id
```

### Step 4 — Scan existing resources

```bash
python3 scripts/generate-imports.py new-project-id
```

Produces:
- `projects/new-project-id/imports.tf` — VMs, GCS buckets, BigQuery datasets
- `projects/new-project-id/imports-firewalls.tf` — firewall rules + stopped VMs

### Step 5 — Generate HCL config

Terraform reads the import blocks and queries GCP to build the resource definitions:

```bash
cd projects/new-project-id

terraform plan -generate-config-out=generated_imports.tf
terraform plan -generate-config-out=generated_firewalls.tf
```

> **Firewall tip:** The Google provider sometimes generates conflicting empty attributes. Strip them:
> ```bash
> sed -i '' '/source_service_accounts = \[\]/d' generated_firewalls.tf
> sed -i '' '/target_service_accounts = \[\]/d' generated_firewalls.tf
> sed -i '' '/source_tags[[:space:]]*= \[\]/d'  generated_firewalls.tf
> sed -i '' '/target_tags[[:space:]]*= \[\]/d'  generated_firewalls.tf
> ```

### Step 6 — Inject safety lifecycle

```bash
python3 ../../scripts/post-process-imports.py generated_imports.tf
python3 ../../scripts/post-process-imports.py generated_firewalls.tf
```

Every resource gets:

```hcl
lifecycle {
  prevent_destroy = true
  ignore_changes  = all
}
```

### Step 7 — Apply

```bash
rm imports.tf imports-firewalls.tf
cd ../..
make plan  PROJECT=new-project-id   # Must show: N to import, 0 to add, 0 to change, 0 to destroy
make apply PROJECT=new-project-id
```

### Step 8 — Verify

```bash
make plan PROJECT=new-project-id
# Expected: No changes. Your infrastructure matches the configuration.
```

---

## Enabling the drift detector

### 1. Build and push the Docker image

```bash
make build-detector PROJECT=my-gcp-project
```

### 2. Enable in terraform.tfvars

```hcl
enable_drift_detector = true
drift_detector_image  = "europe-west2-docker.pkg.dev/my-gcp-project/drift-detector/drift-detector:latest"
alert_email           = "your-team@example.com"
```

### 3. Add Mailgun credentials to terraform.tfvars.local (gitignored)

```hcl
mailgun_api_key = "your-key"
mailgun_domain  = "yourdomain.com"
mailgun_from    = "Terraform Drift <postmaster@yourdomain.com>"
```

Set `mailgun_region = "us"` in `main.tf` if your Mailgun account is US-based (default is EU).

### 4. Apply

```bash
make apply PROJECT=my-gcp-project
```

The Cloud Scheduler job `trigger-drift-detector` is created automatically, firing on `0 */6 * * *` (Europe/London by default — edit `modules/observability/drift_detector/main.tf` to change timezone).

---

## Safety model

| Guard | What it prevents |
|-------|-----------------|
| `prevent_destroy = true` on all adopted resources | Terraform cannot plan a destroy for any imported resource |
| `check-no-destroy.py` runs before every apply | Blocks apply entirely if the plan contains any delete action |
| No `make destroy` target | Destruction requires deliberate PR → review → manual steps |
| State backup before every plan/apply | Saved to `gs://as-{project}-tfstate/backups/{timestamp}.tfstate` |
| `terraform.tfvars.local` pattern | API keys and sensitive values are never committed |
| `credentials/` gitignored | SA keys never enter git history |

### Intentional deletion workflow

1. Remove `prevent_destroy = true` from the resource's lifecycle block in a PR
2. Get the PR reviewed and merged
3. Run `make apply` — `check-no-destroy.py` will still catch unexpected deletes
4. Open a second PR to remove the resource block from the `.tf` files

---

## Resource types supported

| GCP resource | Terraform type | Notes |
|---|---|---|
| Compute instances | `google_compute_instance` | GKE nodes (`gke-` prefix) auto-excluded |
| GCS buckets | `google_storage_bucket` | System buckets auto-excluded |
| BigQuery datasets | `google_bigquery_dataset` | |
| Firewall rules | `google_compute_firewall` | GKE/k8s rules (`k8s-`, `gke-`) auto-excluded |
| Cloud Run Jobs | `google_cloud_run_v2_job` | Drift detector itself |
| Cloud Scheduler | `google_cloud_scheduler_job` | Drift trigger |
| Artifact Registry | `google_artifact_registry_repository` | Drift detector image repo |

---

## Makefile reference

```
make init            PROJECT=<name>   Initialise Terraform backend
make plan            PROJECT=<name>   Backup state → plan → destroy-gate
make apply           PROJECT=<name>   Backup state → plan → destroy-gate → apply
make import          PROJECT=<name> RESOURCE=<tf-addr> ID=<gcp-id>
make drift           PROJECT=<name>   Exit 2 if drift found (CI-friendly)
make rollback        PROJECT=<name> BACKUP=<timestamp>
make build-detector  PROJECT=<name>   Build + push drift detector image
make run-detector    PROJECT=<name>   Trigger Cloud Run Job, wait for result
make destroy                          DISABLED — prints instructions, exits 1
```

---

## Requirements

- Terraform >= 1.9
- Google Cloud SDK (`gcloud`, `bq`)
- Python >= 3.10
- Docker (for drift detector image builds)
- A Mailgun account for drift email alerts (free tier works)
