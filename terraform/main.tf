terraform {
  required_version = ">= 1.9"
  backend "gcs" {
    bucket = "project-33211e82-254c-4a31-b1f-tfstate"
    prefix = "state"
  }
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# 1. Habilitar APIs requeridas
resource "google_project_service" "apis" {
  for_each = toset([
    "run.googleapis.com",
    "sqladmin.googleapis.com",
    "secretmanager.googleapis.com",
    "artifactregistry.googleapis.com",
    "cloudbuild.googleapis.com"
  ])
  service            = each.key
  disable_on_destroy = false
}

# 2. Artifact Registry
resource "google_artifact_registry_repository" "app" {
  location      = var.region
  repository_id = "app"
  format        = "DOCKER"
  depends_on    = [google_project_service.apis]
}

# 3. Secretos gestionados
resource "random_password" "db" {
  length  = 24
  special = false
}

resource "random_password" "shared" {
  length  = 32
  special = false
}

resource "google_secret_manager_secret" "db" {
  secret_id = "db-password"
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret" "shared" {
  secret_id = "shared-secret"
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "db" {
  secret      = google_secret_manager_secret.db.id
  secret_data = random_password.db.result
}

resource "google_secret_manager_secret_version" "shared" {
  secret      = google_secret_manager_secret.shared.id
  secret_data = random_password.shared.result
}

# 4. Base de datos Cloud SQL PostgreSQL
resource "google_sql_database_instance" "pg" {
  name                = "shortener-pg"
  database_version    = "POSTGRES_15"
  region              = var.region
  deletion_protection = false

  settings {
    tier = "db-f1-micro"
  }
  depends_on = [google_project_service.apis]
}

resource "google_sql_database" "db" {
  name     = "shortener"
  instance = google_sql_database_instance.pg.name
}

resource "google_sql_user" "u" {
  name     = "shortener"
  instance = google_sql_database_instance.pg.name
  password = random_password.db.result
}

# 5. Service Accounts y permisos
resource "google_service_account" "backend" {
  account_id   = "backend-sa"
  display_name = "Backend Service Account"
}

resource "google_service_account" "frontend" {
  account_id   = "frontend-sa"
  display_name = "Frontend Service Account"
}

resource "google_project_iam_member" "backend_sql" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.backend.email}"
}

resource "google_secret_manager_secret_iam_member" "b_db" {
  secret_id = google_secret_manager_secret.db.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.backend.email}"
}

resource "google_secret_manager_secret_iam_member" "b_sh" {
  secret_id = google_secret_manager_secret.shared.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.backend.email}"
}

resource "google_secret_manager_secret_iam_member" "f_sh" {
  secret_id = google_secret_manager_secret.shared.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.frontend.email}"
}

# 6. Cloud Run: Backend
resource "google_cloud_run_v2_service" "backend" {
  name     = "backend"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"

  template {
    service_account = google_service_account.backend.email
    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [google_sql_database_instance.pg.connection_name]
      }
    }
    containers {
      image = "${var.region}-docker.pkg.dev/${var.project_id}/app/backend:latest"
      
      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }

      env {
        name  = "DB_HOST"
        value = "/cloudsql/${google_sql_database_instance.pg.connection_name}"
      }
      env {
        name  = "DB_NAME"
        value = "shortener"
      }
      env {
        name  = "DB_USER"
        value = "shortener"
      }
      env {
        name = "DB_PASSWORD"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.db.secret_id
            version = "latest"
          }
        }
      }
      env {
        name = "SHARED_SECRET"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.shared.secret_id
            version = "latest"
          }
        }
      }
    }
  }
  depends_on = [google_artifact_registry_repository.app]
}

# 7. Cloud Run: Frontend
resource "google_cloud_run_v2_service" "frontend" {
  name     = "frontend"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"

  template {
    service_account = google_service_account.frontend.email
    containers {
      image = "${var.region}-docker.pkg.dev/${var.project_id}/app/frontend:latest"

      env {
        name  = "BACKEND_URL"
        value = google_cloud_run_v2_service.backend.uri
      }
      env {
        name = "SHARED_SECRET"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.shared.secret_id
            version = "latest"
          }
        }
      }
    }
  }
  depends_on = [google_artifact_registry_repository.app, google_cloud_run_v2_service.backend]
}

# 8. Acceso público
resource "google_cloud_run_v2_service_iam_member" "public_front" {
  name     = google_cloud_run_v2_service.frontend.name
  location = var.region
  role     = "roles/run.invoker"
  member   = "allUsers"
}

resource "google_cloud_run_v2_service_iam_member" "public_back" {
  name     = google_cloud_run_v2_service.backend.name
  location = var.region
  role     = "roles/run.invoker"
  member   = "allUsers"
}

# 9. Acceso obligatorio del evaluador (Sección 5 del README)
resource "google_project_iam_member" "eval_viewer" {
  project = var.project_id
  role    = "roles/viewer"
  member  = "user:vdrestrepot@unal.edu.co"
}

resource "google_project_iam_member" "eval_deleter" {
  project = var.project_id
  role    = "roles/resourcemanager.projectDeleter"
  member  = "user:vdrestrepot@unal.edu.co"
}

output "frontend_url" {
  value = google_cloud_run_v2_service.frontend.uri
}
