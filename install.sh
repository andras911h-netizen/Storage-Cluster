#!/usr/bin/env bash
# One-command installer: Nextcloud on a head server, storage pooled from other servers.
#   Head:     curl -fsSL <raw-url>/install.sh | sudo bash -s -- head
#   Storage:  run the line that the head prints
set -euo pipefail

REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/refs/heads/main}"
APP_DIR="${APP_DIR:-/opt/storage-cluster}"
GARAGE_ETC="${GARAGE_ETC:-/etc/garage}"
GARAGE_LIB="${GARAGE_LIB:-/var/lib/garage}"
GARAGE_IMAGE="dxflrs/garage:v2.6.0"

say() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# RPC_HOST is set on storage servers, so that all pool changes are made on the head
RPC_HOST=""
# the image logs every command at info level; only show warnings and errors
g() { docker exec -e RUST_LOG=garage=warn garage /garage ${RPC_HOST:+-h "$RPC_HOST"} "$@"; }

layout_get() { g json-api GetClusterLayout; }
layout_version() { layout_get | python3 -c 'import sys,json;print(json.load(sys.stdin)["version"])'; }
has_role() {
  layout_get | python3 -c 'import sys,json
sys.exit(0 if any(r["id"]==sys.argv[1] for r in json.load(sys.stdin)["roles"]) else 1)' "$1"
}
# Bytes a server currently gives to the pool (0 if it has not joined)
capacity_of() {
  layout_get | python3 -c 'import sys,json
print(next((r.get("capacity") or 0 for r in json.load(sys.stdin)["roles"] if r["id"]==sys.argv[1]),0))' "$1"
}
# Cap the bucket at 90% of the pooled capacity so no disk fills up completely
sync_quota() {
  local total
  total="$(layout_get | python3 -c 'import sys,json;print(sum(r.get("capacity") or 0 for r in json.load(sys.stdin)["roles"]))')"
  g bucket set-quotas nextcloud --max-size "$((total * 9 / 10))" >/dev/null
}

install_requirements() {
  if ! command -v python3 >/dev/null || ! command -v openssl >/dev/null; then
    if command -v apt-get >/dev/null; then apt-get update -qq && apt-get install -y -qq python3 openssl
    elif command -v dnf >/dev/null; then dnf install -y -q python3 openssl
    else die "Please install python3 and openssl, then run this again"; fi
  fi
  if ! command -v docker >/dev/null; then
    say "Installing Docker"; curl -fsSL https://get.docker.com | sh
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  if ! command -v tailscale >/dev/null; then
    say "Installing Tailscale"; curl -fsSL https://tailscale.com/install.sh | sh
  fi
  if ! tailscale status >/dev/null 2>&1; then
    say "Sign in to Tailscale"
    tailscale up ${TS_AUTHKEY:+--auth-key="$TS_AUTHKEY"}
  fi
  TS_IP="$(tailscale ip -4 | head -n1)"
  [ -n "$TS_IP" ] || die "Tailscale has no IPv4 address"
}

start_garage() {
  local secret="$1"
  # Lets services bind to the Tailscale IP even if Tailscale starts after Docker at boot
  echo 'net.ipv4.ip_nonlocal_bind=1' > /etc/sysctl.d/99-tailscale-bind.conf
  sysctl -q -p /etc/sysctl.d/99-tailscale-bind.conf
  mkdir -p "$GARAGE_ETC" "$GARAGE_LIB/meta" "$GARAGE_LIB/data"
  cat > "$GARAGE_ETC/garage.toml" <<CFG
metadata_dir = "$GARAGE_LIB/meta"
data_dir = "$GARAGE_LIB/data"
db_engine = "sqlite"
metadata_auto_snapshot_interval = "6h"
# a single copy of everything: all space is usable, no redundancy (RAID 0 style)
replication_factor = 1
rpc_bind_addr = "$TS_IP:3901"
rpc_public_addr = "$TS_IP:3901"
rpc_secret = "$secret"

[s3_api]
s3_region = "garage"
api_bind_addr = "$TS_IP:3900"
CFG
  chmod 600 "$GARAGE_ETC/garage.toml"
  docker rm -f garage >/dev/null 2>&1 || true
  docker run -d --name garage --restart unless-stopped --network host \
    -v "$GARAGE_ETC/garage.toml:/etc/garage.toml:ro" \
    -v "$GARAGE_LIB/meta:$GARAGE_LIB/meta" \
    -v "$GARAGE_LIB/data:$GARAGE_LIB/data" \
    "$GARAGE_IMAGE" >/dev/null
  for _ in $(seq 30); do
    if g status >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  die "Garage did not start. See: docker logs garage"
}

# ufw and some cloud images block containers from reaching their own host, which
# Nextcloud must do to reach storage. Allow it now and again after every reboot.
open_storage_port() {
  command -v iptables >/dev/null || return 0
  cat > /etc/systemd/system/storage-cluster-firewall.service <<'UNIT'
[Unit]
Description=Let the Nextcloud container reach storage on this host
After=netfilter-persistent.service ufw.service docker.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'iptables -C INPUT -p tcp -s 172.16.0.0/12 --dport 3900 -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp -s 172.16.0.0/12 --dport 3900 -j ACCEPT'

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable storage-cluster-firewall >/dev/null 2>&1
  systemctl restart storage-cluster-firewall
}

