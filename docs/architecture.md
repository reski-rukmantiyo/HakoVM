# Architecture

hako is three layers. Two of them are Apple's.

```
┌──────────────────────────────────────────────┐
│ hako (this repo, Swift)                       │
│   CLI · MCP server · sessions · share guard  │
├──────────────────────────────────────────────┤
│ Containerization framework (Apple, Swift)    │
│   ContainerManager · LinuxContainer · exec   │
│   OCI pull · ext4 writer · vsock gRPC client │
├──────────────────────────────────────────────┤
│ Virtualization.framework (Apple, system)     │
│   vCPUs · memory · virtio-blk/fs/vsock       │
└──────────────────────────────────────────────┘
          │ boots
          ▼
┌──────────────────────────────────────────────┐
│ Guest: Linux 6.18 (Apple Containerization    │
│        kernel config)                        │
│   /sbin/vminitd (Apple, static Swift)        │
│     gRPC over vsock: exec, signals, stdio    │
│   rootfs: OCI image flattened to ext4        │
│   no NIC — loopback only                     │
└──────────────────────────────────────────────┘
```

## Boot path

```mermaid
sequenceDiagram
    participant CLI as hako
    participant S as ~/.hako
    participant VZ as Virtualization.framework
    participant G as guest (vminitd)
    CLI->>S: base ext4 for image? (build once from OCI layers)
    CLI->>S: clonefile → containers/id/rootfs.ext4  (0–1 ms)
    CLI->>VZ: configure: kernel, initfs, rootfs, virtiofs shares, vsock
    VZ->>G: boot kernel (~100 ms) → vminitd (~100 ms)
    CLI->>G: gRPC over vsock: start init process
    CLI->>G: exec command, stream stdio (~8 ms)
    G-->>CLI: exit status
    CLI->>G: stop (kill -1, umount)
    CLI->>VZ: VM stop; delete containers/id
    opt --commit NAME
        CLI->>S: clonefile rootfs.ext4 → commits/NAME.ext4
    end
```

1. `ContainerManager` resolves the image from the local store, or pulls it.
2. The image layers are flattened into an ext4 block file per sandbox.
3. `LinuxContainer.create()` builds a `VZVirtualMachineConfiguration`:
   kernel, initfs (read-only ext4 with `vminitd`), rootfs block, virtiofs
   shares, a vsock device, and with `--net nat` or `host-only` one virtio-net
   device on a vmnet network. With `--net none` no network device is attached.
4. `start()` boots the VM. The kernel command line is
   `console=hvc0 tsc=reliable panic=0 init=/sbin/vminitd ro rootfstype=ext4 root=/dev/vda`.
5. `vminitd` mounts the rootfs, sets up the container's mount namespace, and
   opens a gRPC server on vsock. The host connects and starts the container's
   init process, which in hako is a placeholder `sleep infinity`, or systemd
   with `--systemd` ([systemd-docker.md](systemd-docker.md)).
6. `exec()` calls spawn processes through that same gRPC channel. Stdout and
   stderr stream back over vsock; exit status is returned by `wait()`.

## Host filesystem layout

```
~/.hako/
  kernel/vmlinux-arm64      # from `hako setup` (Apple Containerization config, Linux 6.18)
  store/
    content/                # OCI blobs
    initfs.ext4             # Apple's vminit guest image, flattened
    containers/<id>/        # one dir per live run: rootfs.ext4 clone, pid, bootlog
  snapshots/<MiB>/            # one flattened base per image and disk size; runs clone it
  commits/NAME.ext4 + .json   # saved rootfs images from --commit
  run/NAME.sock + .json       # one socket per `hako up` sandbox
  quarantine/<time>-<id>/     # what the share guard replaced
```

```mermaid
flowchart LR
    OCI["OCI image layers<br/>store/content"] -->|"flatten once"| BASE["snapshots/BASE["rootfs/&lt;digest&gt;.ext4"]lt;MiBBASE["rootfs/&lt;digest&gt;.ext4"]gt;/BASE["rootfs/&lt;digest&gt;.ext4"]lt;digestBASE["rootfs/&lt;digest&gt;.ext4"]gt;"]
    BASE -->|"clonefile"| R1["containers/run-1/rootfs.ext4"]
    BASE -->|"clonefile"| R2["containers/run-2/rootfs.ext4"]
    R1 -->|"--commit deps"| C1["commits/deps.ext4"]
    C1 -->|"clonefile"| R3["containers/run-3/rootfs.ext4"]
    C1 -->|"clonefile"| R4["containers/run-4/rootfs.ext4"]
    R3 -->|"--commit deps-ml"| C2["commits/deps-ml.ext4"]
```

Every arrow is copy-on-write. Disk cost is the blocks that differ.

## Security boundary

The guest is a real VM. It shares no kernel with the host. What crosses the
boundary is exactly:

