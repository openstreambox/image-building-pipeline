# Crash logs across warm resets (draft)

A silent reset can leave no clue about the preceding failure. On ROCK 5B and
ROCK 5B+, the source kernel build adds a ramoops reserved-memory node to the
board device trees. Ramoops lets the kernel keep its last crash log in RAM.
Stock systemd-pstore saves and clears that log on the next boot.

## Kernel device tree

`manifests/kernel/rk3588-ramoops.dtsi` reserves 1 MiB at
`0x1f000000–0x1f0fffff`: 128 KiB crash records, 512 KiB console, and
`max-reason=2` (oops and panic). The rest holds four crash records.
`lib/kernel/ramoops.sh` includes this node in both Rock board sources before
`bindeb-pkg` compiles and packages the DTBs. The include and helper are kernel
fingerprint inputs. Package revisions advance to avoid reusing released bytes.
The boot script is unchanged. A device-tree build failure fails the build,
not a boot-time edit. Existing required symbols are PSTORE, PSTORE_RAM and
PSTORE_CONSOLE, built in.

The reservation alone does not keep the record on a ROCK 5B+: in its default
reset mode the RK806 PMIC restarts on a SoC reset, so DRAM loses power. From
`7.2.0-ceralive17+osb3` the ROCK 5B+ device tree sets `rockchip,reset-mode = <1>`,
which resets the PMIC's registers and leaves the rails up. On one ROCK 5B+ with
that property a reboot, a panic and a watchdog reset each kept the record, and a
power cut still cleared it. ROCK 5B and Orange Pi 5 Plus keep the PMIC default:
neither has been measured.

This applies to newly built kernels, not existing released kernel packages.
Production image assembly requires the matching authenticated kernel release;
this draft does not publish one or alter the release admission checks.

## Stock archive and read-only access

`Storage=external` and `Unlink=yes` select systemd-pstore's own archive and
acknowledgement. Its service waits for the required `/data` mount and tmpfiles
setup. Tmpfiles is ordered after the `/data` mount attempt even when fstab
marks it `nofail`. A service-local bind maps `/data/ceralive/pstore` to
`/var/lib/systemd/pstore`; the original stock unit and binary remain in use.
The bind exists only in that service's mount namespace. Outside it, read the
persistent directory directly. Missing `/data` prevents service execution, so
pstore remains available for recovery. Tmpfiles creates the private 0700
archive. Before each stock collection, a small ordered pre-step moves existing
flat ramoops files into a unique history directory so a later warm reboot cannot
replace them. It retains at most 31 previous collections plus the current one,
pruning by zero-padded sequence number and limiting history to 44 MiB of apparent
size. Allocation uses exclusive directory creation and retries collisions. The
wall clock is saved only in `collected-at`: the time the previous flat files
were moved into history, or an interrupted move was resumed, rather than the
original stock collection time. Backward steps and repeated boot epochs do not
affect retention. Empty allocations are removed, and interrupted
moves resume in the same generation. With pstore decompression, the configured
1 MiB RAM reservation can yield about 1.4 MiB in the current collection;
filesystem metadata and block allocation add overhead. This is a rolling bound,
not a promise to keep every crash indefinitely. A larger reservation requires
reviewing this budget. Tmpfiles has no age-based cleanup rule: only sequence-based
count and size pruning removes saved generations. The size budget counts only
numbered generation directories.

For support export, use stock files (root permissions are required):

```sh
sudo find /data/ceralive/pstore -type f -name '*ramoops*' -exec tail -v -n +1 -- '{}' +
sudo journalctl -u systemd-pstore.service
```

The find command is read-only, supports both direct and nested archive files,
and prints nothing for an empty archive. systemd owns the filenames and layout;
there is no custom JSON schema, latest-boot reader, collector or clearing script.
The small pre-step only rotates saved files; stock pstore still reads and clears
the kernel store.
CeraUI currently has no consumer of the removed reader. The reset cause is a
separate per-boot record, described below.
Persistent `/data` survives A/B rootfs replacement. Journal copies have independent
journald retention; use
`journalctl -u systemd-pstore.service -o verbose --all` to include the `FILE=`
contents rather than just the move messages. After a boot without an RTC, journal
files containing those `FILE=` copies can be vacuumed early because their first
entries predate clock synchronization. The archive on `/data` is the durable copy.

## Reset cause witness

