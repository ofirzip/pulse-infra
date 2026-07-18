# pulse-infra

Terraform IaC for the GCP resources backing [pulse-demo](https://github.com/ofirzip/pulse-demo).

## Resources

| Resource | Type | Name |
|---|---|---|
| Pub/Sub topic | `google_pubsub_topic` | `pulse-events` |
| Pub/Sub subscription | `google_pubsub_subscription` | `pulse-events-sub` |
| BigQuery dataset | `google_bigquery_dataset` | `pulse_raw` |
| BigQuery table | `google_bigquery_table` | `events` |
| Firestore database | `google_firestore_database` | `(default)` |
| GCS bucket | `google_storage_bucket` | `pulse-analytics-reports` |
| Service account | `google_service_account` | `pulse-runner` |

## Structure

```
environments/prod/   ← Terraform entry point
modules/
  pubsub/            ← topic + subscription
  bigquery/          ← dataset + table
  firestore/         ← native-mode database
  storage/           ← reports bucket
  iam/               ← service account + bindings
bootstrap/           ← one-time state bucket creation
```

## VAST Observations demo — intentional misconfigurations

This repo doubles as a live demo of VAST's **Observation** catalog at the **Build/Deploy** lifecycle stage (the *Code* stage is covered by `pulse-demo`). It deliberately provisions realistic misconfigurations so VAST's IaC/permission scanners have something to flag:

| Misconfiguration | Where | Seeded Observation(s) | Fires today? |
|---|---|---|---|
| `pulse-runner` SA granted `roles/owner` (far beyond pipeline needs) | `modules/iam/main.tf` | `blast.unused_permissions`, `blast.broad_service_grant` (active); `blast.admin_grant` (roadmap) | ✅ drift/broad-grant |
| Reports bucket world-readable (`allUsers` → objectViewer) | `modules/storage/main.tf` | `sensitivity.public_data_store`, `exposure.public_workload` | roadmap |
| Cloud Function publicly invokable (`allUsers` → invoker) | `environments/prod/main.tf` | `exposure.public_workload`, `exploitability.unauthenticated_endpoint` | roadmap |
| No CMEK on GCS/BigQuery (Google-managed keys only) | `modules/storage`, `modules/bigquery` | `sensitivity.unencrypted_data` | roadmap |

The `blast` drift story is cross-repo: `pulse-runner`'s broad grant here is measured against the *narrow* GCP permission usage in `pulse-demo`'s code. `terraform apply` is **not** required — VAST scans the IaC statically; keep the config `terraform validate`-clean.

## Prerequisites

1. GCP project `pulse-analytics-prod-498809` with billing enabled
2. APIs enabled: Pub/Sub, BigQuery, Firestore, Cloud Storage, IAM, Cloud Resource Manager
3. Application Default Credentials: `gcloud auth application-default login`

## Usage

```bash
# One-time bootstrap (creates GCS state bucket)
bash bootstrap/create_state_bucket.sh

# Standard workflow
cd environments/prod
terraform init
terraform plan
terraform apply
```
