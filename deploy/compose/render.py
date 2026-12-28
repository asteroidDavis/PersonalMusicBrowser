#!/usr/bin/env python3
"""Render a bridge-network Docker Compose stack from the Helm chart values.

Reads deploy/helm/music-browser/values.yaml (plus values-mini.yaml and any
extra --values overrides) so the Helm chart stays the single source of truth.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
from typing import Any

import yaml


def deep_merge(base: dict[str, Any], override: dict[str, Any]) -> dict[str, Any]:
    merged = dict(base)
    for k, v in override.items():
        if isinstance(v, dict) and isinstance(merged.get(k), dict):
            merged[k] = deep_merge(merged[k], v)
        else:
            merged[k] = v
    return merged


def load_values(chart_dir: Path, extra_values: list[Path]) -> dict[str, Any]:
    values: dict[str, Any] = {}
    for path in [chart_dir / "values.yaml", chart_dir / "values-mini.yaml", *extra_values]:
        if path.is_file():
            data = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
            values = deep_merge(values, data)
    return values


def k8s_mem_to_compose(limit: str) -> str:
    if limit.endswith("Mi"):
        return f"{limit[:-2]}m"
    if limit.endswith("Gi"):
        return f"{limit[:-2]}g"
    return limit.lower()


def render(chart_dir: Path, out_dir: Path, extra_values: list[Path]) -> None:
    values = load_values(chart_dir, extra_values)
    chart_meta = yaml.safe_load((chart_dir / "Chart.yaml").read_text(encoding="utf-8"))

    hostname = os.environ.get("HOSTNAME_FQDN") or values.get("hostname", "music.home.arpa")
    lan_ip = os.environ.get("LAN_IP") or "127.0.0.1"
    default_registry = values.get("image", {}).get("registry", "ghcr.io/asteroiddavis")
    default_tag = values.get("image", {}).get("tag") or chart_meta.get("appVersion", "latest")

    mb = values["musicBrowser"]
    pb = values["pocketbase"]
    ing = values["ingress"]
    dns = values["lanDns"]

    mb_port = int(mb.get("port", 3000))
    pb_port = int(pb.get("port", 8090))
    mb_uid = int(mb.get("fsGroup", 10001))
    pb_uid = int(pb.get("fsGroup", 10002))
    traefik_image = ing.get("image", "traefik:v3.6")
    coredns_image = dns.get("image", "coredns/coredns:1.12.1")
    min_tls = ing.get("minTlsVersion", "VersionTLS13")
    sec_headers = ing.get("securityHeaders", {})
    hsts_seconds = int(sec_headers.get("hstsSeconds", 31536000))
    hsts_subdomains = bool(sec_headers.get("includeSubdomains", True))
    access_log = ing.get("accessLog", {})
    upstreams = " ".join(dns.get("upstreams", ["1.1.1.1", "9.9.9.9"]))

    mb_env: dict[str, str] = {
        "BIND_ADDR": f"0.0.0.0:{mb_port}",
        "DATABASE_URL": "sqlite:/data/music_browser.db",
        "POCKETBASE_URL": f"http://pocketbase:{pb_port}",
        "AUTH_COOKIE_SECURE": "true",
        "CSRF_COOKIE_SECURE": "true",
        "CSRF_SECRET": "${CSRF_SECRET:-dev-local-csrf-secret-change-me-32b}",
        "TRUST_DIR": "/etc/music-browser/trust",
        "HOME": "/data",
    }
    for k, v in (mb.get("env") or {}).items():
        mb_env[str(k)] = str(v)

    compose = {
        "services": {
            "traefik": {
                "image": traefik_image,
                "user": "65532:65532",
                "read_only": True,
                "restart": "unless-stopped",
                "cap_drop": ["ALL"],
                "security_opt": ["no-new-privileges:true"],
                "mem_limit": k8s_mem_to_compose(
                    ing.get("resources", {}).get("limits", {}).get("memory", "128Mi")
                ),
                "ports": [
                    "${BIND_IP:-127.0.0.1}:${HTTP_PORT:-80}:8080",
                    "${BIND_IP:-127.0.0.1}:${HTTPS_PORT:-443}:8443",
                ],
                "volumes": [
                    "./traefik/traefik.yml:/etc/traefik/traefik.yml:ro",
                    "./traefik/dynamic.yml:/etc/traefik/dynamic.yml:ro",
                    "${TLS_CERT_DIR:-./certs}:/etc/traefik/certs:ro",
                ],
                "depends_on": {
                    "music-browser": {"condition": "service_healthy"},
                },
                "healthcheck": {
                    "test": ["CMD", "traefik", "healthcheck", "--ping"],
                    "interval": "10s",
                    "timeout": "5s",
                    "retries": 6,
                },
                "networks": ["control-plane"],
            },
            "coredns": {
                "image": coredns_image,
                "user": "65532:65532",
                "read_only": True,
                "restart": "unless-stopped",
                "cap_drop": ["ALL"],
                # /coredns carries file cap_net_bind_service; keep in bounding set
                # so exec succeeds while still listening on unprivileged 5353.
                "cap_add": ["NET_BIND_SERVICE"],
                "security_opt": ["no-new-privileges:true"],
                "mem_limit": k8s_mem_to_compose(
                    dns.get("resources", {}).get("limits", {}).get("memory", "64Mi")
                ),
                "command": ["-conf", "/etc/coredns/Corefile"],
                "ports": [
                    "${BIND_IP:-127.0.0.1}:${DNS_PORT:-53}:5353/udp",
                    "${BIND_IP:-127.0.0.1}:${DNS_PORT:-53}:5353/tcp",
                ],
                "volumes": [
                    "./coredns/Corefile:/etc/coredns/Corefile:ro",
                ],
                "networks": ["control-plane"],
            },
            "pocketbase": {
                "image": f"${{IMAGE_PREFIX-{default_registry}/}}music-browser-pocketbase:${{IMAGE_TAG:-{default_tag}}}",
                "user": f"{pb_uid}:{pb_uid}",
                "read_only": True,
                "restart": "unless-stopped",
                "cap_drop": ["ALL"],
                "security_opt": ["no-new-privileges:true"],
                "mem_limit": k8s_mem_to_compose(
                    pb.get("resources", {}).get("limits", {}).get("memory", "256Mi")
                ),
                "tmpfs": ["/tmp"],
                "volumes": [
                    "${DATA_DIR:-./data}/pb:/pb_data",
                ],
                "healthcheck": {
                    "test": ["CMD", "wget", "-qO-", f"http://127.0.0.1:{pb_port}/api/health"],
                    "interval": "5s",
                    "timeout": "3s",
                    "retries": 12,
                },
                "networks": ["control-plane"],
            },
            "music-browser": {
                "image": f"${{IMAGE_PREFIX-{default_registry}/}}music-browser:${{IMAGE_TAG:-{default_tag}}}",
                "user": f"{mb_uid}:{mb_uid}",
                "read_only": True,
                "restart": "unless-stopped",
                "cap_drop": ["ALL"],
                "security_opt": ["no-new-privileges:true"],
                "mem_limit": k8s_mem_to_compose(
                    mb.get("resources", {}).get("limits", {}).get("memory", "384Mi")
                ),
                "tmpfs": ["/tmp"],
                "environment": mb_env,
                "volumes": [
                    "${DATA_DIR:-./data}/app:/data",
                    "${TRUST_DIR:-./trust}:/etc/music-browser/trust:ro",
                ],
                "depends_on": {
                    "pocketbase": {"condition": "service_healthy"},
                },
                "healthcheck": {
                    "test": [
                        "CMD",
                        "python3",
                        "-c",
                        f"import urllib.request; urllib.request.urlopen('http://127.0.0.1:{mb_port}/healthz')",
                    ],
                    "interval": "5s",
                    "timeout": "3s",
                    "retries": 12,
                },
                "networks": ["control-plane"],
            },
        },
        "networks": {
            "control-plane": {
                "driver": "bridge",
            }
        },
    }

    traefik_static: dict[str, Any] = {
        "entryPoints": {
            "web": {"address": ":8080"},
            "websecure": {"address": ":8443"},
            "ping": {"address": ":8082"},
        },
        "ping": {"entryPoint": "ping"},
        "providers": {
            "file": {
                "filename": "/etc/traefik/dynamic.yml",
                "watch": False,
            }
        },
        "log": {"level": "INFO"},
    }
    if access_log.get("enabled", True):
        traefik_static["accessLog"] = {"format": access_log.get("format", "json")}

    traefik_dynamic = {
        "tls": {
            "certificates": [
                {
                    "certFile": "/etc/traefik/certs/tls.crt",
                    "keyFile": "/etc/traefik/certs/tls.key",
                }
            ],
            "options": {
                "default": {
                    "minVersion": min_tls,
                }
            },
        },
        "http": {
            "middlewares": {
                "https-redirect": {
                    "redirectScheme": {
                        "scheme": "https",
                        "permanent": True,
                    }
                },
                "security-headers": {
                    "headers": {
                        "stsSeconds": hsts_seconds,
                        "stsIncludeSubdomains": hsts_subdomains,
                        "stsPreload": False,
                        "contentTypeNosniff": True,
                        "frameDeny": True,
                    }
                },
            },
            "routers": {
                "trust-http": {
                    "entryPoints": ["web"],
                    "rule": f"Host(`{hostname}`) && PathPrefix(`/trust`)",
                    "priority": 100,
                    "service": "music-browser",
                },
                "http-redirect": {
                    "entryPoints": ["web"],
                    "rule": f"Host(`{hostname}`)",
                    "priority": 10,
                    "middlewares": ["https-redirect"],
                    "service": "music-browser",
                },
                "app-https": {
                    "entryPoints": ["websecure"],
                    "rule": f"Host(`{hostname}`)",
                    "middlewares": ["security-headers"],
                    "service": "music-browser",
                    "tls": {"options": "default"},
                },
            },
            "services": {
                "music-browser": {
                    "loadBalancer": {
                        "servers": [{"url": f"http://music-browser:{mb_port}"}],
                    }
                }
            },
        },
    }

    records = dict(dns.get("records") or {})
    records.setdefault(hostname, lan_ip)
    host_lines = "\n".join(f"        {ip} {name}" for name, ip in sorted(records.items()))
    corefile = (
        ".:5353 {\n"
        "    hosts {\n"
        f"{host_lines}\n"
        "        fallthrough\n"
        "    }\n"
        f"    forward . {upstreams}\n"
        "    cache 300\n"
        "    errors\n"
        "    health :8080\n"
        "    ready :8181\n"
        "}\n"
    )

    env_example = (
        f"BIND_IP={lan_ip}\n"
        f"LAN_IP={lan_ip}\n"
        f"HOSTNAME_FQDN={hostname}\n"
        f"HTTP_PORT={int(ing.get('httpPort', 80))}\n"
        f"HTTPS_PORT={int(ing.get('httpsPort', 443))}\n"
        "DNS_PORT=53\n"
        f"IMAGE_PREFIX={default_registry}/\n"
        f"IMAGE_TAG={default_tag}\n"
        "CSRF_SECRET=replace-with-random-48-char-secret\n"
        "TLS_CERT_DIR=./certs\n"
        "TRUST_DIR=./trust\n"
        "DATA_DIR=./data\n"
    )

    (out_dir / "traefik").mkdir(parents=True, exist_ok=True)
    (out_dir / "coredns").mkdir(parents=True, exist_ok=True)

    (out_dir / "docker-compose.yml").write_text(
        "# Generated from deploy/helm/music-browser — do not edit by hand.\n"
        + yaml.safe_dump(compose, sort_keys=False),
        encoding="utf-8",
    )
    (out_dir / "traefik" / "traefik.yml").write_text(
        yaml.safe_dump(traefik_static, sort_keys=False),
        encoding="utf-8",
    )
    (out_dir / "traefik" / "dynamic.yml").write_text(
        yaml.safe_dump(traefik_dynamic, sort_keys=False),
        encoding="utf-8",
    )
    (out_dir / "coredns" / "Corefile").write_text(corefile, encoding="utf-8")
    (out_dir / ".env.example").write_text(env_example, encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description="Translate Helm chart values into Docker Compose.")
    parser.add_argument("--chart", default="deploy/helm/music-browser", type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--values", action="append", default=[], type=Path)
    args = parser.parse_args()
    render(args.chart, args.out, args.values)


if __name__ == "__main__":
    main()
