# Not read in the client's own VPC (network_project_id set): the deployer
# can only read the subnet there, and the subnet names its network
# (network_self_link).
data "google_compute_network" "vpc" {
  count   = var.network_project_id == null ? 1 : 0
  project = var.project_id
  name    = var.vpc_name
}

data "google_compute_subnetwork" "subnet" {
  project = coalesce(var.network_project_id, var.project_id)
  region  = var.region
  name    = var.subnet_name
}

resource "google_container_cluster" "main" {
  project             = var.project_id
  name                = var.cluster_name
  location            = var.region # regional (not zonal)
  deletion_protection = var.enable_deletion_protection

  # Empty: GKE picks the latest stable version of the REGULAR channel.
  min_master_version = var.k8s_version != "" ? var.k8s_version : null

  network    = var.network_project_id == null ? data.google_compute_network.vpc[0].self_link : var.network_self_link
  subnetwork = data.google_compute_subnetwork.subnet.self_link

  ip_allocation_policy {
    cluster_secondary_range_name  = var.pods_range_name
    services_secondary_range_name = var.services_range_name
  }

  # Private cluster — nodes have no public IPs; master is publicly reachable
  # so kubectl works without a bastion (private_endpoint = false).
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    # Must not overlap any range in the VPC.
    master_ipv4_cidr_block = var.master_ipv4_cidr_block
  }

  remove_default_node_pool = true
  initial_node_count       = 1

  network_policy {
    enabled  = true
    provider = "CALICO"
  }

  # Required for network policy / Calico
  addons_config {
    network_policy_config {
      disabled = false
    }

    # Provisions Filestore instances for ReadWriteMany PVCs. Only on when
    # ERD's workspace uses Filestore (enable_filestore_csi_driver), because
    # the driver needs the Filestore API (file.googleapis.com) enabled.
    gcp_filestore_csi_driver_config {
      enabled = var.enable_filestore_csi_driver
    }
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  logging_service    = "logging.googleapis.com/kubernetes"
  monitoring_service = "monitoring.googleapis.com/kubernetes"

  maintenance_policy {
    recurring_window {
      start_time = "2024-01-01T04:00:00Z"
      end_time   = "2024-01-01T08:00:00Z"
      recurrence = "FREQ=WEEKLY;BYDAY=SU"
    }
  }

  release_channel {
    channel = "REGULAR"
  }

  resource_labels = {
    env     = var.env
    cluster = var.cluster_name
    managed = "terraform"
  }

  lifecycle {
    ignore_changes = [
      # GKE auto-upgrades the master.
      min_master_version,
    ]
  }
}

resource "google_container_node_pool" "main" {
  project  = var.project_id
  name     = "${var.cluster_name}-pool"
  location = var.region
  cluster  = google_container_cluster.main.name

  version = var.k8s_version != "" ? var.k8s_version : null

  # min/max are per zone.
  autoscaling {
    min_node_count = var.min_nodes
    max_node_count = var.max_nodes
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  node_config {
    machine_type = var.node_machine_type

    # A dedicated SA rather than the Compute default SA.
    service_account = var.node_service_account

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    disk_type    = "pd-ssd"
    disk_size_gb = 100
    # Ubuntu required for Landlock LSM (CONFIG_SECURITY_LANDLOCK) — used by
    # ekai-erd sandbox isolation. COS disables Landlock by default.
    image_type = "UBUNTU_CONTAINERD"

    labels = {
      env     = var.env
      cluster = var.cluster_name
      managed = "terraform"
    }

    tags = [
      "gke-node",
      "${var.cluster_name}-node",
    ]

    metadata = {
      disable-legacy-endpoints = "true"
    }
  }

  lifecycle {
    ignore_changes = [
      # GKE auto-upgrades nodes; Terraform should not revert it.
      version,
    ]
  }
}
