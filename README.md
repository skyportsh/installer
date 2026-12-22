# Skyport Installer

Official installation scripts for the Skyport Panel and skyportd daemon.

## Quick Install

**Panel:**
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/skyportsh/installer/main/install-panel.sh)
```

**Daemon:**
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/skyportsh/installer/main/install-daemon.sh)
```

## Supported Operating Systems

| OS | Versions |
|---|---|
| Ubuntu | 24.04 |
| Debian | 13 |

## Panel Stack

- Skyport Panel: a single binary built on Laravel for Rust (no PHP, Node.js or Composer)
- Pre-built release tarballs for x86_64 and aarch64, verified by SHA-256 (bleeding edge builds `main` from source with Rust and Bun)
- SQLite (default) or MySQL/MariaDB
- Nginx reverse proxy, with an optional Let's Encrypt certificate via Certbot
- systemd: `skyport-panel.service`, `skyport-queue.service` (background jobs), plus `skyport-scheduler.timer` running the scheduler every minute

## Daemon

The daemon installer downloads a pre-built binary (stable) or compiles from source (bleeding edge) and configures a systemd service.

## Updating

**Panel:**
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/skyportsh/installer/main/update-panel.sh)
```

**Daemon:**
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/skyportsh/installer/main/update-daemon.sh)
```

Both scripts back up your data before updating and restart services automatically. The panel updater downloads the new version while the old one keeps running, swaps it in (keeping the previous version in `/var/www/skyport.previous`), and rolls back on its own if anything fails before the database migrations.

`update-panel.sh` also upgrades a PHP panel (1.0.0-alpha2 and earlier) to the Rust panel in place: the database, `.env`, uploads and themes are kept, the SSR service is removed, `skyport-queue.service` is switched to `skyport-panel queue:work`, and everyone has to sign in again afterwards.

## Migrating from Pterodactyl

> [!WARNING]
> Pterodactyl migration is temporarily unavailable: its importer runs inside the PHP panel, and Skyport Panel 1.0.0-alpha3 and later run on Rust. It will come back as a panel command.

On a PHP Skyport panel (1.0.0-alpha2 and earlier), install Skyport first, then run the migration script on the same machine:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/skyportsh/installer/main/migrate-panel.sh)
```

This migrates users, locations, nodes, eggs (→ cargo), allocations, and servers. User passwords are preserved so existing users can log in immediately.

## License

MIT
