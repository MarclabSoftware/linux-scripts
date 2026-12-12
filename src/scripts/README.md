# Operational scripts

Run `SCRIPT --help` (or `-h`) to see its options without loading the host's
configuration. Each command can run independently of the provisioner.
The deployment matrix lists the tools and companion files each one needs.

## Configuration and installation

Copy only the selected script and its required companion files. Scripts normally
load their adjacent `.env`; the header documents the component-specific
`*_ENV_FILE` override. Sidecars are trusted shell code, not a general-purpose
data format. Values assigned by a sidecar can replace exported values; CLI
options override them where supported. `cert_monitor.sh` instead receives its
environment from the caller or its systemd unit. Its CLI takes precedence.

Copy an `.example` to the same name without `.example`, edit the copy and use
mode `0600` for private configuration. Do not replace an existing sidecar during
an upgrade. The account running a script needs read access to its configuration
and write access to its outputs. Scripts run as root must be installed in paths
that untrusted accounts cannot change.

Start with `--check-config` where supported. It validates settings and, for some
commands, referenced paths. Use the command's documented `--dry-run` mode to
preview an operation. For Vaultwarden, `vaultwarden_restore.sh --verify latest`
stages and checks the latest snapshot while the service keeps running.

Install `firewall_common.sh` and `firewall_cache.py` beside `geo_ip_downloader.sh`
and `ip_blocker.sh`. The shell library handles DNS, configuration, logging and
signals. The Python helper publishes cache generations. Both `firewall_cache.py`
and the media helper `media_validate.py` describe their inputs in `--help`.

## Deployment matrix

All Bash commands need the Linux/GNU baseline described in the root README.
The dependencies below name the additional component tools, not every coreutil.
Docker access grants substantial control over the host even without UID 0.

| Script or family | Main additional dependencies | Privilege / files needed |
| --- | --- | --- |
| `cert_monitor.sh` | OpenSSL, inotify-tools; systemd-notify under its unit | Certificate reader and PFX destination writer; `.env` is loaded by the unit |
| `mtls_certificates.sh` | OpenSSL 3.x or 4.x | Normal user; password files and private output directory; one shared client identity |
| `npm_cleaner.sh` | findutils | Certificate tree reader for preview, writer for deletion; `.env` |
| `npmplus_ech_cloudflare.sh` | POSIX shell, curl, jq, OpenSSL, flock | NPMplus ECH hook; API token in an owner-only `.env` |
| `docker_network.sh` | Docker CLI/daemon, Python 3 for IPAM | Docker access; `.env`; verifies explicitly requested driver, IPv6 and IPAM settings |
| `geo_ip_downloader.sh` | curl, AWK, Python 3, flock; md5sum for RIPE | List directory writer; optional `.env`; invoked by `ip_blocker.sh` |
| `ip_blocker.sh` | iprange 2.0+ with IPv6/directory/filelist features; native nftables with raw payload sets; curl, Python 3, flock, sha256sum | Root; downloader beside it, firewall `.env` and configured list trees |
| `ethtool_optimizations.sh` | ethtool | Root or appropriate network capability; `.env` |
| `devices.sh` | udevadm | Normal user; no sidecar; reads USB metadata |
| `power_state.sh` | mosquitto_pub with options-file support | Sysfs/options reader and MQTT socket access; `.env` plus private `.conf` |
| `webos_devmode.sh` | OpenSSH client, curl | Normal user; `.env`, SSH key, writable token/known-hosts state directory |
| `ssh_audit.sh` | Git, Python 3 | Normal user; writable user cache; fetches upstream on each audit |
| `update_arch.sh` | pacman, flock; enabled optional tools | Root; `.env` and optional backup `.paths`; package operations change the host |
| `update_debian.sh` | apt-get, flock; enabled optional tools | Root; `.env` and optional backup `.paths`; package operations change the host |
| `cold_backup.sh` | rsync, findmnt, blkid; mount tools for real runs | Root for mounting; `.env`; mounted readable targets for dry run |
| `clone_disk.sh` | rsync, parted, util-linux, ext4/FAT tools | Root; interactive source/destination validation and wipe confirmation |
| `vaultwarden_backup_send.sh` | sqlite3, cp, tar, sha256sum, OpenSSH, flock | Source data/SSH access; `.env`; receiver installed on the destination |
| `vaultwarden_backup_receive.sh` | tar, sha256sum, sqlite3, cp, flock; Docker for standby refresh | Restricted SSH account; `vaultwarden_recovery.env` |
| `vaultwarden_restore.sh` | sha256sum, sqlite3, flock; Docker Compose for apply | Snapshot/data access; `vaultwarden_recovery.env`; Docker only for live restore |
| `update_zbdonglee.sh` | curl, timeout, flock, SHA-256 tools, Python 3/uv, universal-silabs-flasher; Docker Compose if configured | Serial-device access; `.env`; explicitly confirmed reset when requested |
| `argonone_install.sh`, `pigpiod_install.sh` | Script-specific package/build tools | Supported Raspberry Pi hardware; interactive installation/elevation |
| `media/convert_to_mp4.sh`, `standardize_mp4.sh`, `fix_corrupt_images.sh` | FFmpeg, ffprobe, Python 3 | Normal user with media write access; `media_common.sh` and optional `media_tools.env` |
| `media/archive_source_files.sh` | findutils, realpath, FFmpeg, ffprobe, Python 3 | Source/archive write access; same media library/configuration |
| `media/install_static_ffmpeg.sh` | curl, timeout, flock, tar, xz, checksum tools | Download/build directory access and install privilege; optional `.env`; x86_64/aarch64 |
| `unbound_update_root_hints.sh` | curl, unbound-checkconf, unbound-control | Root under the supplied service; installed at the libexec path in the systemd guide |

