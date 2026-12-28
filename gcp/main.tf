# The Atomity GCP connection: the same steps as the wizard, in one apply.
#
#   1. FOCUS billing export      manual, once (Google has no API for it)
#   2. Export bucket             google_storage_bucket.export
#   3. Atomity read access       *_iam_member.atomity_*   (read-only roles only)
#   4. Daily export              google_bigquery_data_transfer_config.daily_export
#   5. History                   google_bigquery_job.backfill
#
# The export runs as a service account in the customer's project
# (atomity-export-*). Atomity never runs anything here and gets no write
# access: it only reads the Parquet files, the inventory and the metrics.

locals {
  use_org = var.organization_id != ""

  export_prefix  = trim(var.export_prefix, "/")
  atomity_member = "serviceAccount:${var.atomity_service_account}"
  focus_table    = "`${var.project_id}.${var.focus_dataset}.${var.focus_table}`"

  # Matches the wizard's role table.
  atomity_project_roles = toset(["roles/compute.viewer", "roles/monitoring.viewer"])
  atomity_org_roles = toset([
    "roles/compute.viewer",
    "roles/monitoring.viewer",
    "roles/resourcemanager.folderViewer",
    "roles/browser",
  ])

  # One export account per project and bucket, without needing the
  # Atomity connection ID on the first apply.
  exporter_id = "atomity-export-${substr(md5("${var.project_id}/${var.bucket_name}"), 0, 8)}"

  # Writes gs://<bucket>/<prefix>/<run_date>/*.parquet, the layout the Atomity
  # connector reads. EXPORT DATA needs a literal URI, so the run date is
  # formatted in with EXECUTE IMMEDIATE. Each run rewrites its own day folder,
  # so reruns never duplicate data. The 3-day window picks up late charges.
  daily_export_sql = <<-SQL
    EXECUTE IMMEDIATE FORMAT("""
    EXPORT DATA OPTIONS(
      uri = 'gs://${var.bucket_name}/${local.export_prefix}/%s/*.parquet',
      format = 'PARQUET',
      overwrite = true,
      compression = 'SNAPPY'
    ) AS
    SELECT *
    FROM ${local.focus_table}
    WHERE DATE(ChargePeriodStart) >= DATE_SUB(DATE '%s', INTERVAL 3 DAY)
      AND DATE(ChargePeriodStart) < DATE '%s'
    """, CAST(@run_date AS STRING), CAST(@run_date AS STRING), CAST(@run_date AS STRING));
  SQL

  backfill_sql = <<-SQL
    EXPORT DATA OPTIONS(
      uri = 'gs://${var.bucket_name}/${local.export_prefix}/backfill/*.parquet',
      format = 'PARQUET',
      overwrite = true,
      compression = 'SNAPPY'
    ) AS
    SELECT *
    FROM ${local.focus_table}
    WHERE DATE(ChargePeriodStart) >= DATE_SUB(CURRENT_DATE(), INTERVAL ${var.backfill_days} DAY)
      AND DATE(ChargePeriodStart) < CURRENT_DATE();
  SQL
}

# Fails the plan early, with a clear message, when a connection input is
# missing. Terraform 1.5 has no cross-variable validation.
resource "terraform_data" "connection_inputs" {
  count = var.manage_connection ? 1 : 0

  lifecycle {
    precondition {
      condition     = var.project_id != "" && var.bucket_name != "" && var.atomity_service_account != ""
      error_message = "Set project_id, bucket_name and atomity_service_account (or manage_connection = false)."
    }
    precondition {
      condition     = var.focus_dataset != "" && var.focus_table != ""
      error_message = "Set focus_dataset and focus_table: the FOCUS dataset and table names from the BigQuery console."
    }
  }
}

resource "google_project_service" "connection" {
  for_each = var.manage_connection ? toset([
    "bigquery.googleapis.com",
    "bigquerydatatransfer.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "storage.googleapis.com",
    "iam.googleapis.com",
  ]) : toset([])

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false

  depends_on = [terraform_data.connection_inputs]
}

# ---------------------------------------------------------------------------
# 2. Export bucket
# ---------------------------------------------------------------------------

resource "google_storage_bucket" "export" {
  count = var.manage_connection && var.create_bucket ? 1 : 0

  project       = var.project_id
  name          = var.bucket_name
  location      = var.bucket_location
  force_destroy = var.delete_bucket_contents_on_destroy

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  # Daily runs overwrite their own day folder. Versioning keeps the replaced
  # files for a week, in case a run is ever wrong.
  versioning {
    enabled = true
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      days_since_noncurrent_time = 7
      with_state                 = "ARCHIVED"
    }
  }

  dynamic "lifecycle_rule" {
    for_each = var.retention_days > 0 ? [var.retention_days] : []
    content {
      action {
        type = "Delete"
      }
      condition {
        age = lifecycle_rule.value
      }
    }
  }

  depends_on = [google_project_service.connection]
}

