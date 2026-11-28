# Protocol Versioning

Keeps installer and updater messaging aligned with decoupled Panel/`skyportd` app versions and `protocol_version`.

## When this applies

- Editing `install-panel.sh`, `update-panel.sh`, `install-daemon.sh`, or `update-daemon.sh`.

## Rules

- **CRITICAL**: NEVER instruct operators that `skyportd` and Panel must share the same `APP_VERSION` or release tag; compatibility is governed by `config('app.protocol_version')` (`protocol_version`).
- **CRITICAL**: NEVER write `APP_VERSION` into `.env` during install or update (`panel/config/app.php` reads `composer.json` automatically unless overridden).
- **ALWAYS** warn clearly in `update-panel.sh` only when `.env` explicitly sets a stale `APP_VERSION` that differs from `composer.json`.