DNS overrides in the firewall/downloader additionally require their documented
resolver tools. Address, interface and provider choices remain administrator
configuration; examples do not infer a host's topology.

## Backups and deletion

Vaultwarden snapshots and pre-update configuration archives are **not encrypted
at rest by these scripts**. SSH encrypts the Vaultwarden transfer. Keep snapshot
directories and their storage access private. PKCS#12 encryption belongs to the
certificate tools and does not change this backup behavior.

The update scripts read one absolute backup path per `.paths` line. Empty lines
and lines starting with `#` are ignored. Prefix an optional path with `?`, for
example `?/etc/example-optional.conf`. Missing required paths or tar/read errors
abort before package updates. Spaces are literal parts of a path; shell quotes,
globs and tar options are not interpreted. Only a complete archive is renamed
from `.part` to its final owner-only `.tar.gz` name.

`cold_backup.sh --check-config` compares normalized paths without accessing
the configured drives or triggering automounts. The copy and preview modes
check the actual paths, links, mounts and UUIDs on the selected drive.
`cold_backup.sh --dry-run` uses rsync's preview with no mount, unmount, lock,
directory creation or sync. Source and destination filesystems must already be
mounted. Real runs validate the source mount before `--delete`; one failed drive
does not prevent attempting the other. An occupied mount is left attached and
reported as an error. The in-place rsync policy is a mirror operation,
not a snapshot transaction.

`clone_disk.sh` supports ext4 root plus one FAT boot partition with Raspberry Pi
firmware or systemd-boot. It has no unattended or dry-run mode. Swap files are
excluded from copying, retained when valid or recreated on the destination;
swap partitions are not recreated. A live file-level clone is not automatically
application-consistent. Failed unmounts remain visible for operator recovery.

Before mirroring, ensure all destination trees are disjoint from one another
and from the sources. The backup verifies the actual mount and UUID again
before copying. Vaultwarden snapshots need a matching snapshot ID, regular
key files and a complete manifest covering all data files.

Vaultwarden restore acquires receiver and standby locks, stages beside the real
data directory, and checks container startup and health before committing.
Failed restore attempts recover the previous data and initial running/stopped
state when possible. Failed rollback retains the named transaction directory;
do not remove it until the active data and container state have been verified.
`--verify` does not require Docker or change the live data directory.

## Device updates and service accounts

