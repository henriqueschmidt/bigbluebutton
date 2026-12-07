#!/usr/bin/env bash
# Manages a BigBlueButton 4.0 installation inside a systemd-nspawn container so CI
# can install BBB once per workflow run, archive the rootfs, and boot isolated
# instances across test shards.
set -euo pipefail

MACHINE="bbb"
ROOTFS="/var/lib/machines/${MACHINE}"
HOST_IP="192.168.200.1"
CONTAINER_IP="192.168.200.2"
SUBNET="192.168.200.0/24"
HOST_IPV6="fd00:bbb::1"
CONTAINER_IPV6="fd00:bbb::2"
BBB_HOST="bbb-ci.test"
VETH_HOST="ve-${MACHINE}"
APT_CACHE_HOST="/var/cache/apt/archives"
ARTIFACTS_HOST="/artifacts"
SOFFICE_TMP="/tmp/bbb-soffice-bigbluebutton"
CA_CERT_REL="usr/local/share/ca-certificates/bbb-dev/bbb-dev-ca.crt"

log() {
  printf '[bbb-container] %s\n' "$*"
}

ensure_host_tools() {
  if command -v systemd-nspawn >/dev/null 2>&1 && command -v zstd >/dev/null 2>&1 && command -v rsync >/dev/null 2>&1; then
    log "Host tools already available (systemd-nspawn, zstd, rsync)"
    return 0
  fi

  sudo tee /etc/apt/apt.conf.d/80-ci-retries >/dev/null <<'EOL'
Acquire::Retries "5";
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
EOL

  local attempt
  for attempt in 1 2 3 4 5; do
    if sudo timeout 180 apt-get update -qq \
      && sudo DEBIAN_FRONTEND=noninteractive timeout 180 apt-get install -yq --no-install-recommends systemd-container zstd rsync; then
      return 0
    fi
    log "Attempt ${attempt}/5 to install host tools failed; retrying in 15s"
    sleep 15
  done

  echo "::error::Failed to install systemd-container / zstd / rsync on runner host" >&2
  return 1
}

write_container_resolv_conf() {
  local src=""
  if [ -r /run/systemd/resolve/resolv.conf ]; then
    src=/run/systemd/resolve/resolv.conf
  elif [ -r /etc/resolv.conf ]; then
    src=/etc/resolv.conf
  fi

  local tmp
  tmp=$(mktemp)
  if [ -n "$src" ]; then
    grep -E '^[[:space:]]*(nameserver|search|domain|options)[[:space:]]' "$src" \
      | grep -Ev '^[[:space:]]*nameserver[[:space:]]+(127\.|::1\b)' >"$tmp" || true
  fi

  if ! grep -qE '^[[:space:]]*nameserver[[:space:]]' "$tmp"; then
    cat >"$tmp" <<'EOL'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOL
  fi

  sudo rm -f "${ROOTFS}/etc/resolv.conf"
  sudo install -m 0644 "$tmp" "${ROOTFS}/etc/resolv.conf"
  rm -f "$tmp"
}

setup_host_network() {
  sudo mkdir -p /etc/systemd/network
  sudo tee "/etc/systemd/network/10-${MACHINE}-veth.network" >/dev/null <<EOL
[Match]
Name=${VETH_HOST}

[Network]
Address=${HOST_IP}/24
Address=${HOST_IPV6}/64
IPForward=yes
IPMasquerade=ipv4
EOL

  if systemctl is-active --quiet systemd-networkd.service; then
    sudo networkctl reload || true
  fi

  sudo sysctl -qw net.ipv4.ip_forward=1
  sudo iptables -C FORWARD -i "${VETH_HOST}" -j ACCEPT 2>/dev/null \
    || sudo iptables -I FORWARD -i "${VETH_HOST}" -j ACCEPT
  sudo iptables -C FORWARD -o "${VETH_HOST}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || sudo iptables -I FORWARD -o "${VETH_HOST}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  sudo iptables -t nat -C POSTROUTING -s "${SUBNET}" ! -o "${VETH_HOST}" -j MASQUERADE 2>/dev/null \
    || sudo iptables -t nat -A POSTROUTING -s "${SUBNET}" ! -o "${VETH_HOST}" -j MASQUERADE

  # Replace any previous entry for BBB_HOST so host tools and browsers resolve the fixed container IP.
  sudo sed -i "/[[:space:]]${BBB_HOST}\([[:space:]]\|$\)/d" /etc/hosts
  echo "${CONTAINER_IP} ${BBB_HOST}" | sudo tee -a /etc/hosts >/dev/null

  sudo mkdir -p "/etc/systemd/system/systemd-nspawn@${MACHINE}.service.d"
  sudo tee "/etc/systemd/system/systemd-nspawn@${MACHINE}.service.d/override.conf" >/dev/null <<'EOL'
[Service]
ExecStart=
ExecStart=systemd-nspawn --quiet --keep-unit --boot --link-journal=no --network-veth --settings=override --machine=%i
DevicePolicy=auto
TasksMax=infinity
LimitNOFILE=65536
EOL
  sudo systemctl daemon-reload
}

