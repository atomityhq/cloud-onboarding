# Automatic ingestion for GCP, the equivalent of aws/events.tf (S3 -> SNS ->
# HTTPS) and azure/eventgrid.tf (Blob -> Event Grid -> webhook):
#
#   GCS OBJECT_FINALIZE under the export prefix
#     -> Pub/Sub topic
#     -> push subscription, authenticated with an OIDC token for the push
#        service account, audience = the Atomity webhook URL
#     -> Atomity ingests the new Parquet files
#
# There is no shared secret. Atomity verifies Google's signature on the token,
# its audience and its service account email. Everything here lives in the
# customer's project; Atomity gets no access to it.
#
# Off until gcp_events_webhook_url is set (second apply, after registering in
# Atomity).

locals {
  gcp_events_enabled = var.gcp_events_webhook_url != ""

  events_project = var.gcp_events_project_id != "" ? var.gcp_events_project_id : var.project_id
  events_bucket  = var.gcp_events_bucket != "" ? var.gcp_events_bucket : var.bucket_name
  events_prefix  = var.gcp_events_object_prefix != "" ? var.gcp_events_object_prefix : "${local.export_prefix}/"

  # The bucket created by main.tf is in project_id. Otherwise look it up: it
  # may live in another project than the Pub/Sub topic.
  events_bucket_created = var.manage_connection && var.create_bucket && local.events_bucket == var.bucket_name
  events_bucket_project = local.gcp_events_enabled ? (
    local.events_bucket_created ? var.project_id : data.google_storage_bucket.billing[0].project
  ) : ""

  pubsub_agent = local.gcp_events_enabled ? "serviceAccount:service-${data.google_project.events[0].number}@gcp-sa-pubsub.iam.gserviceaccount.com" : ""
}

resource "terraform_data" "events_inputs" {
  count = local.gcp_events_enabled ? 1 : 0

  lifecycle {
    precondition {
      condition = alltrue([
        local.events_project != "",
        local.events_bucket != "",
        var.gcp_events_push_service_account != "",
        var.gcp_events_topic != "",
        var.gcp_events_subscription != "",
        var.gcp_events_binding_id != "",
      ])
      error_message = "Paste every gcp_events_* value Atomity showed after registering automatic ingestion."
    }
  }
}

data "google_project" "events" {
  count = local.gcp_events_enabled ? 1 : 0

  project_id = local.events_project
}

data "google_storage_bucket" "billing" {
  count = local.gcp_events_enabled && !local.events_bucket_created ? 1 : 0

  name = local.events_bucket
}

# Cloud Storage publishes the notifications as the service agent of the
# bucket's project.
data "google_storage_project_service_account" "gcs" {
  count = local.gcp_events_enabled ? 1 : 0

  project = local.events_bucket_project

  depends_on = [google_project_service.connection]
}

resource "google_project_service" "pubsub" {
  count = local.gcp_events_enabled ? 1 : 0

  project            = local.events_project
  service            = "pubsub.googleapis.com"
  disable_on_destroy = false

  depends_on = [terraform_data.events_inputs]
}

# Identity of the push requests. It needs no roles of its own.
resource "google_service_account" "push" {
  count = local.gcp_events_enabled ? 1 : 0

  project      = local.events_project
  account_id   = split("@", var.gcp_events_push_service_account)[0]
  display_name = "Atomity billing push"
  description  = "Pub/Sub signs push requests to Atomity as this account."
}

resource "google_pubsub_topic" "billing" {
  count = local.gcp_events_enabled ? 1 : 0

  project      = local.events_project
  name         = var.gcp_events_topic
  kms_key_name = var.gcp_events_kms_key_name

  depends_on = [google_project_service.pubsub]
}

resource "google_pubsub_topic" "dead_letter" {
  count = local.gcp_events_enabled ? 1 : 0

  project      = local.events_project
  name         = "${var.gcp_events_topic}-dead-letter"
  kms_key_name = var.gcp_events_kms_key_name

  message_retention_duration = "1209600s"

  depends_on = [google_project_service.pubsub]
}

