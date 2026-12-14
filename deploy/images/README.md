# Images and release binaries

| Image | Contents | User |
| --- | --- | --- |
| `music-browser` | `music-browser`, `bulk-import`, `music-operations` (venv), `repomix` (Node 22) | 10001, unprivileged |
| `music-browser-pocketbase` | PocketBase (release zip checksum-verified at build), `pb_migrations` without the CI seed users | 10002, unprivileged |

Locally, `make images` builds only the host architecture with plain
`docker build` (BuildKit — no `docker buildx` plugin needed). CI builds both
`linux/amd64` and `linux/arm64` per-platform, runs `test-images.sh` against
each, and separately verifies the dual-platform buildx build produces
amd64+arm64 manifests (see `.github/workflows/ci.yml`). On pushes to `main`
CI also publishes both images to `ghcr.io/asteroiddavis` tagged
`<version>`, `<version>-<UTC timestamp>`, and `latest` (`music-browser`
uses the latest git tag, `music-browser-pocketbase` the PocketBase
version). Rust is
cross-compiled on the build host (`FROM --platform=$BUILDPLATFORM`), so arm64
builds don't run `cargo` under QEMU.

```sh
make images                                    # host arch, tagged :dev
make images PLATFORMS=linux/arm64 IMAGE_TAG=dev
make test-images                               # build, then smoke-test each image
make release-binaries IMAGE_TAG=v0.2.0         # dist/*.tar.gz + SHA256SUMS
```

`IMAGE_PREFIX`/`IMAGE_TAG` adjust the image tags. `MUSIC_OPERATIONS_REF`
picks the music_operations git ref installed in the image (default `main`).

On arm64, `music-operations --list-operations` reports `anthemscore` as
unavailable (AnthemScore has no Linux arm64 build); `repomix` works.
`generate_sheet_music` jobs need an x86_64/Windows/macOS host.

Defaults baked into `music-browser`: `BIND_ADDR=0.0.0.0:3000`,
`DATABASE_URL=sqlite:/data/music_browser.db`. Mount `/data` (and `/pb_data`
for PocketBase) on persistent storage. TLS is terminated by the gateway, so
`HTTPS_ENABLED` stays `false` in the container.
