#!/usr/bin/env bash
#
# setup-wg-gateway.sh - send a machine's IPv4 traffic out through a public VPS
#                       with WireGuard, and forward public ports back to it.
#
# Run it from your own PC. See  ./setup-wg-gateway.sh --help
#
set -euo pipefail

PROG=${0##*/}

log() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  sed "s/@PROG@/$PROG/g" <<'EOF'
@PROG@ - route a machine's IPv4 traffic through a public VPS with WireGuard

WHAT IT DOES
  Builds a WireGuard tunnel between two Linux machines that you can reach over SSH:

    GATEWAY   a machine with a public static IPv4 (typically a VPS)
    CLIENT    a machine behind NAT (home server, LXC container, VM, ...)

  Result:
    * outbound: ALL IPv4 traffic of the CLIENT leaves through the GATEWAY, so the
      client appears on the internet with the gateway's public IP. The client's
      local LAN and its IPv6 connectivity are not touched.
    * inbound:  chosen public ports on the GATEWAY (default TCP 80,443 and UDP 443)
      are forwarded through the tunnel to the CLIENT, which sees the real source
      IPs. No port forwarding is needed on the router at the client's site.

  The script runs on YOUR PC and configures both machines over SSH. Key pairs are
  generated on each machine (private keys never leave it) and the public keys are
  exchanged automatically. It is idempotent: it only installs what is missing,
  reuses existing keys, rewrites the configs and restarts only its own tunnel.

USAGE
  @PROG@ --gateway HOST --client HOST [options]

REQUIRED
  -g, --gateway HOST     SSH destination of the PUBLIC machine
                         (ssh alias, hostname, IP or user@host)
  -c, --client HOST      SSH destination of the machine BEHIND NAT
                         (same format; IPv6 addresses work too)
  Use root@host, or a host alias that already logs in as root: both machines
  are configured as root.

SSH OPTIONS
      --gateway-port N   SSH port of the gateway          (default: ssh config / 22)
      --client-port N    SSH port of the client           (default: ssh config / 22)
      --gateway-key FILE SSH identity file for the gateway
      --client-key FILE  SSH identity file for the client
  Authentication: SSH keys/agent are tried first. If that fails you are asked for a
  password (needs 'sshpass' on this PC). To avoid the prompt, set the environment
  variables GATEWAY_PASS / CLIENT_PASS (never put passwords on the command line).

TUNNEL OPTIONS
      --wg-if NAME       WireGuard interface name on both sides      (default: wg1)
      --port N           UDP port WireGuard listens on, on the gateway (default: 51821)
      --tunnel-net A.B.C tunnel network /24, gateway = .1, client = .2
                                                               (default: 10.99.0)
      --tcp "P1 P2 ..."  public TCP ports forwarded to the client (default: "80 443")
      --udp "P1 P2 ..."  public UDP ports forwarded to the client (default: "443")
                         use "" to forward nothing
      --public-iface IF  gateway's public interface                (default: auto)
      --public-ip IP     public IPv4 the client should connect to  (default: auto)
                         needed when the gateway sits behind 1:1 NAT (some clouds)
      --firewall MODE    auto | ufw | iptables                       (default: auto)
                           ufw      add NAT + route rules through ufw (must be active)
                           iptables add rules via wg-quick PostUp/PostDown
                           auto     ufw if it is active, else iptables;
                                    firewalld is detected and refused
  -y, --yes              do not ask for confirmation
  -h, --help             show this help

SUPPORTED SYSTEMS (detected automatically on each machine)
  package managers   apt, apk, pacman, dnf     (only missing packages are installed)
  init systems       systemd, OpenRC           (tunnel is enabled at boot)
  needs on this PC   bash >= 4, ssh (+ sshpass for password logins)
  needs on both      root access, a kernel with WireGuard (Linux >= 5.6, or the module).
                     In an LXC container the module must be loaded on the HOST
                     (an unprivileged container is fine).

EXAMPLES
  @PROG@ --gateway root@203.0.113.10 --client root@192.168.1.50
  @PROG@ -g myvps -c root@fd00::1234 --port 51822 --tcp "80 443 8448" -y
  CLIENT_PASS='secret' @PROG@ -g myvps -c root@10.0.0.5 --firewall iptables

NOTES
  * Only IPv4 goes through the tunnel. Keep AAAA DNS records pointing wherever
    they point now, and point the A records at the gateway's public IP.
  * If your hosting provider has its own firewall/security group, open the WireGuard
    UDP port and the forwarded ports there too.
  * Nothing on the gateway may already listen on the forwarded ports.
EOF
}

