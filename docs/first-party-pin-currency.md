# First-party pin currency [EXISTS]

An internally consistent image can still downgrade a board. On 2026-09-15,
the image selected cerastream `2026.9.2` while `2026.9.3` was released and had
been installed through APT. Reflashing restored the stale-format capture
preflight bug. The Rockchip plugin had the same release-versus-pin gap.

## Run the guard

```sh
python3 ci/check-first-party-pins.py
tests/first-party-pin-currency.test.sh -v
```

Requirements: Python 3.12+, Bash and `dpkg` (comparison only; nothing is
installed). The offline tests also use the existing CI dependency PyYAML.
Exit codes: **0** current or explicitly overridden; **1** stale pins;
**2** unverifiable evidence, malformed input, or inconsistent manifests.
Forward versions pass this currency check; existing authenticated package-fetch
and checksum gates still determine whether those exact artifacts exist.

The `v2 Pipeline CI` shellcheck job runs the guard before downstream jobs.
The registered unit suite executes the real CLI and each workflow's actual
guard command against both current and deliberately downgraded fixture trees.
The release candidate and scheduled real-build workflows also check currency
before building, using a tighter evidence-age bound.

## What is authoritative

| Input | What the guard measures |
|---|---|
| `lib/fetch-debs.sh` `FIRST_PARTY_APT_PKGS` | Exact app-package coverage; an added/unmapped or removed package fails closed |
| `manifests/first-party-deb-versions.txt` | Effective exact pin on **each** architecture; arch-specific rows override generic rows as in the fetcher |
| `versions.yaml` | Component provenance, read through `get_pin`; it must agree with selected component package versions |
| `manifests/rk3588-userspace-deb-versions.txt` | Active first-party platform filename version and decoded GitHub URL tag; commented predecessors do not count |
| `manifests/first-party-releases.json` | Independently observed published stable release and package versions, not copied from image pins |

Covered components: `srt`, `cerastream`, `CeraUI`, `srtla`,
`gstlibuvcsrc`, `modem-stack`, `gstreamer-rockchip`, `librga`, and
`apt-credentials` (from the `apt-worker` repository, not its Worker release train).
Component `srtla` is the Rust sender, renamed from `srtla-send-rs` at the 4.1.0
cutover; its GitHub repository was not renamed, so `ci/pin_versions.py`
`COMPONENT_REPOS` — not the component name — resolves the repository for release
lookups, and `CERALIVE/srtla` (the retired C receiver) is never queried.
The modem companion follows its release tag; its nine upstream-versioned
packages are compared individually against the release's package manifest.
Their per-source rebuild counters are **not** inferred from the component tag.
GitHub sanitizes `~` in their asset names, so the release manifest—not the
asset filename—supplies those Debian versions.

Cloud/receiver-only entries in `versions.yaml`, third-party MPP and multimedia
config, and source-commit kernel inputs are not first-party device package
release pins. They keep their existing gates. Neither platform library moves
into `REPOS` or the app layer. `librga-ceralive-dev` is not an image package.

Version comparison uses Debian's numeric comparator after removing an optional
`v`/`srt-v`/`apt-credentials-v` prefix and recognized hash/timestamp build suffixes. In particular,
`+ceralive.10` is **newer** than `+ceralive.9`; that suffix is never discarded
as SemVer build metadata. Unknown version schemes fail closed.

## Reviewed local packages

`manifests/first-party-local-sha256.txt` is the only place that pins the sha256 of
a first-party package supplied with `--first-party-local-debs`. Receipts in this
document describe a build; the fetch reads the manifest. The Debian rebuilds and
`moblink-lend` follow the same rules from `manifests/debian-rebuild-debs.txt`.

- A supplied package must match its one row in version, architecture and sha256.
  Without a row it is refused, also when its version pin is a published release.
- A package with a row is never downloaded. If its file is not supplied, the
  first-party fetch stops before its own transport instead of taking the released
  version.
- A `+osbN` or `.osbN` version pin must have a row, and so must arm64
  `ceralive-device` (`FIRST_PARTY_LOCAL_SHA256_REQUIRED` in `lib/fetch-debs.sh`).
  CeraUI's version pin stays at CeraLive's release, so its row alone names the
  build the image carries.
- A missing manifest, a malformed row or a second row for a package is refused,
  and so is a first-party package listed in `debian-rebuild-debs.txt`.

To change the CeraUI build, replace its row in the same commit that records the
new source. For an unreviewed local build, point `FIRST_PARTY_LOCAL_SHA256_FILE`
at a copy of the manifest with that package's row changed.

## Release evidence and network policy

PR CI deliberately uses a **committed catalog**, not a live GitHub request (release
builds and the weekly audit refresh it in the job; see below).
The ordinary PR token cannot read private sibling repositories such as
cerastream, and an anonymous 404 is not proof that a newer release is absent.
This keeps PR checks deterministic within an explicitly bounded observation
window and avoids exposing a cross-repository credential to PR code.

Refresh using a local `gh` login with read access to all component repositories:

```sh
python3 ci/check-first-party-pins.py --refresh
```

The refresh enumerates all release pages, excludes drafts/prereleases and
binding-only release trains, and picks the greatest component version, not
GitHub's manually selected `latest` flag or a lexicographic tag maximum.
It requires the selected newest release to carry all image packages. It
never falls back to an older complete release if the newest is incomplete.
Only `apt-credentials-v*` tags in `apt-worker` are considered for the credentials
component; Worker tags cannot substitute for it. The first release,
`apt-credentials-v1.0.0`, is published and served on beta (stable promotion is a
separate step). A previous catalog predating a component may omit it during
refresh's regression comparison, but the newly written catalog must cover every
current component. Previously recorded components still fail on a lower discovered
version. Ordinary catalog checks remain strict. Offline CLI tests pin a synthetic
historical credentials row in their private fixture independently of live releases.
It updates only the catalog, **never the three pin inputs or overrides**.
If pins are stale, a successful catalog refresh still exits **1** after
writing the new evidence; this is the expected signal to review the pins.

Each GitHub command has a 60-second timeout and at most three attempts. Missing
credentials, API/rate-limit errors, malformed responses and incomplete releases
fail closed; a failed discovery leaves the previous catalog untouched. Review
and commit the refreshed catalog in a normal PR. Do not hand-edit release
versions or restamp `checked_at` without re-querying the release sources.

**Freshness bounds:** ordinary CI allows at most **168 hours (seven days)**;
release candidates and scheduled real builds allow **24 hours**. Future-dated
or expired evidence fails, including with a rollback override. Maintain the
catalog with every first-party release and at least weekly; refresh within a
day before a real CI image build. PR CI keeps using the committed snapshot. Release
builds (`release.yml`) and the weekly `real-build-audit.yml` refresh the evidence
themselves in the job (`--refresh --max-age-hours 24`), so they no longer depend on a
manual refresh commit: they use the optional read-only secret
`FIRST_PARTY_RELEASE_READ_TOKEN`, and without it `gh` falls back to the runner user's
login. The refresh never edits pins, so a pin behind a newer first-party release
still fails the build. The committed snapshot used by PR CI still needs a
reviewed refresh at least weekly.

The daily **First-party release catalog expiry warning** workflow checks the
committed snapshot on `master`. With fewer than **48 hours** left in its
**168-hour** freshness window, or after expiry, it opens or updates one
**First-party release catalog needs refresh** issue. Run
`python3 ci/check-first-party-pins.py --refresh` with your local `gh` login and
open the usual refresh PR. Close the issue after the refreshed catalog lands
on `master`. The workflow only files the reminder. The freshness gate still
fails on expired evidence.

An unreadable or invalid catalog fails the scheduled check and reports the
reason in the run log without publishing a freshness result. An invalid
catalog does not open or update the issue. Check the failed run and use the
same refresh procedure. `checked_at` must include a timezone and cannot be
in the future.

**Limit:** a release published after `checked_at` is invisible until refresh,
up to the bounds above. The printed timestamp is the scope of the verdict;
the output never calls a snapshot check a live lookup. This is the deliberate
availability/currency trade-off of the committed-manifest option, not a claim
to catch APT changes or new releases instantaneously. For the freshest manual
pre-build check, run `--refresh --max-age-hours 24` immediately before `./build`.
Direct local `./build` is unchanged; CI is the enforced surface in this change.

## Media pin serving receipt — 2026-09-16