The two coordinator URLs and their SHA-256 digests are paired in
[the example](update_zbdonglee.env.example). The defaults use
[release v2026.6.0-pre1](https://github.com/Nerivec/silabs-firmware-builder/releases/tag/v2026.6.0-pre1).
Update URL and digest together. Recovery images need release digests too. A
failed download or checksum aborts before stopping containers. Use one working
directory and account for updates so all runs share the device lock.
The AUR installers and SSH audit verify the cached origin and report the Git
revision. Check for an older pigpiod `override.conf` before using the named
`90-linux-scripts.conf` drop-in. The installer restarts the daemon.

The MQTT options file must belong to the publisher, have no group or other
access and be a regular file. webOS reuses a saved token only for SSH exit 255.
An empty token or failed remote command needs attention even with a cache.

## Firewall

### Policy and scope

Native nftables only. `ip_blocker` owns **one inet table** and adds filtering,
not permission to reach host or Docker services. It neither flushes the ruleset
nor edits other tables. Later base-chain drops still apply; keep service/port
access policy in the host firewall, router or OCI rules.

The effective public allowlist is:

```text
((country networks - remote blocks) + manual allows) - manual blocks
```

Private IPv4, ULA/link-local IPv6, loopback, `wg*`, `docker0` and `br-*`
origins bypass GeoIP and SSH meters. WireGuard's inner traffic is already
authenticated; its outer WAN UDP handshake is **not** exempt. Private source
addresses alone are not authentication: maintain anti-spoofing at the perimeter.
Established/related traffic in either direction bypasses GeoIP; changing a list
does not terminate existing sessions. ICMPv6, including extension headers,
bypasses GeoIP for NDP, MLD and path-MTU discovery.

IPv6 GeoIP filtering is opt-in. With it enabled, **every** chosen provider must
supply valid IPv6 lists; Nirsoft is IPv4-only. Without it, IPv6 country downloads
and subtraction are skipped, not implicitly blocked.

New, untrusted SSH traffic has a per-source meter: 10 packets/second, burst 5,
65,536 entries per family, one-minute idle expiry. Allocation failure drops new
untracked sources; established sessions remain usable. GeoIP drop logs are
capped per family at 30/minute (burst 10); SSH logs at 5/minute (burst 5).
Separate unconditional drop rules enforce both policies even when logging is
exhausted. Replacing the whole table resets meters and counters. Refreshing only the sets preserves them.

### Configuration, cache and startup

Run `ip_blocker.sh --check-config` before applying; it validates configuration,
not reachability or the future kernel batch. The firewall sidecar owns countries,
IPv6 and list paths. It passes `-c`, `-6`, `-o` to the downloader, overriding
its optional standalone defaults. Tune download concurrency/retries there only
if needed. `DNS_SERVERS` optionally uses bounded `dig` queries; unresolved
overrides fall back to the system resolver. Downloads contact the configured
sources directly, with bounded retries.

For root runs, use absolute canonical sidecar paths owned by root, including
the parent directories. The [systemd guide](../../systemd/README.md#root-network-units)
covers migration. `IP_BLOCKER_POLICY_DIR` contains `allow/manual`, `block/manual`
and any legacy manual files. CLI runs default to the list root. Avoid ambiguous
zero-padded IPv4 octets in local files.

Downloads default to HTTPS, including redirects. Review all sources before
setting `IP_BLOCKER_ALLOW_HTTP_BLOCKLISTS=true` for legacy block feeds.
`IP_BLOCKER_ALLOW_REMOTE_DEFAULT=true` explicitly permits an entire address
family from a remote allow source. The default checks the aggregated ranges.
Cache names use SHA-256 of each URL, with fallback to the old key on upgrades.
Keep source indexes private. GeoIP accepts 1–32 workers and 1–6 attempts.
A single-family block feed is valid when that family is enabled. A feed that
loses previously active coverage needs its previous valid data or the refresh
fails. For a domain requested in both families, one usable answer suffices.

HTTP success alone is insufficient: markup, address-free responses and partial
downloads are rejected. Country data also rejects wrong-family entries and
catch-all prefixes, including noncanonical /0. An unavailable source may reuse
only its exact validated cache, preserving the last-success timestamp. If required
data is still missing, the run fails and **live rules stay unchanged**. With remote
blocking enabled, this also applies to missing blocklists: no silent downgrade
to GeoIP-only. Summaries report fresh/cached GeoIP and blocklist counts and
oldest cache age. The firewall also reports resulting set entry counts and duration.
There is intentionally no cache-age cutoff: operator-visible stale data is
preferable to silently losing the policy.

GeoIP IPv4 octets are normalized to decimal before publication, including
cached lists and range endpoints. RIPE allocation counts become exact start/end
ranges; iprange then converts them to CIDRs without assuming alignment or a
power-of-two count. RIPE IPv4 cache files containing CIDRs are rejected.
If neither a fresh download nor a valid cache is available, the run fails and
active rules stay intact.

The optimizer emits IPv4 intervals and IPv6 CIDRs. Remote feeds accept addresses,
CIDRs and ordered endpoint ranges in either family. Malformed address rows produce
a summary diagnostic. Each source is parsed once per update. A previous result
can be reused when SHA-256 matches the new raw input, parser version, IPv6 mode
and both staged derivatives, including an absent family. An unusable fresh input
can still fall back to the exact previous raw source. Feed files and manual policy
files retain their identities even when directories contain spaces or brackets.

**Filter profiles.** Every profile checks established sessions first and sends
only new TCP connections on the configured SSH port through the SSH exemptions
and meters. Select the lookup strategy with `IP_BLOCKER_FILTER_PROFILE`:

| Value | Intended traffic | GeoIP lookup for new public packets |
|---|---|---|
| `private` (default) | Mixed ingress and new private traffic on ordinary interfaces | Keep the private shortcut, then check the first 16 address bits and the exact set |
| `public` | Mostly public ingress | Merge the private exemptions after all vetoes, then check the prefix and exact sets |
| `state` | Simple rules or predominantly admitted traffic | Keep the private shortcut and use only the exact set |

A prefix hit alone never grants access. Interface exemptions, ICMPv6 and selective
software offload follow the same policy across profiles.

**Kernel refresh.** The script checks the live table against the last successful
schema and set fingerprints. An identical policy needs no kernel write. Changes
to managed elements replace the exact sets and prefix indexes in one checked
transaction, preserving SSH meters, counters and the flowtable. A missing table,
missing receipt, changed structure or unexpected rule triggers a complete rebuild
of the owned table. Counters and current meter entries are excluded from the drift
comparison. The hidden receipt is in the list root and is safe to discard.

**Cache publication.** On Linux the filesystem holding the lists must support
`renameat2(RENAME_EXCHANGE)`. Each cache publishes its validated raw/IPv4/IPv6
or IPv4/IPv6 directories as one generation. Existing directory paths become
relative symlinks into `.active-generation`. Their old contents stay accessible
during migration. The writer syncs staged files and directories before the exchange.
Keep separately managed symlinks outside these generated cache paths. The raw
index belongs to its generation; the old standalone index is supported for migration.

The firewall holds its stable `IP_BLOCKER_LOCK_DIR/lock` throughout the run.
The downloader and firewall also lock the GeoIP output directory while generating
and consuming its two families. The service does not wait for Docker or network-online;
failed runs retry after 60 seconds. No tables are restored at reboot: router/OCI
restrictions remain important until the first successful run. See the
[unit guide](../../systemd/README.md).

### NAT and flow offload

No NAT is generated here. Docker owns container NAT; a VPN exit can load the
separate `wireguard_nat.nft.example` from its lifecycle hooks. That example
matches the incoming tunnel and outgoing uplink. IPv4 has no source-prefix
restriction. IPv6 matches all ULA sources (`fc00::/7`). Set the source ranges
in the example to the actual tunnel prefixes before deployment.

Offload requires candidate interfaces (`IP_BLOCKER_FLOWTABLE_INTERFACES`) and
trusted **initiating** interfaces (`IP_BLOCKER_FLOWTABLE_TRUSTED_INTERFACES`).
Admission priority is forward `+10`, after the usual Docker `0` and Fail2ban
`-1` hooks; verify actual priorities on the target. Only established, original-
direction TCP/UDP is eligible. DNAT/published services are never offloaded, so
later bans remain effective. This does not accelerate local services or
WireGuard encryption.

An offloaded trusted flow bypasses later forwarding hooks: exclude traffic
requiring continuous inspection or immediate bans. Both ends and bridge ports
must exist; absent interfaces safely leave the normal path active. Bridge ports
are a snapshot at each run, not a dynamic Docker watcher. Route/interface changes
may require a refresh; do not assume an offload cache follows every topology
change instantly. These limits follow the [kernel flowtable design](https://docs.kernel.org/networking/nf_flowtable.html).

### Install and verify

Install `ip_blocker.sh`, `geo_ip_downloader.sh`, `firewall_common.sh` and `firewall_cache.py` in the same directory. Configure
the firewall using [`ip_blocker.env.example`](ip_blocker.env.example), then run
`ip_blocker.sh --check-config`. Preserve host-specific sidecars when replacing
scripts. NAT is configured separately as described above.

Keep an independent recovery connection available when applying the firewall.
After a run, check its exit status and logs, inspect its nftables table and test
new connections and any VPN exit routing. The script manages only its configured
table; other firewall loaders and their rules require separate administration.

Focused tests:

```bash
(
    set -e
    for part in config connectivity recovery safety parser input forwarding refresh; do
        bash "tests/test_firewall_${part}.sh"
    done
    bash tests/test_geoip_lists.sh
    unshare -Urn bash tests/test_firewall_lock.sh
    bash tests/test_systemd_units.sh
)
```

Failure-injection tests exercise caches, retries and rollback. Kernel tests use
disposable network namespaces with synthetic interfaces, not real WireGuard
encryption or production Docker. They check IPv4/IPv6, SSH saturation/expiry,
NAT/source preservation, trusted offload, non-offloaded public bans and foreign
table preservation. Verify actual service behavior on each deployment host,
including after reboot.

## Media behavior

The media commands retain mapped streams, metadata and chapters. Legacy video
is converted to H.264 at CRF 14; H.264, HEVC and AV1 are copied to avoid another
lossy generation. Incompatible audio, including PCM and AC3 inside existing MP4,
is converted to AAC; AAC/MP3 are copied. Text subtitles become `mov_text`.
Unsupported MP4 streams fail closed. A modern codec does not guarantee playback
on every client; retain masters and test the actual target devices.

Keep `media_common.sh` and `media_validate.py` beside the entry points. The
validator requires Python 3 and FFmpeg/ffprobe. Before publication it checks
stream/channel counts, decoded video-frame counts (including explicitly doubled
bob deinterlacing), available stream/container durations and start offsets, then
strictly decodes every output video/audio stream. Decode errors in sources also
block automatic publication or archival. Timing tolerances allow 120 ms for
codec priming/container rounding. Unknown durations are not invented, and raw
MPEG bitrate duration estimates are excluded from the container comparison.
These checks do not prove perceptual fidelity, identical scenes or preservation
of every packet timestamp; ambiguous/damaged sources need separate review.

An `.avi` must probe as AVI: raw-MJPEG fallback can invent the wrong frame rate.
No header is repaired automatically. Conversion preserves variable frame timing
and skips existing sibling MP4s regardless of extension case. M4V, ASF, WebM,
TS, MXF, MOD, TOD and OGV are included in the default source extensions.

Output is staged beside its destination, receives the original timestamp,
owner/group and mode, and is published only after validation. Inputs changed
during processing are rejected. Standardization keeps its previous file as
`FILE.mp4.ORIGINAL`, without overwriting an existing previous version. An
identical candidate is skipped; a different candidate with an existing previous
version needs deliberate operator handling. Small files are probed normally;
size alone does not establish corruption.

Unrepairable video/image inputs keep their original names by default.
`MEDIA_MARK_UNREPAIRABLE=1` explicitly enables `.BROKEN` quarantine. Image repair
keeps `.CORRUPT` originals by default; its FFmpeg metadata mapping is not a
certificate that every EXIF field or animation survived. Inspect repaired images
before using them as the only viewing copy.

`archive_source_files.sh --dry-run` writes only a filename-based eligibility
preview; it creates no archive, log or temporary listing and does not decode
media. A real run validates the matching MP4, stages and byte-compares an archive
copy, publishes without clobbering, then removes the unchanged source. The
archive must be outside the scan tree. A matching name, count and duration do
not prove scene identity; review correspondence before moving masters out of a
viewing library. Moving external Immich assets can affect their application
metadata. Media `--check-config` creates no log.

These are manual single-job maintenance tools. Do not run overlapping jobs or
allow another program to edit the same files during publication. Source-change
checks reduce this risk but are not a filesystem-wide transaction or an
exclusive lock against Samba/other applications. Full validation reads both
files and adds I/O; prefer selective batches to repeated whole-library runs.

## Ambiguous ECH publication

The ECH hook verifies a failed or uncertain PATCH with a
[Cloudflare record GET](https://developers.cloudflare.com/api/resources/dns/subresources/records/methods/get/).
If the new DNS value is confirmed, rotation completes. If the old value is
confirmed, local rotation rolls back. If neither can be established, the hook
returns failure, retains both generations of keys and IDs, and writes
`.npmplus_ech_cloudflare.pending`. Later rotations refuse to proceed.

Recovery is an operator action: pause the invoking schedule, inspect the named
record through an authenticated channel, and select the matching key **and ID**
generation named in the pending file. Restore those matching runtime files and
reload NPMplus using the deployment's normal procedure. Verify the record and
service agree before removing the marker and obsolete recovery copies and
resuming rotation. Do not delete the marker merely to silence the failure.
These recovery files contain private key material; never paste them into a
ticket or commit them. A failed local rollback likewise retains recovery data.
