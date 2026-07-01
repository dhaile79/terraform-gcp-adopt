output "instance_name" {
  value = google_compute_instance.main.name
}

output "internal_ip" {
  value = google_compute_instance.main.network_interface[0].network_ip
}

output "external_ip" {
  value = (
    length(google_compute_instance.main.network_interface[0].access_config) > 0
    ? google_compute_instance.main.network_interface[0].access_config[0].nat_ip
    : null
  )
}

output "self_link" {
  value = google_compute_instance.main.self_link
}
