# Cloak key migration runbook

Moving an instance off the repo-committed Cloak fallback key onto its own key,
without stranding existing ciphertexts.

Applies to any instance running `MIX_ENV=dev` (or `test`). Release builds
(`MIX_ENV=prod`) were never affected — `config/runtime.exs` raises without
`CLOAK_KEY`, so a release always had a real key.

Requires commits `889e5785` and `f2acb924` (dual-cipher vault +
`scripts/reencrypt_vault_rows.exs`).

---

## Does your instance need this?

Judge by who can reach the **database**, not the app — the key only matters to
someone holding the encrypted rows.

| Instance | Priority | Why |
|---|---|---|
| Internet-reachable, `MIX_ENV=dev` | **Do it** | A database dump plus a clone of this repo is plaintext. |
| Release build (`MIX_ENV=prod`) | Not applicable for the vault columns, but **do step 8** | `config/runtime.exs` raises without `CLOAK_KEY` (`:73-88`), so a release always had a real key, and `retired_cloak_key` defaults to it (`:95-110`) — nothing there was ever on the committed fallback. Tenant CA keys are a separate envelope and *do* affect production: see step 8. |
| Local-only dev instance (laptop, LAN, not exposed) | **Low** | The only people who can read the database are people who already have your filesystem. The committed key adds little for an attacker who is already local. |

For a local-only instance the honest answer is that this is hygiene, not an
incident. Worth doing if any of these apply, otherwise it can wait:

- Database dumps leave the machine — shared for debugging, copied to a ticket,
  synced to a backup service, or committed by accident.
- The instance proxies traffic carrying real third-party credentials. Note that
  **recorded request/response bodies and headers are not encrypted at all**
  (audit finding H5, redaction is off by default), so for that data the Cloak key
  is not what is protecting you — this migration does not change that.
- You want one procedure across instances rather than a per-instance exception to
  remember later.

What is worth checking on a local instance regardless, because it ships in the
same commits:

- `max_connections_per_ip` now defaults to **1000** (was 5000). If the instance
  runs load or system tests from loopback aliases, watch for
  `:ip_limit_exceeded` before concluding a suite regression is a proxy bug.
  Override with `ALTERNERA_MAX_CONNECTIONS_PER_IP`.
- `/api/system/*` now enforces tenant access. Local scripts driving those
  endpoints with a tenant-scoped key against a *different* tenant will get 403.

---

## Why

When `CLOAK_KEY` is unset, `config/runtime.exs` falls back to a key committed to
this repository. Every vault-encrypted column is then encrypted under a key
anyone with a clone holds: endpoint and reverse-proxy TLS private keys, upstream
client-certificate keys, auth-profile tokens, test variables, Observatory API
keys. Database access alone yields plaintext.

Rotating the key in place does **not** work. Cloak selects a cipher for
decryption by the tag embedded in the ciphertext, so reusing the `AES.GCM.V1`
tag with a new key still selects that cipher and then fails the AEAD check —
surfacing as the atom `:error`, not an exception (see
`Alternera.Vault.safe_decrypt/1`). Hence a second cipher: `V2` for new
writes, `V1` retained decrypt-only, then a migration pass.

---

## Prerequisites

- [ ] Commits pulled on the target instance.
- [ ] You can restart the instance.
- [ ] Distributed Erlang is enabled, so the migration script can reach the node
      over RPC. `scripts/start_server.sh` already does this
      (`--name alternera@127.0.0.1 --cookie alternera_secret`, with the
      distribution port on loopback only, so run the script on the same
      machine). A server started as a bare `mix phx.server` has no node name
      and the script cannot connect.
- [ ] `psql`/`pg_dump` access to the instance's database.

---

## Step 1 — Back up the vault-backed tables

Store the dump **outside the repository** and `chmod 600` it: it contains
private keys.

```bash
pg_dump -h <host> -U <user> -d <db> -Fc \
  -t public.endpoint_certificates \
  -t public.observatory_targets \
  -t public.tenant_certificates \
  -t public.auth_profiles \
  -t public.upstream_client_certificates \
  -t public.server_certificates \
  -t public.variables \
  -f /secure/path/vault-backup.dump

chmod 600 /secure/path/vault-backup.dump
pg_restore --list /secure/path/vault-backup.dump | head   # must list the tables
```

Verify the dump with `pg_restore --list`. An unverified backup is worse than
none, because it invites confidence.

