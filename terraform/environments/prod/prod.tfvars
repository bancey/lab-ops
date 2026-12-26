env = "prod"

tenant_id = "efc9b6c0-5193-43b1-a5a7-2ef3f29cd613"

cloudflare_records = {
  "hass.heimelska.co.uk" = {
    type    = "CNAME"
    value   = "home.bancey.xyz"
    proxied = true
    ttl     = 1
    zone    = "lab"
  }
  "vps01.heimelska.co.uk" = {
    type    = "CNAME"
    value   = "vps-a1b66cea.vps.ovh.net"
    proxied = false
    ttl     = 1
    zone    = "lab"
  }
  "ziti.heimelska.co.uk" = {
    type    = "CNAME"
    value   = "vps-a1b66cea.vps.ovh.net"
    proxied = false
    ttl     = 1
    zone    = "lab"
  }
  "join.ziti.heimelska.co.uk" = {
    type    = "CNAME"
    value   = "vps-a1b66cea.vps.ovh.net"
    proxied = false
    ttl     = 1
    zone    = "lab"
  }
}

kubernetes_virtual_machines = {
  wanda = {
    target_nodes              = ["wanda"]
    ansible_trigger           = "24_12_2026_kernel_7_0_0_56"
    rebuild_trigger           = "30_11_2026_disk_full"
    cloud_init_network_config = true
    cluster_cidr              = "10.42.0.0/16"
    service_cidr              = "10.43.0.0/16"
    bgp_as                    = 64601
    disk_size                 = 20
    image                     = "resolute-server-cloudimg-amd64.img"
    master = {
      count              = 1
      cidr               = "10.151.15.8/29"
      gateway_ip_address = "10.151.15.1"
      vlan_tag           = "15"
    }
    worker = {
      count              = 4
      cidr               = "10.151.15.16/29"
      gateway_ip_address = "10.151.15.1"
      vlan_tag           = "15"
      memory             = 6144
    }
  }
  tiny = {
    target_nodes          = ["hela", "loki", "thor"]
    ansible_trigger       = "13_05_2025_2225"
    ansible_reboot_hosts  = false
    k3s_etcd_datastore    = true
    image                 = "noble-server-cloudimg-amd64.img"
    cluster_cidr          = "10.44.0.0/16"
    service_cidr          = "10.45.0.0/16"
    bgp_as                = 64602
    disk_size             = 20
    load_balancer_address = "10.151.16.200"
    master = {
      count              = 3
      cidr               = "10.151.16.8/29"
      gateway_ip_address = "10.151.16.1"
      vlan_tag           = "16"
      memory             = 6144
    }
    worker = {
      count              = 3
      cidr               = "10.151.16.16/29"
      gateway_ip_address = "10.151.16.1"
      vlan_tag           = "16"
      memory             = 12288
      disk_size          = 50
    }
  }
}

virtual_machines = {
  openziti = {
    node                = "loki"
    vm_id               = 290
    vm_description      = "OpenZiti private edge router"
    cpu_cores           = 2
    memory              = 4096
    ip_address          = "10.151.14.230"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 3
    startup_delay       = 10
    storage             = "local-lvm"
    disk_size           = 30
    image               = "noble-server-cloudimg-amd64.img"
  }
  openziti-restore-test = {
    node                = "thor"
    vm_id               = 999
    vm_description      = "OpenZiti controller restore test - remove after."
    cpu_cores           = 2
    memory              = 4096
    ip_address          = "10.151.14.231"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 3
    startup_delay       = 10
    storage             = "local-lvm"
    disk_size           = 30
    image               = "resolute-server-cloudimg-amd64.img"
  }
}

