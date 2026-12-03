<?php

declare(strict_types=1);

/**
 * Pterodactyl → Skyport data migration helper.
 * Run from the Skyport panel directory:
 *   PTERO_DB_PASS=xxx PTERO_APP_KEY=base64:... php migrate-data.php [--overwrite-existing-users] <host> <port> <database> <user>
 */

use App\Models\User;
use Illuminate\Encryption\Encrypter;
use Illuminate\Support\Carbon;
use Illuminate\Support\Collection;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Hash;
use Illuminate\Support\Facades\Schema;
use Illuminate\Support\Str;
use Laravel\Fortify\Fortify;
use Laravel\Fortify\RecoveryCode;

if (! function_exists('skyport_ptero_create_encrypter')) {
    function skyport_ptero_create_encrypter(?string $appKey, string $cipher = 'AES-256-CBC'): ?Encrypter
    {
        if ($appKey === null) {
            return null;
        }

        $trimmed = trim($appKey);
        if ($trimmed === '') {
            return null;
        }

        if (str_starts_with($trimmed, 'base64:')) {
            $rawKey = base64_decode(substr($trimmed, 7), true);
            if ($rawKey === false) {
                return null;
            }
        } else {
            $rawKey = $trimmed;
        }

        if (! Encrypter::supported($rawKey, $cipher)) {
            return null;
        }

        return new Encrypter($rawKey, $cipher);
    }
}

if (! function_exists('skyport_ptero_decrypt_totp_secret')) {
    function skyport_ptero_decrypt_totp_secret(?Encrypter $encrypter, ?string $rawSecret): ?string
    {
        if ($encrypter === null || $rawSecret === null || trim($rawSecret) === '') {
            return null;
        }

        try {
            $decrypted = $encrypter->decrypt($rawSecret, false);
        } catch (\Throwable) {
            return null;
        }

        if (! is_string($decrypted)) {
            return null;
        }

        if (preg_match('/^s:(\d+):"([^"]+)";$/', $decrypted, $matches) === 1 && strlen($matches[2]) === (int) $matches[1]) {
            $decrypted = $matches[2];
        }

        $normalized = strtoupper(trim($decrypted));

        if (preg_match('/^[A-Z2-7]+=*$/', $normalized) !== 1) {
            return null;
        }

        $secret = rtrim($normalized, '=');

        if (strlen($secret) < 16) {
            return null;
        }

        return $secret;
    }
}

if (! function_exists('skyport_ptero_parse_timestamp')) {
    function skyport_ptero_parse_timestamp(?string $value): mixed
    {
        if ($value === null) {
            return now();
        }

        $trimmed = trim($value);
        if ($trimmed === '' || str_starts_with($trimmed, '0000-00-00')) {
            return now();
        }

        try {
            $parsed = Carbon::parse($trimmed);

            return $parsed->year >= 1970 ? $parsed : now();
        } catch (\Throwable) {
            return now();
        }
    }
}

if (! function_exists('skyport_ptero_table_columns')) {
    /**
     * @return list<string>
     */
    function skyport_ptero_table_columns(PDO $ptero, string $table): array
    {
        if (preg_match('/^[a-z_]+$/', $table) !== 1) {
            return [];
        }

        $driver = (string) $ptero->getAttribute(PDO::ATTR_DRIVER_NAME);

        if ($driver === 'sqlite') {
            $rows = $ptero->query("PRAGMA table_info({$table})")->fetchAll(PDO::FETCH_ASSOC);

            return array_values(array_map(static fn (array $row): string => (string) $row['name'], $rows));
        }

        $rows = $ptero->query("SHOW COLUMNS FROM `{$table}`")->fetchAll(PDO::FETCH_ASSOC);

        return array_values(array_map(static fn (array $row): string => (string) $row['Field'], $rows));
    }
}