> **Docker note:** run `pg_dump` *inside* the container writing to a file, then
> `docker cp` it out. Piping `-Fc` through `docker compose exec` corrupts the
> stream silently — `pg_restore` then reports "did not find magic string in file
> header".

Optionally record per-row fingerprints so you can prove afterwards exactly what
changed:

```sql
select 'endpoint_certificates' t, id::text, length(key_pem_encrypted) len,
       encode(sha256(key_pem_encrypted), 'hex') sha
from endpoint_certificates where key_pem_encrypted is not null;
```

---

## Step 2 — Generate a key

One key per instance. Do not share a key between instances, and do not reuse
this project's committed fallback.

```bash
elixir -e '32 |> :crypto.strong_rand_bytes() |> Base.encode64() |> IO.puts()'
```

Back the value up somewhere you can recover it. Lose it and the encrypted
columns are unrecoverable.

---

## Step 3 — Put it in the server's environment

### Native instance (no Docker)

**`.env` is not read by a native run.** Nothing in `mix.exs` or `config/` loads
it — that file only reaches the app because Docker Compose's `env_file` injects
it. Set `CLOAK_KEY` wherever the server process actually gets its environment:

- a systemd unit — `Environment=CLOAK_KEY=…` or `EnvironmentFile=`
- a shell profile, or `direnv`
- exported in the shell before `./scripts/start_server.sh`

### Docker instance

Append to `.env`:

```bash
printf '\nCLOAK_KEY=%s\n' "$(elixir -e '32 |> :crypto.strong_rand_bytes() |> Base.encode64() |> IO.write()')" >> .env
grep -c '^CLOAK_KEY=' .env    # must be exactly 1
```

---

## Step 4 — Restart

**Native:** stop and start the server however you normally do. A new OS process
picks up both the new environment and `config/runtime.exs` in one go.

**Docker:** `docker compose up -d app` — **recreate, not `restart`**.
`docker compose restart` reuses the environment frozen at container-create time,
so the new key silently will not load and both ciphers fall back to the
committed literal. Everything still appears to work, which is what makes this
trap expensive.

---

## Step 5 — Verify the key actually loaded

Do this **before** migrating. It is the check that catches step 3 or 4 having
gone wrong.

```bash
elixir --name chk@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" -e '
cfg = :rpc.call(:"alternera@127.0.0.1", Application, :get_env, [:alternera, Alternera.Vault])
Keyword.get(cfg, :ciphers) |> Enum.each(fn {label, {_mod, opts}} ->
  sha = :crypto.hash(:sha256, opts[:key]) |> Base.encode16(case: :lower) |> String.slice(0, 12)
  IO.puts("#{label}: tag=#{inspect(opts[:tag])} key_sha=#{sha}")
end)'
```

Expect two lines — `AES.GCM.V2` and `AES.GCM.V1` — with **different** key
hashes.

| Observed | Meaning |
|---|---|
| Two ciphers, different hashes | Correct. Proceed. |
| Two ciphers, **identical** hashes | The new key did not reach the app. Fix step 3/4 first. |
| One cipher only | Running old code, or `retired_cloak_key` resolved to nil. Do not proceed. |

Checking `CLOAK_KEY` from your shell proves nothing about what the beam
inherited. For a native instance you can also confirm inside the node:
`System.get_env("CLOAK_KEY") |> is_binary()`.

---

## Step 6 — Migrate

Dry run first; it writes nothing.

```bash
elixir --name mig@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
  scripts/reencrypt_vault_rows.exs

elixir --name mig@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
  scripts/reencrypt_vault_rows.exs --apply
```

The script decrypts each value before touching it, proves the replacement reads
back as the same plaintext and really carries the `V2` tag, and reports rather
than overwrites any row it cannot read. It is idempotent — re-run the dry pass
and every row should report `SKIP`.

---

## Step 7 — Confirm nothing is left on V1

Every Cloak ciphertext starts with a 12-byte tag prefix, so you can scan by tag
regardless of which module wrote the value. This is the authoritative check.