write_nspawn_config() {
  local install_mode=0
  local workspace_path=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --install)
        install_mode=1
        shift
        ;;
      --bind-workspace)
        workspace_path="${2:?--bind-workspace requires a path}"
        shift 2
        ;;
      *)
        echo "Unknown option for write-nspawn-config: $1" >&2
        return 2
        ;;
    esac
  done

  local docker_bin
  docker_bin=$(readlink -f "$(command -v docker)")

  sudo mkdir -p /etc/systemd/nspawn "${SOFFICE_TMP}" "${ROOTFS}${SOFFICE_TMP}"
  sudo chmod 1777 "${SOFFICE_TMP}"
  sudo mkdir -p "${ROOTFS}/usr/bin"
  sudo touch "${ROOTFS}/usr/bin/docker"

  local cfg
  cfg=$(mktemp)
  cat >"$cfg" <<EOL
[Exec]
Boot=yes
PrivateUsers=no
Hostname=${BBB_HOST}
Capability=all
ResolvConf=off
Timezone=copy
LinkJournal=no

[Files]
Bind=/var/run/docker.sock
BindReadOnly=${docker_bin}:/usr/bin/docker
Bind=${SOFFICE_TMP}
EOL

  if [ -d /usr/libexec/docker ]; then
    sudo mkdir -p "${ROOTFS}/usr/libexec/docker"
    echo "BindReadOnly=/usr/libexec/docker" >>"$cfg"
  fi

  if [ "$install_mode" -eq 1 ]; then
    sudo mkdir -p "${ARTIFACTS_HOST}" "${APT_CACHE_HOST}/partial" "${ROOTFS}${ARTIFACTS_HOST}" "${ROOTFS}/var/cache/apt/archives"
    {
      echo "Bind=${ARTIFACTS_HOST}"
      echo "Bind=${APT_CACHE_HOST}:/var/cache/apt/archives"
    } >>"$cfg"
  fi

  if [ -n "$workspace_path" ]; then
    sudo mkdir -p "${ROOTFS}${workspace_path}"
    echo "Bind=${workspace_path}" >>"$cfg"
  fi

  cat >>"$cfg" <<'EOL'

[Network]
VirtualEthernet=yes
EOL

  sudo install -m 0644 "$cfg" "/etc/systemd/nspawn/${MACHINE}.nspawn"
  rm -f "$cfg"
}

