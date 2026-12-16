# Installs from before the client-VPC option have these without count.
# Without these blocks Terraform would plan to delete the private services
# access range and connection and create new ones.
moved {
  from = google_compute_global_address.private_service_range
  to   = google_compute_global_address.private_service_range[0]
}

moved {
  from = google_service_networking_connection.private_vpc_connection
  to   = google_service_networking_connection.private_vpc_connection[0]
}