```sql
with v1 as (select decode('010a4145532e47434d2e5631','hex') p),
     v2 as (select decode('010a4145532e47434d2e5632','hex') p)
select col, v1_count, v2_count from (
  select 'endpoint_certificates.key_pem_encrypted' col,
    count(*) filter (where substring(key_pem_encrypted from 1 for 12) = (select p from v1)) v1_count,
    count(*) filter (where substring(key_pem_encrypted from 1 for 12) = (select p from v2)) v2_count
    from endpoint_certificates
  union all select 'server_certificates.key_pem_encrypted',
    count(*) filter (where substring(key_pem_encrypted from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(key_pem_encrypted from 1 for 12) = (select p from v2))
    from server_certificates
  union all select 'upstream_client_certificates.key_pem_encrypted',
    count(*) filter (where substring(key_pem_encrypted from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(key_pem_encrypted from 1 for 12) = (select p from v2))
    from upstream_client_certificates
  union all select 'observatory_targets.encrypted_system_api_key',
    count(*) filter (where substring(encrypted_system_api_key from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(encrypted_system_api_key from 1 for 12) = (select p from v2))
    from observatory_targets
  union all select 'observatory_targets.encrypted_load_api_key',
    count(*) filter (where substring(encrypted_load_api_key from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(encrypted_load_api_key from 1 for 12) = (select p from v2))
    from observatory_targets
  union all select 'variables.encrypted_value',
    count(*) filter (where substring(encrypted_value from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(encrypted_value from 1 for 12) = (select p from v2))
    from variables
  union all select 'auth_profiles.encrypted_client_secret',
    count(*) filter (where substring(encrypted_client_secret from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(encrypted_client_secret from 1 for 12) = (select p from v2))
    from auth_profiles
  union all select 'auth_profiles.encrypted_password',
    count(*) filter (where substring(encrypted_password from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(encrypted_password from 1 for 12) = (select p from v2))
    from auth_profiles
  union all select 'auth_profiles.encrypted_refresh_token',
    count(*) filter (where substring(encrypted_refresh_token from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(encrypted_refresh_token from 1 for 12) = (select p from v2))
    from auth_profiles
  union all select 'auth_profiles.encrypted_static_token',
    count(*) filter (where substring(encrypted_static_token from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(encrypted_static_token from 1 for 12) = (select p from v2))
    from auth_profiles
  union all select 'client_api_keys.digest_encrypted',
    count(*) filter (where substring(digest_encrypted from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(digest_encrypted from 1 for 12) = (select p from v2))
    from client_api_keys
  union all select 'client_api_keys_removed.digest_encrypted',
    count(*) filter (where substring(digest_encrypted from 1 for 12) = (select p from v1)),
    count(*) filter (where substring(digest_encrypted from 1 for 12) = (select p from v2))
    from client_api_keys_removed
) t where v1_count > 0 or v2_count > 0 order by col;
```

Any row with `v1_count > 0` is a column the script does not migrate. That is
**safe** — the retired cipher still reads it — but it means the migration is not
complete and the `retired` cipher cannot be dropped.

### The script covers every plain-Cloak column

`scripts/reencrypt_vault_rows.exs` migrates all thirteen:

- `auth_profiles.encrypted_client_secret`, `.encrypted_password`,
  `.encrypted_refresh_token`, `.encrypted_static_token`
- `client_api_keys.digest_encrypted`, `client_api_keys_removed.digest_encrypted`
- `endpoint_certificates.key_pem_encrypted`
- `observatory_targets.encrypted_system_api_key`, `.encrypted_load_api_key`,
  `.encrypted_system_api_key_2`
- `server_certificates.key_pem_encrypted`
- `upstream_client_certificates.key_pem_encrypted`
- `variables.encrypted_value`