bootstrap_rootfs() {
  log "Exporting ubuntu:24.04 base rootfs into ${ROOTFS}"
  docker pull -q ubuntu:24.04
  local cid
  cid=$(docker create ubuntu:24.04)
  sudo systemctl stop "systemd-nspawn@${MACHINE}.service" 2>/dev/null || true
  sudo rm -rf "${ROOTFS}"
  sudo mkdir -p "${ROOTFS}"
  docker export "$cid" | sudo tar -x -C "${ROOTFS}"
  docker rm -f "$cid" >/dev/null

  # Remove Docker container markers so BBB package maintainer scripts treat this
  # as a real systemd system and start/enable units normally.
  sudo rm -f "${ROOTFS}/.dockerenv" "${ROOTFS}/usr/sbin/policy-rc.d"

  # Reuse the runner's Ubuntu mirrors (e.g. Azure regional mirrors on GitHub-hosted runners).
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    sudo cp /etc/apt/sources.list.d/ubuntu.sources "${ROOTFS}/etc/apt/sources.list.d/ubuntu.sources"
  fi
  if [ -f /etc/apt/apt-mirrors.txt ]; then
    sudo cp /etc/apt/apt-mirrors.txt "${ROOTFS}/etc/apt/apt-mirrors.txt"
  fi

  sudo mkdir -p "${ROOTFS}/etc/apt/apt.conf.d"
  sudo tee "${ROOTFS}/etc/apt/apt.conf.d/80-ci-retries" >/dev/null <<'EOL'
Acquire::Retries "5";
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
EOL

  write_container_resolv_conf

  echo "${BBB_HOST}" | sudo tee "${ROOTFS}/etc/hostname" >/dev/null
  sudo tee "${ROOTFS}/etc/hosts" >/dev/null <<EOL
127.0.0.1 localhost
::1 localhost ip6-localhost ip6-loopback
${CONTAINER_IP} ${BBB_HOST}
EOL

  sudo mkdir -p "${ROOTFS}/etc/systemd/network"
  sudo tee "${ROOTFS}/etc/systemd/network/10-host0.network" >/dev/null <<EOL
[Match]
Name=host0

[Network]
Address=${CONTAINER_IP}/24
Address=${CONTAINER_IPV6}/64
Gateway=${HOST_IP}
EOL

  sudo mkdir -p "${APT_CACHE_HOST}/partial" "${ROOTFS}/var/cache/apt/archives"

  log "Installing systemd and base server packages inside rootfs"
  sudo systemd-nspawn --quiet --directory="${ROOTFS}" --resolv-conf=off \
    --bind="${APT_CACHE_HOST}:/var/cache/apt/archives" \
    /bin/bash -euo pipefail -c '
      export DEBIAN_FRONTEND=noninteractive
      for attempt in 1 2 3 4 5; do
        if timeout 300 apt-get update && apt-get install -yq --no-install-recommends \
          systemd systemd-sysv dbus dbus-user-session libpam-systemd udev \
          iproute2 iputils-ping netcat-openbsd iptables \
          sudo locales lsb-release ca-certificates curl wget gnupg \
          procps psmisc lsof cron logrotate software-properties-common \
          dpkg-dev apt-transport-https tzdata; then
          break
        fi
        if [ "$attempt" -eq 5 ]; then
          echo "Failed to bootstrap base packages inside container" >&2
          exit 1
        fi
        echo "Base bootstrap attempt ${attempt}/5 failed, retrying in 20s" >&2
        sleep 20
      done

      systemctl enable systemd-networkd.service systemd-networkd-wait-online.service
      systemctl mask systemd-resolved.service

      sed -i "s/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/" /etc/locale.gen
      locale-gen
      update-locale LANG=en_US.UTF-8

      rm -f /.dockerenv /usr/sbin/policy-rc.d
    '

  sudo systemd-machine-id-setup --root="${ROOTFS}"
}

start_container() {
  sudo mkdir -p "${SOFFICE_TMP}"
  sudo chmod 1777 "${SOFFICE_TMP}"

  log "Starting systemd-nspawn@${MACHINE}.service"
  if ! sudo systemctl start "systemd-nspawn@${MACHINE}.service"; then
    sudo systemctl status "systemd-nspawn@${MACHINE}.service" --no-pager || true
    sudo journalctl -u "systemd-nspawn@${MACHINE}.service" --no-pager -n 100 || true
    return 1
  fi

  # Fallback in case the host does not use systemd-networkd to configure ve-bbb.
  local veth_addrs
  veth_addrs=$(ip -4 addr show dev "${VETH_HOST}" 2>/dev/null || true)
  if ! grep -q "${HOST_IP}/" <<<"$veth_addrs"; then
    sudo ip addr replace "${HOST_IP}/24" dev "${VETH_HOST}"
    sudo ip -6 addr replace "${HOST_IPV6}/64" dev "${VETH_HOST}" 2>/dev/null || true
    sudo ip link set "${VETH_HOST}" up
  fi

  local _
  for _ in $(seq 1 60); do
    if sudo systemd-run --machine="${MACHINE}" --pipe --wait --collect --quiet /bin/true 2>/dev/null \
      && ping -c 1 -W 1 "${CONTAINER_IP}" >/dev/null 2>&1; then
      log "Container ${MACHINE} is up and reachable at ${CONTAINER_IP}"
      return 0
    fi
    sleep 1
  done

  echo "::error::Container ${MACHINE} failed to become reachable within 60s" >&2
  sudo systemctl status "systemd-nspawn@${MACHINE}.service" --no-pager || true
  sudo journalctl -u "systemd-nspawn@${MACHINE}.service" --no-pager -n 100 || true
  ip addr show dev "${VETH_HOST}" || true
  return 1
}

