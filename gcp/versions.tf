terraform {
  required_version = ">= 1.5.7"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 5.0, < 7.0"
    }
  }
}

# Uses Application Default Credentials (gcloud auth application-default login,
# Cloud Shell, or the Infrastructure Manager service account). Every resource
# sets its project explicitly.
provider "google" {
  project = var.project_id != "" ? var.project_id : var.gcp_events_project_id
}