###############################  defaults  ###################################
GATEWAY=""; CLIENT=""
WG_IF="wg1"; WG_PORT="51821"; WG_PREFIX="10.99.0"
FWD_TCP="80 443"; FWD_UDP="443"
PUB_IF=""; PUBLIC_IP=""; FIREWALL="auto"; ASSUME_YES=0

(( BASH_VERSINFO[0] >= 4 )) || die "bash >= 4 is required on this PC"
declare -A TARGET=() PORT=() IDENT=() PASS=() USEPASS=()
PASS[gateway]="${GATEWAY_PASS:-}"
PASS[client]="${CLIENT_PASS:-}"

need_arg() { [[ $# -ge 2 ]] || die "option $1 needs a value (see --help)"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)        usage; exit 0 ;;
    -g|--gateway|--vps) need_arg "$@"; GATEWAY=$2; shift 2 ;;
    -c|--client|--ct)   need_arg "$@"; CLIENT=$2; shift 2 ;;
    --gateway-port)   need_arg "$@"; PORT[gateway]=$2; shift 2 ;;
    --client-port)    need_arg "$@"; PORT[client]=$2; shift 2 ;;
    --gateway-key)    need_arg "$@"; IDENT[gateway]=$2; shift 2 ;;
    --client-key)     need_arg "$@"; IDENT[client]=$2; shift 2 ;;
    --wg-if)          need_arg "$@"; WG_IF=$2; shift 2 ;;
    --port)           need_arg "$@"; WG_PORT=$2; shift 2 ;;
    --tunnel-net)     need_arg "$@"; WG_PREFIX=$2; shift 2 ;;
    --tcp)            need_arg "$@"; FWD_TCP=$2; shift 2 ;;
    --udp)            need_arg "$@"; FWD_UDP=$2; shift 2 ;;
    --public-iface)   need_arg "$@"; PUB_IF=$2; shift 2 ;;
    --public-ip)      need_arg "$@"; PUBLIC_IP=$2; shift 2 ;;
    --firewall)       need_arg "$@"; FIREWALL=$2; shift 2 ;;
    -y|--yes)         ASSUME_YES=1; shift ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[[ -n "$GATEWAY" && -n "$CLIENT" ]] || die "--gateway and --client are required (see --help)"
