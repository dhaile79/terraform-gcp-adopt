resource "google_bigquery_dataset" "main" {
  dataset_id                 = var.dataset_id
  friendly_name              = var.dataset_id
  description                = "${var.dataset_id} — managed by Terraform"
  location                   = var.location
  project                    = var.project_id
  delete_contents_on_destroy = false

  labels = {
    env        = var.env_label
    managed-by = "terraform"
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [labels]
  }
}
