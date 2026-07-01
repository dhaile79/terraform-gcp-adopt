#!/usr/bin/env bash
# bootstrap-project.sh — idempotent GCP project bootstrap for Terraform adoption.
# Safe to run multiple times. Creates only what is missing.
#
# Usage: bash scripts/bootstrap-project.sh <gcp-project-id>
# Example: bash scripts/bootstrap-project.sh my-gcp-project
#
# SA naming: derived from the last segment of the project ID.
#   my-gcp-project     → terraform-sa-dev
#   my-gcp-project-staging → terraform-sa-staging
#   my-gcp-project-prod    → terraform-sa-prod

set -euo pipefail

# ── Args ──────────────────────────────────────────────────────────────────────

PROJECT="${1:-}"
if [[ -z "$PROJECT" ]]; then
  echo "Usage: bash scripts/bootstrap-project.sh <gcp-project-id>" >&2
  exit 1
fi

# Derive environment suffix from last hyphen-separated segment of project ID
ENV_SUFFIX="${PROJECT##*-}"

STATE_BUCKET="as-${PROJECT}-tfstate"
SA_NAME="terraform-sa-${ENV_SUFFIX}"
SA_EMAIL="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"
CREDS_DIR="projects/${PROJECT}/credentials"
KEY_FILE="${CREDS_DIR}/${SA_NAME}-key.json"
TFVARS_FILE="projects/${PROJECT}/terraform.tfvars"
REGION="europe-west2"

REQUIRED_APIS=(
  "storage.googleapis.com"
  "bigquery.googleapis.com"
  "iam.googleapis.com"
  "cloudresourcemanager.googleapis.com"
  "compute.googleapis.com"
  "run.googleapis.com"
  "cloudfunctions.googleapis.com"
  "cloudbuild.googleapis.com"
  "eventarc.googleapis.com"
  "cloudscheduler.googleapis.com"
  "secretmanager.googleapis.com"
  "artifactregistry.googleapis.com"
  "cloudasset.googleapis.com"
)

# ── Production safety gate ─────────────────────────────────────────────────────

if [[ "$PROJECT" == *"prod"* ]]; then
  echo ""
  echo "⚠️  WARNING: You are targeting a PRODUCTION project: ${PROJECT}"
  echo "   Type the full project name to confirm: "
  read -r CONFIRM
  if [[ "$CONFIRM" != "$PROJECT" ]]; then
    echo "❌  Aborted — project name did not match."
    exit 1
  fi
fi

echo ""
echo "=== Bootstrap: ${PROJECT} ==="
echo ""

# ── Step 1: Verify project exists ────────────────────────────────────────────

echo "→ Verifying project exists..."
if ! gcloud projects describe "$PROJECT" --format="value(projectId)" &>/dev/null; then
  echo "❌  Project '${PROJECT}' not found or no access. Create it first:" >&2
  echo "    gcloud projects create ${PROJECT} --name='<Display Name>'" >&2
  exit 1
fi
echo "   ✓ Project ${PROJECT} found"

# ── Step 2: Enable required APIs (idempotent) ────────────────────────────────

echo "→ Checking required APIs..."
ENABLED_APIS=$(gcloud services list --project="$PROJECT" --format="value(config.name)" 2>/dev/null)

APIS_TO_ENABLE=()
for API in "${REQUIRED_APIS[@]}"; do
  if echo "$ENABLED_APIS" | grep -q "^${API}$"; then
    echo "   ✓ ${API}"
  else
    echo "   + ${API} (will enable)"
    APIS_TO_ENABLE+=("$API")
  fi
done