setup_head() {
  install_requirements
  if ! docker compose version >/dev/null 2>&1; then
    apt-get install -y -qq docker-compose-plugin || apt-get install -y -qq docker-compose-v2 \
      || die "Install the Docker Compose plugin, then run this again"
  fi
  mkdir -p "$APP_DIR"
  cd "$APP_DIR"
  curl -fsSL "$REPO_RAW/docker-compose.yml" -o docker-compose.yml
  [ -s rpc_secret ] || (umask 077; openssl rand -hex 32 > rpc_secret)
  local secret head_addr head_id
  secret="$(cat rpc_secret)"

  say "Starting the storage gateway"
  start_garage "$secret"
  head_addr="$(g node id -q)"
  head_id="${head_addr%@*}"
  has_role "$head_id" || g layout assign "$head_id" -z dc1 --gateway >/dev/null

  say "Run this on EACH storage server (keep it private, it contains the cluster secret):"
  printf '\ncurl -fsSL %s/install.sh | sudo bash -s -- node %s %s\n' "$REPO_RAW" "$secret" "$head_addr"

  if [ "$(layout_version)" -lt 1 ]; then
    say "Waiting for the first storage server to join..."
    until [ "$(layout_version)" -ge 1 ]; do sleep 5; done
  fi

  if [ ! -f .env ]; then
    say "Creating the Nextcloud storage bucket"
    for _ in $(seq 20); do
      if g bucket info nextcloud >/dev/null 2>&1; then break; fi
      g bucket create nextcloud >/dev/null 2>&1 || sleep 3
    done
    local out key s3_secret ts_name
    out="$(g key create nextcloud-key)"
    key="$(awk '/^Key ID:/{print $3}' <<<"$out")"
    s3_secret="$(awk '/^Secret key:/{print $3}' <<<"$out")"
    [ -n "$key" ] && [ -n "$s3_secret" ] || die "Could not read the S3 key"
    g bucket allow nextcloud --read --write --owner --key "$key" >/dev/null
    ts_name="$(tailscale status --json | python3 -c 'import sys,json;print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
    (umask 077; cat > .env <<CFG
TS_IP=$TS_IP
TS_NAME=$ts_name
HTTP_PORT=${HTTP_PORT:-8080}
S3_KEY=$key
S3_SECRET=$s3_secret
DB_PASSWORD=$(openssl rand -hex 16)
DB_ROOT_PASSWORD=$(openssl rand -hex 16)
ADMIN_PASSWORD=$(openssl rand -hex 12)
CFG
    )
  fi
  sync_quota

  open_storage_port

  say "Starting Nextcloud"
  docker compose up -d
  if ! docker compose exec -T app curl -s -m 10 -o /dev/null "http://$TS_IP:3900/"; then
    die "Nextcloud cannot reach storage on port 3900. Check this server's firewall, then run this again"
  fi
  # shellcheck disable=SC1091
  . ./.env
  # shellcheck disable=SC2153
  say "Ready. Open http://$TS_NAME:$HTTP_PORT  (or http://$TS_IP:$HTTP_PORT)"
  echo "Login: admin / $ADMIN_PASSWORD   (the first start takes a few minutes)"
}

setup_node() {
  local secret="$1" head_addr="$2" head_id my_id cap free used current want joined=""
  head_id="${head_addr%@*}"
  install_requirements
  say "Starting storage"
  start_garage "$secret"
  my_id="$(g node id -q)"
  my_id="${my_id%@*}"
  [ "$my_id" != "$head_id" ] || die "Run the node command on a storage server, not on the head"

  say "Connecting to the head server"
  for _ in $(seq 10); do
    if g node connect "$head_addr" >/dev/null 2>&1; then joined=1; break; fi
    sleep 3
  done
  [ -n "$joined" ] || die "Cannot reach the head. Check that both are in the same tailnet and the command was copied whole"
  RPC_HOST="$head_addr"

  # CAP_GB is in GiB. Default: 35, or less if the disk cannot hold that plus 3 GiB spare
  cap="${CAP_GB:-}"
  if [ -z "$cap" ]; then
    free="$(df -B1 --output=avail "$GARAGE_LIB" | tail -n1 | tr -d ' ')"
    used="$(du -sB1 "$GARAGE_LIB/data" | cut -f1)"
    cap=$(((free + used) / 1073741824 - 3))
    if [ "$cap" -gt 35 ]; then cap=35; fi
  fi
  [ "$cap" -ge 1 ] || die "Not enough free disk space"
  want=$((cap * 1073741824))
  current="$(capacity_of "$my_id")"

  # New servers join. Joined servers only grow, unless CAP_GB is given
  if [ "$current" -ne "$want" ] && { [ -n "${CAP_GB:-}" ] || [ "$want" -gt "$current" ]; }; then
    say "Setting this server to ${cap} GiB"
    # retried because two servers may join at the same moment
    for _ in $(seq 10); do
      if [ "$(capacity_of "$my_id")" -eq "$want" ]; then break; fi
      has_role "$head_id" || g layout assign "$head_id" -z dc1 --gateway >/dev/null 2>&1 || true
      g layout assign "$my_id" -z dc1 -c "${cap}GiB" >/dev/null 2>&1 || true
      g layout apply --version "$(($(layout_version) + 1))" >/dev/null 2>&1 || sleep $((RANDOM % 5 + 2))
    done
    [ "$(capacity_of "$my_id")" -eq "$want" ] || die "Could not update the pool. Run the same command again"
  fi

  if g bucket info nextcloud >/dev/null 2>&1; then sync_quota; fi
  say "This server is part of the pool."
}

main() {
  [ "$(id -u)" = 0 ] || die "Run with sudo"
  case "${1:-}" in
    head) setup_head ;;
    node) [ $# -eq 3 ] || die "Copy the full node command that the head printed"
          setup_node "$2" "$3" ;;
    *) die "Usage: install.sh head | node <secret> <head-address>" ;;
  esac
}
# Keep this on the last line: a half-downloaded script then does nothing
main "$@"
