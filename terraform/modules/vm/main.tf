locals {
  data_disk = "${var.vm_name}-data"
  logs_disk = "${var.vm_name}-logs"
}

# Persistent disks live outside the VM: replacing the VM keeps the apps and their data.
resource "google_compute_disk" "data" {
  name = local.data_disk
  type = "pd-balanced"
  zone = var.zone
  size = var.data_disk_gb
  lifecycle { prevent_destroy = true }
}

resource "google_compute_disk" "logs" {
  name = local.logs_disk
  type = "pd-balanced"
  zone = var.zone
  size = var.logs_disk_gb
  lifecycle { prevent_destroy = true }
}

# The VM runs as its own service account (no project-wide default account).
resource "google_service_account" "vm" {
  account_id   = "${var.vm_name}-vm"
  display_name = "VM ${var.vm_name}"
}

resource "google_project_iam_member" "vm_logging" {
  project = var.project
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.vm.email}"
}

resource "google_compute_instance" "vm" {
  name                      = var.vm_name
  machine_type              = var.machine_type
  zone                      = var.zone
  deletion_protection       = var.deletion_protection
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = var.image # pinned image: the OS only changes when the instance repo says so
      size  = var.boot_disk_gb
    }
  }

  # device_name makes /dev/disk/by-id/scsi-0Google_PersistentDisk_<name> match the cloud-config
  attached_disk {
    source      = google_compute_disk.data.id
    device_name = local.data_disk
  }
  attached_disk {
    source      = google_compute_disk.logs.id
    device_name = local.logs_disk
  }

  network_interface {
    network    = var.network
    subnetwork = var.subnetwork == "" ? null : var.subnetwork
    # no access_config: no public IP. Apps are reached through Cloudflare Tunnel; admin access through IAP.
  }

  service_account {
    email  = google_service_account.vm.email
    scopes = ["https://www.googleapis.com/auth/logging.write"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    enable-oslogin         = "TRUE"
    enable-guest-attributes = "TRUE"
    user-data = templatefile("${path.module}/cloud-config.tftpl", {
      timezone            = var.timezone
      interactive_user    = var.interactive_user
      dockremap_uid_start = var.dockremap_uid_start
      dockremap_gid_start = var.dockremap_gid_start
      data_disk           = local.data_disk
      logs_disk           = local.logs_disk
      apps_root           = var.apps_root
    })
  }

  lifecycle {
    # Protect the disks' data: never create the replacement VM before the old one released them.
    create_before_destroy = false
  }
}

# SSH only through IAP's address range (used by the deploy workflow).
resource "google_compute_firewall" "iap_ssh" {
  name          = "${var.vm_name}-allow-iap-ssh"
  network       = var.network
  direction     = "INGRESS"
  source_ranges = ["35.235.240.0/20"]
  target_service_accounts = [google_service_account.vm.email]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# Who may log in (OS Login) and who may deploy via IAP.
resource "google_compute_instance_iam_member" "deploy_login" {
  instance_name = google_compute_instance.vm.name
  zone          = var.zone
  role          = "roles/compute.osAdminLogin"
  member        = "serviceAccount:${var.deploy_service_account}"
}

resource "google_compute_instance_iam_member" "admin_login" {
  for_each      = toset(var.admin_members)
  instance_name = google_compute_instance.vm.name
  zone          = var.zone
  role          = "roles/compute.osAdminLogin"
  member        = each.value
}

# Health check without SSH: the VM publishes a guest attribute when it is up (see cloud-config).
check "vm_booted" {
  data "google_compute_instance_guest_attributes" "ready" {
    name      = google_compute_instance.vm.name
    zone      = var.zone
    query_path = "apps/ready"
  }
  assert {
    condition     = try(data.google_compute_instance_guest_attributes.ready.query_value[0].value, "") == "true"
    error_message = "VM ${var.vm_name} has not reported apps/ready yet (guest attribute). Check the serial console output."
  }
}

output "instance_id" { value = google_compute_instance.vm.instance_id }
