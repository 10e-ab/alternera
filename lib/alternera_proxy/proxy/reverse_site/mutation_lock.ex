defmodule AlterneraProxy.Proxy.ReverseSite.MutationLock do
  @moduledoc """
  Serializes reverse-site create/update mutations with a single global
  Postgres transaction-scoped advisory lock.

  Two reverse-site checks are pure application-level reads with no backing DB
  constraint, so both have a TOCTOU window under concurrency:

    * `EnforceSiteLimit` — count-then-insert against `max_reverse_sites`.
    * `ManageHostnames.check_available/2` — wildcard/literal hostname-collision
      detection (the exact-string case IS DB-backed by a unique index; the
      wildcard-covers-literal / nested-wildcard cases are not).

  Taking this lock in the create/update transaction makes both checks atomic:
  concurrent mutations serialize on the lock, so each sees the others'
  committed rows before deciding.

  The lock is **global** (a single fixed key), not per-tenant, because hostname
  uniqueness is cross-tenant — two different tenants can race to claim
  overlapping wildcard/literal hostnames. Reverse-site mutations are a rare,
  admin-driven action, so serializing them globally is acceptable.

  `pg_advisory_xact_lock` releases automatically at transaction end, so callers
  must invoke this inside the Ash create/update transaction — `before_action`
  and `after_action` hooks run there. Outside a transaction it degrades to a
  no-op (acquired and released within the implicit single-statement
  transaction) rather than leaking a session-held lock.
  """

  # Arbitrary but stable key identifying the reverse-site mutation critical
  # section. Any other advisory-lock user must avoid this value.
  @lock_key 2_607_026

  @doc """
  Acquires the global reverse-site mutation advisory lock for the current
  transaction. Blocks until granted; returns `:ok`.
  """
  @spec acquire_xact!() :: :ok
  def acquire_xact! do
    AlterneraProxy.Repo.query!("SELECT pg_advisory_xact_lock($1)", [@lock_key])
    :ok
  end
end