[[ "$WG_IF" =~ ^[A-Za-z0-9_=+.-]{1,15}$ ]]        || die "invalid --wg-if '$WG_IF'"
[[ "$WG_PORT" =~ ^[0-9]+$ ]] && (( WG_PORT >= 1 && WG_PORT <= 65535 )) || die "invalid --port '$WG_PORT'"
[[ "$WG_PREFIX" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || die "--tunnel-net must look like 10.99.0"
[[ "$FWD_TCP" =~ ^[0-9\ ]*$ && "$FWD_UDP" =~ ^[0-9\ ]*$ ]] || die "--tcp/--udp take space-separated port numbers"
[[ "$FIREWALL" =~ ^(auto|ufw|iptables)$ ]]        || die "--firewall must be auto, ufw or iptables"
[[ -z "$PUBLIC_IP" || "$PUBLIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--public-ip must be an IPv4 address"
for r in gateway client; do
  [[ -z "${PORT[$r]:-}" || "${PORT[$r]}" =~ ^[0-9]+$ ]] || die "invalid --$r-port"
  [[ -z "${IDENT[$r]:-}" || -r "${IDENT[$r]}" ]]        || die "cannot read --$r-key file"
done
command -v ssh >/dev/null || die "ssh not found on this PC"
TARGET[gateway]=$GATEWAY
TARGET[client]=$CLIENT

cat >&2 <<EOF

This will:
  GATEWAY ($GATEWAY)
    - install missing packages (wireguard-tools, iproute; iptables if needed)
    - create $WG_IF ($WG_PREFIX.1/24, UDP $WG_PORT), enable IPv4 forwarding
    - NAT the client out, forward TCP [$FWD_TCP] and UDP [$FWD_UDP] to the client
      (firewall mode: $FIREWALL)
  CLIENT ($CLIENT)
    - install missing packages (wireguard-tools, iproute)
    - create $WG_IF ($WG_PREFIX.2/24) and send ALL IPv4 traffic through the gateway
      (its local LAN and IPv6 stay direct), start the tunnel at boot

EOF
if [[ "$ASSUME_YES" != 1 ]]; then
  read -rp "Continue? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || exit 0
fi

###############################  SSH plumbing  ###############################
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o ServerAliveInterval=15)

ssh_role() {   # ssh_role <gateway|client> <remote command...>
  local role=$1; shift
  local o=("${SSH_OPTS[@]}")
  if [[ -n "${PORT[$role]:-}"  ]]; then o+=(-p "${PORT[$role]}");  fi
  if [[ -n "${IDENT[$role]:-}" ]]; then o+=(-i "${IDENT[$role]}"); fi
  if [[ "${USEPASS[$role]:-0}" == 1 ]]; then
    SSHPASS="${PASS[$role]}" sshpass -e ssh "${o[@]}" -o PubkeyAuthentication=no \
      -o PreferredAuthentications=password "${TARGET[$role]}" "$@"
  else
    ssh "${o[@]}" -o BatchMode=yes "${TARGET[$role]}" "$@"
  fi
}

prepare_auth() {   # keys first, password (sshpass) as fallback
  local role=$1 pw
  if [[ -n "${PASS[$role]:-}" ]]; then
    USEPASS[$role]=1
  elif ssh_role "$role" true >/dev/null 2>&1; then
    USEPASS[$role]=0
  else
    [[ -t 0 ]] || die "cannot log in to the $role with SSH keys and there is no terminal to ask for a password (set ${role^^}_PASS)"
    read -rsp "SSH password for ${TARGET[$role]} ($role): " pw; echo
    PASS[$role]=$pw
    USEPASS[$role]=1
  fi
  if [[ "${USEPASS[$role]}" == 1 ]]; then
    command -v sshpass >/dev/null || die "password login needs 'sshpass' on this PC (or set up SSH keys for the $role)"
  fi
  ssh_role "$role" true >/dev/null 2>&1 || die "cannot log in to the $role (${TARGET[$role]}): check address, user and credentials"
}

# VAR='value' lines for the named variables (prepended to the remote script)
emit_vars() { local v; for v in "$@"; do printf "%s='%s'\n" "$v" "${!v}"; done; }

# Shared helper code, sent in front of every remote script (POSIX sh).
prelude() {
  cat <<'PRELUDE'
set -eu
log() { echo "  [$ROLE] $*" >&2; }
[ "$(id -u)" -eq 0 ] || { log "must run as root (log in as root@host)"; exit 1; }
PM=""; INIT=""

detect_pm() {
  if   command -v apt-get >/dev/null 2>&1; then PM=apt
  elif command -v apk     >/dev/null 2>&1; then PM=apk
  elif command -v pacman  >/dev/null 2>&1; then PM=pacman
  elif command -v dnf     >/dev/null 2>&1; then PM=dnf
  else log "no supported package manager found (apt, apk, pacman, dnf)"; exit 1; fi
  log "package manager: $PM"
}

detect_init() {
  if   [ -d /run/systemd/system ];            then INIT=systemd
  elif command -v rc-service >/dev/null 2>&1; then INIT=openrc
  else log "need systemd or OpenRC to start the tunnel at boot"; exit 1; fi
}

pkg_installed() {
  case "$PM" in
    apt)    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed' ;;
    apk)    apk info -e "$1" >/dev/null 2>&1 ;;
    pacman) pacman -Qi "$1" >/dev/null 2>&1 ;;
    dnf)    rpm -q "$1" >/dev/null 2>&1 ;;
  esac
}

