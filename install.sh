#!/bin/sh
# QuixiMind Installer (macOS & Linux)
# Installs the native `qm` Rust CLI per-user (~/.local/bin/qm)
# with SHA-256 verification. Pass `--docker [--port 5439]` to also start the
# prebuilt ghcr.io/quixiai/quiximind:latest PostgreSQL + pgvector container.
set -eu

REPO="${QUIXIMIND_REPO:-QuixiAI/QuixiMind}"
IMAGE="${QUIXIMIND_IMAGE:-ghcr.io/quixiai/quiximind:latest}"
CONTAINER_NAME="${QUIXIMIND_CONTAINER:-quiximind}"
VOLUME_NAME="${QUIXIMIND_VOLUME:-quiximind_data}"
INSTALL_DIR="$HOME/.local/bin"
USE_DOCKER=0
PORT="5439"
VERSION="latest"

while [ $# -gt 0 ]; do
  case "$1" in
    --docker) USE_DOCKER=1; shift ;;
    --port) PORT="$2"; shift 2 ;;
    --system) INSTALL_DIR="/usr/local/bin"; shift ;;
    --version) VERSION="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: install.sh [--docker] [--port 5439] [--system] [--version latest|v0.3.0]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

detect_target() {
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os" in
    Darwin) os_part="apple-darwin" ;;
    Linux)  os_part="unknown-linux-gnu" ;;
    *) echo "Unsupported OS: $os" >&2; exit 1 ;;
  esac
  case "$arch" in
    arm64|aarch64) arch_part="aarch64" ;;
    x86_64|amd64)  arch_part="x86_64" ;;
    *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
  esac
  echo "${arch_part}-${os_part}"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "Neither sha256sum nor shasum found" >&2
    exit 1
  fi
}

install_cli() {
  target="$(detect_target)"
  asset="qm-${target}.tar.gz"
  if [ "$VERSION" = "latest" ]; then
    base_url="https://github.com/${REPO}/releases/latest/download"
  else
    base_url="https://github.com/${REPO}/releases/download/${VERSION}"
  fi

  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT

  echo "Downloading ${asset} from ${REPO} (${VERSION})..."
  if curl -fsSL "${base_url}/${asset}" -o "${tmpdir}/${asset}" \
     && curl -fsSL "${base_url}/SHA256SUMS.txt" -o "${tmpdir}/SHA256SUMS.txt"; then
    expected="$(grep " ${asset}\$" "${tmpdir}/SHA256SUMS.txt" | awk '{print $1}')"
    actual="$(sha256_file "${tmpdir}/${asset}")"
    if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
      echo "SHA-256 verification failed for ${asset}" >&2
      exit 1
    fi
    tar -xzf "${tmpdir}/${asset}" -C "$tmpdir"
    mkdir -p "$INSTALL_DIR"
    cp "${tmpdir}/qm" "${INSTALL_DIR}/qm"
    chmod +x "${INSTALL_DIR}/qm"
    echo "Installed qm to ${INSTALL_DIR}/qm (SHA-256 verified)"
  elif command -v cargo >/dev/null 2>&1; then
    echo "Prebuilt release not found; falling back to cargo install from GitHub..."
    cargo install --git "https://github.com/${REPO}.git" quiximind
  else
    echo "Could not download release archive and cargo is not installed." >&2
    exit 1
  fi
}

start_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "Docker is required for --docker mode." >&2
    exit 1
  fi

  if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    echo "Container '${CONTAINER_NAME}' already exists; starting it..."
    docker start "$CONTAINER_NAME" >/dev/null
  else
    echo "Starting ${IMAGE} on 127.0.0.1:${PORT} -> 5432..."
    docker run -d \
      --name "$CONTAINER_NAME" \
      --restart unless-stopped \
      -e "POSTGRES_PASSWORD=${QUIXIMIND_PASSWORD:-quiximind}" \
      -p "127.0.0.1:${PORT}:5432" \
      -v "${VOLUME_NAME}:/var/lib/postgresql/data" \
      "$IMAGE" >/dev/null
  fi

  printf "Waiting for PostgreSQL..."
  i=0
  while [ "$i" -lt 30 ]; do
    if docker exec "$CONTAINER_NAME" pg_isready -U quiximind -d quiximind >/dev/null 2>&1; then
      echo " ready!"
      break
    fi
    printf "."
    sleep 1
    i=$((i + 1))
  done

  echo ""
  echo "QuixiMind is running!"
  echo "  DATABASE_URL=postgres://quiximind_app:quiximind_app@127.0.0.1:${PORT}/quiximind"
  echo "  qm --database-url postgres://quiximind_app:quiximind_app@127.0.0.1:${PORT}/quiximind doctor"
}

install_cli
if [ "$USE_DOCKER" -eq 1 ]; then
  start_docker
fi