if (! function_exists('skyport_build_migrated_two_factor_state')) {
    /**
     * @return array{enabled: bool, locked: bool, two_factor_secret: ?string, two_factor_recovery_codes: ?string, two_factor_confirmed_at: mixed}
     */
    function skyport_build_migrated_two_factor_state(
        bool $useTotp,
        ?string $rawTotpSecret,
        ?string $totpAuthenticatedAt,
        ?Encrypter $pteroEncrypter,
    ): array {
        if (! $useTotp) {
            return [
                'enabled' => false,
                'locked' => false,
                'two_factor_secret' => null,
                'two_factor_recovery_codes' => null,
                'two_factor_confirmed_at' => null,
            ];
        }

        $plainSecret = skyport_ptero_decrypt_totp_secret($pteroEncrypter, $rawTotpSecret);

        if ($plainSecret === null) {
            return [
                'enabled' => false,
                'locked' => true,
                'two_factor_secret' => null,
                'two_factor_recovery_codes' => null,
                'two_factor_confirmed_at' => null,
            ];
        }

        $encrypter = Fortify::currentEncrypter();
        $recoveryCodes = Collection::times(8, static fn (): string => RecoveryCode::generate())->all();

        return [
            'enabled' => true,
            'locked' => false,
            'two_factor_secret' => $encrypter->encrypt($plainSecret),
            'two_factor_recovery_codes' => $encrypter->encrypt(json_encode($recoveryCodes, JSON_THROW_ON_ERROR)),
            'two_factor_confirmed_at' => skyport_ptero_parse_timestamp($totpAuthenticatedAt),
        ];
    }
}

if (! function_exists('skyport_evict_user_sessions_and_tokens')) {
    /**
     * @param  callable(string): void  $log
     */
    function skyport_evict_user_sessions_and_tokens(int $userId, string $normalizedEmail, callable $log): void
    {
        $sessionDriver = (string) config('session.driver', 'database');
        $sessionTable = (string) config('session.table', 'sessions');

        if (Schema::hasTable($sessionTable)) {
            DB::table($sessionTable)->where('user_id', $userId)->delete();
        }

        if ($sessionDriver !== 'database' && $sessionDriver !== 'array') {
            $log("SECURITY: Session driver is '{$sessionDriver}' — active sessions for user id={$userId} cannot be selectively evicted from DB. Flush your session store or rotate APP_KEY.");
        }

        if (Schema::hasTable('passkeys')) {
            DB::table('passkeys')->where('user_id', $userId)->delete();
        }

        if (Schema::hasTable('personal_access_tokens')) {
            DB::table('personal_access_tokens')
                ->where('tokenable_type', User::class)
                ->where('tokenable_id', $userId)
                ->delete();
        }

        if (Schema::hasTable('api_keys') && Schema::hasColumn('api_keys', 'user_id')) {
            DB::table('api_keys')->where('user_id', $userId)->delete();
        }

        if (Schema::hasTable('password_reset_tokens')) {
            DB::table('password_reset_tokens')->whereRaw('LOWER(TRIM(email)) = ?', [$normalizedEmail])->delete();
        }
    }
}