pkg_for() {   # logical name -> package name for this distro
  case "$1" in
    wg)       echo wireguard-tools ;;
    ip)       if [ "$PM" = dnf ]; then echo iproute;      else echo iproute2; fi ;;
    iptables) if [ "$PM" = dnf ]; then echo iptables-nft; else echo iptables; fi ;;
  esac
}

pkg_install() {
  case "$PM" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq </dev/null >&2
      apt-get install -y -qq "$@" </dev/null >&2 ;;
    apk)
      if ! grep -qE '^[^#]*/community' /etc/apk/repositories; then
        main=$(grep -E '^[^#]*/main/?$' /etc/apk/repositories | head -n1 || true)
        if [ -n "$main" ]; then
          echo "$main" | sed 's#/main/*$#/community#' >> /etc/apk/repositories
          log "enabled the community repository"
        fi
      fi
      apk update >&2
      apk add --no-cache "$@" >&2 ;;
    pacman)
      if ! pacman -S --needed --noconfirm "$@" >&2; then
        log "pacman failed; if the package database is outdated, run 'pacman -Syu' on this machine first"
        exit 1
      fi ;;
    dnf)
      dnf install -y -q "$@" >&2 ;;
  esac
}

ensure_pkgs() {   # ensure_pkgs wg ip [iptables]
  need=""
  for l in "$@"; do
    p=$(pkg_for "$l")
    if ! pkg_installed "$p"; then need="$need $p"; fi
  done
  if [ -n "$need" ]; then
    log "installing missing packages:$need"
    pkg_install $need
  else
    log "required packages already installed ($*)"
  fi
  if ! command -v wg >/dev/null 2>&1 || ! command -v wg-quick >/dev/null 2>&1; then
    if [ "$PM" = apk ]; then pkg_install wireguard-tools-wg wireguard-tools-wg-quick; fi
  fi
  if ! command -v wg-quick >/dev/null 2>&1; then log "wg-quick not found after installation"; exit 1; fi
}

make_keys() {   # keeps an existing key, writes <if>.pub
  install -d -m 700 /etc/wireguard
  key="/etc/wireguard/$WG_IF.key"
  if [ ! -s "$key" ]; then
    ( umask 077; wg genkey > "$key" )
    log "generated a new private key"
  fi
  chmod 600 "$key"
  wg pubkey < "$key" > "/etc/wireguard/$WG_IF.pub"
}

svc_wg_restart() {   # enable at boot + (re)start wg-quick for $WG_IF
  if [ "$INIT" = systemd ]; then
    systemctl enable "wg-quick@$WG_IF" >&2
    systemctl restart "wg-quick@$WG_IF" >&2
  else
    cat > /etc/init.d/wg-gateway <<'EOF'
#!/sbin/openrc-run
description="WireGuard tunnel @WG_IF@ (managed by setup-wg-gateway.sh)"

depend() {
	need net
}

start() {
	ebegin "Bringing up @WG_IF@"
	wg-quick down @WG_IF@ >/dev/null 2>&1
	wg-quick up @WG_IF@ >/dev/null
	eend $?
}

stop() {
	ebegin "Taking down @WG_IF@"
	wg-quick down @WG_IF@ >/dev/null 2>&1
	eend $?
}
EOF
    sed -i "s/@WG_IF@/$WG_IF/g" /etc/init.d/wg-gateway
    chmod 755 /etc/init.d/wg-gateway
    rc-update add wg-gateway default >&2 || true
    rc-service wg-gateway restart >&2
  fi
}
PRELUDE
}

# run_remote <gateway|client> VAR... <<'EOF' ...script body... EOF
# Remote stderr = progress messages, remote stdout = result values only.
run_remote() {
  local role=$1; shift
  { printf "ROLE='%s'\n" "$role"; emit_vars "$@"; prelude; cat; } \
    | ssh_role "$role" 'f=$(mktemp) && cat >"$f" && sh "$f"; rc=$?; rm -f "$f"; exit $rc'
}

key_ok() { [[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]]; }

log "checking SSH access"
prepare_auth gateway
prepare_auth client

