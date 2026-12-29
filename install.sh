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
MODULES_DIR="${MODULES_DIR:-/usr/lib/modules}"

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

# Arch Linux: everything comes from pacman, which the vendors' install scripts do not replace
prepare_arch() {
  local packages=(docker docker-compose tailscale python openssl)
  if ! pacman -Q "${packages[@]}" >/dev/null 2>&1; then
    say "Installing packages (on Arch this also updates the whole system)"
    # Arch does not support installing new packages without a full upgrade
    pacman -Syu --needed --noconfirm "${packages[@]}" </dev/null
  fi
  # after a kernel update Docker cannot load its modules until a reboot
  if compgen -G "$MODULES_DIR/*/vmlinuz" >/dev/null && [ ! -d "$MODULES_DIR/$(uname -r)" ]; then
    die "The kernel was updated. Run 'sudo reboot', then run the same command again"
  fi
  systemctl enable --now tailscaled docker
  if systemctl is-active --quiet nftables; then
    echo "WARNING: nftables is running and may block the cluster. Allow tailscale0 and Docker in it, or stop it"
  fi
}

install_requirements() {
  if command -v pacman >/dev/null; then prepare_arch; fi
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
  local secret="$1" peers=""
  # a moved head has a list of its storage servers to reconnect to after every restart
  if [ -s "$APP_DIR/peers" ]; then
    peers="bootstrap_peers = [$(sed 's/.*/"&"/' "$APP_DIR/peers" | paste -sd, -)]"
  fi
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
# the head is often tiny: keep upload buffers small and do not spend CPU on compression
block_ram_buffer_max = "64MiB"
compression_level = "none"
rpc_bind_addr = "$TS_IP:3901"
rpc_public_addr = "$TS_IP:3901"
rpc_secret = "$secret"
$peers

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
After=netfilter-persistent.service iptables.service ufw.service docker.service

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

# Failed uploads leave hidden pieces in the pool that Nextcloud never shows. Clear them daily
schedule_cleanup() {
  cat > /etc/systemd/system/storage-cluster-cleanup.service <<'UNIT'
[Unit]
Description=Remove leftovers of failed uploads from the pool

[Service]
Type=oneshot
ExecStart=/usr/bin/env docker exec -e RUST_LOG=garage=warn garage /garage bucket cleanup-incomplete-uploads --older-than 1d nextcloud
UNIT
  cat > /etc/systemd/system/storage-cluster-cleanup.timer <<'UNIT'
[Unit]
Description=Daily cleanup of failed uploads

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now storage-cluster-cleanup.timer >/dev/null 2>&1
}

# Small heads choke on the web page's default of five 100 MiB upload pieces at once
tune_nextcloud() {
  local occ=(docker compose exec -T -u www-data app php occ) waited=0
  say "Waiting for Nextcloud's setup to finish (the first time can take over 20 minutes)"
  until "${occ[@]}" status 2>/dev/null | grep 'installed: true' >/dev/null; do
    waited=$((waited + 10))
    [ "$waited" -lt 2400 ] || die "Nextcloud is still not ready. See: docker compose logs app"
    sleep 10
  done
  "${occ[@]}" config:system:set files.chunked_upload.max_parallel_count --type=integer --value=1 >/dev/null
  "${occ[@]}" config:system:set files.chunked_upload.max_size --type=integer --value=20971520 >/dev/null
  # the address is new after a head move, so make sure it is trusted
  "${occ[@]}" config:system:set trusted_domains 11 --value="$TS_IP" >/dev/null
  "${occ[@]}" config:system:set trusted_domains 12 --value="$(sed -n 's/^TS_NAME=//p' .env)" >/dev/null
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
  tune_nextcloud
  schedule_cleanup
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
    # the Windows script passes FREE_BYTES, because WSL's virtual disk overstates free space
    free="${FREE_BYTES:-$(df -B1 --output=avail "$GARAGE_LIB" | tail -n1 | tr -d ' ')}"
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

ARCHIVE="head-move.tar.gz"
volume() { docker volume inspect -f '{{.Mountpoint}}' "tailcluster_$1"; }

# Run on the OLD head: stops it, packs everything it holds and sends that to the new head
move_out() {
  local target="$1" work="${WORK_DIR:-/root}" stage
  [ -s "$APP_DIR/.env" ] || die "This is not a working head server"
  tailscale ping -c 1 --until-direct=false "$target" >/dev/null 2>&1 \
    || die "Cannot reach '$target' over Tailscale. Nothing was changed"
  { volume db && volume nextcloud; } >/dev/null || die "Nextcloud's data was not found"

  # the new head needs the storage servers' addresses to reconnect to them
  g json-api GetClusterStatus | python3 -c 'import sys,json
nodes=[n for n in json.load(sys.stdin)["nodes"] if (n.get("role") or {}).get("capacity")]
down=[n.get("hostname") or n["id"][:16] for n in nodes if not n["isUp"]]
if down: sys.exit("Offline storage servers: "+", ".join(down))
for n in nodes: print(n["id"]+"@"+n["addr"])' > "$APP_DIR/peers" \
    || die "All storage servers must be online before moving. Nothing was changed"

  say "Stopping this head"
  (cd "$APP_DIR" && docker compose down)
  docker rm -f garage >/dev/null 2>&1 || true

  say "Packing (a few minutes on a small server)"
  stage="$(mktemp -d "$work/move.XXXXXX")"
  tar -C "$APP_DIR" -cf "$stage/app.tar" .
  tar -C "$GARAGE_LIB/meta" -cf "$stage/meta.tar" .
  # Garage will not start without the marker file that it keeps in its data folder
  tar -C "$GARAGE_LIB/data" -cf "$stage/data.tar" .
  tar -C "$(volume db)" --numeric-owner -cf "$stage/db.tar" .
  tar -C "$(volume nextcloud)" --numeric-owner -cf "$stage/nextcloud.tar" .
  (umask 077; tar -C "$stage" -cf - . | gzip -1 > "$work/$ARCHIVE")
  rm -rf "$stage"

  say "Sending to $target"
  tailscale file cp "$work/$ARCHIVE" "$target:" \
    || die "Sending failed. To start this head again, run the head command"
  say "Sent. Leave this head stopped. A copy is kept in $work/$ARCHIVE"
}

# Run on the NEW head, before move-out: waits for the old head's data, then takes over
move_in() {
  local work="${WORK_DIR:-/root}" stage me ts_name name
  install_requirements
  if ! docker compose version >/dev/null 2>&1; then
    apt-get install -y -qq docker-compose-plugin || apt-get install -y -qq docker-compose-v2 \
      || die "Install the Docker Compose plugin, then run this again"
  fi
  if [ -e "$APP_DIR/.env" ] || volume db >/dev/null 2>&1; then
    die "This server already has a head set up. Use a fresh server"
  fi
  ts_name="$(tailscale status --json | python3 -c 'import sys,json;print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
  me="${ts_name%%.*}"

  say "Now run this on the OLD head:"
  printf '\ncurl -fsSL %s/install.sh | sudo bash -s -- move-out %s\n' "$REPO_RAW" "$me"
  say "Waiting for its data..."
  mkdir -p "$work/incoming"
  until [ -s "$work/incoming/$ARCHIVE" ]; do
    tailscale file get --wait --conflict=overwrite "$work/incoming/"
  done

  say "Restoring"
  stage="$(mktemp -d "$work/move.XXXXXX")"
  tar -C "$stage" -xzf "$work/incoming/$ARCHIVE"
  mkdir -p "$APP_DIR" "$GARAGE_LIB/meta"
  tar -C "$APP_DIR" -xpf "$stage/app.tar"
  tar -C "$GARAGE_LIB/meta" -xpf "$stage/meta.tar"
  mkdir -p "$GARAGE_LIB/data"
  tar -C "$GARAGE_LIB/data" -xpf "$stage/data.tar"
  for name in db nextcloud; do
    docker volume create --label com.docker.compose.project=tailcluster \
      --label "com.docker.compose.volume=$name" "tailcluster_$name" >/dev/null
    tar -C "$(volume "$name")" --numeric-owner -xpf "$stage/$name.tar"
  done
  rm -rf "$stage"
  # public sharing is tied to the old server's address
  rm -f "$APP_DIR/docker-compose.override.yml" "$APP_DIR/Caddyfile"

  cd "$APP_DIR"
  sed -i "s/^TS_IP=.*/TS_IP=$TS_IP/; s/^TS_NAME=.*/TS_NAME=$ts_name/" .env
  curl -fsSL "$REPO_RAW/docker-compose.yml" -o docker-compose.yml
  # the restored identity lets the storage servers recognise this as their head
  start_garage "$(cat rpc_secret)"
  local peer connected
  say "Reconnecting to the storage servers"
  while read -r peer <&3; do
    connected=""
    for _ in $(seq 10); do
      if g node connect "$peer" >/dev/null 2>&1; then connected=1; break; fi
      sleep 3
    done
    [ -n "$connected" ] || echo "WARNING: not connected. Later run: sudo docker exec garage /garage node connect $peer"
  done 3< peers
  open_storage_port
  say "Starting Nextcloud"
  docker compose up -d
  for _ in $(seq 60); do
    if docker compose exec -T -u www-data app php occ config:system:set trusted_domains 11 --value="$TS_IP" >/dev/null 2>&1; then break; fi
    sleep 10
  done
  docker compose exec -T -u www-data app php occ config:system:set trusted_domains 12 --value="$ts_name" >/dev/null \
    || die "Nextcloud did not start. See: docker compose logs app"
  # shellcheck disable=SC1091
  . ./.env
  schedule_cleanup
  say "Moved. Open http://$ts_name:$HTTP_PORT  (or http://$TS_IP:$HTTP_PORT), same login as before"
  g status
}

# A web server on the public address that forwards share links and nothing else
write_caddyfile() {
  cat > Caddyfile <<'CFG'
{
	default_sni __IP__
}
https://__IP__ {
	tls {
		issuer acme {
			profile shortlived
		}
	}
	# encoded slashes and ".." could slip past the list below
	@tricks vars_regexp {http.request.orig_uri} (?i)(%2f|%5c|/(\.|%2e){2}(/|\?|$))
	@share path_regexp ^/((index\.php/)?s/|public\.php/(dav|webdav)(/|$)|(core|dist)/|(apps|custom_apps)/[^/]+/(css|img|js|l10n|fonts)/|(index\.php/)?apps/theming/|(index\.php/)?apps/files_sharing/publicpreview/|(index\.php/)?apps/text/public/|(index\.php/)?avatar/guest/|(index\.php/)?csrftoken$)
	route {
		respond @tricks "Not found" 404
		reverse_proxy @share app:80
		respond "Not found" 404
	}
}
CFG
  sed -i "s/__IP__/$1/g" Caddyfile
}

setup_share() {
  [ -s "$APP_DIR/.env" ] || die "Run this on a working head server"
  cd "$APP_DIR"
  local ip="${PUBLIC_IP:-}" occ=(docker compose exec -T -u www-data app php occ) ready=""
  [ -n "$ip" ] || ip="$(curl -4 -fsS -m 10 https://api.ipify.org)" || die "Could not find the public IP. Put PUBLIC_IP=x.x.x.x after sudo"
  [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "'$ip' is not an IPv4 address"
  write_caddyfile "$ip"
  cat > docker-compose.override.yml <<'CFG'
services:
  share:
    image: caddy:2.11
    restart: unless-stopped
    ports:
      - "80:80"    # only used to get the certificate and to redirect to HTTPS
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
    depends_on:
      - app

volumes:
  caddy_data:
CFG
  "${occ[@]}" config:system:set trusted_domains 13 --value="$ip" >/dev/null
  "${occ[@]}" config:system:set trusted_proxies 0 --value=172.16.0.0/12 >/dev/null

  say "Starting the public share server on $ip"
  docker compose up -d
  docker compose restart share >/dev/null
  say "Waiting for the HTTPS certificate"
  for _ in $(seq 18); do
    if curl -sS -m 5 -o /dev/null "https://$ip/" 2>/dev/null; then ready=1; break; fi
    sleep 5
  done
  if [ -z "$ready" ]; then
    die "No certificate yet. Open TCP ports 80 and 443 in your cloud firewall, then run this again"
  fi
  say "Public sharing is on. In a share link, replace http://<tailscale-ip>:8080 with https://$ip"
}

remove_share() {
  cd "$APP_DIR"
  docker compose rm -sf share >/dev/null 2>&1 || true
  rm -f docker-compose.override.yml Caddyfile
  docker compose exec -T -u www-data app php occ config:system:delete trusted_domains 13 >/dev/null
  say "Public sharing is off. Also close ports 80 and 443 in your cloud firewall"
}

main() {
  [ "$(id -u)" = 0 ] || die "Run with sudo"
  case "${1:-}" in
    head) setup_head ;;
    node) [ $# -eq 3 ] || die "Copy the full node command that the head printed"
          setup_node "$2" "$3" ;;
    share) setup_share ;;
    unshare) remove_share ;;
    move-in) move_in ;;
    move-out) [ $# -eq 2 ] || die "Copy the move-out command that the new head printed"
              move_out "$2" ;;
    *) die "Usage: install.sh head | node <secret> <head-address> | share | unshare | move-in | move-out <new-head>" ;;
  esac
}
# Keep this on the last line: a half-downloaded script then does nothing
main "$@"