# Keeps undeliverable notifications for inspection (14 days).
resource "google_pubsub_subscription" "dead_letter" {
  count = local.gcp_events_enabled ? 1 : 0

  project = local.events_project
  name    = "${var.gcp_events_topic}-dead-letter"
  topic   = google_pubsub_topic.dead_letter[0].id

  message_retention_duration = "1209600s"
  expiration_policy {
    ttl = ""
  }
}

resource "google_pubsub_topic_iam_member" "gcs_publisher" {
  count = local.gcp_events_enabled ? 1 : 0

  project = local.events_project
  topic   = google_pubsub_topic.billing[0].name
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:${data.google_storage_project_service_account.gcs[0].email_address}"
}

# Pub/Sub mints the OIDC token for this one service account.
resource "google_service_account_iam_member" "pubsub_token_creator" {
  count = local.gcp_events_enabled ? 1 : 0

  service_account_id = google_service_account.push[0].name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = local.pubsub_agent
}

# Dead-lettering needs Pub/Sub to publish to the DLQ and ack the source.
resource "google_pubsub_topic_iam_member" "dead_letter_publisher" {
  count = local.gcp_events_enabled ? 1 : 0

  project = local.events_project
  topic   = google_pubsub_topic.dead_letter[0].name
  role    = "roles/pubsub.publisher"
  member  = local.pubsub_agent
}

resource "google_pubsub_subscription_iam_member" "dead_letter_subscriber" {
  count = local.gcp_events_enabled ? 1 : 0

  project      = local.events_project
  subscription = google_pubsub_subscription.atomity[0].name
  role         = "roles/pubsub.subscriber"
  member       = local.pubsub_agent
}

resource "google_pubsub_subscription" "atomity" {
  count = local.gcp_events_enabled ? 1 : 0

  project = local.events_project
  name    = var.gcp_events_subscription
  topic   = google_pubsub_topic.billing[0].id

  ack_deadline_seconds       = 30
  message_retention_duration = "604800s"

  push_config {
    push_endpoint = var.gcp_events_webhook_url

    oidc_token {
      service_account_email = google_service_account.push[0].email
      audience              = var.gcp_events_webhook_url
    }
  }

  retry_policy {
    minimum_backoff = "10s"
    maximum_backoff = "600s"
  }

  dead_letter_policy {
    dead_letter_topic     = google_pubsub_topic.dead_letter[0].id
    max_delivery_attempts = var.gcp_events_max_delivery_attempts
  }

  expiration_policy {
    ttl = ""
  }

  depends_on = [
    google_service_account_iam_member.pubsub_token_creator,
    google_pubsub_topic_iam_member.dead_letter_publisher,
  ]
}

resource "google_storage_notification" "billing" {
  count = local.gcp_events_enabled ? 1 : 0

  bucket             = local.events_bucket
  topic              = google_pubsub_topic.billing[0].id
  payload_format     = "JSON_API_V1"
  event_types        = ["OBJECT_FINALIZE"]
  object_name_prefix = local.events_prefix

  depends_on = [
    google_storage_bucket.export,
    google_pubsub_topic_iam_member.gcs_publisher,
    google_pubsub_subscription.atomity,
  ]
}

# Pub/Sub has no subscription handshake like SNS or Event Grid. Writing this
# small file under the export prefix sends one real notification through the
# whole path (bucket -> topic -> subscription -> signed push -> Atomity), and
# Atomity marks the binding "delivery confirmed". Atomity only imports .parquet
# files, so the file is never read as billing data. Atomity needs no extra
# permission for this: the customer's own Terraform identity writes it.
# A new binding ID writes a new file, which confirms the replacement binding.
resource "google_storage_bucket_object" "delivery_check" {
  count = local.gcp_events_enabled ? 1 : 0

  bucket       = local.events_bucket
  name         = "${local.events_prefix}_atomity/delivery-check-${var.gcp_events_binding_id}.txt"
  content      = "Written by the Atomity onboarding module to confirm Pub/Sub delivery for binding ${var.gcp_events_binding_id}. Safe to delete.\n"
  content_type = "text/plain"

  depends_on = [google_storage_notification.billing]
}