###############################################################################
log "1/5  GATEWAY: packages, firewall and conflict checks, key generation"
###############################################################################
GW_OUT=$(run_remote gateway WG_IF WG_PORT WG_PREFIX FWD_TCP FWD_UDP PUB_IF FIREWALL <<'GW_PREP'
detect_pm
detect_init

# --- firewall backend ---
FW="$FIREWALL"
if [ "$FW" = auto ]; then
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    FW=ufw
  elif [ "$INIT" = systemd ] && systemctl is-active --quiet firewalld 2>/dev/null; then
    log "firewalld is active; this script cannot configure it. Use ufw, or stop firewalld,"
    log "or configure masquerading/forwarding by hand (and re-run with --firewall iptables)."
    exit 1
  else
    FW=iptables
  fi
fi
if [ "$FW" = ufw ]; then
  if ! command -v ufw >/dev/null 2>&1; then log "--firewall ufw given but ufw is not installed"; exit 1; fi
  if ! ufw status | grep -q '^Status: active'; then
    log "ufw is installed but not active. Run 'ufw allow OpenSSH && ufw enable' first (I won't risk locking you out), then re-run."
    exit 1
  fi
fi
log "firewall backend: $FW"

# --- packages ---
if [ "$FW" = iptables ]; then ensure_pkgs wg ip iptables; else ensure_pkgs wg ip; fi

# --- public interface / address ---
if [ -z "$PUB_IF" ]; then
  PUB_IF=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
fi
[ -n "$PUB_IF" ] || { log "cannot detect the public interface (use --public-iface)"; exit 1; }
PUB_IP=$(ip -4 -o addr show dev "$PUB_IF" scope global | awk '{sub(/\/.*/,"",$4); print $4; exit}')
[ -n "$PUB_IP" ] || { log "no global IPv4 address on $PUB_IF"; exit 1; }
log "public interface: $PUB_IF ($PUB_IP)"

# --- conflicts ---
if ! ip link show "$WG_IF" >/dev/null 2>&1; then
  if ss -H -uln "sport = :$WG_PORT" | grep -q .; then
    log "UDP port $WG_PORT is already in use (use --port)"; exit 1
  fi
fi
if ip -4 -o addr show | grep -v " $WG_IF " | grep -q " $WG_PREFIX\."; then
  log "subnet $WG_PREFIX.0/24 is already used by another interface (use --tunnel-net)"; exit 1
fi
for p in $FWD_TCP; do
  if ss -H -ltn "sport = :$p" | grep -q .; then
    log "something on this machine already listens on TCP $p; the port forward would hijack it"; exit 1
  fi
done
for p in $FWD_UDP; do
  if ss -H -uln "sport = :$p" | grep -q .; then
    log "something on this machine already listens on UDP $p; the port forward would hijack it"; exit 1
  fi
done

make_keys

# result (stdout): <public key> <public iface> <detected public ip> <firewall backend>
echo "$(cat "/etc/wireguard/$WG_IF.pub") $PUB_IF $PUB_IP $FW"
GW_PREP
)
read -r GW_PUB PUB_IF DETECTED_IP FW <<<"$(tail -n1 <<<"$GW_OUT")"
key_ok "$GW_PUB" || die "did not get a valid public key from the gateway: '$GW_OUT'"

if [[ -z "$PUBLIC_IP" ]]; then
  PUBLIC_IP=$DETECTED_IP
  if [[ "$PUBLIC_IP" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|169\.254\.) ]]; then
    die "the gateway's interface $PUB_IF has the private address $PUBLIC_IP, so it is probably behind NAT. Re-run with --public-ip <its public IPv4>"
  fi
fi
log "gateway public IP: $PUBLIC_IP (interface $PUB_IF, firewall: $FW)"

###############################################################################
log "2/5  CLIENT: packages, WireGuard support check, key generation"
###############################################################################
CL_OUT=$(run_remote client WG_IF <<'CL_PREP'
detect_pm
detect_init
ensure_pkgs wg ip

# can this machine create a WireGuard interface?
if ip link add wgchk0 type wireguard 2>/dev/null; then
  ip link del wgchk0
else
  log "cannot create a WireGuard interface here (is the 'wireguard' kernel module available?)."
  log "In a Proxmox/LXC container: run 'modprobe wireguard' on the HOST (unprivileged is fine)."
  exit 1
fi

if ! ip -4 route show default | grep -q '^default'; then log "no default IPv4 route on the client"; exit 1; fi

make_keys

# result (stdout): <public key>
cat "/etc/wireguard/$WG_IF.pub"
CL_PREP
)
CL_PUB=$(tail -n1 <<<"$CL_OUT")
key_ok "$CL_PUB" || die "did not get a valid public key from the client: '$CL_OUT'"