if (! function_exists('skyport_migrate_from_pterodactyl')) {
    /**
     * @param  array{
     *     ptero_app_key?: ?string,
     *     ptero_app_cipher?: string,
     *     overwrite_existing_users?: bool,
     *     logger?: callable(string): void
     * }  $options
     * @return array<string, int>
     */
    function skyport_migrate_from_pterodactyl(PDO $ptero, array $options = []): array
    {
        $overwriteExistingUsers = (bool) ($options['overwrite_existing_users'] ?? false);
        $pteroAppKey = isset($options['ptero_app_key']) ? (string) $options['ptero_app_key'] : null;
        $pteroAppCipher = (string) ($options['ptero_app_cipher'] ?? 'AES-256-CBC');
        $log = $options['logger'] ?? static function (string $message): void {
            fwrite(STDERR, $message . "\n");
        };

        $pteroEncrypter = skyport_ptero_create_encrypter($pteroAppKey, $pteroAppCipher);

        $results = [
            'users' => 0,
            'users_2fa_migrated' => 0,
            'users_2fa_locked' => 0,
            'users_conflicted' => 0,
            'users_overwritten' => 0,
            'locations' => 0,
            'nodes' => 0,
            'cargo' => 0,
            'allocations' => 0,
            'servers' => 0,
            'servers_skipped' => 0,
        ];

        // ── Users ──
        $userColumns = skyport_ptero_table_columns($ptero, 'users');
        $useTotpExpr = in_array('use_totp', $userColumns, true) ? 'COALESCE(use_totp, 0) as use_totp' : '0 as use_totp';
        $totpSecretExpr = in_array('totp_secret', $userColumns, true) ? 'totp_secret' : 'NULL as totp_secret';
        $totpAuthAtExpr = in_array('totp_authenticated_at', $userColumns, true) ? 'totp_authenticated_at' : 'NULL as totp_authenticated_at';

        $users = $ptero->query(
            "SELECT id, COALESCE(name_first,'') as name_first, COALESCE(name_last,'') as name_last, email, password, root_admin, {$useTotpExpr}, {$totpSecretExpr}, {$totpAuthAtExpr}, created_at FROM users"
        )->fetchAll(PDO::FETCH_ASSOC);

        $userMap = [];
        foreach ($users as $u) {
            $email = mb_strtolower(trim((string) $u['email']), 'UTF-8');
            if ($email === '') {
                $log("Skipping Pterodactyl user id={$u['id']} with empty email.");
                continue;
            }

            $name = trim($u['name_first'] . ' ' . $u['name_last']) ?: $email;
            $pteroPassword = (string) ($u['password'] ?? '');
            $hasEmptyPassword = $pteroPassword === '';
            $useTotp = (bool) ($u['use_totp'] ?? false);
            $twoFactor = skyport_build_migrated_two_factor_state(
                $useTotp,
                isset($u['totp_secret']) ? (string) $u['totp_secret'] : null,
                isset($u['totp_authenticated_at']) ? (string) $u['totp_authenticated_at'] : null,
                $pteroEncrypter,
            );
            $mustLock = $twoFactor['locked'] || $hasEmptyPassword;

            $existing = DB::table('users')->whereRaw('LOWER(TRIM(email)) = ?', [$email])->first();

            if ($existing !== null) {
                $existingPassword = (string) ($existing->password ?? '');
                $passwordMatches = $existingPassword !== '' && $pteroPassword !== '' && hash_equals($existingPassword, $pteroPassword);

                if ($passwordMatches) {
                    $userMap[$u['id']] = $existing->id;

                    $missingConfirmedTwoFactor = empty($existing->two_factor_secret) || empty($existing->two_factor_confirmed_at);

                    if ($useTotp && $missingConfirmedTwoFactor) {
                        DB::transaction(static function () use ($existing, $email, $twoFactor, $log): void {
                            if ($twoFactor['locked']) {
                                DB::table('users')->where('id', $existing->id)->update([
                                    'password' => Hash::make(Str::random(64)),
                                    'suspended_at' => now(),
                                    'two_factor_secret' => null,
                                    'two_factor_recovery_codes' => null,
                                    'two_factor_confirmed_at' => null,
                                    'remember_token' => null,
                                    'updated_at' => now(),
                                ]);
                                skyport_evict_user_sessions_and_tokens((int) $existing->id, $email, $log);
                            } else {
                                DB::table('users')->where('id', $existing->id)->update([
                                    'two_factor_secret' => $twoFactor['two_factor_secret'],
                                    'two_factor_recovery_codes' => $twoFactor['two_factor_recovery_codes'],
                                    'two_factor_confirmed_at' => $twoFactor['two_factor_confirmed_at'],
                                    'remember_token' => null,
                                    'updated_at' => now(),
                                ]);
                                skyport_evict_user_sessions_and_tokens((int) $existing->id, $email, $log);
                            }
                        });

                        if ($twoFactor['locked']) {
                            $results['users_2fa_locked']++;
                            $log("SECURITY: Locked user {$email} (id={$existing->id}) — Pterodactyl 2FA secret could not be decrypted; password invalidated and account suspended to prevent 2FA downgrade.");
                        } else {
                            $results['users_2fa_migrated']++;
                        }
                    }

                    continue;
                }

                if ($overwriteExistingUsers) {
                    DB::transaction(static function () use ($existing, $email, $name, $u, $pteroPassword, $twoFactor, $mustLock, $log): void {
                        DB::table('users')->where('id', $existing->id)->update([
                            'name' => $name,
                            'email' => $email,
                            'password' => $mustLock ? Hash::make(Str::random(64)) : $pteroPassword,
                            'is_admin' => (bool) $u['root_admin'],
                            'suspended_at' => $mustLock ? now() : null,
                            'two_factor_secret' => $twoFactor['two_factor_secret'],
                            'two_factor_recovery_codes' => $twoFactor['two_factor_recovery_codes'],
                            'two_factor_confirmed_at' => $twoFactor['two_factor_confirmed_at'],
                            'remember_token' => null,
                            'updated_at' => now(),
                        ]);

                        skyport_evict_user_sessions_and_tokens((int) $existing->id, $email, $log);
                    });

                    $userMap[$u['id']] = $existing->id;
                    $results['users_overwritten']++;

                    if ($twoFactor['enabled']) {
                        $results['users_2fa_migrated']++;
                    } elseif ($twoFactor['locked']) {
                        $results['users_2fa_locked']++;
                        $log("SECURITY: Locked overwritten user {$email} (id={$existing->id}) — Pterodactyl 2FA secret could not be decrypted; password invalidated and account suspended to prevent 2FA downgrade.");
                    } elseif ($hasEmptyPassword) {
                        $log("SECURITY: Locked overwritten user {$email} (id={$existing->id}) — empty Pterodactyl password hash.");
                    }

                    continue;
                }

                $results['users_conflicted']++;
                $log("CONFLICT: Skipping Pterodactyl user {$email} (ptero_id={$u['id']}): existing Skyport account (id={$existing->id}) has different credentials. Servers for this user will NOT be reassigned. Delete the colliding account or re-run with --overwrite-existing-users after verifying ownership.");
                continue;
            }

            try {
                $createdAt = skyport_ptero_parse_timestamp(isset($u['created_at']) ? (string) $u['created_at'] : null);
                $id = DB::table('users')->insertGetId([
                    'name' => $name,
                    'email' => $email,
                    'password' => $mustLock ? Hash::make(Str::random(64)) : $pteroPassword,
                    'is_admin' => (bool) $u['root_admin'],
                    'suspended_at' => $mustLock ? now() : null,
                    'two_factor_secret' => $twoFactor['two_factor_secret'],
                    'two_factor_recovery_codes' => $twoFactor['two_factor_recovery_codes'],
                    'two_factor_confirmed_at' => $twoFactor['two_factor_confirmed_at'],
                    'created_at' => $createdAt,
                    'updated_at' => $createdAt,
                ]);
            } catch (\Throwable $e) {
                $results['users_conflicted']++;
                $log("CONFLICT: Failed to insert Pterodactyl user {$email} (ptero_id={$u['id']}): {$e->getMessage()}");
                continue;
            }

            $userMap[$u['id']] = $id;
            $results['users']++;

            if ($twoFactor['enabled']) {
                $results['users_2fa_migrated']++;
            } elseif ($twoFactor['locked']) {
                $results['users_2fa_locked']++;
                $log("SECURITY: Locked user {$email} (id={$id}) — Pterodactyl 2FA secret could not be decrypted; password invalidated and account suspended to prevent 2FA downgrade.");
            } elseif ($hasEmptyPassword) {
                $log("SECURITY: Locked user {$email} (id={$id}) — empty Pterodactyl password hash.");
            }
        }

        // ── Locations ──
        $locations = $ptero->query('SELECT id, short FROM locations')->fetchAll(PDO::FETCH_ASSOC);

        $locationMap = [];
        foreach ($locations as $loc) {
            $name = $loc['short'] ?: 'Default';
            $country = 'Unknown';
            if ($name === '--') {
                $name = 'Default';
            }
            if (preg_match('/,\s*([A-Z]{2})$/', (string) $loc['short'], $m)) {
                $country = $m[1];
                $name = trim((string) preg_replace('/,\s*[A-Z]{2}$/', '', (string) $loc['short']));
            }
            $existing = DB::table('locations')->where('name', $name)->first();
            if ($existing) {
                $locationMap[$loc['id']] = $existing->id;
                continue;
            }
            $id = DB::table('locations')->insertGetId([
                'name' => $name,
                'country' => $country,
                'created_at' => now(),
                'updated_at' => now(),
            ]);
            $locationMap[$loc['id']] = $id;
            $results['locations']++;
        }

        // ── Nodes ──
        $nodes = $ptero->query('SELECT id, name, fqdn, daemonListen, daemonSFTP, scheme, location_id FROM nodes')->fetchAll(PDO::FETCH_ASSOC);

        $nodeMap = [];
        foreach ($nodes as $n) {
            $useSsl = $n['scheme'] === 'https';
            $locationId = $locationMap[$n['location_id']] ?? DB::table('locations')->value('id');
            $fqdn = $n['fqdn'];

            $existing = DB::table('nodes')->where('name', $n['name'])->first();
            if ($existing) {
                $nodeMap[$n['id']] = $existing->id;
                continue;
            }

            if (DB::table('nodes')->where('fqdn', $fqdn)->exists()) {
                $fqdn = $fqdn . ':' . $n['daemonListen'];
            }

            $id = DB::table('nodes')->insertGetId([
                'location_id' => $locationId,
                'name' => $n['name'],
                'fqdn' => $fqdn,
                'daemon_port' => (int) $n['daemonListen'],
                'sftp_port' => (int) $n['daemonSFTP'],
                'use_ssl' => $useSsl,
                'created_at' => now(),
                'updated_at' => now(),
            ]);
            $nodeMap[$n['id']] = $id;
            $results['nodes']++;
        }

        // ── Eggs → Cargo ──
        $eggs = $ptero->query("SELECT id, name, author, startup, COALESCE(config_stop,'') as config_stop, COALESCE(docker_images,'{}') as docker_images, COALESCE(script_container,'') as script_container, COALESCE(script_entry,'') as script_entry, COALESCE(script_install,'') as script_install FROM eggs")->fetchAll(PDO::FETCH_ASSOC);

        $cargoMap = [];
        foreach ($eggs as $egg) {
            $slug = Str::slug((string) $egg['name']);
            $existing = DB::table('cargos')->where('slug', $slug)->first();
            if ($existing) {
                $cargoMap[$egg['id']] = $existing->id;
                continue;
            }

            $dockerImages = json_decode((string) $egg['docker_images'], true) ?: [];

            $definition = [
                'startup' => $egg['startup'],
                'stop' => $egg['config_stop'] ?: 'stop',
            ];

            $id = DB::table('cargos')->insertGetId([
                'name' => $egg['name'],
                'slug' => $slug,
                'author' => $egg['author'] ?: 'unknown',
                'description' => 'Migrated from Pterodactyl',
                'source_type' => 'native',
                'startup_command' => $egg['startup'],
                'config_stop' => $egg['config_stop'] ?: null,
                'docker_images' => json_encode($dockerImages),
                'install_script' => $egg['script_install'] ?: null,
                'install_container' => $egg['script_container'] ?: null,
                'install_entrypoint' => $egg['script_entry'] ?: null,
                'definition' => json_encode($definition),
                'cargofile' => json_encode($definition),
                'created_at' => now(),
                'updated_at' => now(),
            ]);
            $cargoMap[$egg['id']] = $id;
            $results['cargo']++;
        }

        // ── Allocations ──
        $allocations = $ptero->query('SELECT id, node_id, ip, port, ip_alias FROM allocations')->fetchAll(PDO::FETCH_ASSOC);

        $allocMap = [];
        $allocBatch = [];
        $allocPteroIds = [];

        foreach ($allocations as $a) {
            $nodeId = $nodeMap[$a['node_id']] ?? null;
            if (! $nodeId) {
                continue;
            }

            $existing = DB::table('allocations')
                ->where('node_id', $nodeId)
                ->where('bind_ip', $a['ip'])
                ->where('port', $a['port'])
                ->first();

            if ($existing) {
                $allocMap[$a['id']] = $existing->id;
                continue;
            }

            $allocBatch[] = [
                'node_id' => $nodeId,
                'bind_ip' => $a['ip'],
                'port' => (int) $a['port'],
                'ip_alias' => $a['ip_alias'] ?: null,
                'created_at' => now()->toDateTimeString(),
                'updated_at' => now()->toDateTimeString(),
            ];
            $allocPteroIds[] = $a;
        }

        $allocInserted = 0;
        foreach (array_chunk($allocBatch, 50) as $i => $chunk) {
            try {
                DB::table('allocations')->insert($chunk);
                $allocInserted += count($chunk);
            } catch (\Throwable $e) {
                $log("Chunk {$i} failed ({$e->getMessage()}), trying individually...");
                foreach ($chunk as $row) {
                    try {
                        DB::table('allocations')->insert($row);
                        $allocInserted++;
                    } catch (\Throwable) {
                        // Skip duplicate/invalid row
                    }
                }
            }
        }
        $results['allocations'] = $allocInserted;

        foreach ($allocPteroIds as $a) {
            $nodeId = $nodeMap[$a['node_id']] ?? null;
            if (! $nodeId) {
                continue;
            }
            $skyportAlloc = DB::table('allocations')
                ->where('node_id', $nodeId)
                ->where('bind_ip', $a['ip'])
                ->where('port', $a['port'])
                ->first();
            if ($skyportAlloc) {
                $allocMap[$a['id']] = $skyportAlloc->id;
            }
        }

        // ── Servers ──
        $servers = $ptero->query('SELECT id, name, memory, disk, cpu, owner_id, node_id, egg_id, allocation_id, image FROM servers')->fetchAll(PDO::FETCH_ASSOC);
        $hasAllocationServerId = Schema::hasColumn('allocations', 'server_id');

        foreach ($servers as $s) {
            try {
                $nodeId = $nodeMap[$s['node_id']] ?? null;
                $cargoId = $cargoMap[$s['egg_id']] ?? null;
                $userId = $userMap[$s['owner_id']] ?? null;
                $allocId = $allocMap[$s['allocation_id']] ?? null;

                if (! $nodeId || ! $cargoId || ! $userId) {
                    $results['servers_skipped']++;
                    $log('Skipping server ' . $s['name'] . ' (missing mapping: node=' . ($nodeId ?? 'null') . ' cargo=' . ($cargoId ?? 'null') . ' user=' . ($userId ?? 'null') . ')');
                    continue;
                }

                // Prevent duplicate server creation on idempotent re-run without dropping same-name servers on distinct allocations
                $existingQuery = DB::table('servers')
                    ->where('user_id', $userId)
                    ->where('node_id', $nodeId)
                    ->where('name', $s['name']);

                if ($allocId !== null) {
                    $existingQuery->where('allocation_id', $allocId);
                } else {
                    $existingQuery->whereNull('allocation_id');
                }

                if ($existingQuery->exists()) {
                    continue;
                }

                // Prevent cross-tenant allocation hijack if allocation already belongs to another server
                if ($allocId !== null && $hasAllocationServerId) {
                    $assignedServerId = DB::table('allocations')->where('id', $allocId)->value('server_id');
                    if ($assignedServerId !== null) {
                        $log("CONFLICT: Allocation id={$allocId} is already assigned to server id={$assignedServerId}; detaching from migrated server {$s['name']}.");
                        $allocId = null;

                        if (DB::table('servers')
                            ->where('user_id', $userId)
                            ->where('node_id', $nodeId)
                            ->where('name', $s['name'])
                            ->whereNull('allocation_id')
                            ->exists()) {
                            continue;
                        }
                    }
                }

                DB::transaction(static function () use ($userId, $nodeId, $cargoId, $allocId, $s, $hasAllocationServerId, $log): void {
                    $serverId = DB::table('servers')->insertGetId([
                        'user_id' => $userId,
                        'node_id' => $nodeId,
                        'cargo_id' => $cargoId,
                        'allocation_id' => $allocId,
                        'name' => $s['name'],
                        'docker_image' => $s['image'],
                        'memory_mib' => (int) $s['memory'],
                        'cpu_limit' => (int) $s['cpu'],
                        'disk_mib' => (int) $s['disk'],
                        'status' => 'offline',
                        'created_at' => now(),
                        'updated_at' => now(),
                    ]);

                    if ($allocId !== null && $hasAllocationServerId) {
                        $claimed = DB::table('allocations')
                            ->where('id', $allocId)
                            ->whereNull('server_id')
                            ->update([
                                'server_id' => $serverId,
                                'updated_at' => now(),
                            ]);

                        if ($claimed === 0) {
                            DB::table('servers')
                                ->where('id', $serverId)
                                ->update([
                                    'allocation_id' => null,
                                    'updated_at' => now(),
                                ]);
                            $log("CONFLICT: Allocation id={$allocId} was claimed concurrently; detached from migrated server {$s['name']}.");
                        }
                    }
                });

                $results['servers']++;
            } catch (\Throwable $e) {
                $results['servers_skipped']++;
                $log("Failed to migrate server {$s['name']}: {$e->getMessage()}");
            }
        }

        return $results;
    }
}