containers = {
  haproxy0 = {
    node                = "hela"
    ct_id               = 250
    ct_description      = "Hela HAProxy LXC Container. Load Balances services including K8S control plane."
    cpu_cores           = 1
    memory              = 512
    ip_address          = "10.151.16.201"
    gateway_ip_address  = "10.151.16.1"
    network_bridge_name = "vmbr1"
    vlan_tag            = "16"
    startup_order       = 0
    startup_delay       = 0
    storage             = "local-lvm"
  }
  haproxy1 = {
    node                = "loki"
    ct_id               = 251
    ct_description      = "Loki HAProxy LXC Container. Load Balances services including K8S control plane."
    cpu_cores           = 1
    memory              = 512
    ip_address          = "10.151.16.202"
    gateway_ip_address  = "10.151.16.1"
    network_bridge_name = "vmbr1"
    vlan_tag            = "16"
    startup_order       = 0
    startup_delay       = 0
    storage             = "local-lvm"
  }
  haproxy2 = {
    node                = "thor"
    ct_id               = 252
    ct_description      = "Thor HAProxy LXC Container. Load Balances services including K8S control plane."
    cpu_cores           = 1
    memory              = 512
    ip_address          = "10.151.16.203"
    gateway_ip_address  = "10.151.16.1"
    network_bridge_name = "vmbr1"
    vlan_tag            = "16"
    startup_order       = 0
    startup_delay       = 0
    storage             = "local-lvm"
  }
  matter-server = {
    node                = "hela"
    ct_id               = 260
    ct_description      = "Matter Server LXC Container. Provides Matter controller and Thread Border Router (OTBR) for Home Assistant."
    cpu_cores           = 2
    memory              = 2048
    ip_address          = "10.151.14.110"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 5
    startup_delay       = 10
    storage             = "local-lvm"
    unprivileged        = false
    enable_ipv6         = true # OTBR needs SLAAC/RA on its infra interface to border-route between the LAN and the Thread mesh
    device_passthrough = [
      {
        path = "/dev/net/tun" # required by OTBR to create its Thread (wpan0) tun interface
      }
    ]
  }
  mariadb0 = {
    node                = "hela"
    ct_id               = 270
    ct_description      = "MariaDB Galera Cluster Node 0 - Hela"
    cpu_cores           = 2
    memory              = 2048
    disk_size           = "50"
    ip_address          = "10.151.14.210"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 1
    startup_delay       = 5
    storage             = "local-lvm"
  }
  mariadb1 = {
    node                = "loki"
    ct_id               = 271
    ct_description      = "MariaDB Galera Cluster Node 1 - Loki"
    cpu_cores           = 2
    memory              = 2048
    disk_size           = "50"
    ip_address          = "10.151.14.211"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 1
    startup_delay       = 5
    storage             = "local-lvm"
  }
  mariadb2 = {
    node                = "thor"
    ct_id               = 272
    ct_description      = "MariaDB Galera Cluster Node 2 - Thor"
    cpu_cores           = 2
    memory              = 2048
    disk_size           = "50"
    ip_address          = "10.151.14.212"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 1
    startup_delay       = 5
    storage             = "local-lvm"
  }
  proxysql0 = {
    node                = "hela"
    ct_id               = 273
    ct_description      = "ProxySQL 0 - Hela - MariaDB Galera Cluster Load Balancer"
    cpu_cores           = 1
    memory              = 512
    ip_address          = "10.151.14.216"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 2
    startup_delay       = 10
    storage             = "local-lvm"
  }
  proxysql1 = {
    node                = "loki"
    ct_id               = 274
    ct_description      = "ProxySQL 1 - Loki - MariaDB Galera Cluster Load Balancer"
    cpu_cores           = 1
    memory              = 512
    ip_address          = "10.151.14.217"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 2
    startup_delay       = 10
    storage             = "local-lvm"
  }
  proxysql2 = {
    node                = "thor"
    ct_id               = 275
    ct_description      = "ProxySQL 2 - Thor - MariaDB Galera Cluster Load Balancer"
    cpu_cores           = 1
    memory              = 512
    ip_address          = "10.151.14.218"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 2
    startup_delay       = 10
    storage             = "local-lvm"
  }
  postgresql0 = {
    node                = "hela"
    ct_id               = 280
    ct_description      = "PostgreSQL Streaming Replication Node 0 - Hela (Primary)"
    cpu_cores           = 2
    memory              = 2048
    ip_address          = "10.151.14.220"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 1
    startup_delay       = 5
    storage             = "local-lvm"
  }
  postgresql1 = {
    node                = "loki"
    ct_id               = 281
    ct_description      = "PostgreSQL Streaming Replication Node 1 - Loki (Standby)"
    cpu_cores           = 2
    memory              = 2048
    ip_address          = "10.151.14.221"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 1
    startup_delay       = 5
    storage             = "local-lvm"
  }
  postgresql2 = {
    node                = "thor"
    ct_id               = 282
    ct_description      = "PostgreSQL Streaming Replication Node 2 - Thor (Standby)"
    cpu_cores           = 2
    memory              = 2048
    ip_address          = "10.151.14.222"
    gateway_ip_address  = "10.151.14.1"
    network_bridge_name = "vmbr0"
    startup_order       = 1
    startup_delay       = 5
    storage             = "local-lvm"
  }
}

