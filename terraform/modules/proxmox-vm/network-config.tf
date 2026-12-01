resource "proxmox_virtual_environment_file" "network_config" {
  count = var.cloud_init_network_config ? 1 : 0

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