###############################################################################
log "3/5  GATEWAY: WireGuard server, forwarding, NAT, firewall rules"
###############################################################################
run_remote gateway WG_IF WG_PORT WG_PREFIX FWD_TCP FWD_UDP PUB_IF CL_PUB FW <<'GW_CONF'
detect_pm
detect_init
GW_WG_IP="$WG_PREFIX.1"
CL_WG_IP="$WG_PREFIX.2"
CIDR="$WG_PREFIX.0/24"
conf="/etc/wireguard/$WG_IF.conf"

postup=""; postdown=""

if [ "$FW" = iptables ]; then
  # rules applied/removed by wg-quick together with the tunnel
  rules=$(mktemp)
  {
    echo "-t nat -A POSTROUTING -s $CIDR -o $PUB_IF -j MASQUERADE"
    for p in $FWD_TCP; do echo "-t nat -A PREROUTING -i $PUB_IF -p tcp --dport $p -j DNAT --to-destination $CL_WG_IP:$p"; done
    for p in $FWD_UDP; do echo "-t nat -A PREROUTING -i $PUB_IF -p udp --dport $p -j DNAT --to-destination $CL_WG_IP:$p"; done
    echo "-I FORWARD 1 -i $WG_IF -o $PUB_IF -j ACCEPT"
    echo "-I FORWARD 1 -i $PUB_IF -o $WG_IF -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
    for p in $FWD_TCP; do echo "-I FORWARD 1 -i $PUB_IF -o $WG_IF -d $CL_WG_IP -p tcp --dport $p -j ACCEPT"; done
    for p in $FWD_UDP; do echo "-I FORWARD 1 -i $PUB_IF -o $WG_IF -d $CL_WG_IP -p udp --dport $p -j ACCEPT"; done
  } > "$rules"
  postup=$(while read -r r; do echo "PostUp = iptables $r"; done < "$rules")
  postdown=$(sed '1!G;h;$!d' "$rules" \
    | sed -e 's/^-I FORWARD 1 /-D FORWARD /' -e 's/ -A / -D /' \
    | while read -r r; do echo "PostDown = iptables $r || true"; done)
fi

# --- wireguard config ---
( umask 077
cat > "$conf.new" <<EOF
[Interface]
Address = $GW_WG_IP/24
ListenPort = $WG_PORT
PrivateKey = $(cat "/etc/wireguard/$WG_IF.key")
$postup
$postdown

[Peer]
# client
PublicKey = $CL_PUB
AllowedIPs = $CL_WG_IP/32
EOF
)
mv "$conf.new" "$conf"
chmod 600 "$conf"

# --- IPv4 forwarding (persistent + now) ---
mkdir -p /etc/sysctl.d
echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-wg-gateway.conf
sysctl -q -w net.ipv4.ip_forward=1

