# Migration Security

Security invariants for migrating users, credentials, 2FA, and servers from external panels (Pterodactyl/Pelican) into Skyport.

## When this applies

- Editing `lib/migrate-data.php`, `migrate-panel.sh`, or any data import/migration script.
- Adding tests or documentation for panel migration flows.

## Rules

- **CRITICAL**: NEVER bind an imported user or their servers to an existing Skyport account by email match alone. Fortify self-registration is unverified; colliding accounts with different password hashes MUST be skipped by default (`users_conflicted++`, `servers_skipped++`).
- **CRITICAL**: NEVER silently drop 2FA (`use_totp = 1`). Either decrypt `totp_secret` with `PTERO_APP_KEY`, validate RFC 4648 Base32 (strip trailing `=` for Google2FA), re-encrypt with `Fortify::currentEncrypter()`, generate 8 encrypted recovery codes, and set `two_factor_confirmed_at`; OR fail closed by setting `suspended_at = now()` and replacing `password` with a random 64-char hash.
- **NEVER** call PHP `unserialize()` on decrypted `totp_secret` payloads; decrypt with `unserialize = false` and unwrap `s:<len>:"...";` via regex.
- **NEVER** treat empty/null password hashes as matching (`hash_equals('', '')`); require both hashes to be non-empty.
- **ALWAYS** check both `two_factor_secret` AND `two_factor_confirmed_at` on idempotent re-runs (Fortify enforces `confirm => true`).
- **ALWAYS** evict `remember_token`, `sessions`, `passkeys`, `personal_access_tokens` (scoped by `tokenable_type`), and `password_reset_tokens` inside a `DB::transaction()` when explicitly overwriting a colliding user (`--overwrite-existing-users`), and warn if `session.driver` is not `database`.
- **ALWAYS** normalize emails with `mb_strtolower(trim($email), 'UTF-8')` and query with `LOWER(TRIM(email))`.
- **ALWAYS** prevent duplicate server inserts on re-run, refuse to attach allocations already owned by another server (`server_id IS NOT NULL`), and update `allocations.server_id` atomically when inserting a server.
- **NEVER** merge migration changes without passing Pest tests in `panel/tests/Feature/Migration/PterodactylMigrationSecurityTest.php`.
