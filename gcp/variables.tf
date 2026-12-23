# ---------------------------------------------------------------------------
# Connection (main.tf): everything the Atomity GCP wizard walks through by
# hand, except enabling the FOCUS billing export itself. Google offers no API
# or Terraform resource for that one-time console step.
# ---------------------------------------------------------------------------

variable "manage_connection" {
  description = "Create the connection resources (bucket, Atomity read access, daily export, backfill). Set false to deploy only automatic ingestion for a connection that was set up another way."
  type        = bool
  default     = true
}

variable "project_id" {
  description = "Project where Google created the FOCUS billing dataset (the wizard's billing project). The bucket, the export job and Atomity's read access are set up here."
  type        = string
  default     = ""

  validation {
    condition     = var.project_id == "" || can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "Use the project ID (not the number or display name)."
  }
}

variable "atomity_service_account" {
  description = "Atomity's service account email, shown in the Atomity wizard (Grant access step). It is only given read-only roles."
  type        = string
  default     = ""

  validation {
    condition     = var.atomity_service_account == "" || can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][a-z0-9-]{4,28}[a-z0-9]\\.iam\\.gserviceaccount\\.com$", var.atomity_service_account))
    error_message = "Use the service account email shown in the Atomity wizard."
  }
}

variable "bucket_name" {
  description = "Cloud Storage bucket for the Parquet export. Enter the same name in the Atomity wizard."
  type        = string
  default     = ""

  validation {
    condition     = var.bucket_name == "" || can(regex("^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$", var.bucket_name))
    error_message = "Use the bucket name without gs://."
  }
}

variable "create_bucket" {
  description = "Create the bucket. Set false to use an existing bucket in project_id."
  type        = bool
  default     = true
}

variable "bucket_location" {
  description = "Location of a created bucket. Keep it where the FOCUS dataset is (EU in the wizard)."
  type        = string
  default     = "EU"
}

variable "retention_days" {
  description = "Days export files stay in a created bucket. Atomity imports them well before that; 0 keeps them forever."
  type        = number
  default     = 90

  validation {
    condition     = var.retention_days >= 0 && floor(var.retention_days) == var.retention_days
    error_message = "Use a whole number of days, or 0."
  }
}

variable "delete_bucket_contents_on_destroy" {
  description = "Allow terraform destroy to delete a created bucket that still holds export files."
  type        = bool
  default     = false
}

variable "export_prefix" {
  description = "Folder inside the bucket the export writes to. Enter the same value in the Atomity wizard."
  type        = string
  default     = "atomity-billing-export"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$", var.export_prefix))
    error_message = "Use a folder name such as atomity-billing-export, without leading or trailing slashes."
  }
}

variable "focus_dataset" {
  description = "FOCUS dataset Google created in project_id (BigQuery, starts with gcp_billing_immutable_)."
  type        = string
  default     = ""

  validation {
    condition     = var.focus_dataset == "" || (length(var.focus_dataset) <= 1024 && can(regex("^[A-Za-z0-9_]+$", var.focus_dataset)))
    error_message = "Use the dataset name only, without the project."
  }
}

variable "focus_table" {
  description = "FOCUS table inside focus_dataset (starts with gcp_billing_export_focus_)."
  type        = string
  default     = ""

  validation {
    condition     = var.focus_table == "" || (length(var.focus_table) <= 1024 && can(regex("^[A-Za-z0-9_]+$", var.focus_table)))
    error_message = "Use the table name only."
  }
}

variable "focus_dataset_location" {
  description = "BigQuery location of the FOCUS dataset. The daily export and the backfill run there."
  type        = string
  default     = "EU"
}

variable "export_schedule" {
  description = "Schedule of the daily export, in BigQuery Data Transfer syntax."
  type        = string
  default     = "every 24 hours"
}

variable "backfill_days" {
  description = "Days of history exported once when the module is first applied. 0 skips the backfill. Changing it runs a new backfill."
  type        = number
  default     = 90

  validation {
    condition     = var.backfill_days >= 0 && var.backfill_days <= 1095 && floor(var.backfill_days) == var.backfill_days
    error_message = "Use a whole number of days between 0 and 1095."
  }
}

variable "organization_id" {
  description = "Numeric organization ID. When set, Atomity's inventory and metrics read access is granted on the organization (every project) instead of on project_id only."
  type        = string
  default     = ""

  validation {
    condition     = var.organization_id == "" || can(regex("^[0-9]{6,20}$", var.organization_id))
    error_message = "Use the numeric organization ID from IAM -> Settings."
  }
}

