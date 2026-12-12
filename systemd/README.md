# systemd integration

These are system units, not user-manager units. Install only the service and
trigger selected for a particular host. Each template documents its instance:
the service account, root network profile or Unbound configuration name. An account instance is not a path or arbitrary hostname.

## Companion files

| Templates | Install beside the unit / prepare first |
| --- | --- |
| `cert_monitor@.service` | `cert_monitor.sh`, private `.env`, certificate read access and PFX output access |
| `docker_network@.service` | `docker_network.sh`, `.env`, Docker service and account socket access |
| `ethtool_optimizations@.service` | `ethtool_optimizations.sh`, `.env`, ethtool; runs as root |
| `ip_blocker@.service` + `.timer` | `ip_blocker.sh`, `geo_ip_downloader.sh`, `firewall_common.sh`, `firewall_cache.py`, root profile and lists, iprange, Python 3 and nftables |
| `power_state@.service` | `power_state.sh`, `.env`, private Mosquitto options, socket access and the matching udev rule |
| `vaultwarden_backup@.service` + `.timer` | Sender, private shell sidecar read by the script, data, SSH key and configured peer. Timeout 2h |
| `webos_devmode@.service` + `.timer` | Script/sidecar and SSH key; the unit owns a private StateDirectory for cached state |
| `unbound_ca_bundle_reload@.path` + `.service` | Unbound control socket and distribution-specific CA bundle paths |
| `unbound_cache_dump@.service` + `.timer` | Writable `/var/lib/INSTANCE`, Unbound account and control socket |
| `unbound_roothints@.service` + `.timer` | Root-hints helper at the exact libexec path below; Unbound config and control socket |
| `kbd_backlight_off@.service` | Actual sysfs LED name as the escaped instance; no script |
| `getty@.service.d/` | Getty drop-in; applies console blanking and powerdown through optional `setterm` commands |

The getty drop-in sets a one-minute idle timeout before starting the login
console and re-arms it after startup. Keyboard input wakes the display and
restarts the timeout. Display setup is best-effort so it cannot prevent console
login when power management is unavailable.

`cert_monitor` reads its `.env` through `EnvironmentFile=`. Keep that file
compatible with systemd's environment syntax. Other script-specific sidecars
are normally sourced by the script; do not put arbitrary shell syntax in a file
also consumed as a systemd `EnvironmentFile=`.

