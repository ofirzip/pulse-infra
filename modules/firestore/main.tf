resource "google_firestore_database" "default" {
  project     = var.project_id
  name        = "(default)"
  location_id = var.location_id
  type        = "FIRESTORE_NATIVE"

  # DELETE (vs the provider default ABANDON) so `terraform destroy` actually
  # removes the database — otherwise it is left behind and a later re-apply
  # fails with "database already exists". Enables clean teardown/redeploy cycles.
  deletion_policy = "DELETE"
}