exec_in_container() {
  sudo systemd-run --machine="${MACHINE}" --pipe --wait --collect "$@"
}

install_trust_ca_on_host() {
  sudo mkdir -p /usr/local/share/ca-certificates/bbb-dev
  sudo cp "${ROOTFS}/${CA_CERT_REL}" "/${CA_CERT_REL}"
  sudo chmod 644 "/${CA_CERT_REL}"
  sudo update-ca-certificates >/dev/null
}

sync_fonts_to_host() {
  # convert-local.sh invokes the host Docker daemon with -v /usr/share/fonts:/usr/share/fonts:ro
  # (and fontconfig dirs). Merge BBB's installed fonts into the host directories using hardlinks
  # when on the same filesystem so host Playwright deps and BBB LibreOffice share the exact same
  # font union without clobbering host packages or duplicating disk space.
  local dir src dst
  for dir in /usr/share/fonts /usr/share/fontconfig /etc/fonts/conf.avail /etc/fonts/conf.d; do
    src="${ROOTFS}${dir}"
    dst="${dir}"
    if [ -d "$src" ]; then
      sudo mkdir -p "$dst"
      sudo rsync -a --ignore-existing --link-dest="$src" "${src}/" "${dst}/"
    fi
  done
  if command -v fc-cache >/dev/null 2>&1; then
    sudo fc-cache -f || true
  fi
}

bind_webroot_on_host() {
  sudo mkdir -p /var/www/bigbluebutton-default
  if ! mountpoint -q /var/www/bigbluebutton-default; then
    sudo mount --bind "${ROOTFS}/var/www/bigbluebutton-default" /var/www/bigbluebutton-default
  fi
}

wait_ready() {
  local deadline=$((SECONDS + 180))
  local bbb_uid
  bbb_uid=$(exec_in_container --quiet /usr/bin/id -u bigbluebutton | tr -d '\r\n')

  local core_units=(
    postgresql@16-main.service
    redis-server.service
    nginx.service
    haproxy.service
    coturn.service
    freeswitch.service
    livekit-server.service
    livekit-sip.service
    bbb-apps-akka.service
    bbb-fsesl-akka.service
    bbb-web.service
    bbb-graphql-server@8085.service
    bbb-graphql-middleware.service
    bbb-graphql-actions.service
    bbb-shared-notes-server.service
    bbb-export-annotations.service
    bbb-webrtc-sfu.service
    bbb-webrtc-recorder.service
    "user@${bbb_uid}.service"
  )

  log "Waiting for BigBlueButton API and core services inside ${MACHINE}..."
  local api_ok=0 hasura_ok=0 services_ok=0
  local api_resp unit state substate
  local kicked=""

  while (( SECONDS < deadline )); do
    api_ok=0
    hasura_ok=0
    services_ok=1

    api_resp=$(curl --cacert "/${CA_CERT_REL}" -fsS --max-time 5 "https://${BBB_HOST}/bigbluebutton/api" 2>/dev/null || true)
    if grep -q '<returncode>SUCCESS</returncode>' <<<"$api_resp"; then
      api_ok=1
    fi

    if exec_in_container --quiet /usr/bin/curl -fsS --max-time 3 http://127.0.0.1:8085/healthz >/dev/null 2>&1; then
      hasura_ok=1
    fi

    for unit in "${core_units[@]}"; do
      state=$(sudo systemctl -M "${MACHINE}" show -p ActiveState --value "$unit" 2>/dev/null || echo "unknown")
      if [ "$state" != "active" ]; then
        services_ok=0
        substate=$(sudo systemctl -M "${MACHINE}" show -p SubState --value "$unit" 2>/dev/null || echo "")
        # Kick units stuck waiting on RestartSec or early boot races once.
        if { [ "$state" = "failed" ] || [ "$substate" = "auto-restart" ]; } && [[ " $kicked " != *" $unit "* ]]; then
          log "Restarting ${unit} (state=${state}, substate=${substate})"
          sudo systemctl -M "${MACHINE}" restart "$unit" || true
          kicked="${kicked} ${unit}"
        fi
      fi
    done

    if [ "$api_ok" -eq 1 ] && [ "$hasura_ok" -eq 1 ] && [ "$services_ok" -eq 1 ]; then
      log "BigBlueButton is ready (${SECONDS}s)"
      sudo timeout 60 systemctl -M "${MACHINE}" --type=service --state=running,exited,failed --all --no-pager --no-legend || true
      return 0
    fi
    sleep 2
  done

  echo "::error::BigBlueButton inside ${MACHINE} did not become ready within 180s (api=${api_ok} hasura=${hasura_ok} services=${services_ok})" >&2
  sudo systemctl -M "${MACHINE}" --failed --no-pager || true
  for unit in "${core_units[@]}"; do
    state=$(sudo systemctl -M "${MACHINE}" show -p ActiveState --value "$unit" 2>/dev/null || echo "unknown")
    if [ "$state" != "active" ]; then
      echo "=== Inactive unit: ${unit} (${state}) ===" >&2
      sudo journalctl -M "${MACHINE}" -u "$unit" --no-pager -n 40 >&2 || true
    fi
  done
  return 1
}