ansible = {
  "haproxy" = {
    nodes    = ["hela", "loki", "thor"]
    playbook = "haproxy.yaml"
    secrets = {
      "keepalived_pass" = "keepalived-pass"
    }
    trigger = "23-02-2026-1500"
  }
  "matter-server" = {
    nodes    = ["hela", "loki", "thor"]
    playbook = "matter-server.yaml"
    trigger  = "23-02-2026-0830"
  }
  "mariadb" = {
    nodes    = ["hela", "loki", "thor"]
    playbook = "mariadb.yaml"
    secrets = {
      "mariadb_root_password"          = "MariaDB-Root-Password"
      "mariadb_galera_password"        = "MariaDB-Galera-Password"
      "proxysql_admin_password"        = "ProxySQL-Admin-Password"
      "proxysql_monitor_password"      = "ProxySQL-Monitor-Password"
      "keepalived_proxysql_pass"       = "ProxySQL-Keepalived-Password"
      "mariadb_bunkerweb_password"     = "MariaDB-Bunkerweb-Password"
      "mariadb_homeassistant_password" = "MariaDB-HomeAssistant-Password"
      "mariadb_pelican_password"       = "MariaDB-Pelican-Password"
      "backup_sas_token"               = "MariaDB-Backup-SAS-Token"
      "gatus_external_endpoint_token"  = "Gatus-External-Endpoint-Token"
    }
    arguments = " -e backup_storage_account_name=banceyprodstor"
    trigger   = "21-10-2026-1200"
  }
  "postgresql" = {
    nodes    = ["hela", "loki", "thor"]
    playbook = "postgresql.yaml"
    secrets = {
      "postgresql_superuser_password"   = "PostgreSQL-Superuser-Password"
      "postgresql_replication_password" = "PostgreSQL-Replication-Password"
      "keepalived_postgresql_pass"      = "PostgreSQL-Keepalived-Password"
      "backup_sas_token"                = "PostgreSQL-Backup-SAS-Token"
      "radarr_postgresql_password"      = "PostgreSQL-Radarr-Password"
      "sonarr_postgresql_password"      = "PostgreSQL-Sonarr-Password"
      "monica_postgresql_password"      = "PostgreSQL-Monica-Password"
      "openwebui_postgresql_password"   = "PostgreSQL-OpenWebUI-Password"
      "paperless_postgresql_password"   = "PostgreSQL-Paperless-Password"
      "vikunja_postgresql_password"     = "PostgreSQL-Vikunja-Password"
    }
    arguments = " -e backup_storage_account_name=banceyprodstor"
    trigger   = "18-06-2026-1800"
  }
}

images = {
  "jammy-server-cloudimg-amd64.img"    = { url = "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img" }
  "noble-server-cloudimg-amd64.img"    = { url = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img" }
  "resolute-server-cloudimg-amd64.img" = { url = "https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img" }
}

twingate_groups = ["all", "plex", "pve", "tiny_k8s", "wanda_k8s"]
twingate_service_accounts = {
  "AzureDevOps" = {}
}
twingate_networks = {
  banceylab = {
    connectors = ["banceylab-connector", "banceylab-connector-2", "banceylab-tiny-k8s"]
  }
}

twingate_resources = {
  "banceylab-tiny-k8s" = {
    record = "10.151.16.0/24"
    twingate = {
      network = "banceylab"
      access = {
        groups           = ["tiny_k8s", "all"]
        service_accounts = ["AzureDevOps"]
      }
      protocols = {
        tcp = {
          policy = "RESTRICTED"
          ports  = ["22", "6443"]
        }
      }
    }
  }
  "banceylab-wanda-k8s" = {
    record = "10.151.15.0/24"
    twingate = {
      network = "banceylab"
      access = {
        groups           = ["wanda_k8s", "all"]
        service_accounts = ["AzureDevOps"]
      }
      protocols = {
        tcp = {
          policy = "RESTRICTED"
          ports  = ["22", "6443"]
        }
      }
    }
  }
}

adguard_filters = {
  "AdGuard DNS filter" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt"
  }
  "AWAvenue Ads Rule" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_53.txt"
  }
  "1Hosts (Lite)" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_24.txt"
  }
  "Dan Pollock's List" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_4.txt"
  }
  "HaGeZi's Normal Blocklist" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_34.txt"
  }
  "HaGeZi's Pro Blocklist" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_48.txt"
  }
  "HaGeZi's Pro++ Blocklist" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_51.txt"
  }
  "OISD Blocklist Small" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_5.txt"
  }
  "OISD Blocklist Big" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_27.txt"
  }
  "Steven Black's List" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_33.txt"
  }
  "Peter Lowe's Blocklist" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_3.txt"
  }
  "HaGeZi's Ultimate Blocklist" = {
    url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_49.txt"
  }
}

adguard_user_rules = [
  "@@||whattoexpect.com^$important",
  "@@||analytics.twingate.com^$important",
  "@@||msmetrics.ws.sonos.com^$important",
  "@@||graph.facebook.com^$important",
  "@@||b-graph.facebook.com^$important",
  "@@||web.facebook.com^$important",
  "@@||graph.instagram.com^$important",
  "@@||e.reddit.com^$important",
  "@@||alb.reddit.com^$important",
  "@@||applicationinsights.azure.com^$important",
  "@@||api.loganalytics.io^$important",
  "@@||dynatrace.com^$important",
]
