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
- with `--net nat` (the CLI default) or `host-only`, one virtio-net NIC on a
  vmnet network
- nothing else. There is no serial console to a pty, no clipboard.

## Networks

`--net` names a `NetMode` (HakoCore). `none` attaches no NIC. `host-only`
creates a vmnet host-mode network inside the VM's own process. `nat:NAME`
joins a vmnet shared-mode network held by one background `hako _net-hold NAME`
process per network:

1. The first run that needs `nat:default` starts its holder (under
   `~/.hako/run/net/.create.lock`, so two runs start it once). Other names come
   from `hako network create`.
2. The holder creates the network on a free /24 (192.168.100.0 to
   192.168.127.0, or `--subnet`), and listens on `~/.hako/run/net/NAME.sock`.
3. A VM process sends `join`. The holder replies with the bytes of
   `vmnet_network_copy_serialization`, the next free address and the gateway.
   The VM process rebuilds the network with
   `vmnet_network_create_with_serialization`; no XPC connection is involved.
4. The VM process keeps the connection open while the VM runs. When it closes,
   also by a crash, the address goes back to the pool.

The holder ignores SIGTERM, SIGINT and SIGHUP. If it dies anyway, its network
goes with it, and the VMs on it lose their network. `hako network ls` and
`hako gc` remove its files; the next run that needs the network starts a new
holder on another subnet, because vmnet keeps the old one while VMs use it.

Egress policy (hostname allowlists through a host-side stack) is planned so
the policy lives outside the guest's reach. See [design.md](design.md) and
[srs-network-modes.md](srs-network-modes.md).

## Signing

Virtualization.framework refuses to create VMs from a binary without the
`com.apple.security.virtualization` entitlement. `make sign` applies it with
an ad-hoc signature, which macOS accepts for local use.
