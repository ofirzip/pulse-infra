terraform {
  required_version = ">= 1.5, < 2.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

data "google_project" "current" {}

module "pubsub" {
  source = "../../modules/pubsub"

  project_id        = var.project_id
  topic_name        = var.topic_name
  subscription_name = var.subscription_name
}

module "bigquery" {
  source = "../../modules/bigquery"

  project_id = var.project_id
  dataset_id = var.bq_dataset_id
  table_id   = var.bq_table_id
  location   = "US"
}

module "firestore" {
  source = "../../modules/firestore"

  project_id  = var.project_id
  location_id = var.firestore_location
}

module "storage" {
  source = "../../modules/storage"

  project_id  = var.project_id
  bucket_name = var.bucket_name
  location    = "US"
}

module "iam" {
  source = "../../modules/iam"

  project_id      = var.project_id
  topic_id        = module.pubsub.topic_id
  subscription_id = module.pubsub.subscription_id
  dataset_id      = module.bigquery.dataset_id
  bucket_name     = module.storage.bucket_name
}

# ── Cloud Functions ───────────────────────────────────────────────────────────

resource "google_project_service" "cloudfunctions" {
  project            = var.project_id
  service            = "cloudfunctions.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "cloudbuild" {
  project            = var.project_id
  service            = "cloudbuild.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "artifactregistry" {
  project            = var.project_id
  service            = "artifactregistry.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_iam_member" "gcf_artifact_reader" {
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:service-${data.google_project.current.number}@gcf-admin-robot.iam.gserviceaccount.com"

  depends_on = [google_project_service.artifactregistry]
}

data "archive_file" "daily_aggregation_source" {
  type        = "zip"
  source_dir  = "${path.root}/../../functions/daily_aggregation"
  output_path = "/tmp/pulse-daily-aggregation.zip"
}

resource "google_storage_bucket_object" "daily_aggregation_source" {
  name   = "functions/daily-aggregation-${data.archive_file.daily_aggregation_source.output_md5}.zip"
  bucket = module.storage.bucket_name
  source = data.archive_file.daily_aggregation_source.output_path
}

resource "google_cloudfunctions_function" "daily_aggregation" {
  project               = var.project_id
  region                = var.region
  name                  = "pulse-daily-aggregation"
  description           = "Daily pipeline: drain Pub/Sub → BQ, sync Firestore, export GCS report"
  runtime               = "python312"
  available_memory_mb   = 512
  timeout               = 540
  entry_point           = "http_daily_aggregation"
  service_account_email = module.iam.service_account_email
  source_archive_bucket = module.storage.bucket_name
  source_archive_object = google_storage_bucket_object.daily_aggregation_source.name
  trigger_http          = true

  depends_on = [
    google_project_service.cloudfunctions,
    google_project_service.cloudbuild,
    google_project_iam_member.gcf_artifact_reader,
  ]
}

# Allow the report dashboard (and anything else) to trigger the pipeline over
# HTTP without authentication — `allUsers` makes the endpoint public.
resource "google_cloudfunctions_function_iam_member" "public_invoker" {
  project        = var.project_id
  region         = var.region
  cloud_function = google_cloudfunctions_function.daily_aggregation.name
  role           = "roles/cloudfunctions.invoker"
  member         = "allUsers"
}