if [[ ${#APIS_TO_ENABLE[@]} -gt 0 ]]; then
  echo "→ Enabling APIs: ${APIS_TO_ENABLE[*]}"
  gcloud services enable "${APIS_TO_ENABLE[@]}" --project="$PROJECT"
  echo "   ✓ APIs enabled"
else
  echo "   ✓ All APIs already enabled"
fi

# ── Step 3: Create state GCS bucket if missing ────────────────────────────────

echo "→ Checking state bucket: gs://${STATE_BUCKET}..."
if gsutil ls "gs://${STATE_BUCKET}" &>/dev/null; then
  echo "   ✓ Bucket already exists"
else
  echo "   + Creating gs://${STATE_BUCKET}..."
  gcloud storage buckets create "gs://${STATE_BUCKET}" \
    --project="$PROJECT" \
    --location="$REGION" \
    --uniform-bucket-level-access
  gcloud storage buckets update "gs://${STATE_BUCKET}" --versioning
  echo "   ✓ Bucket created with versioning enabled"
fi

# ── Step 4: Create Terraform SA if missing ────────────────────────────────────

echo "→ Checking service account: ${SA_EMAIL}..."
if gcloud iam service-accounts describe "$SA_EMAIL" --project="$PROJECT" &>/dev/null; then
  echo "   ✓ Service account already exists"
else
  echo "   + Creating ${SA_NAME}..."
  gcloud iam service-accounts create "$SA_NAME" \
    --project="$PROJECT" \
    --display-name="Terraform SA (${ENV_SUFFIX})" \
    --description="Terraform service account for ${PROJECT}"
  echo "   ✓ Service account created"
fi

# ── Step 5: Bind IAM roles (idempotent — safe to re-run) ──────────────────────

echo "→ Binding IAM roles to ${SA_EMAIL}..."
ROLES=(
  "roles/storage.admin"
  "roles/bigquery.admin"
  "roles/iam.serviceAccountAdmin"
  "roles/secretmanager.admin"
  "roles/run.admin"
  "roles/cloudscheduler.admin"
  "roles/artifactregistry.admin"
  "roles/compute.admin"
  "roles/cloudfunctions.admin"
  "roles/eventarc.admin"
  "roles/cloudasset.viewer"
)

for ROLE in "${ROLES[@]}"; do
  gcloud projects add-iam-policy-binding "$PROJECT" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="$ROLE" \
    --condition=None \
    --format=none \
    --quiet 2>/dev/null
  echo "   ✓ ${ROLE}"
done

# Grant SA permission to assign itself to Cloud Run Jobs (required for drift detector)
gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/iam.serviceAccountUser" \
  --format=none --quiet 2>/dev/null || true
echo "   ✓ roles/iam.serviceAccountUser (actAs self)"

# Grant storage.objectAdmin scoped to state bucket only
gsutil iam ch "serviceAccount:${SA_EMAIL}:roles/storage.objectAdmin" \
  "gs://${STATE_BUCKET}" 2>/dev/null || true
echo "   ✓ roles/storage.objectAdmin on gs://${STATE_BUCKET}"

# ── Step 6: Download SA key if missing ────────────────────────────────────────

echo "→ Checking SA key..."
mkdir -p "$CREDS_DIR"

if [[ -f "$KEY_FILE" ]]; then
  echo "   ✓ Key already exists at ${KEY_FILE}"
else
  echo "   + Downloading key to ${KEY_FILE}..."
  gcloud iam service-accounts keys create "$KEY_FILE" \
    --iam-account="$SA_EMAIL" \
    --project="$PROJECT"
  chmod 600 "$KEY_FILE"
  echo "   ✓ Key downloaded"
fi

# ── Step 7: Write terraform.tfvars skeleton if missing ───────────────────────

echo "→ Checking terraform.tfvars..."
if [[ -f "$TFVARS_FILE" ]]; then
  echo "   ✓ terraform.tfvars already exists — not overwriting"
else
  mkdir -p "projects/${PROJECT}"
  cat > "$TFVARS_FILE" <<EOF
project_id            = "${PROJECT}"
region                = "${REGION}"
zone                  = "${REGION}-b"
credentials_file      = "credentials/${SA_NAME}-key.json"
env_label             = "${ENV_SUFFIX}"

enable_drift_detector = false
alert_email           = ""
drift_detector_image  = ""
EOF
  echo "   ✓ terraform.tfvars written — review and adjust before make init"
fi

# ── Done ──────────────────────────────────────────────────────────────────────

echo ""
echo "✅  Bootstrap complete for ${PROJECT}"
echo ""
echo "SA created : ${SA_EMAIL}"
echo "Key saved  : ${KEY_FILE}"
echo ""
echo "Next steps:"
echo "  1. Review projects/${PROJECT}/terraform.tfvars"
echo "  2. make init  PROJECT=${PROJECT}"
echo "  3. make plan  PROJECT=${PROJECT}"
echo "  4. Verify plan shows 0 to add, 0 to change, 0 to destroy"
echo "  5. Import existing resources one by one with make import"
echo ""
