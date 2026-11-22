terraform {
  required_version = ">= 1.6"
  required_providers {
    google = { source = "hashicorp/google", version = "~> 6.0" }
  }
  # Partial configuration: bucket and prefix come from the instance repo (-backend-config flags).
  # Authentication is the workflow's Workload Identity Federation login; no key file is ever used.
  backend "gcs" {}
}

provider "google" {
  project = var.project
  zone    = var.zone
}
