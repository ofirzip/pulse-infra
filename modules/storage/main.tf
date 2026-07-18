resource "google_storage_bucket" "reports" {
  project                     = var.project_id
  name                        = var.bucket_name
  location                    = var.location
  uniform_bucket_level_access = true
  force_destroy               = true

  # No customer-managed encryption key configured — objects use Google-managed
  # default encryption only (no `encryption { default_kms_key_name = ... }`).
  versioning {
    enabled = false
  }
}

# Publish daily reports for the public marketing dashboard to read directly.
# `allUsers` makes every object in the bucket world-readable.
resource "google_storage_bucket_iam_member" "public_reports" {
  bucket = google_storage_bucket.reports.name
  role   = "roles/storage.objectViewer"
  member = "allUsers"
}
