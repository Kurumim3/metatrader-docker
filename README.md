# MetaTrader 4/5 in Docker with noVNC

Run **multiple MetaTrader 4 (MT4) and MetaTrader 5 (MT5) terminals** on the same Ubuntu/Debian VPS, without a full desktop environment. Docker, Wine and noVNC provide a lightweight browser-based desktop.

> **Disclaimer:** This independent project is not affiliated with MetaQuotes or any broker. Automated trading involves financial risk. Test with a demo account before using real funds.

## Features

- **Multiple MT4 and MT5 terminals:** Run several of each side by side, for example one per account or broker, limited by the VPS resources.
- **MT4 and MT5:** Install either one or both. The menu is available in English or Portuguese.
- **Bot deployment:** Choose which terminals receive your EAs, indicators and `.set` files.
- **Automatic start:** Installed terminals start again after a reboot or container restart.
- **Automatic sizing:** Swap and container limits are calculated from the VPS memory and disk.
- **Browser access:** Connect through noVNC using an SSH tunnel.
- **Backups and restore:** Create, validate, restore and delete backups.
- **Cloudflare WARP:** Optional connectivity modes for download issues or routing MT traffic through WARP.
- **Wine selection:** Wine 10 (recommended) or Wine 11.20.

## Requirements

| Item | Recommendation |
|---|---|
| OS | Ubuntu Server 22.04 LTS or Debian |
| RAM | 1 GB minimum (about one terminal comfortably); 2 GB+ for MT4 and MT5 together or more |
| Disk | At least 10 GB free |
| Access | Root or sudo |
| Local machine | SSH client and modern browser |
| Docker Compose | 2.24.4+ required for Full WARP mode |

Internet access is required for setup and terminal downloads. The script installs Docker when it is missing.

## Quick start

```bash
git clone https://github.com/Kurumim3/metatrader-docker.git
cd metatrader-docker
sudo bash install-mt-docker.sh
```

Choose `A` for the guided installation. Afterwards, open the menu at any time with:

```bash
sudo mt-menu
```

If the script was transferred from Windows, convert its line endings first:

```bash
sed -i 's/\r$//' install-mt-docker.sh
```

## Updating the script

```bash
cd metatrader-docker
git pull
sudo bash install-mt-docker.sh
```

Then run menu option `1`. This regenerates the project files and rebuilds the image, keeping terminal data, `.env` and extra terminals.

The **Update** action under menu option `4` only backs up, rebuilds and restarts using the files already generated. It does not apply a new version of the script.

## Management menu

| Option | Action |
|---|---|
| `A` | Guided installation (base, terminals, bots) |
| `1` | Base installation: Docker, swap, limits and image |
| `2` | Terminals: install MT4/MT5, add an extra one, remove, list |
| `3` | Send or clean EAs, indicators and `.set` files |
| `4` | Status, backups, update, logs, password, timezone, WARP and uninstall |
| `5` | Start, stop or restart the container, MT4 and MT5 |
| `6` | Access instructions |
| `L` | Change language |
| `0` | Exit |

## Command-line usage

```bash
sudo bash install-mt-docker.sh [--lang en|pt] [--show-password] [command]
```

| Command | Purpose |
|---|---|
| `guided` | Guided installation |
| `base` | Base installation |
| `terminals` | Manage terminals |
| `bots` | Send or clean EAs, indicators and `.set` files |
| `status` | Status and diagnostics |
| `backup` | Create a backup |
| `language` | Change interface language |
| `warp` | Manage Cloudflare WARP |
| `terminal-add mt4\|mt5 [id]` | Add an extra terminal |
| `terminal-remove <id>` | Remove a terminal (`--force` is required for `mt4` and `mt5`) |
| `terminal-list` | List terminals |
| `terminal-clean <id>` | Delete EAs, indicators or sets (`--eas`, `--indicators`, `--sets`, `--all`, `--yes`) |
| `help` | Show help |

Run without a command to open the menu.

## Terminals

Use menu option `2`. When installing both MT4 and MT5, MT4 is kept stopped while MT5 is installed to reduce memory use. If the MT4 installation fails, the sequence stops.

The script uses the official MetaQuotes installers unless a local installer is found in `$APP_DIR/data/installers/`, such as one from your broker.

### Multiple MT4 and MT5 terminals

You can run several MT4 and MT5 terminals at the same time, each in its own Wine prefix. All of them appear in the same noVNC desktop.

1. Install the default MT4 and/or MT5: menu `2 → 1`.
2. Add another terminal: menu `2 → 2`, choose MT4 or MT5, and press Enter for an automatic ID.
3. Repeat step 2 for each new terminal.
4. Log into the account in each one through noVNC.

Or from the command line:

```bash
sudo mt-menu terminal-add mt5          # automatic ID, e.g. mt5b
sudo mt-menu terminal-add mt4 mt4x     # custom ID
sudo mt-menu terminal-list
sudo mt-menu terminal-remove mt5b
```

There is no fixed limit, but each terminal uses memory (the script estimates about 350 MB each). On a 1 GB VPS, more than one terminal relies heavily on swap; use 2 GB or more for three or more. The container memory limit depends on the VPS size, not on the number of terminals.