# ---------------------------------------------------------------------------
# Automatic ingestion (events.tf). Leave these empty on the first apply. Then
# register automatic ingestion in Atomity (the wizard's last step, or the
# account's edit button), paste the values it shows, and apply again. The
# resource names derive from the connection ID, so a replacement binding
# updates the same subscription in place.
# ---------------------------------------------------------------------------

variable "gcp_events_webhook_url" {
  description = "Atomity GCP webhook endpoint. Also the OIDC token audience. Empty leaves automatic ingestion off."
  type        = string
  default     = ""

  validation {
    condition = var.gcp_events_webhook_url == "" || can(regex(
      "^https://[A-Za-z0-9.-]+(:[0-9]+)?/api/v1/webhooks/gcp/[0-9a-fA-F-]{36}$",
      var.gcp_events_webhook_url,
    ))
    error_message = "Use the HTTPS GCP event endpoint returned by Atomity registration."
  }
}

variable "gcp_events_project_id" {
  description = "Project for the topic, subscription and push service account, as returned by Atomity. Empty means project_id."
  type        = string
  default     = ""

  validation {
    condition     = var.gcp_events_project_id == "" || can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.gcp_events_project_id))
    error_message = "Use the project ID (not the number or display name)."
  }
}

variable "gcp_events_bucket" {
  description = "Bucket the notifications watch, as returned by Atomity. Empty means bucket_name."
  type        = string
  default     = ""

  validation {
    condition     = var.gcp_events_bucket == "" || can(regex("^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$", var.gcp_events_bucket))
    error_message = "Use the bucket name without gs://."
  }
}

variable "gcp_events_object_prefix" {
  description = "Prefix with a trailing slash, as returned by Atomity (object_name_prefix). Empty means export_prefix."
  type        = string
  default     = ""

  validation {
    condition     = var.gcp_events_object_prefix == "" || can(regex("^[^/].*/$", var.gcp_events_object_prefix))
    error_message = "Use the object_name_prefix returned by Atomity, ending in '/'."
  }
}

variable "gcp_events_push_service_account" {
  description = "Email of the service account Pub/Sub signs push tokens as. Atomity accepts tokens for this account only."
  type        = string
  default     = ""

  validation {
    condition = var.gcp_events_push_service_account == "" || can(regex(
      "^atomity-push-[0-9a-f]{8}@[a-z][a-z0-9-]{4,28}[a-z0-9]\\.iam\\.gserviceaccount\\.com$",
      var.gcp_events_push_service_account,
    ))
    error_message = "Use the push_service_account returned by Atomity registration."
  }
}

variable "gcp_events_topic" {
  description = "Pub/Sub topic name (short name) returned by Atomity."
  type        = string
  default     = ""

  validation {
    condition     = var.gcp_events_topic == "" || can(regex("^atomity-billing-[0-9a-f]{8}$", var.gcp_events_topic))
    error_message = "Use the topic name returned by Atomity registration."
  }
}

variable "gcp_events_subscription" {
  description = "Pub/Sub subscription name (short name) returned by Atomity."
  type        = string
  default     = ""

  validation {
    condition     = var.gcp_events_subscription == "" || can(regex("^atomity-billing-[0-9a-f]{8}-push$", var.gcp_events_subscription))
    error_message = "Use the subscription name returned by Atomity registration."
  }
}

variable "gcp_events_binding_id" {
  description = "Atomity binding ID. Names the small file this module writes to confirm delivery."
  type        = string
  default     = ""

  validation {
    condition     = var.gcp_events_binding_id == "" || can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.gcp_events_binding_id))
    error_message = "Use the binding_id returned by Atomity registration."
  }
}

variable "gcp_events_kms_key_name" {
  description = "Optional Cloud KMS key for the topics. Messages only carry object names and metadata."
  type        = string
  default     = null
}

variable "gcp_events_max_delivery_attempts" {
  description = "Deliveries before a message is moved to the dead-letter topic. At the 600s maximum backoff, 50 covers roughly 8 hours of Atomity being unreachable."
  type        = number
  default     = 50

  validation {
    condition     = var.gcp_events_max_delivery_attempts >= 5 && var.gcp_events_max_delivery_attempts <= 100
    error_message = "Pub/Sub allows 5 to 100 delivery attempts."
  }
}
