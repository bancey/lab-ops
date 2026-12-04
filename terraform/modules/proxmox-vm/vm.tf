# Holds rebuild_trigger so a change to it can force the VM to be replaced
# (replace_triggered_by only accepts resource references, not variables).
resource "terraform_data" "rebuild" {
  triggers_replace = var.rebuild_trigger
}

resource "proxmox_virtual_environment_vm" "vm" {
  name        = var.vm_name
  vm_id       = var.vm_id
  description = var.vm_description
  pool_id     = var.resource_pool
  node_name   = var.target_node
  on_boot     = var.start_on_boot
  tags        = concat(["terraform"], var.tags)

  initialization {
    user_data_file_id    = proxmox_virtual_environment_file.cloud_config.id
    network_data_file_id = var.cloud_init_network_config ? proxmox_virtual_environment_file.network_config[0].id : null
    ip_config {
      ipv4 {
        address = var.ip_address
        gateway = var.gateway_ip_address
      }
    }
  }

  startup {
    order    = var.startup_order
    up_delay = var.startup_delay
  }

  agent {
    enabled = true
  }

  cpu {
    cores        = var.cpu_cores
    sockets      = var.cpu_sockets
    architecture = var.cpu_architecture
    type         = var.cpu_type
  }

  memory {
    dedicated = var.memory
  }

  network_device {
    bridge  = var.network_bridge_name
    vlan_id = var.vlan_tag
  }

  operating_system {
    type = "l26"
  }

  disk {
    datastore_id = "local-lvm"
    file_id      = var.image_id
    interface    = "virtio0"
    iothread     = true
    discard      = "on"
    size         = var.disk_size
  }

  lifecycle {
    replace_triggered_by = [terraform_data.rebuild]
    # The provider replaces the whole VM when network_data_file_id changes, including going
    # from unset to set. cloud-init only reads the network config on a VM's first boot, so a
    # change only matters for new VMs, and they get it when they're created. Ignoring it means
    # turning on cloud_init_network_config leaves VMs that already exist alone. To apply a new
    # network config to an existing VM, rebuild it with rebuild_trigger.
    ignore_changes = [initialization[0].network_data_file_id]
  }
}