install_bbb_in_container() {
  local extra_props_file="${1:-}"
  if [ -n "$extra_props_file" ] && [ -f "$extra_props_file" ]; then
    sudo cp "$extra_props_file" "${ROOTFS}/tmp/bbb-web-extra.properties"
  else
    : | sudo tee "${ROOTFS}/tmp/bbb-web-extra.properties" >/dev/null
  fi

  sudo tee "${ROOTFS}/tmp/ci-install-bbb.sh" >/dev/null <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LANG=C.UTF-8
export LC_CTYPE=C.UTF-8

# 1. Generate CA, trust CA, and generate bbb-ci.test certificate
mkdir -p /root/bbb-ci-ssl
cd /root/bbb-ci-ssl
openssl rand -base64 48 > /root/bbb-ci-ssl/bbb-dev-ca.pass
chmod 600 /root/bbb-ci-ssl/bbb-dev-ca.pass
openssl genrsa -des3 -out bbb-dev-ca.key -passout file:/root/bbb-ci-ssl/bbb-dev-ca.pass 2048
openssl req -x509 -new -nodes -key bbb-dev-ca.key -sha256 -days 1460 \
  -passin file:/root/bbb-ci-ssl/bbb-dev-ca.pass \
  -out bbb-dev-ca.crt -subj "/C=CA/ST=BBB/L=BBB/O=BBB/OU=BBB/CN=BBB-DEV"

mkdir -p /usr/local/share/ca-certificates/bbb-dev
cp /root/bbb-ci-ssl/bbb-dev-ca.crt /usr/local/share/ca-certificates/bbb-dev/
chmod 644 /usr/local/share/ca-certificates/bbb-dev/bbb-dev-ca.crt
update-ca-certificates

cat > bbb-ci.test.ext <<'EOF'
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation, keyEncipherment, dataEncipherment
subjectAltName = @alt_names
[alt_names]
DNS.1 = bbb-ci.test
EOF
openssl req -nodes -newkey rsa:2048 -keyout bbb-ci.test.key -out bbb-ci.test.csr \
  -subj "/C=CA/ST=BBB/L=BBB/O=BBB/OU=BBB/CN=bbb-ci.test" \
  -addext "subjectAltName = DNS:bbb-ci.test"
openssl x509 -req -in bbb-ci.test.csr -CA bbb-dev-ca.crt -CAkey bbb-dev-ca.key \
  -CAcreateserial -out bbb-ci.test.crt -days 825 -sha256 \
  -passin file:/root/bbb-ci-ssl/bbb-dev-ca.pass -extfile bbb-ci.test.ext

mkdir -p /local/certs
cp /root/bbb-ci-ssl/bbb-dev-ca.crt /local/certs/
cat /root/bbb-ci-ssl/bbb-ci.test.crt /root/bbb-ci-ssl/bbb-dev-ca.crt > /local/certs/fullchain.pem
cp /root/bbb-ci-ssl/bbb-ci.test.key /local/certs/privkey.pem

# 2. Setup local apt repository from bind-mounted /artifacts
cd /artifacts
dpkg-scanpackages . /dev/null | gzip -9c > Packages.gz
if ! grep -qF 'deb [trusted=yes] file:/artifacts/ ./' /etc/apt/sources.list 2>/dev/null; then
  echo "deb [trusted=yes] file:/artifacts/ ./" >> /etc/apt/sources.list
fi

# 3. Prepare for install
if dpkg -s firefox >/dev/null 2>&1; then
  apt-mark hold firefox
fi

mkdir -p /etc/systemd/system/bbb-webrtc-sfu.service.d
cat > /etc/systemd/system/bbb-webrtc-sfu.service.d/override.conf <<'EOL'
[Service]
CPUSchedulingPolicy=other
Nice=19
EOL
systemctl daemon-reload

# 4. Wait for Ubuntu package mirrors (same resilience as host install-bbb action)
hosts=$({ grep -ohE 'https?://[^/[:space:]]+' /etc/apt/apt-mirrors.txt 2>/dev/null || true; } | sed -E 's|https?://||' | sort -u)
hosts=${hosts:-archive.ubuntu.com}
deadline=$((SECONDS + 20 * 60))
attempt=1
while :; do
  resolved=""
  unresolved=""
  for h in $hosts; do
    if getent ahosts "$h" >/dev/null; then resolved="$resolved $h"; else unresolved="$unresolved $h"; fi
  done
  if [ -n "$resolved" ]; then
    rc=0
    out=$(timeout 300 apt-get update 2>&1) || rc=$?
    echo "$out"
    if [ "$rc" -ne 124 ] && ! grep -qE '^(W|E): Failed to fetch .*(ubuntu\.com|apt-mirrors\.txt)' <<<"$out"; then
      echo "Ubuntu mirrors OK (attempt $attempt)"
      break
    fi
    reason="apt-get update could not fetch the Ubuntu indexes"
    if [ "$rc" -eq 124 ]; then reason="apt-get update did not finish in 5 minutes"; fi
  else
    reason="DNS failed for:$unresolved"
  fi
  if (( SECONDS >= deadline )); then
    echo "::error::Ubuntu package mirrors unreachable for 20 minutes ($reason)"
    exit 1
  fi
  echo "::warning::Ubuntu mirrors not ready, attempt $attempt ($reason); retrying in 30s"
  attempt=$((attempt + 1))
  sleep 30
done

# 5. Download and patch bbb-install.sh
cd /root
wget -nv https://raw.githubusercontent.com/bigbluebutton/bbb-install/v4.0.x-release/bbb-install.sh -O bbb-install.sh
sed -i "s|> /etc/apt/sources.list.d/bigbluebutton.list||g" bbb-install.sh

cat > /tmp/bbb-ci-install-retry.sh <<'SNIPPET'
  for ci_try in 1 2 3; do
    LC_CTYPE=C.UTF-8 apt-get install -yq -o DPkg::Lock::Timeout=300 bigbluebutton || true
    [ "$(dpkg-query -W -f='${db:Status-Status}' bigbluebutton 2>/dev/null)" = installed ] && break
    [ "$ci_try" = 3 ] && break
    echo "bigbluebutton not installed (attempt $ci_try/3), retrying in 60s"
    sleep 60
    dpkg --configure -a || true
    apt_update
  done
  [ "$(dpkg-query -W -f='${db:Status-Status}' bigbluebutton 2>/dev/null)" = installed ] || err "Failed to install the bigbluebutton package"
SNIPPET
awk -v snip=/tmp/bbb-ci-install-retry.sh \
  '$0 == "  need_pkg bigbluebutton" { while ((getline l < snip) > 0) print l; next } 1' \
  bbb-install.sh > bbb-install.sh.new
mv bbb-install.sh.new bbb-install.sh
grep -q 'ci_try' bbb-install.sh || echo "::warning::bbb-install.sh changed; install retry/fail-fast patch not applied"

# Use the bind-mounted host Docker CLI + socket instead of installing nested docker-ce.
awk '
  /^install_docker\(\) \{/ {
    print "install_docker() {"
    print "  docker version > /dev/null || err \"host docker socket is not reachable from container\""
    print "  say \"using host docker socket\""
    print "}"
    in_fn = 1
    next
  }
  in_fn && /^\}/ { in_fn = 0; next }
  !in_fn { print }
' bbb-install.sh > bbb-install.sh.new
mv bbb-install.sh.new bbb-install.sh
grep -q 'using host docker socket' bbb-install.sh || { echo "::error::Failed to patch install_docker in bbb-install.sh"; exit 1; }

chmod +x bbb-install.sh
./bbb-install.sh -v noble-40-dev -s bbb-ci.test -r packages.bigbluebutton.org -j -W -d /certs/

# 6. Apply CI configuration (mirrors .github/actions/install-bbb/action.yml)
bbb-conf --salt bbbci
sed -i "s/exports.DEBUG = false/exports.DEBUG = true/" /usr/local/bigbluebutton/bbb-graphql-actions/config.js
yq-go e -i '.log_level = "TRACE"' /usr/share/bbb-graphql-middleware/config.yml
echo "HASURA_GRAPHQL_LOG_LEVEL=debug" >> /etc/bigbluebutton/bbb-graphql-server.env
echo "allowOverrideClientSettingsOnCreateCall=true" >> /etc/bigbluebutton/bbb-web.properties
echo "fetchUrlAllowedLocalHosts=bbb-ci.test" >> /etc/bigbluebutton/bbb-web.properties
sed '/^$/d' /tmp/bbb-web-extra.properties >> /etc/bigbluebutton/bbb-web.properties

cat > /etc/bigbluebutton/bbb-conf/apply-config.sh <<'HERE'
#!/bin/bash

# Pull in the helper functions for configuring BigBlueButton
source /etc/bigbluebutton/bbb-conf/apply-lib.sh

# Available configuration options

enableHTML5ClientLog
#enableUFWRules

HERE
chmod +x /etc/bigbluebutton/bbb-conf/apply-config.sh

# 7. Ensure clean cold-boot ordering when shards boot the archived rootfs:
#    - network services wait for host0's static IP (network-online.target)
#    - Hasura waits for postgresql@16-main and retries quickly if Postgres is still warming up
for unit in bigbluebutton.target haproxy.service nginx.service freeswitch.service livekit-server.service; do
  mkdir -p "/etc/systemd/system/${unit}.d"
  cat > "/etc/systemd/system/${unit}.d/10-ci-network-online.conf" <<'EOL'
[Unit]
Wants=network-online.target
After=network-online.target
EOL
done

mkdir -p /etc/systemd/system/bbb-graphql-server@.service.d
cat > /etc/systemd/system/bbb-graphql-server@.service.d/10-ci-boot.conf <<'EOL'
[Unit]
After=postgresql@16-main.service

[Service]
RestartSec=3
EOL

systemctl daemon-reload
bbb-conf --restart
EOS

  sudo chmod +x "${ROOTFS}/tmp/ci-install-bbb.sh"
  exec_in_container /tmp/ci-install-bbb.sh
  sudo rm -f "${ROOTFS}/tmp/ci-install-bbb.sh" "${ROOTFS}/tmp/bbb-web-extra.properties" "${ROOTFS}/tmp/bbb-ci-install-retry.sh"

  install_trust_ca_on_host
  sync_fonts_to_host
  wait_ready

  # Smoke-test the two most container-sensitive BBB subsystems before uploading the rootfs:
  # 1) bbb-web's systemd-run --user conversion sandbox
  # 2) bbb-libreoffice-docker conversion through the host Docker socket
  log "Running post-install smoke tests (systemd-run --user and bbb-soffice)"
  exec_in_container /bin/bash -euo pipefail -c '
    bbb_uid=$(id -u bigbluebutton)
    systemctl is-active --quiet "user@${bbb_uid}.service"
    test -S "/run/user/${bbb_uid}/bus"
    sudo -u bigbluebutton \
      env XDG_RUNTIME_DIR="/run/user/${bbb_uid}" \
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${bbb_uid}/bus" \
      /usr/share/bbb-web/run-in-systemd.sh 15 /bin/true

    printf "hello bbb ci\n" > /tmp/ci-soffice-smoke.txt
    chown bigbluebutton:bigbluebutton /tmp/ci-soffice-smoke.txt
    sudo -u bigbluebutton /usr/share/bbb-libreoffice-conversion/convert.sh \
      /tmp/ci-soffice-smoke.txt /tmp/ci-soffice-smoke.pdf pdf 60
    test -s /tmp/ci-soffice-smoke.pdf
    rm -f /tmp/ci-soffice-smoke.txt /tmp/ci-soffice-smoke.pdf
  '
  log "Post-install smoke tests passed"
}

