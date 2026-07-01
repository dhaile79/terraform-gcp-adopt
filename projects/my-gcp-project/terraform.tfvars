# ── Project identity ──────────────────────────────────────────────────────────
project_id = "my-gcp-project"
region     = "europe-west2"
zone       = "europe-west2-a"
env_label  = "dev"

# SA key path — gitignored, engineer places this file locally
credentials_file = "credentials/terraform-sa-dev.json"

# ── Drift detector ────────────────────────────────────────────────────────────
enable_drift_detector = false
drift_detector_image  = ""   # fill after: make build-detector PROJECT=my-gcp-project
alert_email           = "your-team@example.com"
drift_schedule        = "0 */6 * * *"

# Mailgun — leave empty here; set real values in terraform.tfvars.local (gitignored)
mailgun_api_key = ""
mailgun_domain  = ""
mailgun_from    = ""
