# This file is updated by Terraform to reflect the VMs deployed any updates should be made to the hosts.yaml.tpl file.
all:
  vars:
    ansible_user: bancey
  hosts:
%{ for vm_key, vm in vms ~}
    ${ vm_key }:
      ansible_host: ${ vm.ip_address }
%{ endfor ~}
%{ for ct_key, ct in cts ~}
    ${ ct_key }:
      ansible_host: ${ ct.ip_address }
      ansible_user: root
%{ endfor ~}
  children:
    rpi:
      hosts:
        thanos:
          ansible_host: 10.151.14.5
        gamora:
          ansible_host: 10.151.14.6
        # nebula temporarily excluded: its USB boot drive is failing (read I/O errors). Restore once reimaged on SSD.
        # nebula:
        #   ansible_host: 10.151.14.7
    proxmox_hosts:
      vars:
        ansible_user: root
      hosts:
        wanda:
          ansible_host: 10.151.14.11
        hela:
          ansible_host: 10.151.14.12
        thor:
          ansible_host: 10.151.14.13
        loki:
          ansible_host: 10.151.14.14
    proxmox_wanda:
      vars:
        ansible_user: root
      hosts:
        wanda:
          ansible_host: 10.151.14.11
    proxmox_tiny:
      vars:
        ansible_user: root
      hosts:
        hela:
          ansible_host: 10.151.14.12
        thor:
          ansible_host: 10.151.14.13
        loki:
          ansible_host: 10.151.14.14
    cloud:
      vars:
        ansible_user: ubuntu
      hosts:
        vps01.heimelska.co.uk:
          ansible_host: vps01.heimelska.co.uk
    openziti_controller:
      hosts:
        vps01.heimelska.co.uk:
    openziti_public_routers:
      hosts:
        vps01.heimelska.co.uk:
    openziti_private_routers:
      hosts:
        openziti:
        # nebula temporarily excluded: its USB boot drive is failing (read I/O errors). Restore once reimaged on SSD.
        # nebula:
    openziti_routers:
      children:
        openziti_public_routers:
        openziti_private_routers:
%{ for cluster_key, cluster in k8s ~}
    ${ cluster_key }:
      vars:
        k3s_etcd_datastore: ${ cluster.k3s_etcd_datastore }
        k3s_server:
          flannel-backend: 'none'
          disable:
            - flannel
            - local-storage
            - servicelb
            - traefik
          disable-network-policy: true
          disable-kube-proxy: true
          embedded-registry: true
          kube-apiserver-arg:
            - "oidc-issuer-url=https://login.microsoftonline.com/efc9b6c0-5193-43b1-a5a7-2ef3f29cd613/v2.0"
            - "oidc-client-id=aff85c5e-bc23-48cf-a00b-635674cb74c6"
            - "oidc-username-claim=email"
            - "oidc-groups-claim=groups"
            - "oidc-groups-prefix=entra:"
          write-kubeconfig-mode: "0644"
          cluster-cidr: ${ cluster.cidr }
          service-cidr: ${ cluster.service_cidr }%{ if cluster.load_balancer_address != null }
          tls-san: ${cluster.load_balancer_address}
        k3s_registration_address: ${cluster.load_balancer_address}%{ endif}
      hosts:
%{ for master_key, master in cluster.masters ~}
        ${ master_key }:
          ansible_host: ${ master }
%{ endfor ~}
%{ for worker_key, worker in cluster.workers ~}
        ${ worker_key }:
          ansible_host: ${ worker }
%{ endfor ~}
%{ endfor ~}