pack_rootfs() {
  local output="${1:?pack requires an output .tar.zst path}"

  log "Stopping BigBlueButton and container ${MACHINE} cleanly"
  exec_in_container /usr/bin/bbb-conf --stop || true
  sudo systemctl stop "systemd-nspawn@${MACHINE}.service"

  local _
  for _ in $(seq 1 60); do
    if ! systemctl is-active --quiet "systemd-nspawn@${MACHINE}.service"; then
      break
    fi
    sleep 1
  done

  if systemctl is-active --quiet "systemd-nspawn@${MACHINE}.service"; then
    echo "::error::Container ${MACHINE} did not stop cleanly" >&2
    return 1
  fi

  log "Cleaning ephemeral runtime state inside ${ROOTFS}"
  local log_dir
  for log_dir in \
    "${ROOTFS}/var/log/bigbluebutton" \
    "${ROOTFS}/var/log/nginx" \
    "${ROOTFS}/opt/freeswitch/var/log/freeswitch" \
    "${ROOTFS}/var/log/bbb-apps-akka" \
    "${ROOTFS}/var/log/bbb-fsesl-akka" \
    "${ROOTFS}/var/log/bbb-webrtc-sfu" \
    "${ROOTFS}/var/log/turnserver" \
    "${ROOTFS}/var/log/postgresql" \
    "${ROOTFS}/var/log/redis"; do
    if [ -d "$log_dir" ]; then
      sudo find "$log_dir" -type f -exec truncate -s 0 {} +
    fi
  done

  sudo rm -rf "${ROOTFS}/var/log/journal"/* "${ROOTFS}/var/lib/apt/lists"/*
  sudo find "${ROOTFS}/tmp" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  sudo find "${ROOTFS}/var/tmp" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  sudo find "${ROOTFS}/run" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  sudo mkdir -p "${ROOTFS}${SOFFICE_TMP}" "${ROOTFS}${ARTIFACTS_HOST}"
  sudo rm -f "${ROOTFS}/.dockerenv" "${ROOTFS}/root/bbb-install.sh"
  sudo sed -i '/file:\/artifacts\//d' "${ROOTFS}/etc/apt/sources.list" 2>/dev/null || true

  log "Archiving ${ROOTFS} to ${output}"
  mkdir -p "$(dirname "$output")"
  sudo tar --numeric-owner --acls --xattrs --xattrs-include='*' -C "${ROOTFS}" -cf - . \
    | zstd -T0 -3 -f -o "$output"
  ls -lh "$output"
  df -h /
}

unpack_rootfs() {
  local input="${1:?unpack requires an input .tar.zst path}"
  local extra_props_file="${2:-}"

  if mountpoint -q /var/www/bigbluebutton-default 2>/dev/null; then
    sudo umount /var/www/bigbluebutton-default
  fi
  sudo systemctl stop "systemd-nspawn@${MACHINE}.service" 2>/dev/null || true

  sudo rm -rf "${ROOTFS}"
  sudo mkdir -p "${ROOTFS}"

  log "Extracting ${input} into ${ROOTFS}"
  zstd -d -T0 --stdout "$input" \
    | sudo tar --numeric-owner --acls --xattrs --xattrs-include='*' -xf - -C "${ROOTFS}"
  rm -f "$input"

  write_container_resolv_conf

  if [ -n "$extra_props_file" ] && [ -s "$extra_props_file" ]; then
    sed '/^$/d' "$extra_props_file" | sudo tee -a "${ROOTFS}/etc/bigbluebutton/bbb-web.properties" >/dev/null
  fi

  install_trust_ca_on_host
  sync_fonts_to_host
  bind_webroot_on_host
}

cmd="${1:-}"
shift || true

case "$cmd" in
  ensure-host-tools) ensure_host_tools "$@" ;;
  setup-host-network) setup_host_network "$@" ;;
  write-nspawn-config) write_nspawn_config "$@" ;;
  bootstrap-rootfs) bootstrap_rootfs "$@" ;;
  start) start_container "$@" ;;
  install-bbb) install_bbb_in_container "$@" ;;
  pack) pack_rootfs "$@" ;;
  unpack) unpack_rootfs "$@" ;;
  wait-ready) wait_ready "$@" ;;
  exec) exec_in_container "$@" ;;
  *)
    echo "Usage: $0 {ensure-host-tools|setup-host-network|write-nspawn-config|bootstrap-rootfs|start|install-bbb|pack|unpack|wait-ready|exec}" >&2
    exit 2
    ;;
esac
