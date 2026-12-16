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

# The VM runs WITHOUT a service account unless you give one (var.service_account, created and granted by you),
# so this configuration never needs rights to create accounts or change project IAM.

# The configured image string (a pinned image or a family). The VM is replaced only when THIS string changes;
# Google publishing a newer image inside a family never replaces a running VM (Container-Optimized OS updates itself).
resource "terraform_data" "image" {
  input = var.image
}

resource "google_compute_instance" "vm" {
  name                      = var.vm_name
  machine_type              = var.machine_type
  zone                      = var.zone
  deletion_protection       = var.deletion_protection
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = var.image # a pinned image, or a family such as projects/cos-cloud/global/images/family/cos-stable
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

  dynamic "service_account" {
    for_each = var.service_account == "" ? [] : [var.service_account]
    content {
      email  = service_account.value
      scopes = ["https://www.googleapis.com/auth/logging.write"]
    }
  }

  tags = [var.vm_name] # the firewall rule below targets this tag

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
    ignore_changes        = [boot_disk[0].initialize_params[0].image]
    replace_triggered_by  = [terraform_data.image]
  }
}

# SSH only through IAP's address range (used by the deploy workflow).
resource "google_compute_firewall" "iap_ssh" {
  name          = "${var.vm_name}-allow-iap-ssh"
  network       = var.network
  direction     = "INGRESS"
  source_ranges = ["35.235.240.0/20"]
  target_tags   = [var.vm_name]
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
