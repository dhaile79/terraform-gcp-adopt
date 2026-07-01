provider "google" {
  credentials = var.credentials_file != "" ? file(var.credentials_file) : null
  project     = var.project_id
  region      = var.region
}

# ── Resources are imported here incrementally ─────────────────────────────────
# Run: python3 ../../scripts/generate-imports.py <project-id>
# Then follow the import workflow in the README.

# ── Drift detector ────────────────────────────────────────────────────────────
module "drift_detector" {
  count  = var.enable_drift_detector ? 1 : 0
  source = "../../modules/observability/drift_detector"

  project_id            = var.project_id
  region                = var.region
  zone                  = var.zone
  alert_email           = var.alert_email
  detector_image        = var.drift_detector_image
  mailgun_api_key       = var.mailgun_api_key
  mailgun_domain        = var.mailgun_domain
  mailgun_from          = var.mailgun_from
  mailgun_region        = "eu"   # change to "us" if your Mailgun account is US-based
  always_notify         = true
  service_account_email = "terraform-sa-${var.env_label}@${var.project_id}.iam.gserviceaccount.com"
  env_label             = var.env_label
  schedule              = var.drift_schedule

  bucket_name   = ""
  bq_dataset_id = ""
}
