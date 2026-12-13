# Networking

Each hako VM has at most one network card. `--net MODE` decides what it is
connected to. This page explains the modes, how to use each one, and what each
one exposes. For the flags alone, read [cli.md](cli.md). For how the modes are
built, read [architecture.md](architecture.md#networks).

## Modes

| Mode | The guest reaches | Who runs it |
|---|---|---|
| `none` | nothing: no network card | |
| `nat` (= `nat:default`) | the internet, Mac services listening on all interfaces, other VMs on `nat:default` | a background holder process, started on first use |
| `nat:NAME` | the same, on a network of its own | a holder you create with `hako network create` |
| `host-only` | the Mac only | vmnet, inside the VM's process |
| `internal:NAME` | other VMs on the same internal network, nothing else | a switch in a holder you create |
| `egress:PROFILE` | only the host names listed in a profile, over TCP | a gateway inside the VM's process |
| `bridged:IFACE` | the Mac's LAN, as a device of its own | a relay inside the VM's process |

Defaults:

- **CLI** (`hako run`, `hako up`, `hako bench`): `nat:default`. The guest is online.
- **MCP** (`hako mcp`): `none`. A tool call gets a network only if it asks and the
  server allows it (see [MCP](#mcp)).
- **Claude Code hook**: `none`. `HAKO_NETWORK=1` gives `nat:default`.

`hako ps` and `hako ls` show each sandbox's mode in the NET column.

None of the modes needs root or a guest change. Every control on this page runs
on the Mac, outside the guest's reach.

## Choosing a mode

| You want | Use |
|---|---|
| Untrusted code, no network needed | `none` |
| Install packages, then run offline | `nat` once with `--commit`, then `--from` the commit with `none` ([dependencies.md](dependencies.md)) |
| A network for some VMs that your other VMs cannot reach | `nat:NAME` |
| Talk to a service on your Mac, but no internet | `host-only` |
| Several VMs that talk to each other and nothing else (a database and an app) | `internal:NAME` |
| Internet, but only to a few sites (a package index, an API) | `egress:PROFILE` |
| The VM as a device on your LAN (it needs to be reached from other machines) | `bridged:IFACE` |

## none

```bash
hako run --net none -- ip link        # lo only
```

No network device is attached. Nothing inside the guest can change that.

## nat and nat:NAME

```bash
hako run -- wget -qO- https://example.com          # nat:default
hako network create agents                         # a NAT network of its own
hako up a1 --net nat:agents
hako up a2 --net nat:agents                        # a1 and a2 reach each other
```

- Each NAT network is a vmnet shared-mode network on its own /24, picked from
  192.168.100.0 to 192.168.127.0 and skipping subnets your Mac already uses.
  Pass `--subnet` to `hako network create` to choose one.
- The network is held by a background `hako _net-hold` process. `nat:default`
  starts on the first run that needs it; other names exist only after
  `hako network create`.
- The holder hands out addresses: no two live VMs on one network get the same
  one. A VM's address goes back to the pool when it stops, or when its process
  dies.
- VMs on the same NAT network reach each other on every port. VMs on
  different NAT networks cannot.
- A VM cannot pose as the gateway or another VM. Its frames go through a relay
  in its hako process that lets out only IPv4 and ARP from its own MAC and
  address, as for `bridged`. No IPv6.
- The guest reaches everything the Mac routes to: the internet, the LAN, and a
  VPN or tailnet the Mac is on. Use `egress` or `internal` when that is too much.
- The guest reaches any service on the Mac that listens on all interfaces
  (`0.0.0.0`), at the gateway address (the `.1` of the subnet). Services bound
  to `127.0.0.1` stay out of reach.
- If a holder process dies, the VMs on its network lose their network.
  `hako gc` removes the leftovers, and the next run starts a new holder on
  another subnet.

## host-only

```bash
hako run --net host-only -- sh -c 'ip route; ping -c1 $(ip route | awk "/default/{print \$3}")'
```

Each host-only VM gets a vmnet host-mode network of its own. It reaches the Mac
(the gateway), not the internet and not other host-only VMs. The same rule about
Mac services applies as for `nat`.

## internal:NAME

```bash
hako network create lab --mode internal
hako up db  --net internal:lab
hako up app --net internal:lab
hako exec app -- ping -c1 192.168.101.2            # db's address; see `ip addr` in db
```

- An internal network is a switch in a holder process. It has no gateway: no
  route to the Mac or the internet.
- Each VM gets an address and a MAC from the switch. The switch forwards a frame
  only if it comes from that VM's own MAC and address and goes to another VM's.
  It answers ARP itself and drops everything else: broadcast, IPv6, unknown
  destinations. A guest with root that changes its address or MAC gets nowhere.
- Every VM on the network reaches every other one on any port. Give VMs that
  must not see each other separate networks.
- Throughput between two VMs: 430–740 MB/s, against 1.1–1.3 GB/s on NAT
  ([performance.md](performance.md#network-modes)).

## egress:PROFILE

A profile is a JSON file in `~/.hako/egress/`:

```bash
mkdir -p ~/.hako/egress
cat > ~/.hako/egress/pypi.json <<'EOF'
{"hosts": ["pypi.org", "*.pythonhosted.org"], "tlsOnly": true}
EOF
hako run --net egress:pypi --image python:3.12-alpine -- pip install requests
```

| Key | Meaning |
|---|---|
| `hosts` | Names the guest may reach. `*.example.com` matches every name below `example.com`, not `example.com` itself. |
| `tlsOnly` | Optional, default `false`. `true` refuses connections that do not start with TLS. |
| `allowPrivate` | Optional, default `false`. `true` lets a listed name reach private, VPN and CGNAT addresses (10/8, 172.16/12, 192.168/16, 100.64/10). |

How a connection is decided:

1. The guest's DNS server is hako (the gateway, `192.0.2.1`). A name in the
   profile is resolved with the Mac's resolver; any other name gets NXDOMAIN.
2. Addresses in the answer are dropped if they are loopback, one of the Mac's
   own addresses, a live vmnet subnet, link-local or multicast, or a private,
   VPN or CGNAT address without `allowPrivate`. A listed name that resolves to
   `127.0.0.1` or `192.168.1.1` therefore gets nothing.
3. A TCP connection is allowed only to an address DNS returned for a listed
   name. A connection straight to an IP address is refused.
4. If the connection starts with a TLS ClientHello, its server name must be one
   of the names that address was returned for. A ClientHello without a server
   name is refused.
5. UDP other than DNS to the gateway, ICMP and IPv6 are dropped.

Each egress VM has its own gateway in its hako process. Egress VMs cannot reach
each other. The profile is read when the VM boots: edit it, then start a new VM.

Refusals go to `~/.hako/egress.log`, one JSON line each, at most 1,000 per
sandbox:

```json
{"port":443,"profile":"pypi","reason":"address not returned by DNS for an allowed name","refused":"tcp","sandbox":"a1","target":"1.1.1.1","time":"2026-12-12T22:11:39Z"}
```

What egress does not stop:

- **Other sites on a shared address.** A CDN address of a listed name serves
  other sites too. Plain HTTP can ask for any of them with the `Host` header;
  set `"tlsOnly": true` to close that. With TLS, the gateway checks the server
  name, not the encrypted `Host` header, so domain fronting works where the CDN
  allows it. Encrypted ClientHello hides the server name.
- **Ports.** Any port of an allowed address is reached: with `github.com`
  listed, `git push` over SSH works too.
- **Old answers.** An address stays allowed for the VM's life once DNS returned
  it (up to 4,096 addresses, 16 names each; DNS TTLs are not followed).

Refusals go to `~/.hako/egress.log` until it passes 10 MB; it then moves to
`egress.log.1`.

## bridged:IFACE

> **Warning.** A bridged guest is a device on your LAN. It reaches every other
> device there (printers, NAS, routers' admin pages, other computers) and the
> Mac's own services, and they reach it. Use it for work that needs a LAN
> presence. Never use it for untrusted code. MCP clients never get it.

```bash
hako run --net bridged:en0 -- ip addr show eth0                       # DHCP
hako up web --net bridged:en0 --ip 192.168.1.50/24 --gateway 192.168.1.1
```

- `IFACE` is an interface vmnet can bridge to, usually `en0` or `en1`.
  `networksetup -listallhardwareports` says which is Ethernet and which is
  Wi-Fi. An interface vmnet cannot bridge is refused with the list it can.
- vmnet gives the interface a MAC. hako runs DHCP with that MAC before boot,
  and gives the guest the lease as a fixed address. The guest needs no DHCP
  client. hako renews the lease while the VM runs and releases it at stop.
  DHCP takes about 0.8 s before boot.
- `--ip CIDR --gateway ADDR` skips DHCP. The gateway is also the DNS server.
- vmnet gives a new MAC on every start, so a VM may get a different address on
  each run. Use `--ip` for a fixed one.
- Only IPv4 and ARP leave, and only from the vmnet MAC and the leased address.
  IPv6 and DHCP from the guest are dropped, so a guest cannot pose as another
  device, advertise itself as a router, or answer DHCP for others.
- If the DHCP server refuses a renewal, or the lease runs out, the guest's IPv4
  stops leaving: the address may belong to another device by then.

No root helper is needed: vmnet allows bridged mode for a process with the
virtualization entitlement, which hako has.

## Managing networks

```bash
hako network create NAME [--mode nat|internal] [--subnet CIDR]
hako network ls [--json]          # NAME, MODE, SUBNET, MEMBERS
hako network rm NAME              # refused while a VM is on it
hako gc                           # also removes networks whose holder died
```

Only `nat` and `internal` networks are created this way. `host-only`,
`egress` and `bridged` are set up for each VM when it starts.

## MCP

`hako mcp` gives tool calls no network unless you allow it:

```bash
hako mcp --allow-net nat:agents          # tool calls may use nat, which means nat:agents
hako mcp --allow-net egress:pypi         # only the pypi profile
hako mcp --allow-net internal:lab,egress # internal:lab, or any egress profile
```

| `--allow-net` item | Allows |
|---|---|
| `nat` | `nat:default` |
| `nat:NAME` | that NAT network. A call asking for plain `nat` gets the first one listed |
| `internal` / `internal:NAME` | any internal network / that one |
| `egress` / `egress:PROFILE` | any profile / that one |

`host-only` and `bridged` are refused whatever the flags. A tool asks with the
`net` argument, for example `"net": "egress:pypi"`. More in
[agents.md](agents.md).

## Troubleshooting

| Symptom | Cause |
|---|---|
| `no network named X` | `nat:X` and `internal:X` need `hako network create X` first; only `nat:default` starts by itself |
| `network X is an internal network, not nat` | The name exists with the other mode |
| `network X has N member(s)` on `rm` | Stop the VMs on it first; `hako ps` lists them with their network |
| A NAT VM lost its network | Its holder died. `hako gc`, then start the VM again |
| Egress: `bad address` or NXDOMAIN | The name is not in the profile, or it resolves only to refused addresses. Check `~/.hako/egress.log` |
| Egress: a connection is reset | Look for the reason in `~/.hako/egress.log`: wrong TLS server name, plain HTTP with `tlsOnly`, an address not from DNS |
| Egress: a profile edit has no effect | Profiles are read at boot; start a new VM |
| Bridged: `no DHCP server answered` | The interface has no DHCP server (or is down). Pass `--ip` and `--gateway` |
| Bridged: `cannot bridge to X` | vmnet cannot bridge that interface; the message lists the ones it can |

`HAKO_TRACE=1` prints the phase timings of a run, including the network setup.
