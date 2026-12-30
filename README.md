# Route10 DNSCrypt-Proxy

[![CI](https://img.shields.io/github/actions/workflow/status/unflawed-code/route10-dnscrypt-proxy/ci.yml?label=CI)](https://github.com/unflawed-code/route10-dnscrypt-proxy/actions/workflows/ci.yml)
[![SLSA Provenance](https://img.shields.io/github/actions/workflow/status/unflawed-code/route10-dnscrypt-proxy/release-provenance.yml?branch=main&label=SLSA%20Provenance)](SUPPLY_CHAIN.md)
[![Semgrep CE](https://img.shields.io/github/actions/workflow/status/unflawed-code/route10-dnscrypt-proxy/semgrep-ce.yml?label=Semgrep%20CE)](https://github.com/unflawed-code/route10-dnscrypt-proxy/actions/workflows/semgrep-ce.yml)
[![FileScan.IO Scan](https://img.shields.io/github/actions/workflow/status/unflawed-code/route10-dnscrypt-proxy/filescan-scan.yml?label=FileScan.IO%20Scan)](https://github.com/unflawed-code/route10-dnscrypt-proxy/actions/workflows/filescan-scan.yml)

A specialized deployment of DNSCrypt-proxy (v2.1.22) optimized for the Alta Labs Route10 router environment.

## Custom Features

- **Storage Optimized (UPX)**: Uses high-ratio compression to reduce the binary footprint from ~15MB to ~5MB, preserving space on the limited 25MB `/cfg` partition.
- **Persistent /cfg Integration**: Fully self-contained in `/cfg/dnscrypt-proxy` to ensure the installation survives system reboots and firmware updates.
- **Dynamic Configuration Overrides**: Core configuration files `setup.toml` and `dnscrypt-proxy.toml` support `setup-custom.toml` and `dnscrypt-proxy-custom.toml` to override values.
- **Automated Boot Integration**: Automatically injects a startup hook into `/cfg/post-cfg.sh` to manage the service lifecycle across reboots.
- **Robust DNS Cutover**: `start.sh` handles the complex handoff between `dnsmasq` and DNSCrypt, ensuring a switch only after an upstream connection is verified.
- **Flexible DNS Filtering**: Supports dynamic DNS filtering. Multiple URL sources (Hagezi, etc.) can be configured. These are merged into a single blocklist file.
- **Automated Filter Updates**: A dedicated `update-filters.sh` script installs a `crontab` entry to refresh and reload filters daily (defaults to 4:00 AM).
- **Configurable Auto-Updater**: Supports manual update checks and optional cron-driven release checks via `proxy.sh updater`. Auto-update scheduling is controlled by `settings.enable_auto_update` (`0` by default) and `settings.updater_check_cron` in `conf/setup.toml`.

## Installation & Usage

Configuration files now live under `conf/`.

1. **Deploy**: Copy all files to `/cfg/dnscrypt-proxy/`.
2. **Permissions**: `chmod 700 /cfg/dnscrypt-proxy/*.sh /cfg/dnscrypt-proxy/scripts/*.sh`
3. **Install**: Run `/cfg/dnscrypt-proxy/setup.sh`.
   - This installs the binary and adds a commented boot hook to `/cfg/post-cfg.sh`.
4. **Start**: Run `/cfg/dnscrypt-proxy/proxy.sh start`.

## Router Integration Notes

- **`https-dns-proxy` handoff**: `start.sh` assumes DNSCrypt becomes the active upstream resolver. After DNSCrypt is verified, the script stops the `https-dns-proxy` service.
- **`dnsmasq` upstream cutover**: `start.sh` rewrites the `dnsmasq` upstream configuration so the router uses only `127.0.0.1#5059`.
- **WAN DNS disabled via `noresolv=1`**: the script sets `dhcp.@dnsmasq[0].noresolv='1'`, preventing parallel resolution through ISP/WAN-provided servers.
- **Rollback behavior**: if DNSCrypt cannot be validated, the script automatically restores the previous `dnsmasq` configuration to prevent internet loss.

## Configuration

| Base File | Override File | Purpose |
| :--- | :--- | :--- |
| `conf/setup.toml` | `conf/setup-custom.toml` | Versions, update schedule, blocklist sources, and storage paths. |
| `conf/dnscrypt-proxy.toml` | `conf/dnscrypt-proxy-custom.toml` | Standard dnscrypt-proxy settings. |

## CLI Reference

Both main scripts support a `-f` (force) flag for specific maintenance tasks:

### `proxy.sh start -f`

- **Action**: Force Restart.
- **Behavior**: Kills any existing `dnscrypt-proxy` processes, rebuilds the temporary runtime configuration from scratch (merging all active overrides), and performs a full service validation and `dnsmasq` cutover check.
- **Use Case**: Use this after making changes to any `.toml` file to ensure they are applied immediately.

### `proxy.sh update-filters -f`

- **Action**: Force Filter Refresh.
- **Behavior**: Bypasses the default 12-hour staleness check and immediately downloads fresh blocklists from the configured sources. It then signals `dnscrypt-proxy` (via `SIGHUP`) to reload the new filters.
- **Use Case**: Use this if you want to update your blocklists immediately without waiting for the next scheduled cron job.

### `proxy.sh updater check`

- **Action**: Check for a newer GitHub release.
- **Behavior**: Compares the installed version with the latest published release tag. If a newer version exists, the updater downloads the release archive, preserves local custom configuration files, reruns `setup.sh` (omitting binary download if the version has not changed), and restarts the service.
- **Use Case**: Use this for a normal manual update check or to verify that auto-update would succeed.

### `proxy.sh watchdog`

- **Action**: Health check and automatic repair.
- **Behavior**: Runs every minute from cron. It checks that `dnscrypt-proxy` is running, listening on port `5059`, and that `dnsmasq` uses `127.0.0.1#5059`. It also checks that queries resolve, once every 5 minutes. Two failed query checks are needed before a restart. Repairs are limited to one action every 5 minutes to avoid repeated restarts during a WAN outage. If a check fails, it starts or restarts the proxy and repairs the `dnsmasq` cutover.
- **Use Case**: Recover automatically after a crash or a firmware reset that changes `dnsmasq`.

### `proxy.sh updater force`

- **Action**: Force an update cycle.
- **Behavior**: Runs the same archive download and install path even if the current version already matches the latest release.
- **Use Case**: Use this to repair an install, reapply the latest packaged scripts, or validate the updater path.

### Updater Notes

- Manual update command:
  - `/cfg/dnscrypt-proxy/proxy.sh updater check`
- Auto-update cron command:
  - `/bin/ash /cfg/dnscrypt-proxy/proxy.sh updater check >/dev/null 2>&1`
- Auto-update only runs when `settings.enable_auto_update=1` in `conf/setup.toml` or `conf/setup-custom.toml`.
- Updater logs are written to:
  - `/var/log/dnscrypt-proxy-updater.log`
- After updates, shell entrypoints are rechecked and execute permissions are repaired automatically if needed.

## Maintenance

- **Service Status**: `ps w | grep [d]nscrypt-proxy`
- **Logs**: `/var/log/dnscrypt-proxy.log`
- **Updater Logs**: `/var/log/dnscrypt-proxy-updater.log`

## Supply Chain & Verification

Release artifacts include SHA256 checksums and SLSA Build L3 provenance generated by the official SLSA GitHub Generator. See [SUPPLY_CHAIN.md](SUPPLY_CHAIN.md) for verification steps.

Releases from `v3.4.1` are also signed with a detached ECDSA P-256 signature,
and the router refuses to apply an update that does not verify. The trust anchor
that check is pinned against is mirrored outside the repository at
[gist.github.com/unflawed-code/54722b59bf2408d54356ec6495a89098](https://gist.github.com/unflawed-code/54722b59bf2408d54356ec6495a89098),
so a first install can be compared against a copy that did not come from this
repository. For the full path from download to a verified install, see
[Verify A Release](SUPPLY_CHAIN.md#verify-a-release).
