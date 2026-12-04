# Created for every VM, whether or not it uses it. Proxmox rebuilds the cloud-init drive from the
# snippets a VM references on every start, so a VM still pointing at this file can't start once
# it's gone. vm.tf ignores later changes to that reference, so turning cloud_init_network_config
# off again would otherwise delete the file under a VM that still uses it.
resource "proxmox_virtual_environment_file" "network_config" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.target_node

  source_raw {
    data = templatefile("${path.module}/network-config.tftpl", {
      ip_address         = var.ip_address
      gateway            = var.gateway_ip_address
      dns_servers        = var.dns_servers
      dns_search_domains = var.dns_search_domains
    })

    file_name = "${var.vm_name}-network-config.yaml"
  }
}
