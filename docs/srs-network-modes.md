# SRS: network modes (`--net`)

Status: phases 1 to 3 (3.1 to 3.4) and MCP/hook (3.2) implemented; phase 4 (`bridged`) open. Scope: guest networking for `hako run`, `hako up` and
`hako mcp`, in four phases. Design background: the "HakoVM network modes
design" note (decisions of 12 December 2026).

## 1. Purpose

Today the guest has two network states: no NIC (the default) and `--network`,
one vmnet NAT interface per process. This change replaces the boolean with
named network modes, makes NAT the CLI default, and adds `host-only`,
`internal`, `egress` and `bridged`.

| Mode | Guest can reach | Phase |
|---|---|---|
| `none` | nothing | 1 |
| `nat` (CLI default) | internet, Mac services on all interfaces, VMs on the same NAT network | 1 |
| `host-only` | the Mac only | 1 |
| `internal` | VMs on the same internal network only | 2 |
| `egress` | allowlisted hostnames only | 3 |
| `bridged` | the physical LAN | 4 |

## 2. Current behaviour

- `--network` (CLI) and `network: true` (MCP, only with `--allow-network`)
  make `Env.manager` build `VmnetNetwork()`: vmnet shared mode, DHCP off.
- Each `hako run` process and each `hako up` holder builds its own
  `VmnetNetwork`. Its address allocator starts at `subnet.lower + 2`.
- vminitd sets each `eth<n>`'s static address, the default route on `eth0`,
  and `/etc/resolv.conf` (the gateway). It has no DHCP client.
- `Holders.Meta.network` is a `Bool`; `hako ps` prints `network` or `offline`.

## 3. Requirements

### 3.1 Functional: phase 1 (modes, named NAT, host-only)

- **FR-1.** `hako run` and `hako up` take `--net MODE`, where MODE is `none`,
  `nat`, `nat:NAME`, `host-only`, `internal:NAME`, `egress:PROFILE` or
  `bridged:IFACE`. A mode not yet built is rejected with exit 125 and a message
  naming the mode.
- **FR-2.** Without `--net`, the CLI uses `nat:default`. `nat` alone means
  `nat:default`.
- **FR-3.** `--network` stays accepted and means `--net nat:default`. Passing
  both `--network` and `--net` is an error.
- **FR-4.** `hako network create NAME --mode nat [--subnet CIDR]` creates a
  named NAT network. `hako network ls` lists networks with mode, subnet and
  member count. `hako network rm NAME` removes a network with no members and
  refuses otherwise.
- **FR-5.** The first run that needs `nat:default` creates it if it does not
  exist. Two runs that start at once create it once.
- **FR-6.** `--net nat:NAME` for a NAT network that does not exist, other than
  `default`, is an error. hako does not create named networks implicitly.
- **FR-7.** VMs on the same NAT network can reach each other. VMs on different
  NAT networks cannot.
- **FR-8.** No two live VMs on one NAT network get the same IPv4 address.
  Addresses are allocated by the network's holder, not by each VM process.
- **FR-9.** `--net host-only` gives the VM its own vmnet host-mode network,
  created by the VM's process. Host-only VMs cannot reach each other or the
  internet. Their addresses may differ or repeat.
- **FR-10.** `hako ps`, `hako ls` and `hako ps --json` show the mode
  (`none`, `nat:default`, `host-only`, ...) in place of `network`/`offline`.
- **FR-11.** `hako gc` removes holders and files of networks whose holder
  process has died.

### 3.2 Functional: MCP and the Claude Code hook

- **FR-12.** The NAT default applies to the CLI only. An MCP tool call with no
  `net` argument gets `none`. The Claude Code hook gets `none`.
- **FR-13.** `hako mcp --allow-net MODES` (comma-separated, from `nat`,
  `internal`, `egress`) replaces `--allow-network`. `--allow-network` stays as
  an alias for `--allow-net nat`. `nat:NAME` in the list allows that NAT
  network only; a call asking for plain `nat` gets the first NAT network
  listed. This lets the operator keep model-driven VMs off `nat:default`.
- **FR-14.** MCP tools accept `net` as a string. `network: true` maps to
  `nat:default`. A mode not in `--allow-net` is refused.
- **FR-15.** `host-only` and `bridged` are never accepted from MCP clients,
  whatever the flags.

### 3.3 Functional: phase 2 (`internal`)

- **FR-16.** `hako network create NAME --mode internal [--subnet CIDR]` starts
  a userspace switch for that network.
- **FR-17.** A VM on `internal:NAME` gets a virtio-net NIC backed by
  `VZFileHandleNetworkDeviceAttachment`, connected to the switch. It has no
  default gateway.
- **FR-18.** The switch forwards a frame only if its source MAC and IPv4
  address are the ones it assigned to that port. It answers ARP itself and
  drops frames to unknown destinations.
- **FR-19.** The switch has no route to the Mac or the internet.

### 3.4 Functional: phase 3 (`egress`)

- **FR-20.** `--net egress:PROFILE` connects the VM to a switch with a
  userspace TCP/IP stack and DNS on its gateway port.
- **FR-21.** DNS answers only names allowed by the profile. A TCP connection is
  allowed only to an address that DNS returned for an allowed name, and for TLS
  only when the SNI matches that name.
- **FR-22.** No connection reaches `127.0.0.0/8`, the Mac's own interface
  addresses, or any vmnet subnet.