Keep in mind:

- An extra terminal is a copy of the default MT4 or MT5, which must already be installed.

- The copy can include the account, EAs and settings of the original. **Check the account and automated trading in the new terminal**, to avoid running the same strategy twice.
- IDs are generated automatically. A custom ID is `mt4` or `mt5` followed by up to 3 lowercase letters or digits.
- Extra terminals get a new Wine prefix without the additional Wine components installed for the default ones. Test your EAs there.
- Menu option `5` controls only `mt4` and `mt5`.

## Wine

- **Wine 10:** Recommended for compatibility with the official MetaQuotes installer.
- **Wine 11.20 (development):** Newer, but the official installer may fail with “A debugger has been found running”. If the image build fails, the script goes back to Wine 10.

The selected version is stored in `$APP_DIR/.env`.

## Expert Advisors, indicators and `.set` files

Place files in the `EAs/` directory of the project:

```text
EAs/
├── MT4/Experts
├── MT4/Indicators
├── MT5/Experts
├── MT5/Indicators
└── sets/
```

Use `.ex4`/`.mq4` files for MT4, `.ex5`/`.mq5` files for MT5, and `.set` files for settings.

Menu option `3` asks which terminals receive the files. MT4 files go only to MT4 terminals and MT5 files only to MT5 terminals. With more than one terminal selected, it asks where each `.set` file goes.

> **Warning:** When cleaning a terminal, `all` or `sets` also deletes the original `.set` files in `EAs/sets/`. Keep a copy.

## Access through noVNC

noVNC is bound to `127.0.0.1` on the VPS. Connect through an SSH tunnel rather than exposing it.

On your local computer:

```bash
ssh -N -p 22 -L 6080:127.0.0.1:6080 root@YOUR_IP
```

Replace `YOUR_IP`, the SSH port and the username as needed. Keep the tunnel running, then open:

```text
http://localhost:6080/vnc.html?autoconnect=1&resize=scale
```

### VNC password

The password is hidden on screen by default. Reveal it in menu option `6` or with `--show-password`. It is stored in `$APP_DIR/.env`, and only its first 8 characters count. Change it in menu option `4 → 7`.

## Cloudflare WARP (optional)

Manage WARP from menu option `4 → 9`, or with the `warp` command.

- **SOCKS proxy:** A local SOCKS5 proxy, mainly for downloading installers when MetaQuotes blocks the VPS IP. If a download through WARP fails, the script turns this setting off.
- **Full WARP mode:** Routes all traffic from the MT container, including broker connections, through Cloudflare WARP.

Full WARP mode requires Docker Compose `2.24.4+` and adds roughly 100–250 MB of RAM. It can increase latency, and some brokers may not accept shared Cloudflare exit IPs. Check your broker's requirements before using it with live accounts. WARP does not guarantee a fix for connectivity issues.

## Backups and restore

Open menu option `4` to create, restore or delete backups. Backups cover all terminals, are checked for integrity and include a `.sha256` checksum. Restore rolls back if copying fails.

Backups contain account data, so store them securely. They do not include the `EAs/` directory or `$APP_DIR/.env`.

Set `BACKUP_KEEP=N` to keep only the latest `N` backups; by default all are kept:

```bash
sudo BACKUP_KEEP=5 mt-menu backup
```

Keep an independent copy of important backups and verify that restoring works.

## Resource limits

The base installation creates swap when needed and writes the container limits to `$APP_DIR/.env`. Existing values are never overwritten. To recalculate them:

```bash
sudo sed -i -E '/^(MEM_LIMIT|MEMSWAP_LIMIT|PIDS_LIMIT|SHM_SIZE)=/d' /opt/mt-docker/.env
sudo mt-menu base
```

## Configuration and data locations

| Variable | Default | Purpose |
|---|---|---|
| `APP_DIR` | `/opt/mt-docker` | Application directory |
| `ROBOS_DIR` | `<project>/EAs` | EA, indicator and `.set` files |
| `BACKUP_DIR` | `<project>/backups` | Backup location |
| `SSH_PORT` | auto-detected, otherwise `22` | Used in access instructions |

`ROBOS_DIR`, `BACKUP_DIR` and `SSH_PORT` can be set on the command line or in a `.env` file in `$APP_DIR` or next to the script.

| Path | Content |
|---|---|
| `$APP_DIR/.env` | Wine version, VNC password and limits |
| `$APP_DIR/data/prefix-*` | One Wine prefix per terminal |
| `$APP_DIR/data/installers/` | Local installers |
| `$APP_DIR/data/logs/` | Logs |

## Uninstall

Use menu option `4 → U`. The script removes the container and image and keeps data by default. EAs and backups are not removed. To delete the application directory, including all terminal data, type `APAGAR` or `DELETE` when prompted. If `EAs/` or `backups/` are inside that directory, they are deleted too.

## License

Licensed under the Apache License 2.0. See `LICENSE` for details.

## Disclaimer

This project is an independent environment-management tool for running MetaTrader on Linux. It is not financial advice and does not guarantee trading performance, profitability or uninterrupted operation. MetaTrader 4 and MetaTrader 5 are products of MetaQuotes Software Corp.; all trademarks belong to their respective owners.
