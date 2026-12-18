#!/bin/sh
# QuixiMind Installer (macOS & Linux)
# Installs the CLI, local runtime and embedding engine per-user (~/.local/bin/qm)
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
FROM_SOURCE=0
ARCHIVE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --from-source) FROM_SOURCE=1; shift ;;
    --archive) ARCHIVE="$2"; shift 2 ;;
    --docker) USE_DOCKER=1; shift ;;
    --port) PORT="$2"; shift 2 ;;
    --system) INSTALL_DIR="/usr/local/bin"; shift ;;
    --version) VERSION="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: install.sh [--from-source | --archive FILE] [--docker] [--port 5439] [--system] [--version latest|v0.3.0]"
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
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT
  package="$tmpdir/package"
  mkdir -p "$package"

  # A local checkout can install its own changes before the next GitHub release.
  case "$0" in
    install.sh|*/install.sh)
      if [ "$VERSION" = latest ] && [ -z "$ARCHIVE" ] && [ -f "$(dirname "$0")/mcp/scripts/package.ts" ]; then
        FROM_SOURCE=1
      fi ;;
  esac
  if [ "$FROM_SOURCE" -eq 1 ]; then
    root="$(cd "$(dirname "$0")" && pwd)"
    # Xcode upgrades can leave a removed SDK in the invoking shell.
    if [ "$(uname -s)" = Darwin ] && [ -n "${SDKROOT:-}" ] && [ ! -d "$SDKROOT" ]; then unset SDKROOT; fi
    (cd "$root/mcp" && bun install --frozen-lockfile && bun scripts/package.ts "$package")
  else
    if [ -n "$ARCHIVE" ]; then
      asset="$(basename "$ARCHIVE")"
      sums="$(dirname "$ARCHIVE")/SHA256SUMS.txt"
    else
      if [ "$VERSION" = "latest" ]; then
        base_url="https://github.com/${REPO}/releases/latest/download"
      else
        base_url="https://github.com/${REPO}/releases/download/${VERSION}"
      fi
      ARCHIVE="$tmpdir/$asset"
      sums="$tmpdir/SHA256SUMS.txt"
      echo "Downloading $asset from $REPO ($VERSION)..."
      curl -fsSL --retry 3 "$base_url/$asset" -o "$ARCHIVE" || {
        echo "No package for $target ($VERSION). From a QuixiMind checkout use sh install.sh --from-source." >&2
        exit 1
      }
      curl -fsSL --retry 3 "$base_url/SHA256SUMS.txt" -o "$sums"
    fi
    expected="$(awk -v name="$asset" '$2 == name {print $1}' "$sums")"
    if [ -z "$expected" ] || [ "$expected" != "$(sha256_file "$ARCHIVE")" ]; then
      echo "SHA-256 verification failed for $asset" >&2
      exit 1
    fi
    tar -xzf "$ARCHIVE" -C "$package"
  fi

  if [ ! -x "$package/qm" ] || [ ! -x "$package/quiximind/qm-runtime" ] || [ ! -x "$package/quiximind/embeddinggemma" ]; then
    echo "Incomplete QuixiMind package. Expected qm, runtime and embedding engine." >&2
    exit 1
  fi
  # Test the staged files before replacing an existing installation.
  "$package/qm" setup
  mkdir -p "$INSTALL_DIR"
  prefix="$(dirname "$INSTALL_DIR")/lib/quiximind"
  mkdir -p "$prefix"
  release="$(mktemp -d "$prefix/release.XXXXXXXX")"
  cp -R "$package/." "$release/"
  chmod 755 "$release"
  ln -s "$release/qm" "$tmpdir/qm-link"
  previous="$(readlink "$INSTALL_DIR/qm" || true)"
  QUIXIMIND_EMBEDDING_URL=off "$tmpdir/qm-link" setup >/dev/null
  mv -f "$tmpdir/qm-link" "$INSTALL_DIR/qm"
  # Remove only directories installed by this script, never unrelated symlinks.
  if [ "$(dirname "$(dirname "$previous")")" = "$prefix" ] &&
     [ "$(basename "$previous")" = "qm" ] &&
     [ -f "$(dirname "$previous")/.qm-release" ]; then
    rm -rf "$(dirname "$previous")"
  fi
  touch "$release/.qm-release"
  echo "Installed $INSTALL_DIR/qm"
  if [ -x "$release/quiximind/qm-ui" ]; then
    echo "Open desktop chat with $INSTALL_DIR/qm ui"
  fi
  echo "Start MCP with $INSTALL_DIR/qm mcp"
  case ":$PATH:" in
    *":$INSTALL_DIR:"*) ;;
    *) echo "To use qm by name, add $INSTALL_DIR to PATH." ;;
  esac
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
    if docker exec "$CONTAINER_NAME" pg_isready -h 127.0.0.1 -U quiximind -d quiximind >/dev/null 2>&1; then
      echo " ready!"
      break
    fi
    printf "."
    sleep 1
    i=$((i + 1))
  done

  if [ "$i" -ge 30 ]; then
    echo "PostgreSQL failed to become ready" >&2
    exit 1
  fi
  "$INSTALL_DIR/qm" --database-url "postgres://quiximind_app:quiximind_app@127.0.0.1:${PORT}/quiximind" doctor >/dev/null
  echo ""
  echo "QuixiMind is running!"
  echo "  DATABASE_URL=postgres://quiximind_app:quiximind_app@127.0.0.1:${PORT}/quiximind"
  echo "  qm --database-url postgres://quiximind_app:quiximind_app@127.0.0.1:${PORT}/quiximind doctor"
}

install_cli
if [ "$USE_DOCKER" -eq 1 ]; then
  start_docker
fi