# --- ufw: NAT block in before.rules + route rules ---
if [ "$FW" = ufw ]; then
  blk=$(mktemp)
  {
    echo "# BEGIN wg-gateway (managed by setup-wg-gateway.sh)"
    echo "*nat"
    echo ":PREROUTING ACCEPT [0:0]"
    echo ":POSTROUTING ACCEPT [0:0]"
    for p in $FWD_TCP; do echo "-A PREROUTING -i $PUB_IF -p tcp --dport $p -j DNAT --to-destination $CL_WG_IP:$p"; done
    for p in $FWD_UDP; do echo "-A PREROUTING -i $PUB_IF -p udp --dport $p -j DNAT --to-destination $CL_WG_IP:$p"; done
    echo "-A POSTROUTING -s $CIDR -o $PUB_IF -j MASQUERADE"
    echo "COMMIT"
    echo "# END wg-gateway"
  } > "$blk"
  if ! iptables-restore --test < "$blk"; then
    log "the generated NAT rules did not validate, aborting before touching ufw"; exit 1
  fi

  rules=/etc/ufw/before.rules
  if [ ! -f "$rules.bak-wg-gateway" ]; then cp -a "$rules" "$rules.bak-wg-gateway"; fi
  prev=$(mktemp); cp -a "$rules" "$prev"
  tmp=$(mktemp)
  sed '/^# BEGIN wg-gateway/,/^# END wg-gateway/d' "$rules" > "$tmp"
  if grep -q '^\*nat' "$tmp"; then
    log "before.rules already contains a *nat section; merge the NAT rules by hand"; exit 1
  fi
  awk -v blk="$blk" '/^\*filter/ && !done { while ((getline l < blk) > 0) print l; done=1 } { print }' "$tmp" > "$tmp.2"
  if ! grep -q '^# BEGIN wg-gateway' "$tmp.2"; then
    log "could not find the *filter section in before.rules"; exit 1
  fi
  cat "$tmp.2" > "$rules"

  ufw allow "$WG_PORT/udp" comment "wireguard $WG_IF" >&2
  ufw route allow in on "$WG_IF" out on "$PUB_IF" comment "wg-gateway: client to internet" >&2
  for p in $FWD_TCP; do
    ufw route allow in on "$PUB_IF" out on "$WG_IF" to "$CL_WG_IP" port "$p" proto tcp comment "wg-gateway: inbound tcp $p" >&2
  done
  for p in $FWD_UDP; do
    ufw route allow in on "$PUB_IF" out on "$WG_IF" to "$CL_WG_IP" port "$p" proto udp comment "wg-gateway: inbound udp $p" >&2
  done
  if ! ufw reload >&2; then
    log "ufw reload FAILED, restoring the previous before.rules"
    cat "$prev" > "$rules"
    ufw reload >&2 || true
    exit 1
  fi
else
  # plain iptables mode: the WireGuard UDP port must be reachable
  # (the rules above are applied by wg-quick; nothing else to open on a default-ACCEPT firewall)
  log "iptables mode: if another firewall blocks INPUT, open UDP $WG_PORT yourself"
fi

# --- start the tunnel ---
svc_wg_restart
log "tunnel interface is up:"
wg show "$WG_IF" >&2
GW_CONF

###############################################################################
log "4/5  CLIENT: WireGuard client, default route via the gateway, start at boot"
###############################################################################
CL_RESULT=$(run_remote client WG_IF WG_PORT WG_PREFIX GW_PUB PUBLIC_IP <<'CL_CONF'
detect_pm
detect_init
CL_WG_IP="$WG_PREFIX.2"
GW_WG_IP="$WG_PREFIX.1"
conf="/etc/wireguard/$WG_IF.conf"

# helper that adds/removes the routes (keeps quoting out of the .conf)
mkdir -p /usr/local/sbin
cat > /usr/local/sbin/wg-gateway-routes <<'EOF'
#!/bin/sh
# usage: wg-gateway-routes up|down <wg-iface> <gateway-public-ip>
set -e
action=$1; ifc=$2; ep=$3
case "$action" in
  up)
    line=$(ip -4 route show default | grep -v " dev $ifc" | head -n1)
    gw=$(echo "$line"  | sed -n 's/.* via \([^ ]*\).*/\1/p')
    dev=$(echo "$line" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    [ -n "$dev" ] || { echo "no default route found" >&2; exit 1; }
    # keep the tunnel's own packets (to the gateway's public IP) on the real uplink
    if [ -n "$gw" ]; then ip route replace "$ep/32" via "$gw" dev "$dev"
    else                  ip route replace "$ep/32" dev "$dev"; fi
    # everything else goes into the tunnel: two /1 routes override the default route
    # without deleting it, and the connected LAN route stays more specific
    ip route replace 0.0.0.0/1   dev "$ifc"
    ip route replace 128.0.0.0/1 dev "$ifc"
    ;;
  down)
    ip route del "$ep/32" 2>/dev/null || true
    ;;
esac
EOF
chmod 755 /usr/local/sbin/wg-gateway-routes

