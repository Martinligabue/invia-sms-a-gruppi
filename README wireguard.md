# wg-gateway

Give a machine behind NAT a public IPv4 address by tunnelling it through a cheap VPS with WireGuard, using one script that you run from your own PC.

```
                      Internet
                         │
                ┌────────┴─────────┐
                │ GATEWAY (VPS)    │   public static IPv4
                │ wg1  10.99.0.1   │   NAT + port forwarding
                └────────┬─────────┘
                         │  WireGuard (UDP)
                ┌────────┴─────────┐
                │ CLIENT (at home) │   behind NAT, no open ports
                │ wg1  10.99.0.2   │   (server, VM, LXC container...)
                └──────────────────┘
```

- **Outbound:** all IPv4 traffic of the client leaves through the gateway, so it shows the gateway's public IP. The client's local LAN and its IPv6 are not touched.
- **Inbound:** chosen public ports on the gateway (default TCP 80/443 and UDP 443) are forwarded through the tunnel to the client. The client sees the real source IPs. No port forwarding on your home router, and it works behind CGNAT.

Typical use: a reverse proxy (Caddy, nginx, Traefik) in a home lab that should be reachable from the internet with a stable IP, without exposing your home address.

## Quick start

On your PC you need `bash` ≥ 4 and `ssh` (plus `sshpass` only if you log in with passwords).

```bash
git clone https://github.com/<you>/wg-gateway.git
cd wg-gateway
./setup-wg-gateway.sh --gateway root@203.0.113.10 --client root@192.168.1.50
```

The script shows what it is going to do and asks for confirmation (`-y` skips it). When it finishes it checks the handshake and compares the public IP seen by the client with the gateway's.

Then point the **A records** of your domains at the gateway's public IP.

## How it works

The script runs on your PC and configures both machines over SSH:

1. **Gateway:** detects the package manager, installs only missing packages, checks for conflicts (UDP port, tunnel subnet, something already listening on the forwarded ports), and generates a key pair.
2. **Client:** same checks, plus whether the kernel can create a WireGuard interface.
3. The public keys are exchanged automatically. **Private keys never leave the machine that generated them.**
4. **Gateway:** writes the WireGuard config, enables IPv4 forwarding, sets up NAT and port forwarding, starts the tunnel at boot.
5. **Client:** writes the config and starts the tunnel at boot. Two `/1` routes send everything into the tunnel, while a host route keeps the tunnel's own packets on the real uplink and the connected LAN route stays more specific.

It is idempotent: re-running it reuses the existing keys, rewrites the configs and restarts only its own tunnel. Use that to change ports, for example `--tcp "80 443 8448"`.

## Options

| Option | Default | Description |
|---|---|---|
| `-g, --gateway HOST` | required | SSH destination of the public machine (alias, host, IP or `user@host`) |
| `-c, --client HOST` | required | SSH destination of the machine behind NAT |
| `--gateway-port N`, `--client-port N` | ssh config / 22 | SSH ports |
| `--gateway-key FILE`, `--client-key FILE` | ssh default | SSH identity files |
| `--wg-if NAME` | `wg1` | WireGuard interface name on both sides |
| `--port N` | `51821` | WireGuard UDP port on the gateway |
| `--tunnel-net A.B.C` | `10.99.0` | Tunnel /24; gateway is `.1`, client is `.2` |
| `--tcp "P1 P2 ..."` | `"80 443"` | Public TCP ports forwarded to the client |
| `--udp "P1 P2 ..."` | `"443"` | Public UDP ports forwarded to the client (`""` for none) |
| `--public-iface IF` | auto | Gateway's public interface |
| `--public-ip IP` | auto | Public IPv4 the client connects to; needed when the gateway is behind 1:1 NAT |
| `--firewall MODE` | `auto` | `ufw`, `iptables`, or `auto` (see below) |
| `-y, --yes` | | Do not ask for confirmation |
| `-h, --help` | | Full help |

Authentication: SSH keys/agent are tried first, then a password prompt. To skip the prompt, set `GATEWAY_PASS` / `CLIENT_PASS` in the environment. Passwords are deliberately not accepted as command-line arguments.

## Supported systems

| | |
|---|---|
| Package managers | `apt`, `apk`, `pacman`, `dnf` (auto-detected on each machine) |
| Init systems | systemd, OpenRC |
| Gateway firewall | `ufw`, or plain iptables rules applied by `wg-quick` |
| Not supported | firewalld on the gateway (detected and refused with an explanation) |

`--firewall auto` uses ufw if it is active, otherwise the iptables mode. The script never enables a firewall for you, to avoid locking you out of SSH.

Both machines need root access and WireGuard in the kernel (Linux ≥ 5.6, or the module). In an LXC container (for example on Proxmox) the module has to be loaded on the **host** (`modprobe wireguard`); an unprivileged container works.

> Developed and tested with a Debian 13 gateway (ufw) and an Alpine LXC client on Proxmox. The other distro and firewall paths are implemented but less tested; issues and pull requests are welcome.

## What it changes

Gateway:
- `/etc/wireguard/<if>.{conf,key,pub}`
- `/etc/sysctl.d/99-wg-gateway.conf` (`net.ipv4.ip_forward=1`)
- ufw mode: a marked `wg-gateway` NAT block in `/etc/ufw/before.rules` (backup: `before.rules.bak-wg-gateway`), a `ufw allow` for the WireGuard port and `ufw route` rules, all commented `wg-gateway`
- iptables mode: `PostUp`/`PostDown` lines in the WireGuard config
- systemd unit `wg-quick@<if>`, or the OpenRC service `wg-gateway`

Client:
- `/etc/wireguard/<if>.{conf,key,pub}`
- `/usr/local/sbin/wg-gateway-routes` (adds/removes the routes)
- systemd unit `wg-quick@<if>`, or the OpenRC service `wg-gateway`

An existing `wg0` or any other interface is left alone, which is why the defaults are `wg1` and `10.99.0.0/24`.

## Limitations

- IPv4 only. IPv6 is not tunnelled: keep your AAAA records as they are and point only the A records at the gateway.
- One client per run, and the whole client is routed through the tunnel (no split tunnelling yet).
- If your provider has its own firewall or security group, open the WireGuard UDP port and the forwarded ports there too.
- Nothing on the gateway may already listen on a forwarded port; the script aborts if it does.
- `ufw reload` can flush NAT rules that were added by hand outside ufw.

## Troubleshooting

| Symptom | Check |
|---|---|
| No handshake | UDP port open at the provider and in the firewall (`ufw status verbose` / `iptables -S`), `wg show <if>` on both sides |
| "cannot create a WireGuard interface" | Load the `wireguard` module on the host of the VM/container |
| Tunnel up, but the client still shows its own IP | `ip route get 1.1.1.1` on the client should say `dev wg1` |
| Inbound ports don't answer | Something must listen on the client; test with `curl -I http://<gateway-ip>` |
| "private address on the public interface" | The gateway is behind 1:1 NAT: pass `--public-ip` |

## Undo

systemd: `systemctl disable --now wg-quick@wg1`  
OpenRC: `rc-service wg-gateway stop && rc-update del wg-gateway`

Run it on both machines. On the gateway in **ufw mode**, also remove the `wg-gateway` block from `/etc/ufw/before.rules`, delete the rules commented `wg-gateway` (`ufw status numbered`) and the WireGuard port rule, then `ufw reload`. In **iptables mode** the rules disappear together with the tunnel.

## License

Choose one (MIT is a common choice for scripts like this) and add a `LICENSE` file.
