# SRS: more columns in `hako ls`

Status: partly superseded. `CPUS` and `MEMORY` (FR-1 to FR-3) have since moved,
with `NET`, from `hako ls` to the `hako ps` table. Scope: the `hako ls` table only.

## 1. Purpose

`hako ls` lists running `hako up` sandboxes and saved commits in one table.
Today it shows `NAME`, `STATUS`, `IMAGE`, `DISK` and `CREATED`. A user who
wants to know how big a running sandbox is, or when a disk last changed, must
read `~/.hako/run/*.json` or run `stat` by hand. This change adds those facts
to the table.

## 2. Current behaviour

| Column  | Running sandbox                      | Commit                         |
|---------|--------------------------------------|--------------------------------|
| NAME    | sandbox name                         | commit name                    |
| STATUS  | `running`                            | `committed`                    |
| IMAGE   | image reference                      | image the commit came from     |
| DISK    | size of `containers/<id>/rootfs.ext4`| size of `commits/NAME.ext4`    |
| CREATED | `Meta.started`                       | `CommitMeta.created`           |

The holder writes `Holders.Meta` to `~/.hako/run/NAME.json` after boot. It
does not record the VM's CPU count or memory size.

## 3. Requirements

### 3.1 Functional

- **FR-1.** `hako ls` shows a `CPUS` column. For a running sandbox it is the
  number of virtual CPUs the VM was created with (`SandboxSpec.cpus`).
- **FR-2.** `hako ls` shows a `MEMORY` column. For a running sandbox it is the
  guest memory size (`SandboxSpec.memoryMiB`), formatted like `DISK`
  (`1024 MiB` prints as `1 GiB`). It is not the host footprint: the VM
  adds overhead on top (`Session.start`).
- **FR-3.** For a commit, `CPUS` and `MEMORY` show `-`. A commit is a disk
  image. CPU and memory are chosen per run, not stored with the disk.
- **FR-4.** `hako ls` keeps the `CREATED` column with its current meaning:
  sandbox start time, or commit creation time.
- **FR-5.** `hako ls` shows a `MODIFIED` column: the modification time of the
  disk file (`rootfs.ext4` for a sandbox, `NAME.ext4` for a commit). For a
  sandbox this moves while the guest writes. For a commit it moves on
  `hako commit resize` and on a commit that replaces it.
- **FR-6.** When a value cannot be read, the cell shows `-` and the row stays.
  This covers a missing disk file and a holder started by an older hako that
  did not record CPU or memory. A missing disk file now shows `-` in `DISK`
  where it used to show `0 MiB`.
- **FR-7.** Column order: `NAME STATUS IMAGE CPUS MEMORY DISK CREATED MODIFIED`.
  Dates use the existing `yyyy-MM-dd HH:mm` local-time format.

### 3.2 Data

- **DR-1.** `Holders.Meta` gains `cpus: Int?` and `memoryMiB: UInt64?`. The
  holder fills them from the spec it booted. They are optional so that meta
  files written by an older holder still decode. Without that, `Holders.list`
  would skip the file, so `ls` and `ps` would hide a live sandbox and `hako up`
  would miss the name collision.
- **DR-2.** `hako ps --json` encodes `Holders.Meta`, so it gains the two keys.
  This is an additive change to its output. For a holder started by an older
  hako the keys are absent, not `null`.
- **DR-3.** `CommitMeta` does not change.

### 3.3 Non-functional

- **NFR-1.** `hako ls` makes no VM or socket calls for these columns. It reads
  files only, as today.
- **NFR-2.** No new failure path: `hako ls` still exits 0 when a row cannot be
  read in full (FR-6).
- **NFR-3.** None of the new values comes from the guest. CPU and memory come
  from the host-side spec. The mtime is set by the host file system; the guest
  controls only when it writes.

## 4. Out of scope

- Live CPU or memory usage. That needs a query to the guest agent per
  sandbox, and the guest is hostile (its numbers are attacker-controlled).
- Changing a commit's dates. `CREATED` and `MODIFIED` report facts; there is
  no command to edit them.
- A `--json` flag for `hako ls`. `hako ps --json` already covers sandboxes.
- Changes to `hako ps` or `hako commit ls` text output.

## 5. Acceptance

1. `make build` and `make test` pass.
2. With a scratch `HAKO_HOME`, `hako up --cpus 4 --memory 2048 NAME` then
   `hako ls` shows `4` and `2 GiB` on that row, and `-` in both columns for
   each commit.
3. `MODIFIED` on the running row is later than `CREATED` after the guest
   writes a file.
4. A meta file without `cpus` and `memoryMiB` still lists the sandbox, with
   `-` in both columns.
