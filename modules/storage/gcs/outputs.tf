output "bucket_name" {
  value = google_storage_bucket.main.name
}

output "bucket_self_link" {
  value = google_storage_bucket.main.self_link
}

output "gcsfuse_sa_email" {
  value = var.enable_gcsfuse_sa ? google_service_account.gcsfuse_sa[0].email : null
}
