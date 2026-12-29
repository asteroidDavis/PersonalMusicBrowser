.PHONY: backup ara-test ara-plugin ara-clean rust-clean rust-run pocketbase-run pocketbase-run-insecure start stop mini-preflight images test-images release-binaries

backup:
	@BRANCH=$$(git rev-parse --abbrev-ref HEAD | sed 's/\//-/g') && \
	COMMIT=$$(git rev-parse --short HEAD) && \
	cp music_browser/music_browser.db "music_browser/music_browser.db.bak.$${BRANCH}.$${COMMIT}" && \
	echo "Backed up database to music_browser/music_browser.db.bak.$${BRANCH}.$${COMMIT}"

# Host-free C++ unit tests for the JUCE ARA plugin core (~15s, no JUCE deps).
ara-test:
	cmake -S music_ara_client -B music_ara_client/build \
	      -DMUSIC_ARA_BUILD_PLUGIN=OFF -DMUSIC_ARA_BUILD_TESTS=ON
	cmake --build music_ara_client/build --target sendtohub_core_tests -j
	ctest --test-dir music_ara_client/build --output-on-failure

# Full JUCE ARA VST3 build (fetches JUCE + ARA SDK; ~10 min first run).
ara-plugin:
	cmake -S music_ara_client -B music_ara_client/build-plugin \
	      -DMUSIC_ARA_BUILD_PLUGIN=ON -DMUSIC_ARA_BUILD_TESTS=OFF \
	      -DCMAKE_BUILD_TYPE=Release
	cmake --build music_ara_client/build-plugin --target SendToHubPlugin_VST3 -j

ara-clean:
	rm -rf music_ara_client/build music_ara_client/build-plugin music_ara_client/build-precommit

# Rust commands
rust-clean:
	@. ~/.cargo/env && cd music_browser && cargo clean
	@rm -rf music_browser/target
	@echo "Cleaned Rust target directories."

rust-run:
	@. ~/.cargo/env && cd music_browser && cargo run --bin music-browser

# Local PocketBase process over HTTP on 127.0.0.1:8090.
pocketbase-run:
	@if [ -x pocketbase/pocketbase ]; then \
		POCKETBASE_BIN=pocketbase/pocketbase; \
	else \
		POCKETBASE_BIN=pocketbase; \
	fi; \
	echo "Starting PocketBase on HTTP (insecure, for local development only)."; \
	$$POCKETBASE_BIN serve --dir pocketbase/pb_data --http 127.0.0.1:8090

pocketbase-run-insecure: pocketbase-run

# Local Docker Compose control plane (Traefik OSS + Certbot/Pebble TLS + CoreDNS + PocketBase + music-browser).
# Expects a local Docker or Colima daemon to be running. Supports the same options as deploy/compose/deploy.sh:
# HOSTNAME_FQDN, LAN_IP, BIND_IP, HTTP_PORT, HTTPS_PORT, DNS_PORT, POCKETBASE_PORT, TLS_EMAIL, ACME_SERVER,
# CSRF_SECRET, IMAGE_PREFIX, IMAGE_TAG, STATE_DIR, PURGE=1. See deploy/compose/README.md.
start:
	@IMAGE_PREFIX="$(IMAGE_PREFIX)" IMAGE_TAG="$(IMAGE_TAG)" deploy/compose/local.sh start

stop:
	@IMAGE_PREFIX="$(IMAGE_PREFIX)" IMAGE_TAG="$(IMAGE_TAG)" deploy/compose/local.sh stop

# Read-only checks on a small host over SSH, e.g. make mini-preflight HOST=admin@192.168.1.50
# Add PREFLIGHT_ARGS=--container-tests to also check privileged containers.
mini-preflight:
	@if [ -z "$(HOST)" ]; then echo "usage: make mini-preflight HOST=admin@<host-ip> [PREFLIGHT_ARGS=--container-tests]"; exit 2; fi
	@ssh "$(HOST)" 'sh -s -- $(PREFLIGHT_ARGS)' < deploy/mini/preflight.sh > mini-preflight.txt.tmp; \
		rc=$$?; cat mini-preflight.txt.tmp; \
		if [ $$rc -ne 0 ]; then echo "preflight over ssh failed (exit $$rc); kept the previous mini-preflight.txt"; rm -f mini-preflight.txt.tmp; exit $$rc; fi; \
		mv mini-preflight.txt.tmp mini-preflight.txt && echo "Saved mini-preflight.txt"

# Local image builds are single-arch `docker build` (BuildKit, no buildx
# plugin needed). CI builds linux/amd64 and linux/arm64 per-platform and
# verifies a dual-platform manifest; see .github/workflows/ci.yml.
PLATFORMS ?= linux/$(shell uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')
IMAGE_PREFIX ?=
IMAGE_TAG ?= dev
MUSIC_OPERATIONS_REF ?= main
images:
	@if echo "$(PLATFORMS)" | grep -q ','; then \
		echo "error: PLATFORMS must be a single platform for local 'docker build'."; \
		echo "       Multi-arch builds are CI-only (.github/workflows/ci.yml)."; \
		exit 2; \
	fi
	docker build --platform $(PLATFORMS) -f deploy/images/music-browser.Dockerfile \
		--build-arg MUSIC_OPERATIONS_REF=$(MUSIC_OPERATIONS_REF) \
		-t $(IMAGE_PREFIX)music-browser:$(IMAGE_TAG) .
	docker build --platform $(PLATFORMS) -f deploy/images/pocketbase.Dockerfile \
		-t $(IMAGE_PREFIX)music-browser-pocketbase:$(IMAGE_TAG) .

# Build (if needed) then smoke-test each image's basic programs; one test case
# per image, see deploy/images/test-images.sh.
test-images: images
	IMAGE_TAG='$(IMAGE_TAG)' IMAGE_PREFIX='$(IMAGE_PREFIX)' deploy/images/test-images.sh

# Linux release tarballs + SHA256SUMS in dist/ (cross-compiled, no QEMU).
release-binaries:
	@rm -rf dist && mkdir -p dist
	@for arch in amd64 arm64; do \
		docker buildx build --platform linux/$$arch -f deploy/images/music-browser.Dockerfile \
			--target binaries --output type=local,dest=dist/linux-$$arch . && \
		tar -C dist/linux-$$arch -czf dist/music-browser-$(IMAGE_TAG)-linux-$$arch.tar.gz music-browser bulk-import || exit 1; \
	done
	@cd dist && sha256sum *.tar.gz > SHA256SUMS && cat SHA256SUMS
