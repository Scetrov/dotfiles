FROM ghcr.io/jdx/mise:2026.12.15@sha256:a91c955b883f6ea1f24d595685e2e5d5b59e5c664b90fa9145f309e596ce16e2 AS mise
FROM debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl git gh openssh-client less \
    ripgrep fd-find jq file procps iproute2 unzip zip xz-utils zstd \
    build-essential pkg-config libssl-dev libsqlite3-dev sqlite3 \
    python3 python3-venv && \
    ln -s /usr/bin/fdfind /usr/local/bin/fd && \
    rm -rf /var/lib/apt/lists/*

COPY --from=mise /usr/local/bin/mise /usr/local/bin/mise

# Gondolin mounts a fresh home over /root at boot.
ENV MISE_DATA_DIR=/opt/mise
COPY tools.toml /etc/mise/config.toml
RUN mise install && mise reshim && test -x /opt/mise/shims/node && rm -rf /root/.cache/mise

# The host-owned project mount has a different UID from the VM user.
RUN git config --system --add safe.directory /workspace