It previously covered three of them, which made the stopping condition below
(and runtime.exs's "drop the retired entry once nothing decrypts as V1")
wrong: auth-profile tokens, test variables and client-certificate keys kept
their V1 ciphertexts and would have become unreadable the moment the retired
cipher was removed. If a future migration adds an encrypted column, add it to
`targets` — the list is the whole of the guarantee. Cross-check with:

```sql
select table_name, column_name from information_schema.columns
where column_name like 'encrypted%' or column_name like '%_encrypted';
```

### Client keys are hashed under this key too

The hash of a client's API key, or of its client ID and secret, is made with a
key derived from `CLOAK_KEY`, so a new `CLOAK_KEY` changes every one of them.
The server does that itself when it starts with the new key and the old one as
`RETIRED_CLOAK_KEY`; the log says how many (`[ClientKeyRekey]`). Clients notice
nothing, as keys are looked up under both. Before you drop the retired key,
check that no hash is left under another key than the one in use. This lists
the keys that made the stored hashes, and must answer one row for each table:

```sql
select 'client_api_keys' as "table",
       case when key_hash like '%:%' then split_part(key_hash, ':', 1) else 'none' end as server_key,
       count(*)
  from client_api_keys group by 2
union all
select 'client_api_keys_removed',
       case when key_hash like '%:%' then split_part(key_hash, ':', 1) else 'none' end,
       count(*)
  from client_api_keys_removed group by 2;
```

A key left under the old one stops signing its client in when the retired key is
dropped. The log names it by id, and starting the server again tries once more.

Start every instance with the new key at once: one that still runs with the old
key alone does not find a hash made under the new one. If `CLOAK_KEY` is lost,
every client key has to be made again and every client ID and secret entered
again.

`tenant_certificates.ca_key_pem_encrypted` **is** now covered, by a second pass
at the bottom of the script. Those rows may carry either envelope, so they go
through `CertificateHelper.decrypt_private_key/2` — which reads both — rather
than through `Vault.safe_decrypt/1` directly. A row that decrypts under neither
needs step 8 below, not this script.

---

## Verification checklist

- [ ] Two ciphers with different key hashes (step 5)
- [ ] Dry run reports all `SKIP`
- [ ] Tag scan shows `v1_count = 0` everywhere
- [ ] One server key in the client key hashes (the query under step 7)
- [ ] Migrated values decrypt to their original plaintext byte lengths
- [ ] TLS listener still completes a handshake — proves the migrated endpoint
      key is *usable*, not merely readable:
      `openssl s_client -connect 127.0.0.1:8443 -servername localhost </dev/null | grep "Verify return code"`
- [ ] App health endpoint responds
- [ ] No new errors in `logs/error.log`

---

## Rollback

Nothing in the migration is destructive until `--apply`, and a row that fails to
decrypt is reported and left untouched. If `--apply` fails partway, the script
aborts on the first anomaly rather than continuing.

To recover: restore the step-1 dump. **The backup contains `V1` ciphertexts**, so
the `retired` cipher must still be configured to read it.

---

## Dropping the retired cipher

Only once the tag scan shows zero V1 rows across every column.

It is inert before then — with no V1 ciphertexts the cipher is never selected —
so there is no security reason to hurry. Note that removing it makes any earlier
backup undecryptable, since those dumps hold V1 values. Keep the cipher, or
delete the backups at the same time.

---

## Rotating again later: new key, NEW tag

Rotating a second time by setting `RETIRED_CLOAK_KEY` alone is **not** safe, and
it is the one mistake that loses everything at once.

Every write since the V2 cipher landed carries the tag `AES.GCM.V2`. Decryption
selects a cipher *by* that tag. So pointing `CLOAK_KEY` at a new key while the
active tag stays `AES.GCM.V2` selects the new key for rows written under the
old one, fails the AEAD check, and returns `:error` for every encrypted column
in the database — TLS private keys included.

A rotation is therefore always a new key under a **new tag**, with the old key
kept under the tag the stored rows actually carry:

```bash
CLOAK_KEY=<new>          CLOAK_TAG=AES.GCM.V3
RETIRED_CLOAK_KEY=<old>  RETIRED_CLOAK_TAG=AES.GCM.V2
```

Then run `scripts/reencrypt_vault_rows.exs` to move the rows onto V3, and drop
the retired entry once the tag scan is clean — the same sequence as the first
migration, one tag further along. Note the script asserts the *current* tag when
it verifies each rewrite, so bump the `"AES.GCM.V2"` literals in it to match
`CLOAK_TAG` before an apply run.

`config/runtime.exs` refuses to boot when the two tags are equal, so the fatal
case fails loudly at deploy rather than silently at the first read.

---

## Step 8 — Tenant CA private keys (every instance, production included)

Tenant CA keys used to live in their own envelope keyed on
`sha256("<secret_key_base>:<tenant_id>")` rather than in the vault. They are now
vault-encrypted like every other private key, and
`CertificateHelper.decrypt_private_key/2` still reads the old envelope, so
deploying the change strands nothing.

This step applies to **production too** — unlike the rest of this runbook, which
production never needed. It is independent of `CLOAK_KEY` rotation: what breaks
these keys is a change of `SECRET_KEY_BASE`.

### Why it is urgent even when nothing looks wrong

The failure is silent and self-concealing. The interception path reads the
plaintext `ca-key.pem` it already materialised under the SSL storage path and
never consults the database copy again, so a tenant whose stored key is
unreadable keeps intercepting normally. `CaNotifications.reconcile/1` cannot see
it either: it asks only whether an *active row* exists, not whether its key
works, so it will resolve the "no active CA" warning and report the tenant
healthy.

Nothing surfaces the problem until the SSL storage directory is cleared — and at
that point the keys are gone and the only remedy is issuing a new CA and
redistributing trust. **Recovery is possible only while the plaintext files
exist.**

### Order

1. Deploy the new code **first**. It reads both envelopes, so it is a no-op for
   healthy rows.
2. Run the status pass below. It writes nothing.
3. `HEALTHY` everywhere → run the apply pass at your convenience; it just moves
   the rows onto the vault.
4. Anything refused → recover **before** touching the SSL storage volume.
5. Only once every row reports `AES.GCM.V2` is rotating `SECRET_KEY_BASE` safe.
   That is the point of the change.

Back up `tenant_certificates` first, the same way as step 1.

### Dev instance (Mix, distributed node)

The server must be running *with* a node name — `scripts/start_server.sh` passes
`--name alternera@127.0.0.1 --cookie alternera_secret` and keeps the
distribution port on loopback, because that cookie is public: start a dev
node by hand only with `--erl "-kernel inet_dist_use_interface {127,0,0,1}"`
as the script does. A bare `mix phx.server` has no node name and the script
cannot connect.

```bash
elixir --name recover@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
  scripts/recover_tenant_ca_keys.exs            # dry run
elixir --name recover@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
  scripts/recover_tenant_ca_keys.exs --apply
```

### Production release

A release ships **no `scripts/` directory**. Outside a cluster `rel/env.sh.eex`
names the node `alternera_server@127.0.0.1` and binds epmd and the
distribution port to loopback, with a cookie of the installation's own
(`priv/release_cookie`, made on the first start) rather than the
development one, so the scripts above cannot be used. Drive the same code
through the release instead:

```bash
docker compose -f docker-compose.prod.yml exec app \
  /app/bin/alternera_server rpc "Alternera.Release.ca_key_status()"

docker compose -f docker-compose.prod.yml exec app \
  /app/bin/alternera_server rpc "Alternera.Release.recover_tenant_ca_keys()"

docker compose -f docker-compose.prod.yml exec app \
  /app/bin/alternera_server rpc "Alternera.Release.recover_tenant_ca_keys(apply: true)"
```

`recover_tenant_ca_keys/1` raises when any row was refused, so a scripted run
exits non-zero.

Two production specifics:

- Plaintext lives under `/app/priv/ssl/tenants/…`, which is the `app_priv` named
  volume. Confirm that volume is intact before doing anything else.
- If the instance has **never intercepted HTTPS**, those files were never
  written. An orphaned key is then unrecoverable, and the remedy is a new CA.

### What recovery actually does

For each row whose stored ciphertext will not decrypt, it reads the materialised
`ca-key.pem`, compares that key's RSA modulus against the modulus in the row's
*own* `ca_cert_pem`, and only then re-encrypts under the vault. A row whose key
does not match its certificate, or whose plaintext is missing or unparseable, is
reported and left untouched — never rewritten on a guess. The replacement is
proven to read back byte-identically and to carry the `AES.GCM.V2` tag before it
reaches the database.

This closes audit finding **H3**.

---

## Known trap: the HA example ships the committed key

`deploy/ha-example/docker-compose.yml` and `docker-compose.hostnet.yml` both set
`CLOAK_KEY` to the committed fallback value explicitly. Anyone following that
example reproduces the exposure this runbook fixes, and does so in a way that
bypasses the `.env.example` documentation. Replace those with a generated value.

---

## Appendix: restart semantics

| Change | Docker | Native |
|---|---|---|
| `.env` / environment | `docker compose up -d app` (recreate) — `restart` keeps the old env | any restart |
| source file | `docker compose restart app` — `up -d` is a no-op, prints `Running` | any restart |
| `config/config.exs` | `restart` **required** — Phoenix refuses to hot-reload config and serves `CompileError` on every endpoint until then | any restart |

One more Docker-specific note: a host-network container copies `/etc/hosts` at
**creation**, so recreate it after editing host entries, and never add
`extra_hosts:` — that key switches Docker from copying to generating and drops
the machine's own hostname.
