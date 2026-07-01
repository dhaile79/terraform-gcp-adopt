variable "project_id"       { type = string }
variable "region"           { type = string; default = "europe-west2" }
variable "zone"             { type = string; default = "europe-west2-a" }
variable "env_label"        { type = string; default = "dev" }
variable "credentials_file" { type = string; default = "" }

# Drift detector
variable "enable_drift_detector" { type = bool;   default = false }
variable "drift_detector_image"  { type = string; default = "" }
variable "drift_schedule"        { type = string; default = "0 */6 * * *" }
variable "alert_email"           { type = string; default = "" }

# Mailgun (set in terraform.tfvars.local — never commit)
variable "mailgun_api_key" { type = string; default = ""; sensitive = true }
variable "mailgun_domain"  { type = string; default = "" }
variable "mailgun_from"    { type = string; default = "" }
