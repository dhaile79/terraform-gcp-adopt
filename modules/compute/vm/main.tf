resource "google_compute_instance" "main" {
  name         = var.vm_name
  machine_type = var.machine_type
  zone         = var.zone
  project      = var.project_id

  tags = var.network_tags

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = var.disk_size_gb
      type  = var.disk_type
    }
  }

  network_interface {
    network    = var.network
    subnetwork = var.subnetwork

    # No access_config = no external IP (cheaper, more secure)
    dynamic "access_config" {
      for_each = var.enable_external_ip ? [1] : []
      content {}
    }
  }

  dynamic "service_account" {
    for_each = var.service_account_email != "" ? [1] : []
    content {
      email  = var.service_account_email
      scopes = var.service_account_scopes
    }
  }

  metadata = merge(
    { enable-oslogin = "TRUE" },
    var.extra_metadata
  )

  labels = {
    env        = var.env_label
    purpose    = var.purpose_label
    managed-by = "terraform"
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [
      boot_disk[0].initialize_params[0].image,
      service_account,
      labels,
      metadata,
    ]
  }
}
