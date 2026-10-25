#!/usr/bin/env bash
# Install an uploaded release; never enables paid inference or opens a firewall.
# Args:
#   --release-dir: Directory containing the compiled release.
#   --domain: Already configured public DNS name for automatic HTTPS.
set -euo pipefail
release_dir=""
domain=""
while (($#)); do
  case "$1" in
    --release-dir) release_dir="$2"; shift 2 ;;
    --domain) domain="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ "$EUID" == 0 ]] || { echo 'Run this installer through sudo.' >&2; exit 1; }
[[ -d "$release_dir" && -x "$release_dir/mytype-gateway" ]] || { echo 'Release directory is missing.' >&2; exit 1; }
[[ ${#domain} -le 253 && "$domain" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ && "$domain" != *..* ]] || { echo 'A valid DNS name is required.' >&2; exit 1; }
[[ "$(uname -m)" == x86_64 ]] || { echo 'This release requires Linux x86_64.' >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

# Only use Caddy's signed official stable apt repository.
if ! command -v caddy >/dev/null; then
  apt-get update -qq
  apt-get install -y --no-install-recommends ca-certificates curl gpg debian-keyring debian-archive-keyring apt-transport-https
  curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' -o "$release_dir/caddy-signing-key.asc"
  gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg "$release_dir/caddy-signing-key.asc"
  curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' -o /etc/apt/sources.list.d/caddy-stable.list
  chmod 0644 /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq
  apt-get install -y --no-install-recommends caddy
fi

if ! id mytype-gateway >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /var/lib/mytype-gateway --shell /usr/sbin/nologin mytype-gateway
fi
install -d -m 0750 -o root -g mytype-gateway /etc/mytype-gateway
install -d -m 0700 -o mytype-gateway -g mytype-gateway /var/lib/mytype-gateway
install -d -m 0755 /opt/mytype-gateway/releases
release_id="$(date -u +%Y%m%dT%H%M%SZ)"
target_dir="/opt/mytype-gateway/releases/$release_id"
[[ ! -e "$target_dir" ]] || { echo 'Release identifier already exists.' >&2; exit 1; }
install -d -m 0755 "$target_dir"
install -m 0755 "$release_dir/mytype-gateway" "$target_dir/mytype-gateway"

# Validate the candidate before touching any active service files.
MYTYPE_DOMAIN="$domain" caddy validate --config "$release_dir/deploy/Caddyfile" --adapter caddyfile

# Preserve prior configuration and binaries before replacing service files.
backup_dir="/var/backups/mytype-gateway/$release_id"
install -d -m 0700 "$backup_dir"
managed_paths=(/etc/mytype-gateway/config.json /etc/caddy/Caddyfile /etc/mytype-gateway/caddy.env /etc/systemd/system/mytype-gateway.service /etc/systemd/system/caddy.service.d/mytype.conf)
for path in "${managed_paths[@]}"; do
  if [[ -f "$path" ]]; then cp -a --parents "$path" "$backup_dir"; fi
done
previous_release=""
if [[ -L /opt/mytype-gateway/current ]]; then
  previous_release="$(readlink /opt/mytype-gateway/current)"
  printf '%s\n' "$previous_release" > "$backup_dir/previous-release.txt"
fi
gateway_was_active=0
gateway_was_enabled=0
caddy_was_active=0
caddy_was_enabled=0
if systemctl is-active --quiet mytype-gateway; then gateway_was_active=1; fi
if systemctl is-enabled --quiet mytype-gateway 2>/dev/null; then gateway_was_enabled=1; fi
if systemctl is-active --quiet caddy; then caddy_was_active=1; fi
if systemctl is-enabled --quiet caddy 2>/dev/null; then caddy_was_enabled=1; fi

# Restore only this installer's managed files if validation or startup fails.
# Args: Original failing exit status.
# Returns: Exits with that status after attempting to restore the previous service.
rollback_deploy() {
  local failure="$1"
  trap - ERR
  set +e
  echo "Deployment failed; restoring service files from $backup_dir" >&2
  systemctl stop mytype-gateway
  for path in "${managed_paths[@]}"; do
    if [[ -f "$backup_dir$path" ]]; then
      cp -a "$backup_dir$path" "$path"
    else
      rm -f -- "$path"
    fi
  done
  if [[ -n "$previous_release" ]]; then
    ln -s "$previous_release" /opt/mytype-gateway/rollback.next
    mv -Tf /opt/mytype-gateway/rollback.next /opt/mytype-gateway/current
  elif [[ -L /opt/mytype-gateway/current && "$(readlink /opt/mytype-gateway/current)" == "$target_dir" ]]; then
    rm -- /opt/mytype-gateway/current
  fi
  systemctl daemon-reload
  if ((gateway_was_enabled)); then systemctl enable mytype-gateway; else systemctl disable mytype-gateway 2>/dev/null; fi
  if ((caddy_was_enabled)); then systemctl enable caddy; else systemctl disable caddy 2>/dev/null; fi
  if ((gateway_was_active)); then systemctl restart mytype-gateway; fi
  if ((caddy_was_active)); then systemctl restart caddy; else systemctl stop caddy; fi
  exit "$failure"
}
trap 'rollback_deploy "$?"' ERR

if [[ ! -e /etc/mytype-gateway/config.json ]]; then
  python3 - "$release_dir/gateway.example.json" <<'PY'
import json
import sys
from pathlib import Path

config = json.loads(Path(sys.argv[1]).read_text())
config.update(listen_addr="127.0.0.1:8080", state_file="/var/lib/mytype-gateway/state.json", enable_inference=False, provider_billing_verified=False, budget_microusd=0)
config["chat"]["enabled"] = False
config["audio"]["enabled"] = False
target = Path("/etc/mytype-gateway/config.json")
with target.open("x") as output:
    json.dump(config, output, indent=2)
    output.write("\n")
target.chmod(0o640)
PY
  chown root:mytype-gateway /etc/mytype-gateway/config.json
fi
install -m 0644 "$release_dir/deploy/mytype-gateway.service" /etc/systemd/system/mytype-gateway.service
install -m 0644 "$release_dir/deploy/Caddyfile" /etc/caddy/Caddyfile
printf 'MYTYPE_DOMAIN=%s\n' "$domain" > /etc/mytype-gateway/caddy.env
chmod 0644 /etc/mytype-gateway/caddy.env
install -d -m 0755 /etc/systemd/system/caddy.service.d
cat > /etc/systemd/system/caddy.service.d/mytype.conf <<'UNIT'
[Service]
EnvironmentFile=/etc/mytype-gateway/caddy.env
MemoryMax=192M
TasksMax=128
UNIT

MYTYPE_DOMAIN="$domain" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
ln -s "$target_dir" /opt/mytype-gateway/current.next
mv -Tf /opt/mytype-gateway/current.next /opt/mytype-gateway/current
systemd-analyze verify /etc/systemd/system/mytype-gateway.service
systemctl daemon-reload
systemctl enable mytype-gateway caddy
systemctl restart mytype-gateway
systemctl restart caddy
curl --fail --silent --show-error --retry 5 --retry-connrefused --retry-delay 1 --max-time 5 http://127.0.0.1:8080/healthz
systemctl is-active --quiet mytype-gateway
systemctl is-active --quiet caddy
trap - ERR
printf '\nInstalled %s; existing configurations retained. Paid inference remains controlled by config.json.\n' "$release_id"