( umask 077
cat > "$conf.new" <<EOF
[Interface]
Address = $CL_WG_IP/24
PrivateKey = $(cat "/etc/wireguard/$WG_IF.key")
MTU = 1420
Table = off
PostUp = /usr/local/sbin/wg-gateway-routes up %i $PUBLIC_IP
PostDown = /usr/local/sbin/wg-gateway-routes down %i $PUBLIC_IP

[Peer]
# gateway
PublicKey = $GW_PUB
Endpoint = $PUBLIC_IP:$WG_PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
)
mv "$conf.new" "$conf"
chmod 600 "$conf"

if ! svc_wg_restart; then
  log "service failed to start (try: wg-quick up $WG_IF)"; exit 1
fi

# --- verify ---
ping -c1 -W2 "$GW_WG_IP" >/dev/null 2>&1 || true
n=0; hs=0
while [ "$n" -lt 20 ]; do
  hs=$(wg show "$WG_IF" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
  if [ "${hs:-0}" != "0" ]; then break; fi
  n=$((n+1)); sleep 1
done
if [ "${hs:-0}" = "0" ]; then
  log "no handshake with the gateway within 20s"
  echo "no"
  exit 0
fi
log "handshake OK; route for 1.1.1.1: $(ip -4 route get 1.1.1.1 | head -n1)"

fetch() {
  if command -v curl >/dev/null 2>&1;   then curl -fsS -m 10 "$1" 2>/dev/null
  elif command -v wget >/dev/null 2>&1; then wget -qO- -T 10 "$1" 2>/dev/null
  else return 1; fi
}
egress=$(fetch https://api.ipify.org || true)
if [ -z "$egress" ]; then egress=$(fetch http://api.ipify.org || true); fi
echo "yes $egress"
CL_CONF
)
read -r HS EGRESS <<<"$(tail -n1 <<<"$CL_RESULT")"

###############################################################################
log "5/5  Result"
###############################################################################
if [[ "${HS:-no}" != "yes" ]]; then
  cat >&2 <<EOF

The tunnel was configured but no handshake happened. Check:
  - provider firewall / security group: UDP $WG_PORT must be open to $PUBLIC_IP
  - gateway: wg show $WG_IF ; firewall status (ufw status verbose / iptables -S)
  - client:  wg show $WG_IF
EOF
  exit 1
fi

if [[ "${EGRESS:-}" == "$PUBLIC_IP" ]]; then
  printf '\033[1;32mOK\033[0m  the client now reaches the internet as %s\n' "$PUBLIC_IP" >&2
elif [[ -z "${EGRESS:-}" ]]; then
  printf '\033[1;33mWARN\033[0m tunnel is up, but the client has neither curl nor wget (or no internet) to confirm its public IP\n' >&2
else
  printf '\033[1;33mWARN\033[0m tunnel is up but the client reports public IP "%s" (expected %s)\n' "$EGRESS" "$PUBLIC_IP" >&2
fi

cat >&2 <<EOF

Next steps
  * DNS: point the A records of the client's domains to $PUBLIC_IP
    (AAAA records keep going wherever they go now; only IPv4 is tunneled).
  * If your provider has a panel-side firewall/security group, open UDP $WG_PORT
    and the forwarded ports (TCP: ${FWD_TCP:-none}  UDP: ${FWD_UDP:-none}).
  * Once something listens on the forwarded ports on the client, test from outside:
        curl -I http://$PUBLIC_IP
    The client sees the real client IPs (the gateway only does DNAT inbound).
  * Forward more ports later by re-running with e.g.  --tcp "80 443 8448"

Undo
  client: systemctl disable --now wg-quick@$WG_IF        (systemd)
          rc-service wg-gateway stop && rc-update del wg-gateway   (OpenRC)
  gateway: same command as above for its init system, then
      ufw mode:      remove the "wg-gateway" block from /etc/ufw/before.rules
                     (backup: before.rules.bak-wg-gateway), 'ufw status numbered' ->
                     delete the rules commented "wg-gateway" and the $WG_PORT/udp one, 'ufw reload'
      iptables mode: nothing more, the rules were removed with the tunnel
EOF