- **FR-23.** Every refused connection or DNS query is logged with sandbox,
  time, name or address, and port.

As built (phases 2 and 3):

- The `internal` switch runs in the network's `_net-hold` holder. The VM's end
  of the frame socket pair travels with the `join` reply over `SCM_RIGHTS`.
- The `egress` gateway runs in each VM's own process, not in a shared switch:
  egress VMs do not reach each other, so nothing needs to be shared. The guest
  is `192.0.2.2/24`, the gateway and DNS server `192.0.2.1` (TEST-NET-1; not
  `198.18.0.0/15`, which "fake IP" proxy tools hand out from the Mac's resolver).
- Refusals go to `~/.hako/egress.log`, one JSON line each, at most 1,000 lines
  per sandbox.
- `--allow-net` also takes `internal:NAME` and `egress:PROFILE`, to confine MCP
  clients the way `nat:NAME` does. Plain `internal` or `egress` allows any name.

### 3.5 Functional: phase 4 (`bridged`)

- **FR-24.** Bridged networking needs an optional root helper, installed by
  `hako setup --bridged-helper` and never by the default install or
  `install.sh`.
- **FR-25.** The helper opens `vmnet_start_interface(VMNET_BRIDGED_MODE)` on
  the named host interface and relays frames over a Unix socket. It accepts
  connections only from the UID that installed it.
- **FR-26.** `--net bridged:IFACE` without the helper fails with exit 125 and a
  message naming the install command.
- **FR-27.** A bridged guest gets its address by a DHCP client run as an exec
  after boot, or from `--ip CIDR --gateway ADDR`. The docs name both.
- **FR-28.** `bridged` is documented as an expert option, with the security
  warning in NFR-6.

### 3.6 Data

- **DR-1.** `Holders.Meta` gains `net: String?`. The old `network: Bool` is
  still read so that meta files from an older holder decode; `network: true`
  reads as `nat:default`.
- **DR-2.** Each network has `~/.hako/run/net/NAME.json` (mode, subnet,
  holder pid, created) and a socket `~/.hako/run/net/NAME.sock`. Written
  through tmp + rename. The files are in a subdirectory, not at
  `run/net-NAME.*`, because a sandbox named `net-NAME` owns those names.
- **DR-3.** Network names follow the commit-name rule: one path segment of
  `[A-Za-z0-9._-]`.
- **DR-4.** Egress profiles are files under `~/.hako/egress/PROFILE.json`
  (allowed hostnames, optional wildcard suffixes):
  `{"hosts": ["pypi.org", "*.pythonhosted.org"]}`. `*.x.org` matches names
  below `x.org`, not `x.org` itself.

### 3.7 Non-functional

- **NFR-1.** No mode needs a guest kernel change. vminitd is not changed.
- **NFR-2.** Phases 1 to 3 need no root and no entitlement beyond
  `com.apple.security.virtualization`.
- **NFR-3.** Parsing (`NetMode`), the switch frame filter and egress allowlist
  matching live in HakoCore as pure functions with unit tests.
- **NFR-4.** Every control is host-side. Nothing relies on firewall rules or
  agents inside the guest.
- **NFR-5.** `hako run --net none` boots no slower than today's default.
- **NFR-6.** `README.md`, `docs/architecture.md` and `docs/security.md` say
  that the CLI default is online, what each mode exposes, and that `nat` and
  `host-only` reach Mac services listening on all interfaces.

## 4. Out of scope

- Per-VM port forwarding from the Mac into a guest.
- IPv6 policy beyond what vmnet gives by default.
- `VZBridgedNetworkDeviceAttachment` and the `com.apple.vm.networking`
  entitlement. Revisit if a signed release appears.
- Several VMs on one host-only network.
- The credential broker (roadmap #6).

## 5. Open items

1. Can an unsigned CLI pass `vmnet_network_copy_serialization` to another
   process through an anonymous XPC endpoint? FR-7 depends on it; without it,
   the NAT holder needs a launchd agent. **Answered: no XPC is needed.** The
   serialization is an XPC dictionary holding one 120-byte data value. Another
   ad-hoc-signed process rebuilds the network from those bytes, sent over a
   Unix socket, with `vmnet_network_create_with_serialization`. The network
   lives as long as the process that created it: if the holder dies, its
   members lose their network, and vmnet will not reuse the subnet while they
   run.
2. Switch throughput against vmnet NAT, recorded in `docs/performance.md`.
   **Answered:** 430–740 MB/s for the internal switch against 1.1–1.3 GB/s for
   vmnet NAT, VM to VM. Egress matched NAT on an internet download; both were
   limited by the link.

## 6. Acceptance

1. `make build` and `make test` pass.
2. With a scratch `HAKO_HOME`, `hako run -- ip addr` shows `eth0` on
   `nat:default`, and `hako network ls` lists `default`.
3. Two `hako up` sandboxes on `nat:default` have different addresses and can
   ping each other. A third on `nat:other` cannot reach either.
4. Two `host-only` sandboxes cannot reach each other or `1.1.1.1`, and can
   reach the gateway address.
5. `hako run --net none -- ip link` shows only `lo`.
6. An MCP `hako_run` call without `net` has no network; with `net: "nat"` and
   no `--allow-net nat`, it is refused.
7. `scripts/redteam.sh` gains checks for FR-7, FR-9, FR-12, FR-15, FR-18,
   FR-19, FR-21 and FR-22, each in the phase that delivers it.
