output "job_name" {
  value = google_cloud_run_v2_job.drift_detector.name
}

output "registry_url" {
  value = "${var.region}-docker.pkg.dev/${var.project_id}/drift-detector/drift-detector"
}

output "scheduler_name" {
  value = google_cloud_scheduler_job.drift_detector.name
}
