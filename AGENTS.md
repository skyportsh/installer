# Skyport Installer

Official bash and PHP installation, update, and Pterodactyl migration scripts for Skyport Panel and `skyportd`.

## Tech Stack

- Bash (`set -euo pipefail`) targeting Ubuntu 24.04 and Debian 13
- PHP 8.4 standalone migration helpers bootstrapping Laravel 13 + Fortify

## Commands

- `php -l lib/migrate-data.php` - Lint PHP migration helper
- `bash -n migrate-panel.sh` - Check shell script syntax
- `(cd ../panel && php artisan test --compact tests/Feature/Migration)` - Run migration security tests

## Rules

The detailed rules live in `.agents/rules/`. Read the relevant file before acting:

- **Migration Security** - [.agents/rules/migration-security.md](.agents/rules/migration-security.md) - Account collision, 2FA preservation, and secret-handling invariants for panel migration scripts
- **Protocol Versioning** - [.agents/rules/protocol-versioning.md](.agents/rules/protocol-versioning.md) - Decoupled Panel/`skyportd` version messaging and `.env` `APP_VERSION` override handling

## Universal Rules

- **NEVER** pass database passwords or `APP_KEY` values as CLI arguments; always pass secrets via environment variables.
- **ALWAYS** create temporary logs in `/tmp` with `0600` permissions and clean up temporary helper scripts in an `EXIT` trap.
- **ALWAYS** guard optional `grep` pipelines under `set -euo pipefail` with `|| true` and strip `\r` when parsing `.env` files.
