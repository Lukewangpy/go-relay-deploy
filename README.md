# Go Relay Linux Deployment

This bundle installs the generic Go request relay as a systemd service on a
Linux x86_64 host. It does not include application business logic. Python
continues to construct URL, headers, JSON, and query parameters.

## Contents

```text
s7-go-relay-linux-amd64  Go relay binary
deploy.sh                idempotent installer and systemd setup
README.md                deployment and client commands
```

## Install Or Update

Copy this directory to the Linux host, then run the same command for both the
first install and later binary updates:

```bash
cd go-relay-deploy
chmod +x deploy.sh
sudo ./deploy.sh
```

The script performs the single required TCP prerequisite only when the active
value is below `8388608`. When `net.core.rmem_max` already meets the requirement,
it skips `sysctl --system`; it still ensures the setting is persisted for the next
boot. If the sysctl file contains other settings, they are preserved; only the
`net.core.rmem_max` entry is added or updated.

```bash
sudo sh -c 'printf "# Required by the direct Go HTTP/2 client\nnet.core.rmem_max=8388608\n" > /etc/sysctl.d/99-s7-go-client.conf'
sudo sysctl --system
sysctl net.core.rmem_max
```

It verifies that the value is at least `8388608`, installs or updates the binary under
`/opt/s7-go-relay`, creates the restricted `s7relay` account, and starts:

```text
s7-go-relay.service
```

The default listen address is `0.0.0.0:8787`. Override it during install:

```bash
sudo S7_RELAY_LISTEN=127.0.0.1:8787 ./deploy.sh
```

The service environment is stored in `/etc/default/s7-go-relay`. Set
`S7_RELAY_TOKEN` there when the relay is reachable by other machines. The token
and other custom settings are preserved on later deployments. The listen
address is normalized to the deployment value, which defaults to
`0.0.0.0:8787`; the previous environment file is backed up before a change.
Use `S7_RELAY_LISTEN=127.0.0.1:8787` explicitly when local-only binding is
required.

When the binary and service configuration are unchanged, the script skips the
binary replacement and service restart. A changed binary is kept at
`/opt/s7-go-relay/s7-go-relay-linux-amd64.previous` before replacement.

## Verify

```bash
curl http://127.0.0.1:8787/healthz
systemctl status s7-go-relay
```

Expected health response:

```json
{"ok":true}
```

## Mac/Python client

```bash
cd /path/to/s7-demo
env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
  S7_GO_RELAY_URL=http://LINUX_HOST:8787 \
  python3 test_go_relay.py
```

The relay returns the upstream HTTP status in the JSON `status` field. Network
and upstream failures are returned as `error` data; the Python client retries
transient relay failures once and does not raise a `requests` exception.

## Service operations

```bash
sudo systemctl restart s7-go-relay
sudo journalctl -u s7-go-relay -f
sudo systemctl disable --now s7-go-relay
```
