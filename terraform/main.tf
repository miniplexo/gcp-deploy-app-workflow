module "vm" {
  source = "./modules/vm"

  project                = var.project
  zone                   = var.zone
  vm_name                = var.vm_name
  machine_type           = var.machine_type
  image                  = var.image
  boot_disk_gb           = var.boot_disk_gb
  data_disk_gb           = var.data_disk_gb
  logs_disk_gb           = var.logs_disk_gb
  network                = var.network
  subnetwork             = var.subnetwork
  timezone               = var.timezone
  interactive_user       = var.interactive_user
  dockremap_uid_start    = var.dockremap_uid_start
  dockremap_gid_start    = var.dockremap_gid_start
  deploy_service_account = var.deploy_service_account
  service_account        = var.service_account
  admin_members          = var.admin_members
  deletion_protection    = var.deletion_protection
  apps_root              = var.apps_root
}

output "instance_id" { value = module.vm.instance_id }
