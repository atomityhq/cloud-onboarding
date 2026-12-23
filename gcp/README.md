# Atomity for Google Cloud

This module sets up a complete Atomity Google Cloud connection, the same
steps as the onboarding wizard, and optionally automatic ingestion.

| Wizard step | Done by | Resources |
| --- | --- | --- |
| 1. Enable the FOCUS billing export | **You, once, in the console.** Google has no API or Terraform resource for it. | - |
| 2. Export bucket | `main.tf` | `google_storage_bucket.export` (uniform access, public access prevention, versioning, retention) |
| 3. Read access for Atomity | `main.tf` | `roles/storage.objectViewer` on the bucket, plus `roles/compute.viewer` and `roles/monitoring.viewer` on the project, or with `organization_id` those two plus `roles/resourcemanager.folderViewer` and `roles/browser` on the organization |
| 4. Daily export | `main.tf` | Service account `atomity-export-<hash>` in your project and a BigQuery scheduled query that runs as it |
| 5. History | `main.tf` | One BigQuery job exporting the last `backfill_days` days (default 90) |
| Automatic ingestion (optional) | `events.tf` | Pub/Sub topic, push subscription, push service account, dead-letter topic, bucket notification |

**Atomity only gets read-only roles.** It reads the Parquet files, lists
resources and reads metrics. It cannot create, change or delete anything, and
it has no access to the export service account, the BigQuery jobs or the
Pub/Sub resources. The export runs in your project as your own service
account.

## Usage

### Before you start

