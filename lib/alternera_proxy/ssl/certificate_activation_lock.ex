defmodule AlterneraProxy.SSL.CertificateActivationLock do
  @moduledoc """
  Serializes certificate activations with Postgres transaction-scoped advisory
  locks, one lock per exclusivity scope.

  Both `:activate` actions enforce "at most one active row per scope" by
  querying the scope's currently-active siblings and bulk-deactivating them in
  the activation's own transaction. That read-then-write is not atomic on its
  own: under `READ COMMITTED` each transaction's sibling query is evaluated
  against a snapshot taken before the other one committed, so two concurrent
  activations in the same scope each find nothing to deactivate and both set
  their row active.

  What that costs differs per resource, and neither outcome is acceptable:

    * `TenantCertificate` has the partial unique index
      `unique_active_per_tenant` (`where active = TRUE`), so the DB refuses the
      second writer — the rows stay correct, but the losing caller (the MCP
      tool, the JSON:API `/activate` route) gets a constraint violation for
      what is a perfectly ordinary request.
    * `EndpointCertificate` is exclusive installation-wide with no scoping
      column and therefore **no** unique index, so nothing refuses the second
      writer: the table is left with two active rows, and which one the
      secure-ingress listener picks up is then a coin toss.

  Taking this lock before the sibling query makes the pair atomic. The loser
  blocks until the winner commits, and its sibling query — a new statement,
  hence a new `READ COMMITTED` snapshot — then sees the row the winner just
  activated and deactivates it like any other sibling. Both activations
  succeed, in order, which is what a caller means by "activate this one".

  Scoping mirrors the exclusivity being protected: per tenant for
  `TenantCertificate` (two tenants activating their own CAs do not contend),
  one global key for `EndpointCertificate`. The two-argument
  `pg_advisory_xact_lock(int4, int4)` form is a separate lock space from the
  one-argument `bigint` form used by
  `AlterneraProxy.Proxy.ReverseSite.MutationLock`, so the keys here cannot
  collide with it; the class numbers are distinct anyway.

  Activation is an admin-driven, rare action, so serializing it is free in
  practice. `pg_advisory_xact_lock` releases at transaction end, so callers
  must take it inside the Ash update transaction — `before_action` hooks run
  there. Outside a transaction it degrades to a no-op (taken and released
  within the implicit single-statement transaction) rather than leaking a
  session-held lock.
  """

  # Arbitrary but stable class keys identifying the two activation critical
  # sections. Any other two-int advisory-lock user must avoid these values.
  @tenant_class 2_607_027
  @endpoint_class 2_607_028

  # int4 range for the object half of the key: a tenant id is a UUID, so it is
  # hashed. A collision only means two tenants share a lock, which serializes
  # activations that need not have been — never a missed exclusion.
  @int4_max 2_147_483_647

  @doc """
  Acquires the activation lock for one tenant's certificates, for the current
  transaction. Blocks until granted; returns `:ok`.
  """
  @spec acquire_tenant_xact!(String.t() | nil) :: :ok
  def acquire_tenant_xact!(tenant_id) do
    tenant_id |> tenant_lock_key() |> acquire()
  end

  @doc """
  Acquires the installation-wide endpoint-certificate activation lock for the
  current transaction. Blocks until granted; returns `:ok`.
  """
  @spec acquire_endpoint_xact!() :: :ok
  def acquire_endpoint_xact! do
    acquire(endpoint_lock_key())
  end

  @doc """
  The `{classid, objid}` pair one tenant's activations serialize on. Exposed so
  a held lock can be identified in `pg_locks`.
  """
  @spec tenant_lock_key(String.t() | nil) :: {integer(), integer()}
  def tenant_lock_key(tenant_id), do: {@tenant_class, :erlang.phash2(tenant_id, @int4_max)}

  @doc """
  The `{classid, objid}` pair endpoint-certificate activations serialize on.
  """
  @spec endpoint_lock_key() :: {integer(), integer()}
  def endpoint_lock_key, do: {@endpoint_class, 0}

  defp acquire({class, object}) do
    AlterneraProxy.Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [class, object])
    :ok
  end
end