if (! defined('SKYPORT_MIGRATE_LIBRARY_ONLY')) {
    $overwriteExistingUsers = false;
    $positional = [];

    foreach (array_slice($argv, 1) as $arg) {
        if ($arg === '--overwrite-existing-users') {
            $overwriteExistingUsers = true;
            continue;
        }
        $positional[] = $arg;
    }

    if (count($positional) < 4) {
        fwrite(STDERR, "Usage: PTERO_DB_PASS=xxx PTERO_APP_KEY=base64:... php migrate-data.php [--overwrite-existing-users] <host> <port> <database> <user>\n");
        exit(1);
    }

    [$dbHost, $dbPortRaw, $dbName, $dbUser] = $positional;
    $dbPort = (int) $dbPortRaw;

    if ($dbPort <= 0 || $dbPort > 65535 || preg_match('/[;\r\n\0]/', $dbHost) === 1 || preg_match('/[;\r\n\0]/', $dbName) === 1) {
        fwrite(STDERR, "Invalid Pterodactyl DB connection parameters.\n");
        exit(1);
    }

    $dbPass = getenv('PTERO_DB_PASS') ?: '';
    $pteroAppKey = getenv('PTERO_APP_KEY') ?: null;
    $pteroAppCipher = getenv('PTERO_APP_CIPHER') ?: 'AES-256-CBC';

    try {
        $ptero = new PDO("mysql:host={$dbHost};port={$dbPort};dbname={$dbName};charset=utf8mb4", $dbUser, $dbPass);
        $ptero->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    } catch (PDOException $e) {
        fwrite(STDERR, 'Cannot connect to Pterodactyl DB: ' . $e->getMessage() . "\n");
        exit(1);
    }

    require __DIR__ . '/vendor/autoload.php';
    $app = require __DIR__ . '/bootstrap/app.php';
    $app->make('Illuminate\Contracts\Console\Kernel')->bootstrap();

    if (config('database.default') === 'sqlite') {
        DB::statement('PRAGMA journal_mode=WAL');
        DB::statement('PRAGMA synchronous=NORMAL');
    }

    $results = skyport_migrate_from_pterodactyl($ptero, [
        'ptero_app_key' => $pteroAppKey,
        'ptero_app_cipher' => $pteroAppCipher,
        'overwrite_existing_users' => $overwriteExistingUsers,
    ]);

    foreach ($results as $key => $count) {
        echo "{$key}={$count}\n";
    }
}
