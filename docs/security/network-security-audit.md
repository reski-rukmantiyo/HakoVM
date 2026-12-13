# Network modes: security audit and SRS check

Date: 2026-12-13. Branch: `future-branch/feat/net-modes`, on top of `e509bfd`.

This audit checked the seven `--net` modes (`none`, `nat`, `nat:NAME`,
`host-only`, `internal:NAME`, `egress:PROFILE`, `bridged:IFACE`) and MCP's
`--allow-net` against two questions:

1. Can a hostile guest, an MCP client or another local process get more
   network access than the mode promises?
2. Does the code meet every requirement in
   [srs-network-modes.md](srs-network-modes.md), and does a test show it?

The result: one High finding, a regression on shared NAT networks, is
fixed. Eight Medium and Low findings are fixed, and nine more are accepted
and documented. Every unit test and red-team check passes.

## Method

- Two independent code reviews, one of `internal` and `egress`, one of
  `nat`, `host-only`, `bridged` and the MCP and hook policy. Both treated every
  guest frame and every MCP argument as hostile input.
- A requirement-by-requirement check of the SRS against the code, the unit
  tests and `scripts/redteam.sh`.
- Attacks run on real VMs for every finding that a test on a VM could settle.
  The ARP attack below was run on the build before the fix, then after it.
- `swift test`, `hooks/test_hook.py`, the full red-team suite, and `hako bench`
  after the fixes.

## Findings

Severity is for a guest or MCP client acting against the user, the Mac, or
other VMs.

### Fixed

| # | Severity | Mode | Finding | Fix | Evidence |
|---|---|---|---|---|---|
| F1 | High | `nat` | A guest on a shared NAT network could answer ARP for the gateway and intercept every other VM on that network, including their DNS. It needed no privileges: the default capabilities include `CAP_NET_RAW`, and 10 lines of Python were enough. On `main` each VM had its own vmnet network, so this came in with `nat:default`. Every CLI run and every MCP call with `--allow-network` shares that network. | NAT VMs start their own interface on the holder's network (`vmnet_interface_start_with_network`) and relay through `BridgeFilter`, as `bridged` does (`VmnetPort` in `Sources/hako/Bridge.swift`). Only IPv4 and ARP from the vmnet MAC and the allocated address go out. | Before the fix, the victim's gateway entry changed to the attacker's MAC, both from an unprivileged Python guest and from a privileged `arping`. After the fix it kept the real MAC; IP and MAC spoofing were also blocked. Red-team N9 fails on the old build and passes on the new one. |
| F2 | Medium | `egress` | The names kept per allowed address had no limit. A wildcard over a zone that answers every name let a guest grow the hako process by hundreds of MB an hour. | `ResolvedNames` in HakoCore: at most 16 names per address, 16,384 names and 4,096 addresses in all, oldest first out. | Unit test `resolvedNamesStayBounded`, including 100,000 names. |
| F3 | Medium | `egress` | A listed name that resolved to a private address reached it. Examples are split-horizon DNS on a VPN, or a wildcard zone the guest controls pointing at the router, the intranet or a tailnet. | Private, VPN and CGNAT ranges (10/8, 172.16/12, 192.168/16, 100.64/10, 192.0.0/24) are refused unless the profile sets `"allowPrivate": true`. | Unit test `addressPolicy`. On a VM, `192-168-68-1.nip.io` got NXDOMAIN and a log line by default, and reached the router with `allowPrivate`. |
| F4 | Low | `egress` | The Mac's own addresses were refreshed only on DNS answers. If the Mac took an address after DNS returned it, a connection to it passed the check. | Refreshed on every SYN. | Code review. |
| F5 | Low | `egress` | `~/.hako/egress.log` grew without limit across many short-lived sandboxes. The limit of 1,000 lines applied to each sandbox only. | Past 10 MB the log moves to `egress.log.1`. | Code review. |
| F6 | Low | all named networks | `hako network ls` or `hako gc` could delete the socket of a holder that was starting under the same name. That holder then had no socket, and `nat:default` could not start again. | The reaper takes the holder's lock while it removes the files. A starting holder retries for a second. | Red-team N1, N5 and N8 start and remove networks. |
| F7 | Low | `bridged` | A DHCP ACK without a lease time was never renewed and never ran out. An expired lease was cut off up to 60 s late. | A missing lease time counts as an hour. Retries are scheduled no later than the expiry. | Unit test `leaseValidation`. |
| F8 | Low | `--ip`, `--gateway`, holder replies | `IPv4Subnet.address` accepted `+1` as an octet. | Digits only. | Unit test `rejectsBadSubnets`. |

