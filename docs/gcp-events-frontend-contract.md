# GCP event onboarding and replacement

Same lifecycle as Azure (`azure-events-frontend-contract.md`), with two
differences: there is no one-time secret, and there is no subscription
handshake.

Register during onboarding, like AWS and Azure: on the wizard's last step,
before "Validate connection".

1. `POST /api/v1/connections/{id}/gcp-onboarding` (IAM) with
   `{"billing_project_id", "gcs_bucket", "gcs_prefix"}` saves the export
   location on the PENDING connection. Send exactly what "Validate connection"
   will send.
2. `POST .../gcp-events` registers the binding.
3. The customer runs the setup (Cloud Shell, Terraform or console). Each one
   ends with a delivery check that sets `validated_at`: the Cloud Shell script
   publishes the validation message, the Terraform module writes
   `<prefix>_atomity/delivery-check-<binding_id>.txt`, and console users upload
   any file to `<prefix>_atomity/`. All of it runs as the customer: Atomity
   keeps read-only access and never publishes to the customer's topic.
4. Hold "Validate connection" until `validated_at` is set and the binding's
   `bucket` and `object_name_prefix` still match the wizard's values. A binding
   that doesn't match would be disabled as `configuration_changed` after
   validation.

Nothing is ingested while the connection is PENDING (`ingestion_ready` stays
false); validation starts the initial scan. Registering later, from the
accounts table, works the same way without step 1. Registration is
tenant-wide and requires credentials:write.

`gcp-onboarding` answers 409 `INVALID_CONNECTION_STATE` unless the connection
is an automated, PENDING GCP connection, and 400 `INVALID_BILLING_PROJECT_ID`,
`INVALID_GCS_BUCKET` or `INVALID_GCS_PREFIX` for invalid input. An empty
`gcs_prefix` means `atomity-billing-export`.

## Endpoints (through the gateway)

| Method | Path | Permission |
| --- | --- | --- |
| POST | `/api/v1/connections/{id}/gcp-onboarding` (IAM) | credentials:write |
| POST | `/api/v1/connections/{id}/gcp-events` body `{"pubsub_project_id": ""}` | credentials:write |
| GET | `/api/v1/connections/{id}/gcp-events` | credentials:read |
| DELETE | `/api/v1/connections/{id}/gcp-events` | credentials:delete |
| POST | `/api/v1/connections/{id}/gcp-events/retry` | credentials:write |
| POST | `/api/v1/webhooks/gcp/{binding_id}` | public; Google OIDC token |

`pubsub_project_id` is optional and defaults to the connection's
`billing_project_id`.

## Registration response (201)

`binding_id`, `webhook_endpoint`, `push_audience` (same URL),
`push_service_account`, `pubsub_project_id`, `topic`, `subscription`,
`bucket`, `object_name_prefix`, `event_types` (`["OBJECT_FINALIZE"]`),
`payload_format` (`JSON_API_V1`), `validation_attribute` (`atomityValidation`).

None of these are secret. Status returns them too, so the setup can be shown
again at any time. 409 means an enabled binding exists: reload status rather
than registering again.

## Status

`{"enabled": false}` when no binding exists; otherwise the newest binding with
the registration fields plus `enabled`, `validated_at`, `ingestion_ready`,
`readiness_checked_at`, `disabled_reason`, `disabled_at`,
`replacement_required`, `pending`, `attempts`, `needs_attention`,
`last_event_at`, `last_success_at`, `last_import_at`, `export_run_overdue`,
`last_error`.

- `validated_at` null: "Waiting for the first delivery from Pub/Sub". Set by
  the validation message (`atomityValidation=<binding_id>`) or by any
  authenticated notification, including one for a non-Parquet file under the
  prefix (the connector only imports `.parquet` files).
- `export_run_overdue`: no notification-driven import for 48 hours.
- `needs_attention`: offer Retry.

Disabled reasons are the same as Azure: `configuration_changed`,
`disabled_by_user`, `connection_invalid`.

## Webhook responses (what Pub/Sub sees)

Pub/Sub acks 102, 200, 201, 202 and 204 and redelivers anything else.

| Status | When |
| --- | --- |
| 202 `{"accepted": n}` | Authenticated GCS notification; n is 0 for deletes, other prefixes or non-Parquet objects. |
| 202 `{"accepted": 0, "ignored": "<reason>"}` | Authenticated, but can never be processed: binding disabled, wrong subscription or bucket, validation for another binding, malformed GCS metadata. Acked so Pub/Sub does not retry it into the dead-letter topic; logged as a warning. |
| 200 `{"validated": true}` | Validation message for this binding. |
| 401 | Missing or invalid token, wrong audience or service account, unknown binding. Nothing is recorded. |
| 403 | Connection inactive or changed (redelivered; the binding is disabled at the next readiness check). |
| 400 / 413 | Malformed or oversized body. |
| 503 | Database, IAM or Google key fetch unavailable (redelivered). |
