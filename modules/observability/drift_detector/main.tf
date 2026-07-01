# ── Artifact Registry ─────────────────────────────────────────────────────────

resource "google_artifact_registry_repository" "drift_detector" {
  project       = var.project_id
  location      = var.region
  repository_id = "drift-detector"
  format        = "DOCKER"
  description   = "Drift detector container images"

  lifecycle {
    prevent_destroy = true
  }
}

# ── Cloud Run Job ─────────────────────────────────────────────────────────────

resource "google_cloud_run_v2_job" "drift_detector" {
  project  = var.project_id
  name     = "terraform-drift-detector"
  location = var.region

  template {
    template {
      service_account = var.service_account_email
      max_retries     = 1
      timeout         = "600s"

      containers {
        image = var.detector_image

        resources {
          limits = {
            cpu    = "1"
            memory = "512Mi"
          }
        }

        # ── Detector config ────────────────────────────────────────────────────
        env {
          name  = "PROJECT_ID"
          value = var.project_id
        }
        env {
          name  = "ALERT_EMAIL"
          value = var.alert_email
        }
        env {
          name  = "TF_DIR"
          value = "/app/projects/${var.project_id}"
        }

        # ── Behaviour ──────────────────────────────────────────────────────────
        env {
          name  = "ALWAYS_NOTIFY"
          value = var.always_notify ? "true" : "false"
        }

        # ── Mailgun — set via Cloud Run env vars after deployment ──────────────
        # Populate: MAILGUN_API_KEY, MAILGUN_DOMAIN, MAILGUN_FROM, MAILGUN_REGION
        env {
          name  = "MAILGUN_API_KEY"
          value = var.mailgun_api_key
        }
        env {
          name  = "MAILGUN_DOMAIN"
          value = var.mailgun_domain
        }
        env {
          name  = "MAILGUN_FROM"
          value = var.mailgun_from
        }
        env {
          name  = "MAILGUN_REGION"
          value = var.mailgun_region
        }

        # ── Terraform pass-through vars ────────────────────────────────────────
        env {
          name  = "TF_VAR_project_id"
          value = var.project_id
        }
        env {
          name  = "TF_VAR_region"
          value = var.region
        }
        env {
          name  = "TF_VAR_zone"
          value = var.zone
        }
        env {
          name  = "TF_VAR_credentials_file"
          value = ""
        }
        env {
          name  = "TF_VAR_env_label"
          value = var.env_label
        }
        env {
          name  = "TF_VAR_enable_drift_detector"
          value = "true"
        }
        env {
          name  = "TF_VAR_alert_email"
          value = var.alert_email
        }
        env {
          name  = "TF_VAR_drift_detector_image"
          value = var.detector_image
        }
        env {
          name  = "TF_VAR_bucket_name"
          value = var.bucket_name
        }
        env {
          name  = "TF_VAR_bq_dataset_id"
          value = var.bq_dataset_id
        }
      }
    }
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = all
  }

  depends_on = [google_artifact_registry_repository.drift_detector]
}

# ── Cloud Scheduler ───────────────────────────────────────────────────────────

resource "google_cloud_scheduler_job" "drift_detector" {
  project   = var.project_id
  region    = var.region
  name      = "trigger-drift-detector"
  schedule  = var.schedule
  time_zone = "Europe/London"

  http_target {
    http_method = "POST"
    uri = join("", [
      "https://run.googleapis.com/v2/projects/",
      var.project_id,
      "/locations/",
      var.region,
      "/jobs/",
      google_cloud_run_v2_job.drift_detector.name,
      ":run"
    ])

    oauth_token {
      service_account_email = var.service_account_email
      scope                 = "https://www.googleapis.com/auth/cloud-platform"
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}
