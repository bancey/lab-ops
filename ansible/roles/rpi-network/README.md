# RPi Network Role

This Ansible role manages the networking services Docker Swarm stack for Raspberry Pi hosts.

## Services

This stack includes the following services:

- **AdGuard Home** (`adguard`): DNS server with ad-blocking capabilities
  - Ports: 53 (DNS), 8000 (Web UI)
  - Runs on `rpi_network_adguard_hosts` (thanos and gamora). A host added there needs AdGuard set up
    on it first: until it answers DNS it fails the health check, and the update rolls back
  - Volumes: `/opt/adguard/config`, `/opt/adguard/work`

- **Twingate Connector** (`twingate`): Zero-trust VPN connector
  - Network mode: bridge
  - Environment: Configured via playbook variables

- **BunkerWeb** (`bunkerweb`): Security-focused reverse proxy
  - Ports: 80, 443, 5000
  - Environment: Configurable API whitelist

## Stack Location

The rendered Docker Swarm stack file is deployed to:
```
/opt/stacks/network.stack.yml
```

## Variables

Required variables (passed from playbook):
- `twingate`: Dictionary containing network and per-host tokens
- `twingate[inventory_hostname].refresh_token`: Twingate refresh token
- `twingate[inventory_hostname].access_token`: Twingate access token
- `twingate.network`: Twingate network name

From `group_vars/rpi.yaml`:
- `rpi_network_adguard_hosts`: Hosts that run AdGuard
- `rpi_dns_servers`, `rpi_dns_fallback`: The Pis' own DNS servers

## Updates and DNS

AdGuard is also the Pis' own DNS, so an update can stop a host from pulling the image it needs. To
avoid that, the role:
1. pulls every image on every host before deploying
2. updates one AdGuard at a time, and waits for each to answer DNS (the health check) before the next
3. fails if the update doesn't finish, or AdGuard doesn't answer on each of its hosts

`tasks/host_dns.yaml` sets the Pis' DNS servers through NetworkManager: this host's own AdGuard, the
other one, then the router. `rpi-ha.yaml` runs it before anything else. To undo it, delete
`/etc/NetworkManager/conf.d/90-lab-dns.conf` and run `nmcli general reload conf`.

## Usage

### Deploy the stack
```bash
ansible-playbook rpi-ha.yaml --tags network
```

### Manage the stack manually on the host
```bash
# Check status
docker service ls | grep rpi_network

# Reconcile stack
docker stack deploy -c /opt/stacks/network.stack.yml rpi_network

# View logs
docker service logs -f rpi_network_adguard

# Remove stack
docker stack rm rpi_network
```

## Dependencies

- Docker Engine with Swarm enabled

## Directory Structure

```
/opt/stacks/network.stack.yml  # Rendered stack manifest on manager
/opt/adguard/config/           # AdGuard configuration
/opt/adguard/work/             # AdGuard working directory
```
