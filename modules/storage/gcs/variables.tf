variable "project_id"  { type = string }
variable "region"      { type = string }
variable "bucket_name" { type = string }
variable "env_label"   { type = string }

variable "purpose_label" {
  type    = string
  default = "storage"
}

variable "storage_class" {
  type    = string
  default = "STANDARD"
}

variable "enable_gcsfuse_sa" {
  description = "Create a dedicated gcsfuse service account. Only needed for VM-backed SFTP projects."
  type        = bool
  default     = false
}

variable "gcsfuse_sa_account_id" {
  type    = string
  default = "gcsfuse-sa"
}

variable "age_to_nearline" {
  type    = number
  default = 0
}

variable "age_to_coldline" {
  type    = number
  default = 0
}

variable "age_to_archive" {
  type    = number
  default = 0
}

variable "num_newer_versions" {
  type    = number
  default = 3
}
