#!/usr/bin/env bash
set -euo pipefail

echo "Validating rendered stack templates with ansible syntax and YAML parsing"
ansible-playbook -i ansible/hosts.yaml --syntax-check ansible/rpi-ha.yaml

python3 <<'PY'
from pathlib import Path

import yaml
from jinja2 import Environment, FileSystemLoader

env = Environment(loader=FileSystemLoader("stacks"))
# Ansible's bool filter, which the templates use and plain Jinja lacks.
env.filters["bool"] = lambda value: str(value).strip().lower() in ("1", "true", "yes", "on")

render_plan = [
	(
		"network.stack.yml.j2",
		{
			"twingate": {
				"network": "bancetech",
				"thanos": {
					"refresh_token": "mock-refresh-token",
					"access_token": "mock-access-token",
				},
			},
			"rpi_swarm_node_roles": {"thanos": "manager", "nebula": "manager", "gamora": "manager"},
			"rpi_network_adguard_hosts": ["thanos", "gamora"],
			"rpi_network_bunkerweb_replicas": 1,
		},
	),
	(
		"monitoring.stack.yml.j2",
		{
			"adguard_username": "mock-user",
			"adguard_password": "mock-password",
			"rpi_monitoring_adguard_exporter_replicas": 1,
			"rpi_monitoring_gatus_replicas": 1,
			"rpi_monitoring_gatus_hosts": ["thanos", "gamora"],
		},
	),
	(
		# Basic auth on: Gatus loses its published port to the gatus_proxy_<host> nginx.
		"monitoring.stack.yml.j2",
		{
			"adguard_username": "mock-user",
			"adguard_password": "mock-password",
			"rpi_monitoring_adguard_exporter_replicas": 1,
			"rpi_monitoring_gatus_hosts": ["thanos", "gamora"],
			"gatus_basic_enabled": True,
			"hostvars": {
				"thanos": {"gatus_proxy_config": {"checksum": "0" * 40}},
				# gamora deliberately missing, as under --limit: must still render.
				"gamora": {},
			},
		},
	),
]

for template_name, context in render_plan:
	rendered = env.get_template(template_name).render(**context)
	parsed = yaml.safe_load(rendered)
	published = [
		(name, port["published"])
		for name, service in parsed["services"].items()
		for port in service.get("ports", [])
		if port.get("mode") == "host"
	]
	if context.get("rpi_network_adguard_hosts"):
		constraints = parsed["services"]["adguard"]["deploy"]["placement"]["constraints"]
		assert constraints == ["node.role == manager", "node.hostname != nebula"], constraints
	if context.get("rpi_monitoring_gatus_hosts"):
		gatus_8080 = sorted(name for name, port in published if port == 8080)
		expected = sorted(
			("gatus_proxy_" if context.get("gatus_basic_enabled") else "gatus_") + host
			for host in context["rpi_monitoring_gatus_hosts"]
		)
		assert gatus_8080 == expected, f"8080 published by {gatus_8080}, expected {expected}"
	Path("/tmp").joinpath(template_name.replace(".j2", "")).write_text(rendered)
	print(f"Rendered and parsed {template_name}")
PY

echo "Validation passed"
