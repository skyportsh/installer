# Skyport Installer

Official bash and PHP installation, update, and Pterodactyl migration scripts for Skyport Panel and `skyportd`.

## Tech Stack

- Bash (`set -euo pipefail`) targeting Ubuntu 24.04 and Debian 13
- Skyport Panel is a Laravel for Rust binary: installs and updates use its release tarballs
  (`skyport-panel-linux-{x86_64,aarch64}.tar.gz` + `SHA256SUMS`) and its console commands
  (`key:generate`, `environment:setup`, `migrate`, `user:create --password-file`, `schedule:run`)
- `lib/migrate-data.php` is the PHP-panel-era Pterodactyl importer; `migrate-panel.sh` refuses to
  run against a Rust panel until it is ported to a panel command

## Commands

- `bash -n install-panel.sh update-panel.sh migrate-panel.sh install-daemon.sh update-daemon.sh lib/ui.sh` - Check shell script syntax
- `shellcheck *.sh lib/ui.sh` - Lint the scripts

## Rules

The detailed rules live in `.agents/rules/`. Read the relevant file before acting:

- **Migration Security** - [.agents/rules/migration-security.md](.agents/rules/migration-security.md) - Account collision, 2FA preservation, and secret-handling invariants for panel migration scripts
- **Protocol Versioning** - [.agents/rules/protocol-versioning.md](.agents/rules/protocol-versioning.md) - Decoupled Panel/`skyportd` version messaging and `.env` `APP_VERSION` override handling

## Universal Rules

- **NEVER** pass database passwords, admin passwords or `APP_KEY` values as CLI arguments; pass secrets via environment variables, 0600 files (`user:create --password-file`) or write them into `.env` with `set_env_value`.
- **ALWAYS** create temporary logs in `/tmp` with `0600` permissions and clean up temporary helper scripts in an `EXIT` trap.
- **ALWAYS** guard optional `grep` pipelines under `set -euo pipefail` with `|| true` and strip `\r` when parsing `.env` files.
