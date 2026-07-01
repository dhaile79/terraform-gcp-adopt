resource "google_storage_bucket" "main" {
  name          = var.bucket_name
  project       = var.project_id
  location      = var.region
  storage_class = var.storage_class

  uniform_bucket_level_access = true

  versioning {
    enabled = true
  }

  dynamic "lifecycle_rule" {
    for_each = var.age_to_nearline > 0 ? [1] : []
    content {
      action {
        type          = "SetStorageClass"
        storage_class = "NEARLINE"
      }
      condition { age = var.age_to_nearline }
    }
  }

  dynamic "lifecycle_rule" {
    for_each = var.age_to_coldline > 0 ? [1] : []
    content {
      action {
        type          = "SetStorageClass"
        storage_class = "COLDLINE"
      }
      condition { age = var.age_to_coldline }
    }
  }

  dynamic "lifecycle_rule" {
    for_each = var.age_to_archive > 0 ? [1] : []
    content {
      action {
        type          = "SetStorageClass"
        storage_class = "ARCHIVE"
      }
      condition { age = var.age_to_archive }
    }
  }

  lifecycle_rule {
    action { type = "Delete" }
    condition { num_newer_versions = var.num_newer_versions }
  }

  labels = {
    env        = var.env_label
    purpose    = var.purpose_label
    managed-by = "terraform"
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [labels]
  }
}

# Optional: dedicated gcsfuse SA for VM-backed SFTP projects.
# Set enable_gcsfuse_sa = true only when a VM mounts this bucket via gcsfuse.
resource "google_service_account" "gcsfuse_sa" {
  count        = var.enable_gcsfuse_sa ? 1 : 0
  account_id   = var.gcsfuse_sa_account_id
  display_name = "gcsfuse SA — ${var.bucket_name}"
  project      = var.project_id

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_storage_bucket_iam_member" "gcsfuse_sa_binding" {
  count  = var.enable_gcsfuse_sa ? 1 : 0
  bucket = google_storage_bucket.main.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.gcsfuse_sa[0].email}"
}
