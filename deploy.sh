#!/usr/bin/env bash
set -Eeuo pipefail

INSTALL_DIR="${S7_RELAY_INSTALL_DIR:-/opt/s7-go-relay}"
SERVICE_NAME="${S7_RELAY_SERVICE:-s7-go-relay}"
SERVICE_USER="${S7_RELAY_USER:-s7relay}"
LISTEN="${S7_RELAY_LISTEN:-0.0.0.0:8787}"
SYSCTL_FILE="/etc/sysctl.d/99-s7-go-client.conf"
REQUIRED_RMEM=8388608
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BINARY_SOURCE="$SCRIPT_DIR/s7-go-relay-linux-amd64"

if [[ "${EUID}" -ne 0 ]]; then
  exec sudo --preserve-env=S7_RELAY_INSTALL_DIR,S7_RELAY_SERVICE,S7_RELAY_USER,S7_RELAY_LISTEN bash "$0" "$@"
fi

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "error: this bundle targets Linux" >&2
  exit 1
fi
case "$(uname -m)" in
  x86_64|amd64) ;;
  *) echo "error: this binary targets Linux x86_64, host is $(uname -m)" >&2; exit 1 ;;
esac
[[ -x "$BINARY_SOURCE" ]] || { echo "error: missing $BINARY_SOURCE" >&2; exit 1; }

ensure_persistent_rmem() {
  local persisted tmp
  persisted="$(sed -nE 's/^[[:space:]]*net\.core\.rmem_max[[:space:]]*=[[:space:]]*([0-9]+).*$/\1/p' "$SYSCTL_FILE" 2>/dev/null | tail -n1 || true)"
  if [[ -n "$persisted" && "$persisted" -ge "$REQUIRED_RMEM" ]]; then
    echo "persistent net.core.rmem_max=$persisted already satisfies requirement"
    return
  fi
  mkdir -p "$(dirname "$SYSCTL_FILE")"
  tmp="$(mktemp)"
  if [[ -f "$SYSCTL_FILE" ]]; then
    awk '!/^[[:space:]]*net\.core\.rmem_max[[:space:]]*=/' "$SYSCTL_FILE" > "$tmp"
    printf '%s\n' 'net.core.rmem_max=8388608' >> "$tmp"
    if cmp -s "$tmp" "$SYSCTL_FILE"; then
      rm -f "$tmp"
      echo "persistent net.core.rmem_max requires no change"
      return
    fi
    local backup="$SYSCTL_FILE.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$SYSCTL_FILE" "$backup"
    echo "backed up $SYSCTL_FILE to $backup"
  else
    printf '%s\n' '# Required by the direct Go HTTP/2 client' 'net.core.rmem_max=8388608' > "$tmp"
  fi
  install -m 0644 "$tmp" "$SYSCTL_FILE"
  rm -f "$tmp"
}

echo "[1/6] checking Linux TCP receive limit"
actual="$(sysctl -n net.core.rmem_max 2>/dev/null || printf '0')"
if [[ "$actual" -lt "$REQUIRED_RMEM" ]]; then
	ensure_persistent_rmem
	echo "applying $SYSCTL_FILE"
	sysctl --system
	actual="$(sysctl -n net.core.rmem_max 2>/dev/null || printf '0')"
else
	ensure_persistent_rmem
	echo "net.core.rmem_max=$actual already satisfies requirement; skipping sysctl reload"
fi
if [[ "$actual" -lt "$REQUIRED_RMEM" ]]; then
  echo "error: net.core.rmem_max=$actual; expected at least 8388608" >&2
  exit 1
fi
echo "net.core.rmem_max=$actual"

echo "[2/6] creating service account"
if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi

echo "[3/6] installing binary"
install -d -m 0755 "$INSTALL_DIR"
installed_binary="$INSTALL_DIR/s7-go-relay-linux-amd64"
binary_changed=1
if [[ -f "$installed_binary" ]] && cmp -s "$BINARY_SOURCE" "$installed_binary"; then
	binary_changed=0
	echo "binary unchanged; skipping replacement"
else
	if [[ -f "$installed_binary" ]]; then
		cp -a "$installed_binary" "$installed_binary.previous"
	fi
	install -m 0755 "$BINARY_SOURCE" "$installed_binary"
	echo "installed updated binary"
fi
chown -R root:root "$INSTALL_DIR"

echo "[4/6] writing service environment"
install -d -m 0755 /etc/default
env_changed=0
if [[ ! -f /etc/default/$SERVICE_NAME ]]; then
  cat > "/etc/default/$SERVICE_NAME" <<EOF
S7_MODE=relay
S7_RELAY_LISTEN=$LISTEN
# Optional: set S7_RELAY_TOKEN here when binding beyond localhost.
# S7_RELAY_TOKEN=
EOF
  env_changed=1
else
  current_listen="$(sed -nE 's/^S7_RELAY_LISTEN=(.*)$/\1/p' "/etc/default/$SERVICE_NAME" | tail -n1 || true)"
  if [[ "$current_listen" != "$LISTEN" ]]; then
    backup="/etc/default/$SERVICE_NAME.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "/etc/default/$SERVICE_NAME" "$backup"
    if grep -q '^S7_RELAY_LISTEN=' "/etc/default/$SERVICE_NAME"; then
      sed -i "s#^S7_RELAY_LISTEN=.*#S7_RELAY_LISTEN=$LISTEN#" "/etc/default/$SERVICE_NAME"
    else
      printf 'S7_RELAY_LISTEN=%s\n' "$LISTEN" >> "/etc/default/$SERVICE_NAME"
    fi
    echo "updated S7_RELAY_LISTEN=$LISTEN (backup: $backup)"
    env_changed=1
  fi
fi
chmod 0644 "/etc/default/$SERVICE_NAME"

echo "[5/6] installing systemd unit"
unit_file="/etc/systemd/system/$SERVICE_NAME.service"
unit_tmp="$(mktemp)"
cat > "$unit_tmp" <<EOF
[Unit]
Description=Generic Go HTTP/2 request relay
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SERVICE_USER
Group=$SERVICE_USER
EnvironmentFile=-/etc/default/$SERVICE_NAME
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/s7-go-relay-linux-amd64
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
unit_changed=1
if [[ -f "$unit_file" ]] && cmp -s "$unit_tmp" "$unit_file"; then
  unit_changed=0
  rm -f "$unit_tmp"
  echo "systemd unit unchanged; skipping replacement"
else
  install -m 0644 "$unit_tmp" "$unit_file"
  rm -f "$unit_tmp"
fi

echo "[6/6] enabling and starting service"
if command -v systemctl >/dev/null 2>&1; then
  if [[ "$unit_changed" == "1" || "$env_changed" == "1" ]]; then
    systemctl daemon-reload
  fi
  systemctl enable "$SERVICE_NAME.service"
  if [[ "$binary_changed" == "1" || "$unit_changed" == "1" || "$env_changed" == "1" ]]; then
    systemctl restart "$SERVICE_NAME.service" || systemctl start "$SERVICE_NAME.service"
  elif ! systemctl is-active --quiet "$SERVICE_NAME.service"; then
    systemctl start "$SERVICE_NAME.service"
  else
    echo "service unchanged and already active; skipping restart"
  fi
  systemctl --no-pager --full status "$SERVICE_NAME.service" || true
else
  echo "warning: systemctl not found; run $installed_binary manually with S7_MODE=relay" >&2
fi

echo
echo "relay endpoint: http://$(hostname -I 2>/dev/null | awk '{print $1}'):${LISTEN##*:}"
echo "health check: curl http://127.0.0.1:${LISTEN##*:}/healthz"