An independent review of these fixes found nothing blocking. Its Low findings
are fixed too:

- **NAT teardown.** Closing a NAT lease stops a vmnet interface and joins its
  relay thread. It now runs through `blocking {}`, off the actor's thread.
- **Network reference leak.** The VM process now releases its reference to the
  rebuilt network once its interface holds its own. Before, a long-running
  `hako mcp` leaked one per NAT sandbox.
- **Address refresh.** The Mac's addresses are refreshed only for a SYN that
  would otherwise connect, so a SYN flood costs nothing extra.
- **Log rotation.** It runs under a lock shared by every hako process, so two
  processes never rotate the log twice and lose its older half.
- **Inbound frames.** The relay hands the guest only frames addressed to its
  MAC, broadcast or multicast. If vmnet floods unicast, the guest does not
  see its peers' traffic.
- **The reaper** leaves a network alone when it cannot open the lock file for
  any reason other than the file being missing.

A review of `bridged` before this audit found and fixed one High, two Medium
and three Low findings: IPv6 router advertisements from the guest, DHCP from
the guest, writes after `vmnet_stop_interface`, weak lease checks, leases
used after expiry, and leaks. See the "As built" notes in the SRS.

### Accepted and documented

| # | Mode | Limit | Where it is documented |
|---|---|---|---|
| A1 | `nat` | VMs on one NAT network reach each other on every port. A guest reaches whatever the Mac routes to, including the LAN and any VPN or tailnet the Mac is on. Use `egress`, `internal` or a NAT network of its own for untrusted work. | [networking.md](networking.md#nat-and-natname), [security.md](security.md#known-limits) |
| A2 | MCP | `--allow-network` and plain `--allow-net nat` put tool calls on `nat:default` with the user's own CLI sandboxes. After F1 they cannot spoof each other, but they can reach each other's ports. `--allow-net nat:NAME` keeps them apart. | [security.md](security.md#known-limits) |
| A3 | `egress` | Any port of an allowed address is reachable. With `github.com` listed, `git push` over SSH works. | [networking.md](networking.md#egressprofile) |
| A4 | `egress` | Each gateway can hold about 150 MB (256 flows with their buffers). A guest that acknowledges one byte at a time makes the buffers shift on every segment, which costs CPU in its own hako process. | This document. A ring buffer would remove the shifting. |
| A5 | `egress` | A DNS answer too large for one frame (about 90 or more A records) is dropped without the truncation bit. | This document. |
| A6 | `bridged` | The DHCP hostname (`hako-` and the sandbox name) is visible on the LAN. Renewals and the release are broadcast, where RFC 2131 says unicast. | This document, [srs-network-modes.md](srs-network-modes.md). |
| A7 | all | Guests keep `CAP_NET_RAW`, so `ping` works. It no longer matters for spoofing, because every mode that shares a network filters on the host. | This document. |
| A8 | `nat` | VM-to-VM throughput on NAT fell from 1.1–1.3 GB/s to 235–250 MB/s because of the relay (F1). Internet throughput is limited by the link and did not change. | [performance.md](performance.md#network-modes) |
| A9 | `egress` | Behaviour change for existing profiles: a listed name that resolves to a private address is now refused until the profile sets `"allowPrivate": true`. Intranet profiles need that line. | [networking.md](networking.md#egressprofile), this document. |

### Dismissed

- **"A dead holder leaves VMs online."** A review read a code comment that way.
  On a VM, after `kill -9` of the holder, the guest lost both the gateway and
  DNS, which is what the docs say.

## Checked and sound

- **Parsers.** Ethernet, ARP, IPv4, UDP, TCP, DNS, TLS ClientHello and DHCP
  check every length before they read. IP fragments are dropped. Unit tests
  try every truncation of a DHCP reply.
- **`internal` switch.** A frame is forwarded only if its source MAC and IP, and
  the ARP sender, belong to the port, and its destination belongs to another
  port. Broadcast, IPv6 and VLAN frames are dropped. Red-team N5.
- **`egress`.**
  - DNS answers only listed names.
  - TCP goes only to addresses DNS returned for those names.
  - The TLS server name must be one of the names returned for that address.
  - A server name split over TLS records is refused.
  - UDP other than DNS, ICMP and IPv6 are dropped.
  - Red-team N6.
- **`bridged`.**
  - Only IPv4 and ARP from the vmnet MAC and the leased address go out.
  - DHCP from the guest and IPv6 are dropped.
  - A guest cannot forge a reply to hako's DHCP exchange: it never sees the xid.
  - Red-team N7.
- **MCP and hook.**
  - `none` by default.
  - Names go through the commit-name rule, so no path traversal.
  - Case, whitespace, `nat:` and `../` are refused.
  - `host-only` and `bridged` are never granted.
  - The hook passes `--net none` unless `HAKO_NETWORK=1`.
  - Red-team N3 and N4, unit tests in `NetTests`.
- **Local processes.** Holder sockets are mode 0600 under `~/.hako/run`
  (0700), so only the same user can join a network. Received descriptors are
  close-on-exec, and child processes inherit none.

## SRS conformance

Every requirement is met, or met with a deviation that the SRS records:

- FR-20: the egress gateway runs in the VM's process.
- FR-24 to FR-27: no root helper, and DHCP runs on the host.
- New: NAT frames are filtered (F1).

| Requirements | Verified by |
|---|---|
| FR-1, FR-2, FR-13, FR-14, FR-15, DR-3, DR-4 | Unit tests (`NetTests`, `PacketTests`) |
| FR-7, FR-8 | Red-team N1 |
| FR-9 | Red-team N2 |
| FR-12, FR-14 | Red-team N3 |
| FR-15 | Red-team N4 |
| FR-16 to FR-19 | Red-team N5 |
| FR-20 to FR-23 | Red-team N6 |
| FR-26, FR-27 and the bridge filter | Red-team N7 |
| FR-3, FR-4, FR-6, FR-10, DR-3 | Red-team N8, new in this audit |
| No spoofing on NAT (F1) | Red-team N9, new in this audit |
| NFR-5 (boot not slower) | `hako bench`: `nat` boots in 282–314 ms |

Fixed during the check:

- The README listed four of the seven modes.
- `cli.md` called `hako network` NAT-only.
- FR-14 said `network: true` meant `nat:default`. It means the first NAT
  network in `--allow-net`, as FR-13 says.
- DR-4 did not mention `tlsOnly`.
- `architecture.md` did not say that NAT guests reach Mac services on all
  interfaces.

Still checked by hand only:

- FR-5: two runs that start `nat:default` at the same time.
- FR-11: `hako gc` of a dead holder.
- FR-23: the 1,000-line cap in the egress log.
- DR-1: reading an older holder's `network: true`.

## Results

| Check | Result |
|---|---|
| `swift test` | 130 tests in 24 suites pass |
| `hooks/test_hook.py` | all checks pass |
| Red team, including N8 and N9 | all PASS; G3 and G7 skipped (no `py-deps` commit) |
| N9 on the build before F1 | FAIL: the victim's gateway MAC changed to the attacker's |
| `hako bench` (`nat`) | boot 269–284 ms, stop 18 ms |
| `hako mcp --allow-net nat`, 8 NAT calls in one server | 8 of 8 reached `example.com`; the server stayed up |

`scripts/redteam.sh` was removed from the working tree while this audit ran.
N8 and N9 were run from a copy of the committed script with both checks
added. They need to go back into `scripts/redteam.sh` before `make redteam`
can run them.