The SoC reset status (`CRU GLB_RST_ST`) and watchdog `bootstatus` read 0 after
every kind of reset on ROCK 5B+, so neither is used. The RK806 PMIC latches its
last power-on reason in `ON_SOURCE` (0x74): 0x40 after a cold power-on, 0x10
after a warm reset (reboot, panic, watchdog), as long as the PMIC's reset
function is 0. `ceralive-reset-witness.service`
reads 0x72 (`SYS_CFG3`), 0x74 and 0x75 (`OFF_SOURCE`) once per boot and logs one
line, for example:

```text
reset witness: 2026-12-19T20:00:00Z boot_id=... status=ok pmic=spi2.0 on_source=0x10 cause=warm-reset off_source=0x00 sys_cfg3=0x00 rst_fun=0:restart-pmu
```

The same line is appended to `/data/ceralive/reset-witness.log`, which keeps the
newest 100 boots; nothing is written when `/data` is not mounted. Raw values are
always logged. `cause` is decoded only with `rst_fun` 0 and only for 0x40 and
0x10; anything else is `unknown`.
`rst_fun` is `SYS_CFG3` bits 7:6, the PMIC's response to a SoC reset: 0 cycles
every rail (DRAM included), 1 and 2 keep the rails up. The time is the boot's
wall clock, which can be wrong before time sync; `boot_id` matches the journal.

The read uses the rk806 regmap in debugfs (`/sys/kernel/debug/regmap/<dev>/registers`).
`DEBUG_FS` is already enabled, the read takes the driver's regmap lock so it
never interleaves with a driver transfer on the SPI bus, and 0x70-0x7a are
volatile in that regmap, so each read reaches the chip. Regmap debugfs cannot
write. The unit is ordered after `data.mount` without requiring it, and a board
without an RK806 logs one line and records nothing. Read the history with:

```sh
sudo journalctl -u ceralive-reset-witness.service
cat /data/ceralive/reset-witness.log
```

With `rst_fun` 1 the PMIC does not refresh `ON_SOURCE` on a warm reset. On a
ROCK 5B+ it read 0x40 after a power cut and still 0x40 after two reboots and a
panic, so `cause` is `unknown`. That includes the boot after a power cut: a
kernel that selects function 1 sets it before the witness reads the register.
Function 1 also stays set after a change to a kernel that does not select it,
until power is removed. The witness therefore goes by the register and not by the kernel
version. To tell the two apart in that mode, look in the pstore archive: a
console record from the previous boot means that RAM kept power, so it was a
warm reset. No record fits a power cut but does not prove one.

## Qualification still required

No writer of the RK806 reset function was found in the shipped kernel, U-Boot
or TF-A sources, so the leading hypothesis is the chip default, 0. `SYS_CFG3`
has not been read on a board yet, and the closed DDR loader and rail continuity
across a warm reset are unverified. `ON_SOURCE` 0x10 records a restart through
the PMIC reset input. With mode 0 the PMIC cycles all rails, so DRAM, and the
ramoops region with it, is lost whatever its address. The device tree property
`rockchip,reset-mode` on the RK806 node selects mode 1, which resets the
power-off registers and keeps the rails up, or mode 2, which adds a 5 ms
`RESETB` pulse. The kernel writes it at every probe, so a reset that restores
the default is corrected on the next boot, not before it. It needs its own
kernel package revision and bench qualification.

The proposed address is below 512 MiB, but it needs measured checks of the
firmware reservations, full loader relocation/load ranges, DT and `/proc/iomem`
for every RAM size and kernel/bootloader pair. In particular, the initrd loaded
at `0x0a200000` must end below `0x1f000000` (size below 334 MiB); a loader using
`0x12180000` has only 206.5 MiB available. Check actual load addresses and sizes.
ECC is currently disabled in the node; the Reed-Solomon Kconfig dependency does
not enable it. Qualify `ecc-size = <16>` and its reduced record capacity together
with warm-reset preservation before enabling it. Confirm registration, then repeat
panic and watchdog warm resets and verify the stock saved files and clearing.
DDR initialization can erase RAM. Power loss destroys RAM contents; a hang may
leave only console output. No hardware qualification is claimed by host tests.

TODO: other RK3588 boards (including Orange Pi 5 Plus), other ARM families and
x86 need their own address/backend and preservation checks. Do not copy this
reservation to them without qualification. No watchdog policy changes.