- vsock, to `vminitd`, for control and stdio
- virtiofs shares you pass with `--mount`
- with `--net host-only`, one virtio-net NIC on a vmnet network of its own.
  Through it the guest reaches Mac services that listen on all interfaces
- with `nat` (the CLI default), `internal`, `egress` or `bridged`, one
  virtio-net NIC backed by a socket pair to a hako process that filters every
  frame. `nat` also reaches Mac services that listen on all interfaces
- nothing else. There is no serial console to a pty, no clipboard.

## Networks

`--net` names a `NetMode` (HakoCore). `none` attaches no NIC. `host-only`
creates a vmnet host-mode network inside the VM's own process. `nat:NAME`
joins a vmnet shared-mode network held by one background `hako _net-hold NAME`
process per network (`internal:NAME` uses the same holder, described below):

1. The first run that needs `nat:default` starts its holder (under
   `~/.hako/run/net/.create.lock`, so two runs start it once). Other names come
   from `hako network create`.
2. The holder creates the network on a free /24 (192.168.100.0 to
   192.168.127.0, or `--subnet`), and listens on `~/.hako/run/net/NAME.sock`.
3. A VM process sends `join`. The holder replies with the bytes of
   `vmnet_network_copy_serialization`, the next free address and the gateway.
   The VM process rebuilds the network with
   `vmnet_network_create_with_serialization`; no XPC connection is involved.
   It starts its own interface on it (`vmnet_interface_start_with_network`)
   and relays frames between that interface and the guest's file-handle NIC
   through `BridgeFilter` (`VmnetPort`, the same relay as `bridged`): only
   IPv4 and ARP from the vmnet MAC and the allocated address go out. Without
   it, a guest could answer ARP for the gateway and intercept the other VMs
   on the network.
4. The VM process keeps the connection open while the VM runs. When it closes,
   also by a crash, the address goes back to the pool.

The holder ignores SIGTERM, SIGINT and SIGHUP. If it dies anyway, its network
goes with it, and the VMs on it lose their network. `hako network ls` and
`hako gc` remove its files; the next run that needs the network starts a new
holder on another subnet, because vmnet keeps the old one while VMs use it.

`internal:NAME` and `egress:PROFILE` give the VM a virtio-net NIC backed by
`VZFileHandleNetworkDeviceAttachment`: one end of a datagram socket pair, one
Ethernet frame per datagram. hako puts that NIC in the container configuration
itself (`FileHandleNIC`), because `ContainerManager` insists on a gateway and an
internal network has none.

- **internal.** `hako network create NAME --mode internal` starts a
  `_net-hold NAME --mode internal` holder that runs a switch (`SwitchPlane`)
  in place of a vmnet network. On `join` it allocates an address and a MAC,
  creates the socket pair, keeps one end as the VM's port, and sends the other
  with the reply over `SCM_RIGHTS`. `SwitchTable` (HakoCore) decides each
  frame. It forwards only IPv4 whose source MAC and address are the port's own
  and whose destination is another port's. It answers ARP itself and drops
  everything else: broadcast, IPv6, other ethertypes, unknown destinations.
  The switch has no port to the Mac or the internet.
- **egress.** The gateway (`EgressGateway`) runs in the VM's own process, one
  per VM, on `192.0.2.0/24` (guest `.2`, gateway and DNS `.1`). One thread
  polls the guest's socket and every host socket. It answers ARP for the
  gateway and serves DNS: names the profile allows are resolved with the Mac's
  resolver, and their addresses are filtered by `EgressAddressPolicy` and
  remembered. Every other name gets NXDOMAIN. A guest TCP connection is ended
  in the gateway (`TCPFlow`, a small TCP state machine in HakoCore). A host
  socket is opened only to an address DNS returned for an allowed name. If the
  guest's first bytes are a TLS ClientHello, its server name must be one of
  those names (`TLSClientHello`), checked before any byte is passed on. Other
  UDP, ICMP and IPv6 are dropped. Refusals go to `~/.hako/egress.log`, at most
  1,000 lines per sandbox.

- **bridged.** `BridgedPort` opens `vmnet_start_interface` in
  `VMNET_BRIDGED_MODE` on the named interface, in the VM's own process; vmnet
  allows it with the virtualization entitlement, so there is no root helper.
  Before boot it runs DHCP with the vmnet-assigned MAC (`DHCP` in HakoCore) and
  gives the guest the lease as a static address; a timer renews it at half the
  lease time, and stop releases it. Frames from vmnet go to the guest, except
  replies to hako's own DHCP exchange. Frames from the guest go to vmnet only
  if `BridgeFilter` passes them: IPv4 and ARP only, from the vmnet MAC and the
  leased address, with DHCP ports dropped. A refused renewal or an expired
  lease cuts the guest's IPv4 off.

See [design.md](design.md) and [srs-network-modes.md](srs-network-modes.md).

## Signing

Virtualization.framework refuses to create VMs from a binary without the
`com.apple.security.virtualization` entitlement. `make sign` applies it with
an ad-hoc signature, which macOS accepts for local use.
