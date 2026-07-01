variable "project_id"  { type = string }
variable "zone"        { type = string }
variable "vm_name"     { type = string }
variable "network"     { type = string }
variable "env_label"   { type = string }

variable "subnetwork" {
  type    = string
  default = ""
}

variable "machine_type" {
  type    = string
  default = "e2-micro"
}

variable "disk_size_gb" {
  type    = number
  default = 10
}

variable "disk_type" {
  type    = string
  default = "pd-standard"
}

variable "enable_external_ip" {
  description = "Attach an ephemeral external IP. Disable to save cost and reduce attack surface."
  type        = bool
  default     = false
}

variable "service_account_email" {
  description = "SA email to attach. Empty string = no SA attached."
  type        = string
  default     = ""
}

variable "service_account_scopes" {
  type    = list(string)
  default = ["https://www.googleapis.com/auth/cloud-platform"]
}

variable "network_tags" {
  type    = list(string)
  default = []
}

variable "purpose_label" {
  type    = string
  default = "compute"
}

variable "extra_metadata" {
  type    = map(string)
  default = {}
}