> Scope: this receipt covers the plugin pin, which is still current, and the
> engine pin as it stood on 2026-09-16. The engine row in
> `manifests/first-party-deb-versions.txt` advanced to `cerastream=2026.9.5` on
> 2026-09-17 (PR #173); the hashes below do not describe that package.

The plugin `1.14.4+ceralive.6` and engine `2026.9.4` were fetched from the
stable APT indexes **before** their image pins changed. Both architecture
`InRelease` signatures verified with the existing archive key
`3BD975960D38C74A5F06A8044F6501E14003A6B3`; each `Packages.gz` hash matched
its signed Release record. Index URLs:

- `https://apt.ceralive.tv/dists/stable/binary-arm64/Packages.gz`
- `https://apt.ceralive.tv/dists/stable/binary-amd64/Packages.gz`

Each index's `Filename: ./<filename>` resolved against its architecture-qualified
stable directory. Every APT archive was fetched with mTLS and normal TLS
verification, independently hashed with `sha256sum`, and byte-compared with a
separate authenticated GitHub release download using `cmp`.

| Package / architecture | Version | APT SHA-256 = GitHub asset SHA-256 = index SHA-256 |
|---|---|---|
| `gstreamer1.0-rockchip-ceralive` / arm64 | `1.14.4+ceralive.6` | `d131e443dcd88fb7988773b10c9b0125a65536ceb11128f41b3644a0fb41a3b5` |
| `cerastream` / arm64 | `2026.9.4` | `c0c1ab87a07c50c4f3b04da84390273988dff007f1ac628e3cb521a8a1ab5819` |
| `cerastream` / amd64 | `2026.9.4` | `f4ce664356c7a37f6433547590d5bf92f0bd1b922d5c32707740e8b63842f433` |

GitHub sources are `CERALIVE/gstreamer-rockchip` release `1.14.4+ceralive.6`
and private `CERALIVE/cerastream` release `v2026.9.4`, with filenames
`<package>_<version>_<architecture>.deb`. Debian control fields independently
confirmed all three identities. The engine declares the canonical
`gstreamer1.0-libuvcsrc` dependency already pinned by this pipeline.

The plugin's platform manifest uses the checksum **computed from the downloaded
archive**, not a copied sidecar or workflow verdict. Its commented Radxa rollback
row survives unchanged; it remains outside `REPOS` and `FIRST_PARTY_APT_PKGS`.
The engine stays app-layer, with unprefixed Debian version and `v`-prefixed
repo-local provenance tag. The catalog was refreshed through `--refresh`, which
correctly reported the old pins stale before they changed; no guard, test or
rollback override was weakened. No image build, flash or new hardware
qualification is implied by this receipt.

Refreshing the catalog exposed unit fixtures that copied live release values
while hardcoding historical `.3`/`.5` scenarios. The fixture setup now fixes
both sides of those historical inputs explicitly; every existing assertion
remains, including `.2` → `.3` engine and `.2` → `.5` plugin downgrade
rejections. The production CLI and workflow step still check real current pins
against the refreshed catalog, independently of these historical fixtures.

## Engine pin serving receipt — 2026-09-17

The engine `2026.9.5` was fetched from the stable APT indexes **before** its image
pin changed, on both architectures:

- `https://apt.ceralive.tv/dists/stable/binary-arm64/Packages.gz`
- `https://apt.ceralive.tv/dists/stable/binary-amd64/Packages.gz`

Each index's `Filename: ./<filename>` resolved against its architecture-qualified
stable directory. Every APT archive was independently hashed with `sha256sum` and
byte-compared with a separate authenticated GitHub release download using `cmp`;
both comparisons reported the files identical.

| Package / architecture | Version | APT SHA-256 = GitHub asset SHA-256 = index SHA-256 |
|---|---|---|
| `cerastream` / arm64 | `2026.9.5` | `367376cd87912880d4af1ebc4d6b2df50314a072b974ce82803ceb94de42e64d` |
| `cerastream` / amd64 | `2026.9.5` | `495fd58d397b6e5833b0ad84f1d4ff640a7bb27488fb2b58f31c89a2c9d40eab` |

GitHub source is private `CERALIVE/cerastream` release `v2026.9.5`, with filenames
`<package>_<version>_<architecture>.deb`. Debian control fields independently
confirmed both identities; the engine still declares `libc6 (>= 2.41)` and the
canonical `gstreamer1.0-libuvcsrc` dependency already pinned by this pipeline.

The stable index was not immediately current at release time. The `apt-reindex`
`repository_dispatch` fired 9 s after the last asset upload and the reindex run
rewrote `Packages.gz` roughly 100 s later, so a read taken inside that window — or
against an edge cache entry, which the object serves with `cache-control:
public, max-age=3600` — still reported `2026.9.4`. That is publication latency plus
caching, not the historical publisher-provisioning gap: the dispatch was delivered,
the run completed successfully, and no manual re-trigger was performed.

The engine stays app-layer, with unprefixed Debian version and `v`-prefixed
repo-local provenance tag. The catalog was refreshed through `--refresh`; no guard,
test or rollback override was weakened. No image build, flash or new hardware
qualification is implied by this receipt.

## Engine pin receipt — 2026-09-21

At the time of this receipt the pipeline selected `cerastream=2026.9.6` on both
architectures and recorded `v2026.9.6` in its repo-local provenance registry;
the current pin is in `manifests/first-party-deb-versions.txt`. Authenticated `gh release view`
and the tag-ref API independently identify the published release and commit
`b3eb2a0767687415401998353337c3413c09fda9`. Both downloaded Debian assets match
their published sidecars and GitHub asset digests; their control fields confirm
`Package: cerastream`, `Version: 2026.9.6` and the respective architecture.
The pipeline's real first-party curl transport also fetched both exact versions
through the stable GPG-verified architecture indexes. `cmp` proved both APT
archives byte-identical to the separate GitHub downloads.

| Architecture | Release asset | Verified SHA-256 |
|---|---|---|
| arm64 | `cerastream_2026.9.6_arm64.deb` | `75cf2ecbd37957b9bf3d5d2091d670cb0a14a035b0aac7d7d12757b3a2518f3a` |
| amd64 | `cerastream_2026.9.6_amd64.deb` | `22fbcd010ab95d767ef4535701888c25d552321f32e2b1e49b130a0e391cf175` |

This release includes the audio-meter, idle-preview and program-session
teardown-ownership fixes (engine PRs #199–#201). A teardown timeout no longer
permits replacement capture to race unresolved native cleanup. The release keeps
the existing published bindings; this is a binary package bump, not an npm bump.

The image does not build cerastream from a sibling checkout. Its exact Debian
version selects a record in the freshly GPG-verified architecture index, and the
fetcher verifies the archive's SHA-256 and Debian control identity. The producer
tag is therefore checked in the producer repository, not with a cross-repository
Git ancestry test. Image-source ancestry separately proves inclusion of required
pipeline changes. The package-contract test pins both architecture selectors and
the provenance tag independently to this release.

All other component pins, the MPP userspace pin and the HDMI-RX profile policy
remain unchanged. This receipt is not a board soak, flash or OTA authorization.

## CeraUI pin receipt — 2026-10-24

This historical receipt selected stable [CeraUI v2026.10.0](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.10.0),
published 2026-10-24T03:42:10Z, tag commit `7c076c1`. Downloaded release assets
independently passed `sha256sum -c`; `dpkg-deb -f` confirmed `Package:
ceralive-device`, the exact version and the respective architecture.

| Architecture | Debian control version | Release asset SHA-256 = authenticated served-release SHA-256 |
|---|---|---|
| arm64 | `2026.10.0-20261024T034043.7c076c1` | `f69f506e85a28ddc7259732faecb33d2d9a3607c5ba195b7733e71176ee3c398` |
| amd64 | `2026.10.0-20261024T034041.7c076c1` | `0a67dc4d0c812c8b6d0a0941875c8353826f364e01c11ed65efe87d8d4aef9bd` |

The live APT index was **not read directly** during this pin update because it
requires mTLS. The existing authenticated publisher and device receipts were
used instead: [apt-worker reindex run 40059391307](https://github.com/CERALIVE/apt-worker/actions/runs/40059391307)
recorded exactly one `KEEP` and one `Verified served release` for each architecture,
with the versions and hashes above, and completed successfully. Its saved
single-build check passed for both architectures. The Rock 5B+ authenticated
`apt-cache policy` receipt showed the arm64 candidate at priority 990 from the
stable CeraLive index. Subsequent Rock and Orange Pi product-upgrade receipts
recorded that exact arm64 version installed, clean dpkg audits and an active
service. Their verification receipts retain the expected pruned package-doc
notices; they do not supply an archive SHA-256. No amd64 device was tested: its
proof is the publisher receipt plus release asset control and digest checks.

Only the guard's authenticated `--refresh --max-age-hours 24` updated the release
catalog. It first reported the two old device pins and provenance stale (exit 1);
the updated pins must pass the 24-hour and ordinary 168-hour checks. No timestamp
was hand-edited, no rollback exception was added, and no size budget changed.
This is not image build, boot, flash or hardware qualification, or OS publication
authorization. OS 2026.10.97 stays private-drill only; stable/beta pointers remain
untouched.

## CeraUI pin receipt — 2026-10-29

This historical receipt selected stable [CeraUI v2026.10.1](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.10.1),
published 2026-10-29T06:43:44Z, tag commit
`81c16be0a0ff842ab73c6ef8d175c411b746a964`. Both Debian assets and their sidecars
were downloaded with `gh release download v2026.10.1 -R CERALIVE/CeraUI` into
a new empty directory outside the repository. Independent `sha256sum` hashes
matched both sidecars (`sha256sum -c`); `dpkg-deb -f` confirmed package
`ceralive-device`, each exact version and its architecture.

| Architecture | Debian control version | Release asset SHA-256 = authenticated served-release SHA-256 |
|---|---|---|
| arm64 | `2026.10.1-20261029T064207.81c16be` | `b90d912e2bff4ff97358e5a3f4364f3d25ca64ebb28ae3cd441aa5515ffc0f5b` |
| amd64 | `2026.10.1-20261029T064208.81c16be` | `30443d551e80b3d75c30f77684a5b3309b6767b5427f765c95534c5f91251657` |

Direct requests to both stable architecture `InRelease` URLs returned HTTP 403;
no mTLS credentials were read and no local index signature was verified.
As in the previous receipt, serving proof comes from the authenticated
[APT Reindex run 40830981528](https://github.com/CERALIVE/apt-worker/actions/runs/40830981528):
`gh run view 40830981528 -R CERALIVE/apt-worker --log` records both exact versions
as `KEEP` and both hashes as `Verified served release`. The successful run signed
both indexes with archive key `3BD975960D38C74A5F06A8044F6501E14003A6B3` and
its post-publish health check reports `Signature OK`, `by-hash OK` for both
architectures, and `Publication metadata checks passed for channel=stable`.

The catalog was generated by authenticated
`python3 ci/check-first-party-pins.py --refresh --max-age-hours 24 --catalog <temporary-file>`
and copied byte-for-byte into the committed catalog. It initially exited 1 for
the two old device pins and registry provenance. Other component evidence and
all other pins remain unchanged; no timestamp was invented, rollback exception
added or size budget changed. Neither architecture was installed or tested on
hardware. This pin change publishes no image or kernel and changes no channel pointer.

## CeraUI pin receipt — 2026-11-06

The previous image pin selected stable [CeraUI v2026.11.1](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.11.1),
published 2026-11-06T23:58:19Z, tag commit
`77fae5eb21d3e6b7125325dcbc4d1fcbe09638a4`. Authenticated release metadata
confirms a published, non-draft, non-prerelease release. Both Debian assets and
their SHA-256 sidecars were downloaded into an empty directory outside the
repository. Independent `sha256sum -c` checks and GitHub asset digests agree;
`dpkg-deb -f` confirms package `ceralive-device`, the exact versions and their
architectures.

| Architecture | Debian control version | Release asset SHA-256 = sidecar SHA-256 = GitHub asset digest |
|---|---|---|
| arm64 | `2026.11.1-20261106T235641.77fae5e` | `7d61d045de202c082373b7d85c8e481e4b58e02425c8a2880b0239087bcf378b` |
| amd64 | `2026.11.1-20261106T235637.77fae5e` | `8d86a82e3ea511b419fe44816bfc84bd4db1faf3f6300f9bfb057f5a67b82fc3` |

The manifest's architecture selectors and repo-local provenance registry name
these exact release assets. The existing package-contract test independently
checks the registry tag and both fetcher-selected package versions.

The committed release catalog remains unchanged. Its authenticated refresh must
be the final commit after the owner decides which prerequisite PRs land before
this branch; its 168-hour lifetime must cover the subsequent release steps.
APT indexes, serving, installation and hardware were not checked for this pin.
No mTLS credentials were read. This receipt is release-asset identity proof,
not image qualification, kernel publication or a channel-pointer change.

## srtla and CeraUI pin receipt — 2026-11-12

At the time, the pipeline selected `srtla=4.2.0` with provenance `srtla.pin: v4.2.0`.
See the [December 5 receipt](#cerastream-and-srtla-pin-receipt-2026-12-05) for the newer sender pin.
The owner also selected stable CeraUI `v2026.11.2`, which changes the UI version
baked into future images. Its tag points to
`31b06d54ff2e338805d84602a292e9dc95d8de2e`; the release was published
2026-11-10T23:58:58Z.

| Architecture | CeraUI Debian version |
|---|---|
| amd64 | `2026.11.2-20261110T235721.31b06d5` |
| arm64 | `2026.11.2-20261110T235725.31b06d5` |

These versions match the actual release asset names and the authenticated
catalog refresh at `2026-11-12T17:50:18.331926+00:00`. The catalog remains exactly
as generated by `python3 ci/check-first-party-pins.py --refresh`. Before either
pin changed, the offline check exited 1 with `STALE` for CeraUI and srtla on
both architectures and in registry provenance. No other component was stale.
The existing package-contract test retains exact equality for the CeraUI tag
and both architecture versions.

Sender [release notes](https://github.com/CERALIVE/srtla-send-rs/releases/tag/v4.2.0)
retain the approximately one-second slower stall-latch readmission limitation;
the physical-device reconnect path is not qualified. The CeraUI PR pinning this
sender in its own CI is separate. No image was built or flashed, and APT serving,
installation and hardware were not checked for this combined pin change.

## Modem lending service: moblink-lend (2026-12-17)

On arm64 the image now carries `moblink-lend` `1.1.0+git202612170157.c5e6aec2`. It lends
chosen modems as extra connections to a Moblink stream that runs on another device.
CeraUI writes its settings and shows its state. amd64 does not get the package.

It is off by default. The unit is enabled by the package, but it has
`ConditionPathExists=/data/moblink-lend/settings` and the image does not bring that file.
Without it only the path unit waits for the marker of the device's stream, and while that
marker exists a small shell loop looks once a second whether it is the device's own stream
or only traffic passed on for others. Only the own stream pauses lending.

- **Source:** [openstreambox/moblink-rust-relay#11](https://github.com/openstreambox/moblink-rust-relay/pull/11)
  at `c5e6aec2912cfce5d0a25e83334b8df95b4db313`. The binary is built with
  `cargo build --locked --release --target aarch64-unknown-linux-musl --bin moblink-lend`,
  stripped, and packed by `packaging/lend/build-deb.sh`, which takes the version and all
  timestamps from the commit.
- **Same rules as the reviewed rebuilds below, without a stock package behind it:** it is
  listed in `manifests/debian-rebuild-debs.txt`, never fetched, and supplied with
  `--first-party-local-debs`. The fetcher accepts only the listed version and bytes and
  fails if the deb is missing on arm64. It locks with origin `first-party-local-override`,
  and the app layer installs and pins it as a runtime package (`RUNTIME_APP_PKGS`).
- **Contents:** one static binary, `moblink-lend.service`, the path and service unit that
  pause lending while the device sends its own stream, a sysusers entry for the service's
  own user, the license and an example settings file. It depends only on `systemd` and
  `passwd`. The maintainer scripts call `systemctl` only on a running system.
- **Tested:** this package on a ROCK 5B+ running an earlier image: installed, lending a 5G
  modem to a test stream, paused and resumed by the marker, and purged. An earlier build of
  the same service lent the modem to two streams at once. No image was built with it yet.

| Package (arm64) | sha256 |
|---|---|
| `moblink-lend_1.1.0+git202612170157.c5e6aec2_arm64.deb` | `448f39393c90a9e8ae2bfe3866fae52169492fa6ae811f78248c80d0c91cb6bc` |

## Reviewed Debian rebuild: NetworkManager +ceralive.2 (2026-12-24)

On arm64 `network-manager` and `libnm0` go from `1.52.1-1+ceralive.1` to `1.52.1-1+ceralive.2`:
the rebuild of the next section plus two patches that bring the device back to a Wi-Fi
network it already knows. `wpasupplicant` stays at `2:2.10-24+deb13u2+ceralive.1`, and
amd64 keeps Debian's packages.

- **A broken handshake no longer shuts a known network out (`0005`).** A WPA handshake that
  breaks off at the edge of range looks like a wrong password. NetworkManager has nobody to
  ask for a new one, so it left the network alone until somebody connected by hand, edited
  the profile or restarted the service. A profile that connected before and still has its
  password now gets the ordinary tries: four, a pause of 300 seconds, then the next four.
  Passwords that never worked, 802.1X accounts and SIM PINs are still not tried again.
- **A WPA2 profile also finds an access point that offers only WPA3 (`0006`).** This is
  upstream's `6b56139c`, released in 1.58.2. Before, the device joined such a network once
  and never again by itself.
- **Source:** openstreambox/modem-stack at `7d970ce69638d413ca79c3d9c3900d50161c2328`, one
  commit on top of `74e07fa8652a1d629502a58098a501163739995c`, the source of `+ceralive.1`.
  In the package it adds the two patches and their lines in `patches/series`. Built the
  same way against the same Debian snapshot, `20261201T023649Z`.
- **Against `+ceralive.1`:** the same file lists, conffiles, maintainer scripts and
  relations, apart from the version. Of the 19 programs, libraries and plugins 16 hold the
  same bytes, not counting the references to their debug files. The code differs in the
  daemon and in one function of `libnm` (`nm_setting_wireless_ap_security_compatible`, for
  `0006`). In `nm-initrd-generator` only line numbers differ.
- **Tests of these two packages:** an arm64 virtual machine with simulated radios, first
  with `+ceralive.1`, then after an upgrade with `dpkg`. With `+ceralive.1` the device was
  not back within the 60 seconds watched, neither after a broken handshake nor, on the
  WPA3-only network, after a loss of 45 seconds. After the upgrade it was back by itself
  2.4 seconds after handshakes got through again (263 seconds when four tries had failed
  before that), and 14 seconds after the WPA3-only access point returned. The saved
  networks were untouched, hotspot and address sharing worked, and a password that never
  worked was still given up.
- **Ordering:** `1.52.1-1+ceralive.1` < `1.52.1-1+ceralive.2` < `1.52.1-2`, so a later Debian
  upload outranks this rebuild too.
- **Supplied, locked and pinned** under the same rules as `+ceralive.1`.

| Package (arm64) | sha256 |
|---|---|
| `network-manager_1.52.1-1+ceralive.2_arm64.deb` | `8b99e4cfe6b1af58b06970ae629e393cd4271ec127cf230fdce659391673f52c` |
| `libnm0_1.52.1-1+ceralive.2_arm64.deb` | `e771dd4064b9781e0e4bee5e20ee06df70e6450730317eabc5811589adfedea4` |

## Reviewed Debian rebuilds: NetworkManager and wpa_supplicant +ceralive.1 (2026-12-14)

On arm64 the image now carries `network-manager` and `libnm0` `1.52.1-1+ceralive.1`
(since replaced, see the section above) and `wpasupplicant` `2:2.10-24+deb13u2+ceralive.1`
in place of trixie's `1.52.1-1` and `2:2.10-24`.
They let NetworkManager's `Reapply` change the BSSID of an active Wi-Fi
station and move it to that BSS without dropping the connection. CeraUI's Wi-Fi roaming
`steer` level is the only caller, and it is off by default. These packages have no flag
of their own. Stock `Reapply` behaves as before for every caller that does not change
`bssid`. amd64 keeps Debian's packages.

The wpa rebuild sits on trixie-security's `2:2.10-24+deb13u2` (DSA-6715-1, 2026-12-12),
which the image's Debian snapshot does not have yet. So the image also gets the fixes of
both security updates. From `deb13u2`: in AP mode, DPP GAS requests are discarded when
there is no global DPP context (CVE-2026-149800), and two corrections to the EAP-FAST PAC
file path check (Debian bug 1157058). From `deb13u1`: `wpa_config_write` no longer follows
symlinks (TEMP-1148985 in the Debian security tracker), and the PMKSA cache lookup checks
the network and AKM (CVE-2026-78807).

- **Source:** openstreambox/modem-stack `osb/roaming-r0`: NetworkManager at
  `74e07fa8652a1d629502a58098a501163739995c` and wpa at
  `9c64e82991bbba248143f9d40db9a9d40f2935f5`, on top of `osb/release/v1.4.0-osb1`.
  It rebuilds Debian's own sources (pinned in `packaging/upstream-pins.yaml`: trixie's
  NetworkManager `1.52.1-1` and trixie-security's wpa `2:2.10-24+deb13u2`)
  with four NetworkManager patches (`0001` to `0004`) and the wpa series `0020` to `0028`
  after Debian's patches. Built for arm64 with the modem-stack `build-stack.sh` path
  against the Debian snapshot this image uses, `20261201T023649Z`. Two wpa builds from
  that commit gave byte-identical debs.
- **Not Debian packages and not first-party apps:** they are listed in
  `manifests/debian-rebuild-debs.txt` (package, version, architecture, sha256), not in
  `FIRST_PARTY_APT_PKGS`, and are never fetched. A build supplies them with
  `--first-party-local-debs` of `ci/build-hardware-candidates.sh`, or with
  `CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR` for `./build`. The fetcher accepts them only at
  the listed version and bytes and fails if one is missing for the target architecture,
  also when no directory is given at all. The manifest header names the two variables with
  which a build on the stock packages opts out. They lock with origin
  `first-party-local-override`, and the app layer installs and pins them as runtime
  packages (`RUNTIME_APP_PKGS`), the same way it installs `libmm-glib0`.
- **Against stock** (wpa against `2:2.10-24+deb13u2`): the same file lists, conffiles
  with the same content, the same maintainer scripts and the same Depends, Breaks,
  Replaces and Provides, apart from the version. The upgrade from stock is a plain `dpkg -i`, with no
  `--allow-downgrades`.
- **Tests at that source:** the modem-stack package contract upgrades stock to these
  debs and passes on arm64. Its daemon smoke cannot start NetworkManager under
  qemu-user (a netlink platform assertion), so the daemons were checked on hardware.
  On an arm64 board these debs installed over stock by way of the previous wpa rebuild
  (`2:2.10-24+deb13u1+ceralive.1`, the same patch series). Conffiles stayed unchanged and
  `dpkg -V` was clean. The hotspot served a client, a Wi-Fi uplink on a second adapter
  worked, and the board restored to stock exactly.
- **BSSID moves on hardware:** 49 moves through `Reapply` between channel 1 and channel 11,
  with ARP probes every 100 ms. With this rebuild 24 of 26 kept the connection, with the
  previous one 22 of 23, so this sample shows no difference between the two. In a series
  that alternated them, the median gap was 1.8 s and 2.3 s. The three lost moves all
  went to the same access point adapter, where authentication or association timed out.
- **Ordering:** `1.52.1-1` < `1.52.1-1+ceralive.1` < `1.52.1-2` and
  `2:2.10-24+deb13u2` < `2:2.10-24+deb13u2+ceralive.1` < `2:2.10-24+deb13u3`, so a
  later Debian upload outranks this rebuild. In the default image the app layer's
  priority 1001 pin on the installed version still holds these exact bytes. A build with
  `CERALIVE_IMAGE_APT_SOURCE=1` replaces that pin with the single image apt source
  (`mkosi/runtime/image-apt-source.sh`), so there a newer version that source serves
  installs like any other update, and other sources stay refused.
  A Debian stable or security upload for either source means a rebuild on that
  upload and a bump here.

| Package (arm64) | sha256 |
|---|---|
| `network-manager_1.52.1-1+ceralive.1_arm64.deb` | `422fea1d679e98b70e7d43e1f5c5d993fc8789934bfefdab3d7324c860f84844` |
| `libnm0_1.52.1-1+ceralive.1_arm64.deb` | `49aa455b378a68d39e627be7a847fdbc17099d13763d01a03152893de4cae4ce` |
| `wpasupplicant_2.10-24+deb13u2+ceralive.1_arm64.deb` | `16011666873f1212579c155314e7310ff92fd49cfedae6949ffed908c1deb9dc` |

## Image 11 CeraUI train (2026-12-20)

The first image 11 candidate carries CeraUI from an integration train, supplied
with `--first-party-local-debs`. The `ceralive-device` rows in
`manifests/first-party-deb-versions.txt` stay at CeraLive's 2026.12.0, so they
don't name the build. The fetch holds the supplied file to the arm64
`ceralive-device` row in `manifests/first-party-local-sha256.txt` (see
[Reviewed local packages](#reviewed-local-packages)). That row names the build
the image carries now; the hash below is the first candidate's.

- **Source:** commit `0f7854145a91007ab8e5c601438982ade8cf8ae9` in
  [openstreambox/CeraUI](https://github.com/openstreambox/CeraUI/tree/osb-int-20261220.1),
  tag `osb-int-20261220.1`, branch `osb/image-11`.
- **Engine contract:** the package depends on `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. The engine pin below meets both.

| Package (arm64) | sha256 |
|---|---|
| `ceralive-device_2026.12.1-20261219T171939.0f785414_arm64.deb` | `a69a7b5204ad03a66c882a3103d1ef0342694bb513e776b20fdf34a608124f45` |

## Image 11 CeraUI, third candidate (2026-12-20)

The third image 11 candidate replaces the CeraUI build of the second one. The
version pins stay where the section above describes them. The build is held by its
row in `manifests/first-party-local-sha256.txt`.

- **Source:** commit `24ea9d5a3e2c17e60ae7ca3b9927a80364a3fbb7`, 23 commits after the
  second candidate's `705ea498d6`, which is an ancestor.
- **What changed:** Start and Stop settle on evidence from the engine after its
  connection was lost: a lost Start stays owed until its session is seen or the
  engine is replaced, a Stop that lost the engine recovers, and the HUD and System
  Logs show an unconfirmed stream as such. Start is refused while the manual OS
  updater runs.
- **Engine contract:** the package depends on `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. The engine pin below meets both.

| Package (arm64) | sha256 |
|---|---|
| `ceralive-device_2026.12.1-20261220T150447.24ea9d5a_arm64.deb` | `c58f3721df576930fd5475c252fccd113d328fcf1c4368cacbba9f03c935fd25` |

## Image 15 CeraUI (2026-12-25)

The arm64 device package uses commit `0351875b43cc02003bff1ac53f265375e42c9ac5`.
It lets the right password in while another device is guessing, keeps the box
running while a lost stream or camera is brought back, takes the encoder's
video only from the box itself and explains passwords, APN and stream keys in
plain words. Restarting a modem asks first unless the sender reports another
working link. The sender and kernel pins stay unchanged.
The build uses the same container recipe as image 14.

| Package (arm64) | sha256 |
|---|---|
| `ceralive-device_2026.12.1-20261225T084102.0351875b4_arm64.deb` | `f897c5eab5e9aa7308313e369196281cf46b4194d13854e4aee559ff0108894b` |

## Downstream engine rebuild 2026.12.0+osb9 (2026-12-25)

The arm64 engine uses commit `6e0d96629e863f1f0e2301358224ae654cd586f4`,
on `+osb8`'s `e132347b6ef76491a780b24bd4044a052a2e6066`.
A Start tries every connected camera and closes it again. A USB camera in
H.264 can need longer than 0.25 s to close, and the Start was refused. The
engine now waits up to 3 s more and goes on as soon as the camera is closed.
The build uses the same recipe as `+osb8` with the commit time as
`SOURCE_DATE_EPOCH`.
The package order is `2026.12.0+osb8 < 2026.12.0+osb9 < 2026.12.1`.
The amd64 package remains at `2026.12.0`.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb9_arm64.deb` | `8e7cab81d93f87199120853e26f61239f4ee3e59a3a07f2c62e518123675d0bb` |

## Downstream engine rebuild 2026.12.0+osb8 (2026-12-25)

The arm64 engine uses commit `e132347b6ef76491a780b24bd4044a052a2e6066`.
Live changes on a backup camera preserve the intended layout, including
after rollback while both cameras are waiting to rejoin. The build uses
the same recipe as `+osb7` with the commit time as `SOURCE_DATE_EPOCH`.
The package order is `2026.12.0+osb7 < 2026.12.0+osb8 < 2026.12.1`.
The amd64 package remains at `2026.12.0`.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb8_arm64.deb` | `a04598c6abe5837937d0d35be38a7948b8374a00e7346c53bb131021c6856ce2` |

## Image 14 CeraUI (2026-12-25)

The version pin stays; the build is held by its row in
`manifests/first-party-local-sha256.txt`. The same image takes the engine
`+osb7`, the sender osb7 and the kernel `+osb4`.

- **Source:** commit `549029e546df921c2e89be7f91a9dc97d6b94fca`,
  on [image 13](#image-13-ceraui-2026-12-24)'s `490762d7d53b27c0851ebbe84186fcd288b3edd0`.
- **What changed:**
- modems: a modem that comes back, on another port or with a new number, is
    dialled again by itself, also during a stream; a returning SIM gets its stored
    APN and attach setting again;
  - hotspot: the page and the camera ports answer over the hotspot while a cable
    is in, and "Turn Off" asks first;
  - cameras: the shown SRT address carries the stream id the ingest asks for; the
    page says at once that a network camera is away; saved size and frame rate
    stay when an HDMI camera sends another mode for a while;
  - start: a Start waits for a modem that is being set up, start at boot waits for
    the first link and the receiver, and a refusal by the receiver is named;
  - Wi-Fi: a saved network can move to another adapter, and a network's own
    sign-in page opens from its row;
  - page: smaller first load, reconnects at once after a lost link, keeps typed
    values, sliders and switches as the operator set them, and starts in the
    phone's language;
  - updates: an ordinary curl library update no longer restarts the whole box, and
    after a fall-back to an image before 2026.12 streams and update checks work
    again.
- **Build:** the same container recipe as image 12's, from a clean clone of that
  commit.
- **Engine contract:** the package depends on `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. The engine pin below meets both.

| Package (arm64) | sha256 |
|---|---|
| `ceralive-device_2026.12.1-20261224T224657.549029e54_arm64.deb` | `b6c460624ba27f11d7964dc58e54159f7093b2097cc7b7551ba89b2b204e64bf` |

## Image 13 CeraUI (2026-12-24)

The image after 12 replaces the CeraUI build of the
[test candidate after image 12](#test-candidate-after-image-12-2026-12-22),
which image 12 also shipped. The version pin stays; the build is held by its row in
`manifests/first-party-local-sha256.txt`. The same image takes the ModemManager
rebuild `+osb5` and MediaMTX 1.23.0, whose new log lines this CeraUI reads.

- **Source:** commit `490762d7d53b27c0851ebbe84186fcd288b3edd0`, 34 commits after
  `9a22a0f4826cf767b66532f8be25807a7b424990`, which is an ancestor.
- **What changed:**
  - Page: it loads in 30 files instead of 116 and gets through a slow hotspot
    without the failure screen; the sign-in page stays connected, and pages stay
    connected when the clock steps forward.
  - Updates page: it says when the device goes back to the previous version, and
    promises that version only when it is there.
  - Modems: a replugged modem's stored settings are read at once, and the page
    sends nothing before they are there. A modem whose connection died during a
    stream, was left disabled or never started is dialled again, and a box's first
    AT&T or T-Mobile SIM gets its own APN. The reconnect owed after a network
    scan is dropped only when the modem reports its own profile up, on a reading
    newer than the scan.
  - Going live: a missing camera, microphone or network, or a modem without data,
    is named before the start.
  - Camera gateway: the log lines of MediaMTX 1.23 are read, next to the old ones.
- **Build:** the same container recipe as image 12's, from a clean clone of that
  commit.
- **Engine contract:** the package depends on `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. The engine pin below meets both.

| Package (arm64) | sha256 |
|---|---|
| `ceralive-device_2026.12.1-20261224T043221.490762d7d_arm64.deb` | `a7f21f3e769ec8564d1c4cdb4230ea1367b2d4eb868f7722ff752b0f71e60f34` |

## Test candidate after image 12 (2026-12-22)

A bench test build, not a release. It takes image 12 and replaces two packages:
the engine below, and the CeraUI build of
[image 12](#image-12-ceraui-2026-12-21). The version pin of CeraUI stays; the
build is held by its row in `manifests/first-party-local-sha256.txt`.

- **Source:** commit `9a22a0f4826cf767b66532f8be25807a7b424990`, on image 12's
  `2b3c7ab97fb86b9f30bbe54c84a6e478cde60346`.
- **What changed:** the preview meter reads "Meter unavailable" until a level
  arrives, and "Silent" only for measured silence; a stream whose number and id
  arrive in different frames is one stream, so an acknowledged silence or a
  chosen source is kept; a USB restart checks the device again after reading its
  state and after a failed give-back; and the start-up cleanup removes only temp
  files with a valid name.
- **Build:** the same container recipe as image 12's, from a clean clone of that
  commit.
- **Engine contract:** the package depends on `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. The engine pin below meets both.

| Package (arm64) | sha256 |
|---|---|
| `ceralive-device_2026.12.1-20261222T174252.9a22a0f4_arm64.deb` | `eac8a39bb29f648004bf34d7e3fef7de09b9ebaa0c83544f60ec105a5d3ea1b3` |

## Downstream engine rebuild 2026.12.0+osb7 (2026-12-25)

On arm64 the image now selects `cerastream` `2026.12.0+osb7`. amd64 keeps
CeraLive's `2026.12.0`. It is the `+osb6` build below plus these fixes:

- memory: freed video buffers go back to the system, so the engine no longer
  grows with every stream;
- camera over SRT: a pause between two dials of a camera app that is away;
- links: the engine asks the local sender again every few seconds while nobody
  answers, so the stream returns sooner after all links were gone;
- settings: a change applied while the camera or the receiver is away keeps the
  stream; one that needs the missing main camera of a picture in picture, or
  that comes while the network camera on air sends nothing, is refused;
- USB cameras: the chosen camera stays on air when its twin returns or another
  one turns up in its place, is followed to a new port, gets more time to come
  back, and opens at a size it has in a 480p stream;
- sound: the microphone stays whole at a long audio delay.

- **Source:** commit `7ea8797a32afd05bf9218d0cf3b9d38b5ca486a1`, on
  `+osb6`'s `31bc56086214ecde4152548c16fa58f128c86502`.
- **Build:** the same recipe as `+osb1`, with `SOURCE_DATE_EPOCH` set to the
  commit time.
- **Ordering:** `2026.12.0+osb6 < 2026.12.0+osb7 < 2026.12.1`.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb7_arm64.deb` | `a946a9b4a05c6f8ef46e2c49626053c8a39d00bc0a23fd896c525a85686d934f` |

## Downstream engine rebuild 2026.12.0+osb6 (2026-12-22)

On arm64 the image selected `cerastream` `2026.12.0+osb6`. amd64 keeps
CeraLive's `2026.12.0`. It is the `+osb5` build below plus these fixes:

- encoder: the burst when a picture returns after black is bounded, black is told
  from a still picture before the encoder rests, live keyframe asks are limited,
  and the controller's target is kept across a rest;
- start: the wait for the device providers is bounded, so the engine comes up
  when PipeWire does not answer;
- meter: an idle engine that lost PipeWire restarts itself once it has been up
  long enough.

- **Source:** commit `31bc56086214ecde4152548c16fa58f128c86502`, eight commits on
  `+osb5`'s `91d5b79031ba54615917041111c552f507228819`. IPC `SCHEMA_VERSION` is
  unchanged at `0.32.0`. Between the two commits nothing under `.github` or `ci`
  changed, nor did `Cargo.lock`. The engine crate only turns on rustix's `time`
  feature.
- **Build:** the same recipe as `+osb1`, with `SOURCE_DATE_EPOCH` set to the
  commit time (`1797921045`).
- **Package check:** the `+osb1` install check against the image runtime pins,
  with `cerastream --version` printing `2026.12.0+31bc560`.
- **CeraUI contract:** CeraUI requires `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. This package meets both.
- **Ordering:** `2026.12.0+osb5 < 2026.12.0+osb6 < 2026.12.1`.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb6_arm64.deb` | `781f26bfe6cf502717b2669d06b6605300d8c18e301a75dd8b1d0336663096bd` |

## Image 12 CeraUI (2026-12-21)

Image 12 replaces the CeraUI build of the third image 11 candidate. The version
pins stay where the [Image 11 CeraUI train](#image-11-ceraui-train-2026-12-20)
section describes them. The build is held by its row in
`manifests/first-party-local-sha256.txt`.

- **Source:** commit `2b3c7ab97fb86b9f30bbe54c84a6e478cde60346`, one commit on
  `e46276455253`, a merge of `5f0370ee5b` with `e232467373`. It is 15 commits
  after the third candidate's `24ea9d5a3e`, which is an ancestor.
- **What changed:** the audio backend is PipeWire only, and a restored marker
  that names a backend no longer offered is dropped; the restart carrying hold is
  skipped only on the previous backend's measured idle proof or when it left no
  marker; a notice shows while the audio source delivers no sound and ends with
  its stream; a chosen silence is bound to the engine stream it was chosen for,
  which ends on a new session, stream or attempt number or an idle frame, and a
  switch reply that arrives after its stream ended or after a later request was
  answered no longer counts;
  a returning SRT camera gets time before the restart; an autoconnect hold counts
  as ended when the modem has left; an FM350 configuration timeout is treated as
  the restart it starts; and journal temp files a killed process left behind are
  removed.
- **Build:** the same container recipe as the image 11 builds, from a clean clone
  of that commit.
- **Engine contract:** the package depends on `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. The engine pin below meets both.

| Package (arm64) | sha256 |
|---|---|
| `ceralive-device_2026.12.1-20261221T125631.2b3c7ab9_arm64.deb` | `19b4f67ff33709cab5983082b27f07b9e7c0aa3948a606824f35731635be1c01` |

## Downstream engine rebuild 2026.12.0+osb5 (2026-12-21)

On arm64 the image selected `cerastream` `2026.12.0+osb5`. amd64 keeps
CeraLive's `2026.12.0`. It is the `+osb4` build below plus these fixes:

- bitrate: the rate grows only on a stream that fills its target, where a stream
  at half its target counts as filled; a raised target is credited only after the
  stream filled it, and nothing grows while the stream is held back;
- meter: a stopped sole source is reopened while idle, the reopen is decided on
  the current node state, and an idle source counts as running only when PipeWire
  is known to run its capture;
- network input: picture and sound are kept when a sender changes its tracks, and
  a replaced decoder is closed before its track is followed;
- audio: the ALSA clock adapter passes the RK3588 audit, and an admitted
  capssetter is still judged;
- stop: a stop in progress is not reported as a stalled stream.

- **Source:** commit `91d5b79031ba54615917041111c552f507228819`. Every change of
  `+osb4`'s `f9c085a860314b54ae89b9eab90c4c2ab5fbbf3d` is in it as an equivalent
  commit; the two branch from `2d84937b`, so `f9c085a8` is not an ancestor. IPC
  `SCHEMA_VERSION` is unchanged at `0.32.0`. Between the two commits nothing under
  `.github` or `ci` changed, nor did `Cargo.toml` or `Cargo.lock`.
- **Build:** the same recipe as `+osb1`, with `SOURCE_DATE_EPOCH` set to the
  commit time (`1797830902`).
- **Package check:** the `+osb1` install check against the image runtime pins,
  with `cerastream --version` printing `2026.12.0+91d5b79`.
- **CeraUI contract:** CeraUI requires `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. This package meets both.
- **Ordering:** `2026.12.0+osb4 < 2026.12.0+osb5 < 2026.12.1`.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb5_arm64.deb` | `312160eb1c03b6dd415531d88d4c6abb2f1f0b97340e882beb27929ae871bf8b` |

## Downstream engine rebuild 2026.12.0+osb4 (2026-12-20)

On arm64 the image selected `cerastream` `2026.12.0+osb4`. amd64 keeps
CeraLive's `2026.12.0`. It is the `+osb2` build below plus these fixes:

- bitrate: an interrupted line or a pause of the input is told apart from a full
  line, the rate resumes from the last live value after standby, and the send
  buffer threshold follows the session's latency and packet size;
- egress: media carries its production time, only what is late is dropped, and the
  backlog after a hold is released in steps the line can carry;
- sound: embedded audio is queued so a paused feed can't freeze the program, a
  program source that stopped in PipeWire is reopened, and ALSA drift past 200 ms
  is re-anchored instead of slewed;
- meter: a PipeWire source is judged by its latest node answer, and zero-filled
  buffers from a stopped source count as no delivery;
- stop: an end of stream confirmed only after the 1.5 s cutoff still releases the
  session, where it used to stay fenced until the watchdog restarted the engine.

- **Source:** commit `f9c085a860314b54ae89b9eab90c4c2ab5fbbf3d`, which has
  `+osb2`'s `240032763bcf8973f068f3070856ae7952926a93` as an ancestor. IPC
  `SCHEMA_VERSION` is unchanged at `0.32.0`. Between the two commits nothing under
  `ci` changed, nor did `Cargo.toml` or `Cargo.lock`. The release workflow is the
  same, and the CI workflow differs in one line.
- **Build:** the same recipe as `+osb1`, with `SOURCE_DATE_EPOCH` set to the
  commit time (`1797783005`).
- **Package check:** the `+osb1` install check, with `cerastream --version`
  printing `2026.12.0+f9c085a`.
- **CeraUI contract:** CeraUI requires `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. This package meets both.
- **Ordering:** `2026.12.0+osb2 < 2026.12.0+osb3 < 2026.12.0+osb4 < 2026.12.1`.
  `+osb3` was a bench build without the stop fix and never belongs on an image.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb4_arm64.deb` | `77ecc0fc84baf5c6e1db95baa7a09c6c031fc7c1c8dde04f33dc4e3f3ea6aab5` |

## Downstream engine rebuild 2026.12.0+osb2 (2026-12-19)

On arm64 the image selected `cerastream` `2026.12.0+osb2`. amd64 keeps
CeraLive's `2026.12.0`. It is the `+osb1` build below plus the audio meter
fixes: the PipeWire meter and probe sources end with EOS before release, a
stalled capture open no longer holds the meter, the meter source is re-probed
with a fresh sidecar after an HDMI reconnect, and a quarantined release is
judged by when it actually reached NULL.

- **Source:** commit `240032763bcf8973f068f3070856ae7952926a93`, which has
  `+osb1`'s `c61ab56ea97762bc5ecd8a4e25e9244bba5b90c9` as an ancestor. IPC
  `SCHEMA_VERSION` is unchanged at `0.32.0`. Between the two commits nothing
  under `.github` or `ci` changed, and `Cargo.lock` only lists `gstreamer-base`
  as one more dependency of the engine crate.
  It is on branch `osb/release/image-11` of
  [openstreambox/cerastream](https://github.com/openstreambox/cerastream/tree/osb/release/image-11).
  The tag `v2026.12.0+osb2` there marks the earlier commit `11086a16`, not the
  source of this package.
- **Build:** the same recipe as `+osb1`, with `SOURCE_DATE_EPOCH` set to the
  commit time (`1797696151`).
- **Package check:** the `+osb1` install check, with `cerastream --version`
  printing `2026.12.0+2400327`.
- **CeraUI contract:** CeraUI requires `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. This package meets both.
- **Ordering:** `2026.12.0+osb1 < 2026.12.0+osb2 < 2026.12.1`.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb2_arm64.deb` | `ef59af4810181c8b0dee91a8a0d14ae4387e76e3c8a3d245f33904932163a856` |

## Downstream engine rebuild 2026.12.0+osb1 (2026-12-19)

On arm64 the image selected `cerastream` `2026.12.0+osb1`. amd64 keeps
CeraLive's `2026.12.0`. The build is CeraLive's v2026.12.0 plus the 16 commits
merged on its main branch after the tag (control, preview and plugin lifetime
fixes and the adaptive bitrate recovery), and five engine fixes on top:

- bitrate: the adaptive balancer no longer rises or holds back a cut while the
  link is congested, and an adaptive increase at the floor is vetoed while the
  emergency threshold holds;
- egress: a socket the stall detector holds survives a short cut, and a held
  socket is probed so a returning uplink releases the hold.

- **Source:** commit `c61ab56ea97762bc5ecd8a4e25e9244bba5b90c9`, 21 commits
  after tag v2026.12.0, which is an ancestor. IPC `SCHEMA_VERSION` is `0.32.0`,
  the same as in 2026.12.0, and `Provides` and `Depends` match the upstream
  package exactly.
- **Build:** the release workflow's own build, GLIBC floor, packaging and smoke
  steps for arm64, run twice in a Trixie arm64 container from a dated Debian
  snapshot with `SOURCE_DATE_EPOCH` set to the commit time. The two packages are
  identical. The smoke step's `dpkg-deb -c | grep -q` was run as
  `grep >/dev/null`, because `grep -q` exits on the first match and the listing
  then dies of SIGPIPE under `pipefail`. The check itself is the same.
- **Package check:** in a clean Trixie arm64 container it installs with
  `libsrt1.5-ceralive` and `gstreamer1.0-libuvcsrc`, `cerastream --version`
  prints `2026.12.0+c61ab56`, nothing is missing from `ldd`, and the
  `fallbackswitch`, `interaudiosrc` and `interaudiosink` elements load. A
  downgrade to the upstream 2026.12.0 package, the upgrade back, a remove, an
  install over the left configuration and a purge each leave the expected
  package and binary, and an edited `/etc/cerastream.toml` is kept.
- **CeraUI contract:** CeraUI requires `cerastream (>= 2026.12.0)` and
  `cerastream-ipc-1`. This package meets both.
- **Ordering:** `2026.12.0 < 2026.12.0+osb1 < 2026.12.0+osb2 < 2026.12.1`, and
  `2026.12.0-1 < 2026.12.0+osb1`. The pin-currency check compares it with the
  `2026.12.0` release it was built from, the same release amd64 pins.
- **Not on apt.ceralive.tv:** supplied with `--first-party-local-debs` under
  the same rules as the sender rebuilds below.

| Package (arm64) | sha256 |
|---|---|
| `cerastream_2026.12.0+osb1_arm64.deb` | `afee1dbae40457af4c9403ed6db040e63a84d41276bb2e4d1fad951ef87e593f` |

## Downstream srtla sender rebuild on 4.3.0, osb7 (2026-12-25)

On arm64 the image now selects `srtla` `4.3.0+git20261224.25908c6.osb7`:
the osb5 build below plus these fixes:

- the first link that is back carries the stream at once;
- a registration that got no answer is asked again;
- a late acknowledgement of the previous session is not counted, and a resend the
  receiver already has is not logged;
- a link the receiver has no address for no longer blocks a reload of the others.

- **Source:** commit `25908c61eed584183c3a771a4c03b5eb39c61577`,
  which the version names.
- **Build:** osb5's recipe, offline, twice, with identical packages.
- **Ordering:** `4.3.0+git20261218.e4fa335.osb5 < 4.3.0+git20261224.25908c6.osb7 < 4.3.1`.

| Package (arm64) | sha256 |
|---|---|
| `srtla_4.3.0+git20261224.25908c6.osb7_arm64.deb` | `cad4f2c9edb2be28a2f6385c0ebc785d5e3c962a80b8149d8d3fd8e4e1c23a9e` |

## Downstream srtla sender rebuild on 4.3.0, osb5 (2026-12-19)

On arm64 the image selected `srtla` `4.3.0+git20261218.e4fa335.osb5`, the
fork's sender on CeraLive's v4.3.0. amd64 keeps CeraLive's `4.3.0`. Both
architectures now carry the same upstream release, where arm64 was a 4.2.0
rebuild before. The `+osb2` changes below are part of this build. It adds 95
commits on top of tag v4.3.0, which is an ancestor, so nothing in 4.3.0 is lost.
In broad groups:

- reload: joining newly added uplinks without blocking forwarding, keeping a
  delivering link until its successor delivers, and resending a removed link's
  unreported packets on the others;
- stall detection: a path that dies while its link stays associated is judged
  on SRT ACK evidence and the path RTT, with bounded in-transit allowance;
- fresh uplinks: data probes hold them until they prove delivery, and they get
  a start window after registration;
- registration: group checks, `REG_NGP` re-registration and a bounded REG3 wait
  for a join, plus revocation of REG3 grants when the group is gone;
- `--receiver-ipv6` to pin an IPv4 and IPv6 receiver pair, and the bind map
  applied to each link reported in its sample.

- **Source:** tag `v4.3.0+git20261218.e4fa335.osb5` on
  [openstreambox/srtla-send-rs](https://github.com/openstreambox/srtla-send-rs)
  at `d39419954d49d633ab4feb928a6ff82a484efe90`. The version names the last code
  commit, `e4fa335`; the tagged commit on top only sets the crate version in
  `Cargo.toml` and `Cargo.lock`.
- **Tests at that commit:** release build, fmt, clippy, the test suite, loom,
  the Miri subset, cargo-audit and cargo-deny all pass.
- **Build:** the Bookworm arm64 recipe of the `+osb1` receipt below, offline,
  twice. The two packages and executables are identical. Highest imported glibc
  symbol version: `GLIBC_2.34`.
- **On hardware:** `srtla_send -v` prints
  `4.3.0+git20261218.e4fa335.osb5 [srtla_send]` on a ROCK 5B+, and this package
  passed the sender's bonding and recovery runs there.
- **CeraUI contract:** command line, capability document, stats file, control
  socket and the reload interface are those of 4.3.0, with additions only.
- **Ordering:** `4.3.0 < 4.3.0+git20261218.e4fa335.osb5 < 4.3.1`. The
  pin-currency check compares it with the `4.3.0` release it was built from, the
  same release amd64 pins, so the provenance registry still names one sender
  release.
- **Not on apt.ceralive.tv:** supplied with `--first-party-local-debs` under
  the same rules as `+osb1`.

| Package (arm64) | sha256 |
|---|---|
| `srtla_4.3.0+git20261218.e4fa335.osb5_arm64.deb` | `500694e11cb154bb49f6800a92c4bd1998c37a66ba14d086d693956f88e6431f` |

Executable `usr/bin/srtla_send`:
`7c19b80364fca7451eb8f5ae5f186a4c05b20f48eca0102792bf9ae82fbc6d2c`.

## Downstream srtla sender rebuild +osb2 (2026-11-30)

Until the osb5 receipt above, arm64 selected `srtla` `4.2.0+osb2`: the `+osb1` sender below
plus two more fork changes.

- [openstreambox/srtla-send-rs#18](https://github.com/openstreambox/srtla-send-rs/pull/18)
  installs the SIGHUP, SIGTERM and SIGINT handlers in `main`, before the sender
  publishes its stats file or opens the control socket or the SRT listener.
  Every earlier sender published those first and caught signals only after uplink
  setup, so a stop or a reload in that window killed it by signal and left a stale
  stats file. A SIGTERM or SIGINT during uplink setup now cancels the setup.
  Stated limit: a hostname lookup already running on the blocking pool, or the
  synchronous read of the IP list, can still hold a startup SIGTERM until it
  returns (up to the resolver timeout). The exit is then clean but late.
- [openstreambox/srtla-send-rs#19](https://github.com/openstreambox/srtla-send-rs/pull/19)
  moves the receiver hostname lookups that a reload needs for new sockets off the
  packet loop. Before, a reload that added or re-created a link resolved the
  hostname inside the event loop, once per new socket, so every link already
  sending stopped until the resolver answered (about 10 s per socket with a
  silent resolver at glibc defaults). The lookups now run on a separate thread
  and the reload applies when they answer. Everything else keeps the old order:
  a SIGHUP that arrives during the lookups is read after that reload, and
  re-homing waits for it. A reload with no new socket, or to an IP literal,
  applies at once. A link added while DNS is down still fails as before; the rest
  of the bond keeps streaming.

- **Source:** openstreambox/srtla-send-rs `osb/release/v4.2.0-osb2` at
  `2cf38b809570f676c5423066e8a0e4d634edda8b`: `osb/release/v4.2.0-osb1`
  (`0ae0dceb`), then srtla-send-rs#18 (head `85f687df`) and srtla-send-rs#19
  (head `b8b5ae44`, stacked on the first) as a fast-forward, and one commit that sets the crate version to
  `4.2.0+osb2`. The dependency closure is 4.2.0's.
- **Tests at that commit:** `cargo fmt --check` clean;
  `cargo test --workspace --features test-internals` 795 pass and 2 fail, the
  2 being `device_binding::a_failed_flush_*`, which fail the same way on the
  base on that host; the release version and deb ordering contract scripts pass.
- **Build:** the `+osb1` recipe below with only the source pin, release tag name
  (`v4.2.0+osb2`) and output file name changed. In the same session a control
  rebuild of v4.2.0 matched the release deb exactly, and a second build of
  `+osb2` matched the first.
- **Against 4.2.0's deb:** paths, modes, ownership and timestamps are
  identical. `DEBIAN/control` differs in `Version` and `Installed-Size` (5000 to
  5168), and `/usr/bin/srtla_send` differs. Under user-mode emulation with the
  build's arm64 libc, `srtla_send -v` prints `4.2.0+osb2 [srtla_send]` and
  `--capabilities-json` equals `+osb1`'s apart from `version`.
- **CeraUI contract:** command line, capability document, stats file, control
  socket and the reload interface (`SIGHUP` with the ips file and bind map) are
  unchanged. Only the timing changes: signals are caught earlier, and a reload
  that needs a lookup applies when the lookup answers instead of blocking the loop.
  Not yet run on hardware with this package; the image's own acceptance run
  covers it.
- **Ordering:** `4.2.0+osb1 < 4.2.0+osb2 < 4.2.1`; the pin-currency check
  compares it with the `4.2.0` release it was rebuilt from.
- **Not on apt.ceralive.tv:** supplied with `--first-party-local-debs` under
  the same rules as `+osb1`.

| Package (arm64) | sha256 |
|---|---|
| `srtla_4.2.0+osb2_arm64.deb` | `f46924cd6bb0ef72ea6037200f5646951844ace95d064d986772079167062ee2` |

Executable `usr/bin/srtla_send`:
`ec6d699ed8ebabe0b91b9e0b73eca52d5413fc76677b387b34be92fc66529bed`.

## Downstream srtla sender rebuild +osb1 (2026-11-25)

Until the `+osb2` receipt above, arm64 selected `srtla` `4.2.0+osb1`: CeraLive's v4.2.0 sender plus
two fork changes,
[openstreambox/srtla-send-rs#12](https://github.com/openstreambox/srtla-send-rs/pull/12)
(register a replacement uplink socket as soon as a reload opens it) and
[openstreambox/srtla-send-rs#15](https://github.com/openstreambox/srtla-send-rs/pull/15)
(fresh-link probation). A link that registers while another link is delivering
carries only paced duplicate copies until its own SRTLA ACK proves the path, and
a link that registers but never delivers backs off its retries. Without it, a
newly added modem that registers but drops media takes original packets from the
first moment, and the receiver late-drops them. It needs nothing from the
receiver; the bench below used a stock BELABOX `srtla_rec` and a variant with
early per-link ACKs. amd64 keeps the released build.

- **Source:** openstreambox/srtla-send-rs `osb/release/v4.2.0-osb1` at
  `0ae0dcebbb019192370104383af6de388320a866`: tag v4.2.0 (`1b5febb7`), one
  docs-only commit from CeraLive's main, #12 (`ddfbe963`), #15 (`9ea1ee54`), and
  one commit that sets the crate version to `4.2.0+osb1` in `Cargo.toml` and
  `Cargo.lock`. The dependency closure is 4.2.0's.
- **Build:** the toolchain, Debian packages, crates, environment and
  `SOURCE_DATE_EPOCH` values that rebuild CeraLive's `srtla_4.2.0_arm64.deb`
  byte for byte. The build lock changes the source pin, the release tag name the
  packaging script checks (`v4.2.0+osb1`) and the output file name, and the
  build tool takes that file name. In the same build session, a control rebuild
  of v4.2.0 matched the release deb exactly and a second build of `+osb1`
  matched the first. The package is produced by the source's own
  `ci/build-deb.sh`.
- **Against 4.2.0's deb:** paths, modes, ownership and timestamps are
  identical (sizes and archive header checksums follow the content). `DEBIAN/control` differs in `Version` and `Installed-Size` (5000 to
  5064), and `/usr/bin/srtla_send` differs. `srtla_send -v` prints
  `4.2.0+osb1 [srtla_send]`.
- **CeraUI contract:** the command line, the capability document, the stats
  file, the control socket and receiver address handling are unchanged. The
  reload interface (`SIGHUP` with the ips file and bind map) is unchanged; the
  handling behind it changed in #12. On a ROCK 5B+ with CeraUI 2026.11.5
  (`1dbec5e62`, the train build that this line's development builds take through
  the local override; the manifest's released pin is 2026.11.2),
  CeraUI's capability probe accepted the sender and spawned it with
  `--conn-timeout-ms 15000 --stats-file … --control-socket … --bind-map …`, its
  per-link telemetry read the stats file, and it reloaded the sender as a second
  uplink came and went, with the same sender process throughout a 20-minute stream.
- **Ordering:** `4.2.0 < 4.2.0+osb1 < 4.2.1` in `ci/pin_versions.py` and
  `dpkg --compare-versions`, so CeraLive's next release reads `STALE`. The
  pin-currency check compares a `X.Y.Z+osbN` pin with the `versions.yaml`
  release it was rebuilt from (`4.2.0`).
- **Not on apt.ceralive.tv.** Supply this deb with `--first-party-local-debs`
  under the same rules as the ModemManager rebuild below. Production mode and
  GitHub Actions refuse local overrides, so this pin works in development-mode
  builds only. A fetch never asks apt or curl for a `+osbN` pin: without the
  local file it stops before any download, so a signed index carrying the same
  version under other bytes can't stand in for the reviewed deb. The installed
  version is pinned in the image like every local override.

| Package (arm64) | sha256 |
|---|---|
| `srtla_4.2.0+osb1_arm64.deb` | `fc09abd4103c3e52f33dd9da6428ef6d9910b6fea95b07bb0fd12f0a62b995d7` |

Executable `usr/bin/srtla_send`:
`6d76ad554c5ceccdb9c26359d24ab267c848becd2b87d794f7baada5ba268574`.

**Bench (the installed package on a ROCK 5B+, 9 V, two sockets on one Ethernet
cable, a stock BELABOX `srtla_rec` and a copy with early per-link ACKs on the
receiving host).** Join time is from the receiver's REG3 to the first original
DATA on the new socket.

| Input | Stock receiver | Early-ACK receiver |
|---|---:|---:|
| 6 Mbit/s replay, LAN (5 runs) | 318–335 ms | 33–54 ms |
| same, +50 ms RTT on the new socket (2 runs) | 405–406 ms | 101–118 ms |
| same, +100 ms RTT (2 runs) | 477 ms | 205–206 ms |
| 0.3 Mbit/s replay | 765 ms | 105 ms |
| CeraUI test pattern, hardware encoder (3 joins) | 370 ms | not run |

Probe copies left at a median spacing of 30 ms, not the 20 ms pacing floor,
because a 30 fps source delivers packets in per-frame bursts. A ten-sequence ACK
batch therefore costs about 0.27 s plus the path's round trip.
With all SRTLA ACKs on the new socket withheld for 4 s, it carried no original
before the ACKs returned, with either receiver. Streaming through CeraUI with
the hardware encoder, the new socket's media was dropped at the receiving host
for 60 s after each of five joins (control and keepalives passed). It carried no
originals in any of them; all of its 1,157 to 1,686 copies per cycle matched
sequences already sent on the delivering socket, and its first ACK came 290 to
317 ms after the drop ended. A 20-minute stream with joins and leaves kept one
sender process and ended with 38,622 packets received, 10 losses (all
retransmitted in time) and no late drops at the receiver.

## Downstream ModemManager rebuild +osb5 — 2026-12-24

On arm64 the image now selects `modemmanager` and `libmm-glib0`
`1.24.2-2~ceralive.3+osb5`: the `+osb4` rebuild below plus one quilt patch for
the FM350-GL. amd64 keeps the released build.

- **0008, a disconnect succeeds when the PDP context is already gone.** After a
  network mode change the module can drop its active PDP context by itself.
  Deactivating it then answers `+CME ERROR: 54015` or `PDP context not found`, the
  disconnect failed, and the bearer could not be dialled again. The plugin now
  takes exactly these two answers as a successful disconnect.
- The same patch parses a numeric CME code with a range check. A code too large
  for an unsigned integer stays text and cannot wrap to another error.

- **Source:** openstreambox/modem-stack at
  `fa57661062d916118def5eeb66f63da404d5f0a6`, two commits on `+osb4`'s
  `c9b89d21db6d2d5203078ca1aeb84698a2600069`. In `packaging/ModemManager/debian` it
  adds only `0008-fm350gl-disconnect-missing-pdp-context.patch` and its
  `patches/series` line. Built the same way as `+osb4`, with
  `EXACT_SUFFIX='~ceralive.3+osb5'`.
- **Content against `+osb4`:** same file lists in both packages. In loaded sections
  only `ModemManager` (the AT error parser) and `libmm-plugin-fm350gl.so` differ;
  `libmm-glib.so` is byte-identical. Besides that, only debug links, changelogs
  and versions differ.
- **Tests:** the packages were built without their tests. The unit suite of the
  patched source (0001 to 0008) ran apart on amd64 in `debian:trixie`: 32 of 32 pass.
- **Ordering:** `~ceralive.3+osb4` < `~ceralive.3+osb5` < `~ceralive.4`.
- **Not on apt.ceralive.tv:** supplied with `--first-party-local-debs` under
  the same rules as `+osb4`.

| Package (arm64) | sha256 |
|---|---|
| `modemmanager_1.24.2-2~ceralive.3+osb5_arm64.deb` | `549028a490725ad0fbf434040a5a67210be22b9b5e8dbca1aba476f01ae251f6` |
| `libmm-glib0_1.24.2-2~ceralive.3+osb5_arm64.deb` | `61ac66100fdce6d53ae3e647a327e9890e32696df05646b324ec0f1337e18626` |

## Downstream ModemManager rebuild +osb4 — 2026-12-19

Until the `+osb5` receipt above, arm64 selected `modemmanager` and `libmm-glib0`
`1.24.2-2~ceralive.3+osb4`: the `+osb3` rebuild below plus two quilt patches for
the FM350-GL. amd64 keeps the released build.

- **0006, the attach context is written while detached.** A wrong APN in the
  attach context leaves the module detached and searching, and it reads the
  context again only when its radio comes back on. Writing the right APN
  therefore changed nothing until the module registered by itself or restarted.
  Now a profile store on an enabled modem with no bearer reads `+CGATT?`; when
  the module is detached, the plugin cycles the radio once under the modem's
  operation lock and waits for the attach. The store succeeds only when the
  module was read as attached, and its error text says which step failed.
- **0007, no `+COPS=0` in automatic mode.** Every connection attempt on a
  detached module sent `+COPS=0`, which can hold the AT port for 120 s, and a
  profile store queued behind it timed out. The plugin reads `+COPS?` first and
  skips the command when the module already selects automatically.

- **Source:** openstreambox/modem-stack at
  `c9b89d21db6d2d5203078ca1aeb84698a2600069`, on `+osb3`'s `c6d6a5af`. In
  `packaging/ModemManager/debian` it adds only the two patches
  `0006-fm350gl-cycle-the-radio-after-the-attach-context-is-written-while-detached.patch` and
  `0007-fm350gl-skip-cops-0-when-already-automatic.patch` and their
  `patches/series` lines. Built the same way as `+osb3`, with
  `BUILD_SOURCES=modemmanager EXACT_SUFFIX='~ceralive.3+osb4' build-stack.sh arm64` in
  `debian:trixie@sha256:3cda3ca4…dafba2`; the merged runtime closure passes.
- **Tests at that source:** the ModemManager unit run is 51/51, with the parser
  and the dispatch of 0007 driven by a fake parent; the FM350 patch contract passes.
- **Content against `+osb3`:** same file lists in both packages. In loaded sections
  only `ModemManager` (the profile manager's new optional hook) and
  `libmm-plugin-fm350gl.so` differ; `libmm-glib.so` is byte-identical. Besides that,
  only debug links, changelogs and versions differ.
- **Ordering:** `~ceralive.3+osb3` < `~ceralive.3+osb4` < `~ceralive.4`.
  Bench-only test builds named `~ceralive.3+osbtestN` sort above `+osb4` and
  never belong on an image or a box.
- **Not on apt.ceralive.tv:** supplied with `--first-party-local-debs` under
  the same rules as `+osb3`.

| Package (arm64) | sha256 |
|---|---|
| `modemmanager_1.24.2-2~ceralive.3+osb4_arm64.deb` | `54baf41969b7e3e1de7d06e8aba9698b4d73ec1df64dc94077728b2aee24aade` |
| `libmm-glib0_1.24.2-2~ceralive.3+osb4_arm64.deb` | `5ab28750df25c1995e0f43661cf68f8021c60ca49c0f0d9aff5047f403747f27` |

## Downstream ModemManager rebuild +osb3 — 2026-12-01

Until the `+osb4` receipt above, arm64 selected `modemmanager` and `libmm-glib0`
`1.24.2-2~ceralive.3+osb3`: the `+osb2` rebuild below plus one quilt patch from
[openstreambox/modem-stack#13](https://github.com/openstreambox/modem-stack/pull/13).
When an FM350-GL refuses activation of its attach context with
`+CME ERROR: 5847`, the connection attempt still fails, and the fm350gl plugin
then attempts a radio cycle (`+CFUN=4`, `+CFUN=1`, checked with `+CFUN?`) under
the modem's operation lock, so a later dial can meet a fresh attach. It does so
only on an eligible modem: enabled, registered, no bearer connected; at most
twice, at least 600 s apart, between successful activations. Without it, such a
modem can stay registered without data for minutes or until it restarts. amd64 keeps the released build.

- **Source:** openstreambox/modem-stack `osb/release/v1.4.0-osb1` at
  `c6d6a5af2b42a6db9a5c315c021a8259926d6813`, the merge of #13 onto `+osb2`'s
  `e12cc071`. In `packaging/ModemManager/debian` it adds only
  `patches/0005-fm350gl-cycle-the-radio-after-cme-5847-on-the-attach-context.patch`
  and its `patches/series` line. Built the same way as `+osb2`: the same 20
  carried arm64 debs, ModemManager rebuilt with
  `BUILD_SOURCES=modemmanager EXACT_SUFFIX='~ceralive.3+osb3' build-stack.sh arm64` in
  `debian:trixie@sha256:3cda3ca4…dafba2`; package-set equality and the merged
  runtime closure pass.
- **Content against `+osb2`:** same file lists in both packages. In loaded
  sections only `libmm-plugin-fm350gl.so` differs. `ModemManager`, `mmcli`, every other plugin and
  shared object differ only in `.gnu_debuglink`/`.gnu_debugaltlink`, and
  `libmm-glib.so.0.11.0` is byte-identical. Besides that, only the changelogs differ.
- **Tests at that source:** `meson test` 31/31, `test-plugin-fm350gl` 26/26
  (8 new), the FM350 patch contract passes and fails on `+osb2`'s source.
- **Hardware:** a test build of an earlier head of #13 ran on an FM350-GL
  (`81600.0000.00.29.22.19`) on a network that attaches on IMS after a module
  start. 3 of 3 module restarts hit 5847 and recovered with no host action,
  and the next dial connected at its first attempt. The radio-on step changed
  after that run, to a raw `+CFUN=1` checked with `+CFUN?`; it is re-checked
  with this build before merge.
- **Ordering:** `~ceralive.3+osb2` < `~ceralive.3+osb3` < `~ceralive.3+osb10`
  < `~ceralive.4`. Bench-only test builds named `~ceralive.3+osbtestN` sort above
  `+osb3` and never belong on an image or a box.
- **Not on apt.ceralive.tv:** supplied with `--first-party-local-debs` under
  the same rules as `+osb2`.

| Package (arm64) | sha256 |
|---|---|
| `modemmanager_1.24.2-2~ceralive.3+osb3_arm64.deb` | `791f1566824b2cd337f92358af525120f5a47fb29adeaa8078334c7a4eaa5d2d` |
| `libmm-glib0_1.24.2-2~ceralive.3+osb3_arm64.deb` | `ff79128ed04a0e17355ace132cae074be838fbba2b8690fe3d32ef5faa9a82c0` |

## Downstream ModemManager rebuild +osb2 — 2026-11-25

Until the `+osb3` receipt above, arm64 selected `modemmanager` and `libmm-glib0`
`1.24.2-2~ceralive.3+osb2`. That is the `+osb1` rebuild below plus one quilt
patch from
[openstreambox/modem-stack#12](https://github.com/openstreambox/modem-stack/pull/12):
the generic `+CREG`/`+CGREG`/`+CEREG` parsers in `mm-modem-helpers.c` accept a
two-digit AcT (10 to 13), and on NR the `<lac>` field of `+CREG`/`+CGREG` is
read as a TAC. Without it, an FM350-GL that registers on 5G SA after
ModemManager's first registration check (for example after a replug) reports
an AcT of 11 that the one-digit patterns don't match, so the modem stays at
`searching` and doesn't connect until someone runs
`mmcli -m <n> --3gpp-register-home`. amd64 keeps the released build.

- **Source:** openstreambox/modem-stack `osb/release/v1.4.0-osb1` at
  `e12cc0712ad1411daa7988602b194c8a76c235e0`, the merge of #12 onto `+osb1`'s
  `c9aa6778`. In `packaging/ModemManager/debian` it adds only
  `patches/0004-modem-helpers-accept-two-digit-act-in-creg.patch` and its
  `patches/series` line. Built the same way as `+osb1`: `libqrtr-glib`,
  `libmbim` and `libqmi` carried from the v1.4.0 release assets (the same 20
  arm64 debs, byte for byte), ModemManager rebuilt with
  `BUILD_SOURCES=modemmanager EXACT_SUFFIX='~ceralive.3+osb2' build-stack.sh arm64` in
  `debian:trixie@sha256:3cda3ca4…dafba2`. The `.buildinfo` build dependencies
  equal `+osb1`'s.
- **Ordering:** `~ceralive.3+osb1` < `~ceralive.3+osb2` < `~ceralive.3+osb10`
  < `~ceralive.4` in `ci/pin_versions.py` and `dpkg --compare-versions`, so an
  installed `+osb1` upgrades to `+osb2` and a newer upstream counter still reads
  `STALE`.
- **Not on apt.ceralive.tv.** Supply exactly these two debs with
  `--first-party-local-debs`. That flag works in development builds only;
  production mode and GitHub Actions refuse it. Their sha256 values are in
  `manifests/first-party-local-sha256.txt`. For a package pinned to a `+osbN`
  version, the fetch accepts only an override with that version and the one
  sha256 listed for it. A missing manifest, a missing or duplicate row, or a
  malformed digest refuses it. A different version (for example the released
  `ceralive.3` or the earlier `+osb1`) or different bytes is refused. Without
  the override the fetch fails before any download: a `+osbN` pin is never
  requested from apt or curl. Since 2026-12-20 the same check covers every
  first-party package a build supplies locally, whatever its version pin
  ([rules](#reviewed-local-packages)).
  The build's `first-party-local-override.json` and lock record the sha256:

| Package (arm64) | sha256 |
|---|---|
| `modemmanager_1.24.2-2~ceralive.3+osb2_arm64.deb` | `a464c1b34464160447b19a49fe83c05d4510f3616b139406e35e1a05239148d3` |
| `libmm-glib0_1.24.2-2~ceralive.3+osb2_arm64.deb` | `452984c27e35ced36034e00eabc9af543b47eb158a7ea05845b1c22cf232086c` |

- **Content check against `+osb1`** (per-file sha256, `.gnu_debugaltlink` and
  `.gnu_debuglink` masked as before):
  - File lists, maintainer scripts, conffiles, triggers, shlibs and symbols are
    identical. Control (version, libmm-glib0's `Recommends`), md5sums and the
    changelog differ.
  - `libmm-glib.so.0.11.0` is identical.
  - `/usr/sbin/ModemManager` carries the patch: a new `mm_3gpp_creg_lac_is_tac`,
    and `registration_state_changed` and `registration_status_check_ready`
    grow. `.rodata` grows by the six rewritten `creg_regex[]` patterns. `.text`
    is smaller only because one fewer Cortex-A53 erratum-843419 stub page is
    needed.
  - 18 plugin and shared `.so` files differ only in `.note.gnu.build-id`, since
    the patched header shifts DWARF line numbers. Apart from that build-ID note,
    which sits in a loadable segment, every loaded section is byte-identical.
- **Tests:** the ModemManager meson suite with the patch passes (30/30, helper
  tests 214/214).
- **Hardware:** not yet proven on an FM350-GL on 5G SA.

## Downstream ModemManager rebuild — 2026-11-24

Superseded by `+osb2` above. Until then, on arm64 the image selected
`modemmanager` and `libmm-glib0` `1.24.2-2~ceralive.3+osb1`. That is
modem-stack v1.4.0's ModemManager source (released as `1.24.2-2~ceralive.3`)
with one change: the fm350gl `+CGCONTRDP` parser fix, proposed upstream as
[CERALIVE/modem-stack#36](https://github.com/CERALIVE/modem-stack/pull/36).
Without it, an FM350-GL on a network that leaves the bearer id empty in that
answer (seen on T-Mobile US) never connects: the first attempt fails to parse,
and every retry gets `+CME ERROR: 5847`. amd64 keeps the released build.

- **Source:** openstreambox/modem-stack `osb/release/v1.4.0-osb1` at
  `c9aa6778fe95d9ff0e2f18e4934162edb4d4adf5`. This is tag `v1.4.0`, then a
  cherry-pick of the fix (`3e932ea6`), then one build-tooling commit that lets
  `inject-deb-version.sh` take an exact `~ceralive.N+osbM` suffix. Only
  `libqrtr-glib`, `libmbim` and `libqmi` were carried from the v1.4.0 release
  assets, sha256-checked against its release manifest. ModemManager was rebuilt
  with `build-stack.sh arm64` in `debian:trixie@sha256:3cda3ca4…dafba2`.
- **Ordering:** `~ceralive.3+osb1` sorts above `~ceralive.3` and below the
  next upstream counter `~ceralive.4`, and upstream never uses `+`, so it can't
  collide with a published version. `ci/pin_versions.py` accepts the `+osbN`
  form and orders it. A newer upstream release still reads `STALE`, which is
  the point to drop the rebuild or carry it forward.
- **Not on apt.ceralive.tv.** These two debs were supplied with
  `--first-party-local-debs` under the rules in the `+osb2` receipt above, and
  their sha256 rows were in `manifests/first-party-local-sha256.txt` until
  `+osb2` replaced them. This change also made the fetch accept a `+osbN` pin
  only with its one listed sha256; other overrides kept their existing
  behaviour. The `+osb1` hashes were:

| Package (arm64) | sha256 |
|---|---|
| `modemmanager_1.24.2-2~ceralive.3+osb1_arm64.deb` | `bdb31a65decfe1e36dcc4a09890757c83705ba2be5862732c3c284ca525b92e4` |
| `libmm-glib0_1.24.2-2~ceralive.3+osb1_arm64.deb` | `dbcb28fdd1a6332b64c829c01a0c708e4e2e70c0bc46180568c4e6fddc2060b8` |

- **Production builds:** an arm64 build in production mode can't select a
  `+osbN` pin, because the override is refused there and the signed index
  doesn't carry it. That needs the pair in a signed first-party index. This
  line builds development-mode release candidates, like its other local
  packages.
- **Content check:** a control rebuild of plain v1.4.0 in the same container,
  under the development version string, matched the published `ceralive.3`
  packages file for file, leaving aside version metadata, the changelog and the
  masked debug-link bytes below. The rebuild compared with `ceralive.3`:
  - Installed paths, modes, ownership and maintainer scripts are identical.
  - The changelog entry and version metadata differ, including libmm-glib0's
    `Recommends` version.
  - 56 of the 57 ELF files are byte-identical once only `.gnu_debugaltlink` and
    `.gnu_debuglink` are masked. Those hold the dwz multifile build-id and the
    debug CRC, and change because the shared dwz file includes the plugin's
    debug info. Every debug CRC and dwz reference resolves within its own build.
  - The only changed runtime binary is
    `usr/lib/aarch64-linux-gnu/ModemManager/libmm-plugin-fm350gl.so`.
  - The debug packages differ in DWARF, as expected.
- **Hardware:** the same plugin code connected an FM350-GL on T-Mobile US on
  4 of 4 activations (boot, after a USB re-enumeration, and two
  disconnect/reconnect cycles), with no 5847.
## CeraUI pin receipt (2026-11-22)

**Superseded.** See the [November 28 receipt](#ceraui-and-cerastream-pin-receipt-2026-11-28)
for the CeraUI pin and the [December 5 receipt](#cerastream-and-srtla-pin-receipt-2026-12-05)
for the newer engine pin.

On November 22, the image selected stable [CeraUI v2026.11.4](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.11.4),
published 2026-11-22T21:12:28Z at tag commit
`500ab9ef24d39abb2d02947475a38c0b1b8334c9`.

| Architecture | Exact Debian version | Signed index SHA-256 = GitHub asset digest |
|---|---|---|
| arm64 | `2026.11.4-20261122T210830.500ab9e` | `9a98b5cf8fce80c7267aeb75bdf29fcaa8aa8475ea16f8a1cfd0acbea6014efe` |
| amd64 | `2026.11.4-20261122T210926.500ab9e` | `6934a8aa341925c8391d94dff13802a2a9e184dd3a64560fb785b58092b8d8a4` |

After [stable reindex run 45070806957](https://github.com/CERALIVE/apt-worker/actions/runs/45070806957),
the workstation's read-only mTLS reader fetched `InRelease` and `Packages.gz`
for both stable architectures. Both signatures verified with archive key
`3BD975960D38C74A5F06A8044F6501E14003A6B3`. The compressed and decompressed
indexes matched their signed sizes and SHA-256 hashes, and each listed one
exact `ceralive-device` entry matching the corresponding release asset digest.

The authenticated `python3 ci/check-first-party-pins.py --refresh` generated the
catalog without manual edits. It exited 1 before the bump because only the old
CeraUI tag and both Debian pins were stale. The package contract asserted all
three values at the time. No other first-party pin changed in that refresh.

This verifies the repository's signed package listings, not downloaded Debian
payloads or packages installed into a candidate. No image was built, booted or
flashed, and hardware was not checked. The stock USB73 drop-in from #320 was
already on the base branch and unchanged by that pin.

## CeraUI and cerastream pin receipt (2026-11-28)

Both pins below are historical; see the
[December 16 receipt](#ceraui-and-cerastream-pin-receipt-2026-12-16).

The retained signed stable ARM64 index dated 2026-11-27 lists the new
`ceralive-device` build but no longer lists
`2026.11.4-20261122T210830.500ab9e`, blocking ROCK 5B+ Capsule 4.
The archive key, Release identity, and signed index size and SHA-256 were
verified offline. All 16 first-party selections match the retained index
after the refresh. The digests of the four updated builds also match the
published release assets.

| Package | Architecture | Exact Debian version | SHA-256 |
|---|---|---|---|
| `ceralive-device` | arm64 | `2026.11.7-20261127T200436.3c400b3` | `9842f019a2d673f87eaae5d20546cd98c56857631fe2511ef0fdeab30f6b5448` |
| `ceralive-device` | amd64 | `2026.11.7-20261127T200549.3c400b3` | `d477abe6511f277d06a132da0e5145f7dcddfd85ee3d0a91ecd0f8f3fb6f0e6b` |
| `cerastream` | arm64 | `2026.11.1` | `0dd69ae9af5840e53bf184d69fee164a9dc23fcec8c9deab748b82005d86081f` |
| `cerastream` | amd64 | `2026.11.1` | `5e6bc71b18f1192a0687e14d4811ec07becf896e318cc3f3c465bbdf582e0003` |

The stable APT reindex receipts for [CeraUI](https://github.com/CERALIVE/apt-worker/actions/runs/46061678746)
and [cerastream](https://github.com/CERALIVE/apt-worker/actions/runs/46019906928)
verify serving on both architectures. For amd64 the proof is the publisher
receipt, not an independently retained index. The offline package contract
uses fixtures from these receipts to reject exact pins absent from the index.

The authenticated GitHub catalog refresh flagged both old component pins.
[CeraUI v2026.11.7](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.11.7)
uses `@ceralive/cerastream` 2026.11.4 (schema 0.26.0) and calls out
[cerastream v2026.11.1](https://github.com/CERALIVE/cerastream/releases/tag/v2026.11.1)
for preview cleanup and journal severity. The engine retains IPC major 1
and the existing native package dependencies. No kernel or platform pin
changed. This verifies package selection, not a build, boot, or media test.

## cerastream and srtla pin receipt (2026-12-05)

The pipeline selected `cerastream=2026.11.2` and Rust sender `srtla=4.3.0`
on amd64 and arm64, with provenance tags `v2026.11.2` and `v4.3.0`.
The catalog is the byte-for-byte authenticated snapshot checked at
`2026-12-05T16:56:42.427930+00:00`. Before the bump, it reported those two
packages stale on both architectures and in the provenance registry. Other
package and provenance pins, including CeraUI `v2026.11.7`, did not change.

The successful stable APT Reindex runs for [cerastream (November 29)](https://github.com/CERALIVE/apt-worker/actions/runs/46300256438)
and [srtla (November 30)](https://github.com/CERALIVE/apt-worker/actions/runs/46459301985)
verified the served archives and stable index signatures for both architectures.

| Package | Architecture | Exact Debian version | Publisher-verified served SHA-256 |
|---|---|---|---|
| `cerastream` | arm64 | `2026.11.2` | `560afee545a3803703235eb8e692a13a4d8b885a99d1174bb94aa7e2b54fd712` |
| `cerastream` | amd64 | `2026.11.2` | `e22d636e0a2ae56f7093c81f838c45b48a369fe49b89292464b2f4c7c067f546` |
| `srtla` | arm64 | `4.3.0` | `2abf3b078212b4c0e03231d51eac38bc835768c00de218d4870c061a3e1917fe` |
| `srtla` | amd64 | `4.3.0` | `8dd6480f574c6fe5befa49badd4b39b6472c3396d382b76db9de2888469778e8` |

These dated publisher receipts are not an independent read of the live APT
index. No package was installed, no image was built or published, and the
combined runtime was not tested on hardware.

## CeraUI and cerastream pin receipt (2026-12-16)

Both [CeraUI v2026.12.0](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.12.0)
packages require `cerastream (>= 2026.12.0)` and `cerastream-ipc-1`.
Both [cerastream v2026.12.0](https://github.com/CERALIVE/cerastream/releases/tag/v2026.12.0)
packages provide that IPC interface. Debian control fields confirmed the
package names, architectures, versions and dependencies.

| Package | Architecture | Exact Debian version | SHA-256 |
|---|---|---|---|
| `ceralive-device` | arm64 | `2026.12.0-20261216T011108.9f892b2` | `db7b7b6091f3e003d7ca7baebb3426fe3a1d7b7106dab20045d6a17af8ac4c64` |
| `ceralive-device` | amd64 | `2026.12.0-20261216T011218.9f892b2` | `2995decd011dbfc4eed69d31a2017a6d2111522290db74e2d7a75bd89088fb18` |
| `cerastream` | arm64 | `2026.12.0` | `7b5be46d2bee56a22a08f96ee8b41db19eeec798de27277b51651c9eed8572bb` |
| `cerastream` | amd64 | `2026.12.0` | `d0b7826fc784d0195fd72f142333f3fa8f024ea0dbfd3699973ecef1c635dddd` |

The downloaded archives matched their SHA-256 sidecars, GitHub asset digests
and stable APT serving records for [CeraUI](https://github.com/CERALIVE/apt-worker/actions/runs/49691165585)
and [cerastream](https://github.com/CERALIVE/apt-worker/actions/runs/49456584186).
The publisher verified both index signatures. This is not an independent
live index read, an image build or a board test.

## Intentional rollback

Edit `manifests/first-party-pin-overrides.json` in the **same reviewed PR** as
the rollback. It is an empty list normally. Each exception binds an exact
subject, exact raw pin, exact observed released version, a non-empty reason,
and an inclusive UTC expiry date:

```json
[
  {
    "subject": "gstreamer1.0-rockchip-ceralive[arm64]",
    "pinned": "1.14.4+ceralive.4",
    "released": "1.14.4+ceralive.5",
    "reason": "Bisect the encoder regression; tracking issue #NNN",
    "expires": "2026-09-22"
  }
]
```

The output becomes `ROLLBACK` and prints the reason and expiry. There is no
environment-variable bypass, wildcard, or waiver for missing evidence.
A different pin or newer release invalidates the exception. Blank reasons,
expired/duplicate/unknown entries and unused exceptions fail. Remove the entry
when restoring currency. Existing artifact identity and qualification rules
remain in force; this exception authorizes only the currency comparison.

An app rollback usually needs three entries: `package[amd64]`,
`package[arm64]`, and `versions.yaml:component`. Copy the exact `pinned=` and
`released=` values from each diagnostic; provenance tags retain their prefix.
This prevents accidentally approving only one architecture or a stale banner.

The commented Radxa predecessor rows remain usable too. Restoring `librga2`
or `gstreamer1.0-rockchip1` is reported as stale **regardless of numeric
ordering**: Radxa's `2.2.0-1` is a packaging label, not a newer CeraLive API.
Use an exception naming the predecessor subject and version, with `released`
set to the CeraLive component tag. Restore the corresponding family/package
wiring as required by the existing gates; this guard does not rewrite it.

## Pinned versus installed: a separate advisory signal

The guard can read an **already captured** inventory without any board access:

```sh
python3 ci/check-first-party-pins.py --installed test-results/installed.tsv
```

The TSV has three columns: Debian package name, architecture, installed
version. An operator can later collect it with
`dpkg-query -W -f='${Package}\t${Architecture}\t${Version}\n'` on the device;
no collection, SSH, service, capture, or hardware command is run by the guard.

It reports `INSTALLED-NEWER`, `INSTALLED-OLDER`, `INSTALLED-MATCH`,
`INSTALLED-BUILD-DRIFT`, `INSTALLED-UNCOMPARABLE`, or `NOT-OBSERVED` per image
package/architecture. Partial inventories are labelled, never assumed matched.
Installed drift is advisory because operator-driven APT updates are legitimate;
it does not waive or strengthen the independent release-pin verdict.
Automated inventory collection or surfacing this in CeraUI belongs in a
separate diagnostics change. No new board observations are claimed here.
