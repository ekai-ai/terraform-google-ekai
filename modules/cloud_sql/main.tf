locals {
  name_prefix = "${var.env}-cloudsql"
}

# The secrets_name secret holds {"backend_db_password": "..."}. self_service
# generates the password instead.
data "google_secret_manager_secret_version" "db_credentials" {
  count   = var.self_service ? 0 : 1
  project = var.project_id
  secret  = var.secrets_name
}

resource "random_password" "backend_db" {
  count   = var.self_service ? 1 : 0
  length  = 24
  special = false
}

locals {
  credentials      = var.self_service ? {} : jsondecode(data.google_secret_manager_secret_version.db_credentials[0].secret_data)
  backend_user     = var.self_service ? "ekai_backend" : local.credentials["backend_db_username"]
  backend_password = var.self_service ? random_password.backend_db[0].result : local.credentials["backend_db_password"]
  backend_db_name  = var.self_service ? "ekai_backend" : local.credentials["backend_db_name"]
}

# In the client's own VPC (network_id set) the private services access
# connection is theirs: it's used, never created here. A VPC has one, and
# creating another would replace the ranges it already has.
data "google_compute_network" "vpc" {
  count   = var.network_id == null ? 1 : 0
  project = var.project_id
  name    = var.vpc_name
}

locals {
  network_id = var.network_id == null ? data.google_compute_network.vpc[0].id : var.network_id
}

resource "google_compute_global_address" "private_service_range" {
  count         = var.network_id == null ? 1 : 0
  project       = var.project_id
  name          = "${local.name_prefix}-psc-range"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 20
  network       = local.network_id
}

resource "google_service_networking_connection" "private_vpc_connection" {
  count                   = var.network_id == null ? 1 : 0
  network                 = local.network_id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_service_range[0].name]
  # GCP holds the peering for a while after Cloud SQL is deleted, and a
  # DELETE fails with "Producer services still using this connection".
  # GCP cleans it up asynchronously.
  deletion_policy = "ABANDON"
}

resource "google_sql_database_instance" "postgres" {
  project             = var.project_id
  name                = "${local.name_prefix}-${var.db_version}"
  database_version    = "POSTGRES_${var.db_version}"
  region              = var.region
  deletion_protection = var.enable_deletion_protection

  depends_on = [google_service_networking_connection.private_vpc_connection]

  settings {
    tier              = var.instance_tier
    availability_type = var.env == "prod" ? "REGIONAL" : "ZONAL"
    disk_type         = "PD_SSD"
    disk_autoresize   = true

    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = var.env == "prod" ? true : false
      start_time                     = "03:00"
      transaction_log_retention_days = var.env == "prod" ? 7 : 1

      backup_retention_settings {
        retained_backups = var.env == "prod" ? 14 : 3
        retention_unit   = "COUNT"
      }
    }

    maintenance_window {
      day          = 7 # Sunday
      hour         = 4
      update_track = "stable"
    }

    ip_configuration {
      ipv4_enabled                                  = false
      private_network                               = local.network_id
      allocated_ip_range                            = var.psa_range_name
      enable_private_path_for_google_cloud_services = true
    }

    database_flags {
      name  = "log_connections"
      value = "on"
    }

    database_flags {
      name  = "log_disconnections"
      value = "on"
    }

    database_flags {
      name  = "log_lock_waits"
      value = "on"
    }

    insights_config {
      query_insights_enabled  = true
      query_string_length     = 1024
      record_application_tags = true
      record_client_address   = false
    }
  }

  # Cloud SQL deletion takes 5-15 minutes — wait long enough so the
  # service networking connection teardown doesn't race with it.
  timeouts {
    create = "30m"
    update = "30m"
    delete = "30m"
  }
}

# Users are created before their database (depends_on on the databases), so
# destroy drops the database first, with every object the role owns, then
# the role. The other way around, DROP USER fails with "role ... cannot be
# dropped because N objects depend on it".
resource "google_sql_user" "backend_db_user" {
  project  = var.project_id
  instance = google_sql_database_instance.postgres.name
  name     = local.backend_user
  password = local.backend_password
}

resource "google_sql_database" "backend_db" {
  project   = var.project_id
  instance  = google_sql_database_instance.postgres.name
  name      = local.backend_db_name
  charset   = "UTF8"
  collation = "en_US.UTF8"

  depends_on = [google_sql_user.backend_db_user]
}