# ---------------------------------------------------------------------------
# 3. Atomity read access (read-only roles only)
# ---------------------------------------------------------------------------

resource "google_storage_bucket_iam_member" "atomity_reader" {
  count = var.manage_connection ? 1 : 0

  bucket = var.bucket_name
  role   = "roles/storage.objectViewer"
  member = local.atomity_member

  depends_on = [google_storage_bucket.export]
}

resource "google_project_iam_member" "atomity" {
  for_each = var.manage_connection && !local.use_org ? local.atomity_project_roles : toset([])

  project = var.project_id
  role    = each.value
  member  = local.atomity_member

  depends_on = [google_project_service.connection]
}

resource "google_organization_iam_member" "atomity" {
  for_each = var.manage_connection && local.use_org ? local.atomity_org_roles : toset([])

  org_id = var.organization_id
  role   = each.value
  member = local.atomity_member

  depends_on = [terraform_data.connection_inputs]
}

# ---------------------------------------------------------------------------
# 4. Daily export, run by the customer's own service account
# ---------------------------------------------------------------------------

resource "google_service_account" "exporter" {
  count = var.manage_connection ? 1 : 0

  project      = var.project_id
  account_id   = local.exporter_id
  display_name = "Atomity billing export"
  description  = "Runs the daily FOCUS export to gs://${var.bucket_name}/${local.export_prefix}/. Atomity does not use this account."

  depends_on = [google_project_service.connection]
}

# Runs the export query. Project level, because BigQuery jobs are created in
# the project.
resource "google_project_iam_member" "exporter_job_user" {
  count = var.manage_connection ? 1 : 0

  project = var.project_id
  role    = "roles/bigquery.jobUser"
  member  = "serviceAccount:${google_service_account.exporter[0].email}"

  depends_on = [google_project_service.connection]
}

# Reads the FOCUS table. Granted on this one project, so it works whichever
# dataset Google created the export in, without editing a Google-managed dataset.
resource "google_project_iam_member" "exporter_data_viewer" {
  count = var.manage_connection ? 1 : 0

  project = var.project_id
  role    = "roles/bigquery.dataViewer"
  member  = "serviceAccount:${google_service_account.exporter[0].email}"

  depends_on = [google_project_service.connection]
}

# Writes (and, for reruns, replaces) the Parquet files in this bucket only.
resource "google_storage_bucket_iam_member" "exporter_writer" {
  count = var.manage_connection ? 1 : 0

  bucket = var.bucket_name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.exporter[0].email}"

  depends_on = [google_storage_bucket.export]
}

resource "google_bigquery_data_transfer_config" "daily_export" {
  count = var.manage_connection ? 1 : 0

  project              = var.project_id
  display_name         = "Atomity FOCUS export to ${var.bucket_name}"
  location             = var.focus_dataset_location
  data_source_id       = "scheduled_query"
  schedule             = var.export_schedule
  service_account_name = google_service_account.exporter[0].email
  params = {
    query = local.daily_export_sql
  }

  depends_on = [
    google_project_service.connection,
    google_project_iam_member.exporter_job_user,
    google_project_iam_member.exporter_data_viewer,
    google_storage_bucket_iam_member.exporter_writer,
  ]
}

# ---------------------------------------------------------------------------
# 5. History: one export of the last backfill_days days, run once on apply
#    with the identity running Terraform.
# ---------------------------------------------------------------------------

resource "google_bigquery_job" "backfill" {
  count = var.manage_connection && var.backfill_days > 0 ? 1 : 0

  project  = var.project_id
  location = var.focus_dataset_location
  # Job IDs are permanent. The ID changes with the query, so a changed
  # bucket, prefix or backfill_days runs a new backfill; nothing else does.
  job_id = "atomity_backfill_${substr(sha256(local.backfill_sql), 0, 16)}"

  labels = {
    created-by = "atomity-onboarding"
  }

  query {
    query          = local.backfill_sql
    use_legacy_sql = false

    # Required to be empty for EXPORT DATA statements.
    create_disposition = ""
    write_disposition  = ""
  }

  depends_on = [
    google_project_service.connection,
    google_storage_bucket.export,
  ]
}
