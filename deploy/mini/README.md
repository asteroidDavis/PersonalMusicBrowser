# mini preflight

`mini` is the deployment profile for small hosts: `arm64` or `amd64`, ~2–4 GB
of RAM, slow disks (a NAS, mini PC, or single-board computer).

`preflight.sh` is a read-only POSIX `sh` script (BusyBox-compatible) that
probes a target host over SSH without installing anything or modifying OS,
firewall, DNS, or storage settings.

- **Docker Compose (MVP control plane)** is the primary deployment target — it
  requires Docker Engine + Docker Compose v2 and does **not** require `k3s`,
  `k3d`, or privileged containers. See [`deploy/compose/README.md`](../compose/README.md).
- **Native K3s** is optional and checked only for informational sizing if you
  plan to install the Helm chart directly on a K3s cluster.

## Run

Enable SSH on the target host, then from the repo root:

```sh
make mini-preflight HOST=admin@<host-ip>
# Optional: also run throwaway container checks
make mini-preflight HOST=admin@<host-ip> PREFLIGHT_ARGS=--container-tests
```

or directly without `make`:

```sh
ssh admin@<host-ip> 'sh -s --' < deploy/mini/preflight.sh > mini-preflight.txt
```

Output is saved to `mini-preflight.txt` (git-ignored because it lists LAN
addresses). The block between `-----BEGIN SUMMARY-----` and
`-----END SUMMARY-----` prints `KEY=VALUE` lines used to verify host sizing.

## What it checks

| Area | Checks |
| --- | --- |
| System | model, OS version, arch (`aarch64` / `x86_64`), page size |
| Memory | total >= 3500 MB, available >= 1500 MB, swap |
| Kernel | cgroup v1/v2 controllers, overlay, networking modules, IP forwarding |
| Containers | Docker path, version, root dir, storage and cgroup driver, Compose v2 |
| Kubernetes (optional) | preinstalled `k3s`, `kubectl`, `helm` (not required for Docker Compose MVP) |
| Network | addresses, gateway, resolvers, port 53/80/443 usage, reachability of `ghcr.io`, Docker Hub, GitHub |
| Storage | free space per real filesystem and Docker root, disk type (HDD/SSD) |

The verdict prints `go`, `likely`, or `no-go` for Docker Compose (and optional
Kubernetes checks). For the Docker Compose MVP, only the Compose verdict needs
to be `go` or `likely`.