The templates use recent systemd sandboxing. The power-state retry settings
require systemd 254 or newer
([upstream directive definition](https://github.com/systemd/systemd/blob/main/man/systemd.service.xml)).
The Unbound CA helper requires `fast_reload` support
([Unbound 1.23.0 or newer](https://www.nlnetlabs.nl/news/2025/Apr/24/unbound-1.23.0-released/)).
That command needs a threaded build and has configuration limitations and extra
temporary memory use; review the
[Unbound control manual](https://unbound.docs.nlnetlabs.nl/en/latest/manpages/unbound-control.html).
Check these features on the target before enabling the corresponding unit.

## Install and validate a selected pair

First install the component's script and configuration. In the following webOS
example, replace `ACCOUNT` with the real account owning the scripts directory.
Run the commands from the repository root:

```bash
sudo install -m 0644 systemd/webos_devmode@.service systemd/webos_devmode@.timer /etc/systemd/system/
sudo systemctl daemon-reload
systemd-analyze verify webos_devmode@ACCOUNT.service webos_devmode@ACCOUNT.timer
```

Validate the concrete instance so systemd checks its actual executable path.
A manual run performs the real operation:

```bash
sudo systemctl start webos_devmode@ACCOUNT.service
systemctl status webos_devmode@ACCOUNT.service
sudo systemctl enable --now webos_devmode@ACCOUNT.timer
systemctl list-timers webos_devmode@ACCOUNT.timer
```

Use the equivalent selected service/trigger for other components. Timers and
paths select their same-name service; do not add an unnecessary `Unit=`.
One-shot services can be inactive after successful completion; check their exit
result and actual output. A loaded unit or an active timer does not prove that
the underlying backup, DNS update or device action succeeded.

The firewall is ordered after `network.target`, without waiting for Docker or
`network-online.target`. This is not a connectivity guarantee: actual sources
have bounded download attempts and validated per-source caches. A failed run is
retried after 60 seconds without a start-limit cutoff; successful runs keep the
timer's schedule (first attempt 20 seconds after timer activation, then every
four hours). Missing required data prevents replacement of live rules.

This deliberately does not persist firewall tables across reboots or promise
protection before the first successful run. Keep the router/OCI access policy
in force. Missing flowtable interfaces only disable offload; they do not block
the base filter. See the [firewall guide](../src/scripts/README.md#firewall)
for policy, cache handling, NAT and flow offload.

## Root network units

**Migrate files before replacing the firewall or Ethernet unit.** The instance
selects a profile under `/etc/linux-scripts/PROFILE`. Root no longer executes
the scripts in the account home. Keep a working management session and a copy
of the old installation. Complete these steps with the old schedule stopped
and no running refresh. Retain the current kernel table throughout migration.

1. Install the four files listed above and `ethtool_optimizations.sh` as needed
   under `/usr/local/libexec/linux-scripts`. Use root-owned directories and
   executables at mode 0755. The sourced library can use 0644.
2. Create `/etc/linux-scripts/PROFILE` as root with mode 0700. Review and copy
   `ip_blocker.env`, optional `geo_ip_downloader.env` and, if used,
   `ethtool_optimizations.env` as root-owned regular files at 0600. Remove
   overrides for the old list and lock paths. Leave the global lock at
   `/run/ip_blocker.lock/lock` for both service and CLI.
3. Put the manual trees under `/etc/linux-scripts/PROFILE/lists`. Create all
   four directories `{allow,block}/manual/{v4,v6}` even when empty. Include
   `sources.txt`, `domains.txt` and any legacy manual files. Keep this tree
   read-only to the service. Put a trusted copy of the other list data under
   `/var/lib/linux-scripts/PROFILE/lists`. Preserve hidden generations, relative
   aliases and timestamps together. Use root ownership and mode 0700 on the
   state directory. Review cache links before use.
4. Validate the same paths used by the unit. Replace `PROFILE` throughout.

```bash
sudo env IP_BLOCKER_ENV_FILE=/etc/linux-scripts/PROFILE/ip_blocker.env \
  GEOIP_ENV_FILE=/etc/linux-scripts/PROFILE/geo_ip_downloader.env \
  IP_BLOCKER_LIST_DIR=/var/lib/linux-scripts/PROFILE/lists \
  IP_BLOCKER_POLICY_DIR=/etc/linux-scripts/PROFILE/lists \
  /usr/local/libexec/linux-scripts/ip_blocker.sh --check-config
sudo env ETHTOOL_ENV_FILE=/etc/linux-scripts/PROFILE/ethtool_optimizations.env \
  /usr/local/libexec/linux-scripts/ethtool_optimizations.sh --dry-run
```

Install the matching templates, reload the manager and verify the concrete
instances with `systemd-analyze verify`. Start each selected service once.
Check its journal, actual sets, new connections and offload settings before
enabling the schedule. To roll back, stop the schedule, restore matching old
files and units together, reload and verify again. Never remove a lock while
another process may hold it.

If protection must start before networking, arrange a separate local boot
policy on that host and test offline boot, administrative access and recovery
before enabling it. These templates leave upstream restrictions in place.

## Root-hints helper installation and recovery

The root-hints unit invokes `unbound_update_root_hints.sh` to download, validate
and publish hints, with rollback on failure. Install the helper and units before
enabling the timer. This example uses the `unbound` instance:

```bash
sudo install -d -m 0755 /usr/local/libexec/linux-scripts
sudo install -m 0755 src/scripts/unbound_update_root_hints.sh /usr/local/libexec/linux-scripts/unbound_update_root_hints.sh
sudo install -m 0644 systemd/unbound_roothints@.service systemd/unbound_roothints@.timer /etc/systemd/system/
sudo systemctl daemon-reload
systemd-analyze verify unbound_roothints@unbound.service unbound_roothints@unbound.timer
```

For the normal `unbound` instance, the unit uses `/etc/unbound/root.hints`,
`/etc/unbound/unbound.conf` and `/run/unbound/unbound.ctl`. Confirm that these
match the existing installation; adapt a drop-in if they differ. The service
needs curl, unbound-checkconf and unbound-control. It publishes a mode-0644 file
only after a successful download; unchanged hints do not trigger a reload.

After publication, the helper checks configuration and reloads Unbound. On
failure it restores the previous inode, ownership and permissions, then reloads
the previous configuration. If recovery also fails, `.root-hints.*` beside the
destination contains the previous and candidate files and the service fails.
Keep that directory until the chosen hints, configuration and actual DNS service
have been checked. No automatic deletion of failed recovery data is scheduled.

## Local development verification

`bash tests/test_systemd_units.sh` checks template/trigger conventions and asks
systemd-analyze to parse the units in a temporary synthetic installation. Dummy
executables satisfy missing host packages; no service is started. The separate
root-hints test injects download, validation, reload and rollback failures.
These checks do not replace validation on the deployment host.
