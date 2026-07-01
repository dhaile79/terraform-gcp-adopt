terraform {
  backend "gcs" {
    bucket = "as-my-gcp-project-tfstate"
    prefix = "terraform/state"
  }
}
