# What to enter in the Atomity wizard ("Complete your connection").
output "connection_details" {
  description = "Values for the Atomity wizard."
  value = var.manage_connection ? {
    billing_project_id = var.project_id
    gcs_bucket         = var.bucket_name
    gcs_prefix         = local.export_prefix
    iam_scope          = local.use_org ? "organization" : "project"
    organization_id    = var.organization_id
  } : null
}

output "export_service_account" {
  description = "Service account in your project that runs the daily export."
  value       = var.manage_connection ? google_service_account.exporter[0].email : null
}

output "daily_export" {
  description = "BigQuery scheduled query that writes the daily Parquet files."
  value       = var.manage_connection ? google_bigquery_data_transfer_config.daily_export[0].name : null
}

output "backfill_job" {
  description = "One-time history export. Check its status in BigQuery -> Job history."
  value       = length(google_bigquery_job.backfill) > 0 ? google_bigquery_job.backfill[0].job_id : null
}

output "gcp_events_topic" {
  value = local.gcp_events_enabled ? google_pubsub_topic.billing[0].id : null
}

output "gcp_events_subscription" {
  value = local.gcp_events_enabled ? google_pubsub_subscription.atomity[0].id : null
}

output "gcp_events_dead_letter_subscription" {
  value = local.gcp_events_enabled ? google_pubsub_subscription.dead_letter[0].id : null
}

# The apply already confirms delivery by writing the delivery-check file. If
# Atomity still shows "Waiting for the first delivery" after a few minutes,
# rerun the check with this command.
output "gcp_events_validation_command" {
  value = local.gcp_events_enabled ? "gcloud pubsub topics publish ${var.gcp_events_topic} --project=${local.events_project} --message='{}' --attribute=atomityValidation=${var.gcp_events_binding_id}" : null
}