Enable the FOCUS export: [Billing export](https://console.cloud.google.com/billing/export),
select your billing account, **FOCUS cost export**, **Enable**, choose the
project and the **EU** location. Google then creates a dataset starting with
`gcp_billing_immutable_` and a table starting with `gcp_billing_export_focus_`
in that project. It can take a few hours to appear.

Run Terraform as someone who can, in that project: enable APIs, create
buckets and service accounts, set project IAM, and create BigQuery jobs and
scheduled queries (Owner, or Editor plus Project IAM Admin). With
`organization_id`, you also need Organization Administrator to grant the
organization roles. Cloud Shell has Terraform installed and is already signed
in.

### Quickest: the Cloud Shell script

`cloud-shell/atomity-gcp.sh` runs this module for you in
[Cloud Shell](https://shell.cloud.google.com/), the same way
`azure/cloud-shell/` does for Azure. It downloads a pinned release of this
module, checks its checksum, shows the plan, and only applies after you type
`yes`. The Terraform state stays in `~/atomity-gcp`, so later runs and
`remove` work across sessions. The onboarding wizard shows the command with
your values filled in:

```
curl -fsSLO https://github.com/atomityhq/cloud-onboarding/releases/download/gcp-shell-vX.Y.Z/atomity-gcp.sh
echo "<sha256>  atomity-gcp.sh" | sha256sum -c - && bash atomity-gcp.sh apply \
  --project-id acme-finops-prod \
  --atomity-service-account <Atomity service account> \
  --bucket acme-billing-export \
  --focus-dataset gcp_billing_immutable_... \
  --focus-table gcp_billing_export_focus_...
```

| Command | Does |
| --- | --- |
| `apply` | Plan, confirm, create or update. Add `--enable-gcp-events` and the values Atomity shows after **Register** to set up automatic ingestion in the same run. A later run with only those flags reuses the saved connection settings. |
| `plan` | Plan only. |
| `remove` | Removes Atomity's roles, the daily export, its service account and the automatic ingestion resources, after confirming. **The export bucket and its files are kept.** |

`bash atomity-gcp.sh --help` lists every option. The script is released as
`gcp-shell-vX.Y.Z`. It pins the `gcp-tf-vX.Y.Z` releases listed in
`cloud-shell/TERRAFORM_TAGS`, so a Terraform release must be published before
the script release that pins it.

### 1. First apply: the connection

1. In Atomity, add a Google Cloud account and open the wizard. Copy the
   **Atomity service account** email from the Grant access step.
2. Download the release (`gcp-tf-vX.Y.Z.zip`), check its checksum, and
   unzip it.
3. Copy `terraform.tfvars.example` to `terraform.tfvars` and fill in the
   first section.
4. Run:

   ```
   terraform init
   terraform apply
   ```
5. Enter the `connection_details` output in the wizard (billing project,
   bucket, prefix, organization scope). The wizard's manual steps are already
   done; continue to **Complete your connection**.

### 2. Second apply: automatic ingestion (optional)

1. On **Complete your connection**, turn on **Enable automatic ingestion** and
   select **Register**. Atomity shows the `gcp_events_*` values.
2. Add them to the same `terraform.tfvars` and run `terraform apply` again.
3. That is all. The apply ends by writing a small file,
   `<prefix>/_atomity/delivery-check-<binding id>.txt`. Its notification goes
   through the whole path (bucket, topic, subscription, signed push) to
   Atomity, which then shows **Pub/Sub delivery confirmed** and unlocks
   **Validate connection**. Atomity only imports `.parquet` files, so this file
   is never read as billing data. You may delete it.

If the status still waits after a few minutes, run the command in the
`gcp_events_validation_command` output. It publishes the same check directly
to the topic. Either way, the first real export file confirms delivery too.

### Automatic ingestion only

For a connection set up by hand, set `manage_connection = false` and only the
`gcp_events_*` values. The bucket can be in another project than the
Pub/Sub resources.

### Infrastructure Manager

[Infrastructure Manager](https://cloud.google.com/infrastructure-manager/docs)
is Google's managed Terraform service, the successor of Deployment Manager.
It can deploy this module unchanged, with the same variables:

```
gcloud infra-manager deployments apply projects/<project>/locations/europe-west1/deployments/atomity \
  --service-account=projects/<project>/serviceAccounts/<deployer sa> \
  --local-source=. \
  --inputs-file=terraform.tfvars
```

Deployment Manager is not offered: Google has deprecated it.

## How the daily export works

The scheduled query runs every 24 hours as `atomity-export-<hash>` and writes
`gs://<bucket>/<prefix>/<run date>/*.parquet`: the FOCUS rows of the three
days before the run date, so late charges are picked up. Each run replaces its
own date folder, so reruns never duplicate data. The backfill writes
`<prefix>/backfill/`. Atomity reads every `.parquet` file under the prefix.

The export account has `roles/bigquery.jobUser` and `roles/bigquery.dataViewer`
on the project, and `roles/storage.objectAdmin` on the export bucket only.

The backfill job runs once, on the first apply, as the identity running
Terraform. BigQuery job IDs are permanent: the ID is derived from the query,
so changing the bucket, prefix or `backfill_days` runs a new backfill, and
nothing else does.

## How Atomity authenticates the notifications

There is no shared secret. Pub/Sub sends each push request with a
Google-signed OIDC ID token for the push service account. Atomity accepts a
request only if:

- the token's signature verifies against Google's published keys, its issuer
  is `accounts.google.com` and it has not expired;
- its audience is exactly this binding's webhook URL;
- its `email` is the push service account registered for this binding, and
  `email_verified` is true;
- the body names this binding's subscription, and the GCS attributes name
  this binding's bucket.

Nobody but principals in your project can make Google mint a token for that
service account, so a request with a valid token came from your
subscription. Atomity also re-checks the connection on every delivery: if it
was deleted, deactivated, or its bucket or prefix changed, deliveries are
refused and the binding is disabled with `configuration_changed`.

## What automatic ingestion creates

| Resource | Purpose |
| --- | --- |
| `pubsub.googleapis.com` | Enabled if needed (never disabled on destroy). |
| Service account `atomity-push-<id>` | Identity of the push requests. Holds no roles. |
| Topic `atomity-billing-<id>` | GCS publishes notifications here. |
| `roles/pubsub.publisher` for the Cloud Storage service agent of the bucket's project | Lets GCS publish to the topic. |
| `roles/iam.serviceAccountTokenCreator` for the Pub/Sub service agent, on the push service account only | Lets Pub/Sub mint the push token. |
| Push subscription `atomity-billing-<id>-push` | OIDC-authenticated push to Atomity, 7-day retention, 10s-600s backoff. |
| Dead-letter topic and subscription | Notifications Atomity could not take after `gcp_events_max_delivery_attempts` (default 50) deliveries, kept 14 days. |
| Bucket notification | `OBJECT_FINALIZE`, payload `JSON_API_V1`, limited to the export prefix. |
| `<prefix>/_atomity/delivery-check-<binding id>.txt` | Confirms delivery (see above). |

## Replacing, disconnecting, removing

- Changing the connection's bucket or prefix, or disabling automatic
  ingestion in Atomity, stops delivery on Atomity's side; it deletes nothing
  in your project. To resume, register again in Atomity and apply with the
  new values. Resource names stay the same, so the subscription is updated in
  place, and the new binding ID writes a new delivery-check file.
- To cut Atomity off immediately, remove its IAM bindings (or
  `terraform destroy`).
- `terraform destroy` removes everything this module created. It stops at a
  created bucket that still holds files, unless
  `delete_bucket_contents_on_destroy = true`. The FOCUS export itself stays
  enabled until you turn it off in Billing export.
