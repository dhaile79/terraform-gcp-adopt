variable "project_id"            { type = string }
variable "region"                { type = string }
variable "zone"                  { type = string }
variable "alert_email"           { type = string }
variable "detector_image"        { type = string }
variable "service_account_email" { type = string }
variable "env_label"             { type = string }
variable "bucket_name"           { type = string }
variable "bq_dataset_id"         { type = string }

# Mailgun — leave empty here; set via Cloud Run env vars or tfvars per project
variable "mailgun_api_key" {
  type    = string
  default = ""
  sensitive = true
}
variable "mailgun_domain" {
  type    = string
  default = ""
}
variable "mailgun_from" {
  type    = string
  default = ""
}
variable "mailgun_region" {
  description = "us or eu"
  type        = string
  default     = "eu"
}

variable "always_notify" {
  description = "Send an all-clear email even when no drift is detected (heartbeat)"
  type        = bool
  default     = false
}

variable "schedule" {
  description = "Cron schedule (Europe/London timezone)"
  type        = string
  default     = "0 */6 * * *"
}

variable "tf_enable_vm" {
  type    = bool
  default = false
}

variable "tf_enable_gcs" {
  type    = bool
  default = false
}

variable "tf_enable_bigquery" {
  type    = bool
  default = false
}

variable "tf_enable_functions" {
  type    = bool
  default = false
}
