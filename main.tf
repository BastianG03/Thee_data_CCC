terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.12.0"
    }
  }

  required_version = ">= 1.3.0"
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# -------------------------
# VPC
# -------------------------


resource "google_compute_network" "custom_vpc" {
  name                    = "three-data-vpc"
  auto_create_subnetworks = false

  lifecycle {
    prevent_destroy = true
  }
}


resource "google_compute_subnetwork" "custom_subnet" {
  depends_on = [google_compute_network.custom_vpc]
  name          = "three-data-subnet"
  ip_cidr_range = var.subnet_range
  region        = var.region
  network       = google_compute_network.custom_vpc.id
  private_ip_google_access = true

  lifecycle {
    prevent_destroy = false
  }
}

resource "google_compute_global_address" "private_ip_range" {
  name          = "private-ip-range"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.custom_vpc.id
}

resource "google_service_networking_connection" "private_vpc_connection" {
  network                 = google_compute_network.custom_vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_ip_range.name]

  lifecycle {
    prevent_destroy = false
  }
}

resource "google_vpc_access_connector" "custom_serverless_connector" {
  depends_on = [google_compute_subnetwork.custom_subnet]
  name   = "three-data-connector"
  region = var.region
  network = google_compute_network.custom_vpc.name
  ip_cidr_range = var.subnet_range_new

  max_throughput = 300
  min_throughput = 200

  lifecycle {
    prevent_destroy = false
  }
}


# -------------------------
# Cloud SQL Instance
# -------------------------
resource "google_sql_database_instance" "db_instance" {
  depends_on = [google_service_networking_connection.private_vpc_connection]
  name             = var.db_instance_name
  database_version = "MYSQL_8_0"
  region           = var.region
  deletion_protection = false

  settings {
    tier = "db-f1-micro"
    ip_configuration {
      ipv4_enabled    = false
      enable_private_path_for_google_cloud_services = true
      private_network = google_compute_network.custom_vpc.id
    }
  }
}

resource "google_sql_database" "db" {
  name     = "appdb"
  instance = google_sql_database_instance.db_instance.name
}

resource "google_sql_user" "db_user" {
  name     = var.db_username
  instance = google_sql_database_instance.db_instance.name
  password = var.db_password
}

# Service Account for Backend Cloud Run
resource "google_service_account" "backend_sa" {
  account_id   = "backend-cloud-run-sa"
  display_name = "Backend Cloud Run Service Account"
}

# Grant Cloud SQL Client role to Backend Service Account
resource "google_project_iam_member" "backend_sql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.backend_sa.email}"
}

# Service Account for Frontend Cloud Run
resource "google_service_account" "frontend_sa" {
  account_id   = "frontend-cloud-run-sa"
  display_name = "Frontend Cloud Run Service Account"
  lifecycle {
    prevent_destroy = false
  }
}


# -------------------------
# Artifact Registry for Docker Images
# -------------------------
resource "google_artifact_registry_repository" "repo" {
  location      = var.region
  repository_id = "app-repo"
  format        = "DOCKER"

  lifecycle {
    prevent_destroy = false
  }
}

# -------------------------
# Cloud Run Backend
# -------------------------
resource "google_cloud_run_v2_service" "backend" {
  name     = "backend-service"
  location = var.region

  deletion_protection = false

  ingress = "INGRESS_TRAFFIC_INTERNAL_ONLY"
  template {
    service_account = google_service_account.backend_sa.email

    vpc_access {
      network_interfaces {
        network = google_compute_network.custom_vpc.name
        subnetwork = google_compute_subnetwork.custom_subnet.name
      }
      egress = "PRIVATE_RANGES_ONLY"
    }

    volumes {
      name = "sock"
      empty_dir {}
    }

    containers {
      name = "app"
      image = "${google_artifact_registry_repository.repo.location}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.repo.repository_id}/backend:latest"


      ports {container_port = 8080}
      env {
        name  = "INSTANCE_CONNECTION_NAME"
        value = google_sql_database_instance.db_instance.connection_name
      }
      env {
        name  = "INSTANCE_UNIX_SOCKET"
        value = "/cloudsql/${google_sql_database_instance.db_instance.connection_name}"
      }
      env {
        name  = "DB_NAME"
        value = "appdb"
      }
      env {
        name  = "DB_USER"
        value = var.db_username
      }
      env {
        name  = "DB_PASS"
        value = var.db_password
      }

      volume_mounts {
        name       = "sock"
        mount_path = "/cloudsql"
      }
    }


    containers {
      name  = "cloudsql-proxy"
      image = "gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.14.1"

      args = [
        # Write sockets under /cloudsql (shared volume)
        "--unix-socket=/cloudsql",
        # Private IP route: add '=private-ip'
        "--private-ip",
        google_sql_database_instance.db_instance.connection_name
      ]
      volume_mounts {
        name       = "sock"
        mount_path = "/cloudsql"
      }
    }
  }

  traffic {
    percent         = 100
    type = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
  }
}


# Allow Serverless VPC Access egress to Cloud SQL private IPs

resource "google_compute_firewall" "allow_cloudrun_to_cloudsql" {
  name    = "allow-cloudrun-to-cloudsql"
  network = google_compute_network.custom_vpc.name

  direction     = "EGRESS"
  priority      = 1000
  source_ranges = [var.subnet_range_new]  # e.g., "10.10.0.0/24"
  destination_ranges = ["10.172.0.0/16"] # e.g., "10.172.0.0/16"

  allow {
    protocol = "tcp"
    ports = ["3306", "3307"]
  }
  # MySQL + proxy backend port
}



# -------------------------
# Cloud Run Frontend
# -------------------------
resource "google_cloud_run_v2_service" "frontend" {
  name     = "frontend-service"
  location = var.region

  deletion_protection = false

  template {
    vpc_access {
      network_interfaces {
        network = google_compute_network.custom_vpc.name
        subnetwork = google_compute_subnetwork.custom_subnet.name
      }
      egress = "ALL_TRAFFIC"
    }

    service_account = google_service_account.frontend_sa.email

    containers {
      name = "app"
      image = "${google_artifact_registry_repository.repo.location}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.repo.repository_id}/frontend:latest"
      env {
        name  = "API_ADDRESS"
        value = google_cloud_run_v2_service.backend.uri
      }
    }
  }

  ingress = "INGRESS_TRAFFIC_ALL"

  traffic {
    percent         = 100
    type = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
  }
}






# -------------------------
# IAM for Cloud Run
# -------------------------
# IAM policy to allow frontend to invoke backend
resource "google_cloud_run_v2_service_iam_member" "backend_invoker" {
  name     = google_cloud_run_v2_service.backend.name
  location = google_cloud_run_v2_service.backend.location
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.frontend_sa.email}"
}

# IAM policy to allow unauthenticated access to frontend (public access)
resource "google_cloud_run_v2_service_iam_member" "frontend_public" {
  name     = google_cloud_run_v2_service.frontend.name
  location = google_cloud_run_v2_service.frontend.location
  role     = "roles/run.invoker"
  member   = "allUsers"
}




