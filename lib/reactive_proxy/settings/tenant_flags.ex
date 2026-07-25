defmodule ReactiveProxy.Settings.TenantFlags do
  @moduledoc """
  Computes the derived per-tenant streaming flag `body_inspection_required`
  from a tenant's routing rules, mocks, and tests.

  Spec: feature 023, FR-029c (`body_inspection_required`).

  ## Inputs

  `compute/1` accepts either:

    * a tenant id (binary), in which case it loads routing rules and tests
      via Ash; or
    * a `%Tenant{}` struct, equivalent to passing its id; or
    * a pre-collected map `%{rules: [...], mocks: [...], tests: [...]}` —
      used by the rule compiler and tests to avoid an extra DB round-trip.
      `:mocks` and `:tests` are merged before scanning.

  Each rule / mock / test entry may use either the canonical Ash resource
  shape (a `RoutingRule` or `Test` struct) or a plain map with `matchers`
  / `assertions` / `conditions` fields. The scanner is forgiving about both.

  ## Output

      %{
        body_inspection_required: boolean
      }

  Defaults to `false`; becomes `true` only when a concrete body-touching
  artifact is found.

  ## Body inspection sources (FR-029c)

    * Any rule condition of type `"request_body"`, `"request_body_json"`,
      `"request_body_xml"`, or `"request_body_contains"`.
    * Any mock or test matcher of those same types.
    * Any inline test assertion of those same types.

  ## Caching

  This module is a pure function; the rule compiler (T031) is responsible
  for invoking `compute/1` and persisting the result onto the tenant's
  settings row, which is the primary cache. A small ETS-backed memoization
  is provided here for the path-selection hot path: `lookup/1` returns the
  last persisted flags without round-tripping. The compiler must call
  `put/2` to populate the cache.
  """

  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.Testing.Test

  @ets_table :reactive_proxy_tenant_flags

  # Body-inspection condition/matcher type names, in any encoding the data
  # layer or a stub may produce.
  @body_inspection_types ~w(
    request_body
    request_body_json
    request_body_xml
    request_body_contains
  )

  @type flags :: %{
          body_inspection_required: boolean()
        }

  @doc """
  Compute the derived flags for a tenant.

  Accepts a tenant id, a `%Tenant{}` struct, or a pre-collected map with
  `:rules`, `:mocks`, `:tests` keys.
  """
  @spec compute(
          binary()
          | Tenant.t()
          | %{
              optional(:rules) => list(),
              optional(:mocks) => list(),
              optional(:tests) => list()
            }
        ) :: flags()
  def compute(%{rules: rules} = sources) when is_list(rules) do
    mocks = List.wrap(Map.get(sources, :mocks, []))
    tests = List.wrap(Map.get(sources, :tests, []))

    # Only enabled rules/mocks/tests count — a disabled rule has zero
    # runtime effect, so its body-transform shouldn't pin the tenant on
    # the legacy path.
    active_rules = Enum.filter(rules, &enabled?/1)
    active_mocks = Enum.filter(mocks, &enabled?/1)
    active_tests = Enum.filter(tests, &enabled?/1)

    inspection_inputs = active_rules ++ active_mocks ++ active_tests

    %{
      body_inspection_required: Enum.any?(inspection_inputs, &reads_body?/1)
    }
  end

  def compute(%Tenant{id: tenant_id}), do: compute(tenant_id)

  def compute(tenant_id) when is_binary(tenant_id) do
    actor = ReactiveProxy.SystemActor.new()

    rules =
      RoutingRule
      |> Ash.read!(actor: actor, tenant: tenant_id)

    tests =
      Test
      |> Ash.read!(actor: actor, tenant: tenant_id)

    # `Test` is the single Ash resource covering both mocks (tests with a
    # mock response) and spies (tests with assertions) — there is no
    # separate Mock resource, so the whole list rides in `:tests`. The
    # buckets are unioned inside `compute/1` before any flag is derived.
    compute(%{rules: rules, tests: tests})
  rescue
    error ->
      Logger.error(
        "[TenantFlags] Failed to compute flags for tenant #{tenant_id}: #{inspect(error)}"
      )

      # Fail-safe: assume body_inspection_required so the streaming path
      # allocates the inspection buffer until the next compute succeeds.
      # False negatives here would leak past inspection requirements.
      %{body_inspection_required: true}
  end

  # Default to enabled when the field is absent (test stub maps without
  # an :enabled key are treated as active — matches existing test
  # fixtures that don't carry the field).
  defp enabled?(entry) when is_map(entry) do
    case Map.get(entry, :enabled, Map.get(entry, "enabled", true)) do
      false -> false
      _ -> true
    end
  end

  defp enabled?(_), do: true

  @doc """
  Recompute the derived flags for `tenant_id`, persist them to the tenant
  settings row, and populate the ETS cache.

  Called from the rule and test compilers after a successful compile so
  the path selector sees up-to-date flags on the next request.

  Returns `{:ok, flags}` on success, `{:error, reason}` on failure.
  """
  @spec refresh_for_tenant(binary()) :: {:ok, flags()} | {:error, term()}
  def refresh_for_tenant(tenant_id) when is_binary(tenant_id) do
    actor = ReactiveProxy.SystemActor.new()
    flags = compute(tenant_id)

    case persist_flags(tenant_id, flags, actor) do
      :ok ->
        put(tenant_id, flags)
        {:ok, flags}

      {:error, reason} = err ->
        Logger.error(
          "[TenantFlags] Failed to persist flags for tenant #{tenant_id}: #{inspect(reason)}"
        )

        err
    end
  end

  defp persist_flags(tenant_id, flags, actor) do
    with {:ok, tenant} <- Ash.get(Tenant, tenant_id, actor: actor),
         derived_attrs = %{body_inspection_required: flags.body_inspection_required},
         {:ok, updated} <-
           tenant
           |> Ash.Changeset.for_update(:set_derived_flags, derived_attrs)
           |> Ash.update(actor: actor) do
      # Refresh the settings cache so PathSelector / Settings.* read the
      # newly-persisted derived flags on the next request. Without this
      # the ETS-backed SettingsCache holds the prior tenant snapshot
      # until its periodic full refresh (default 60s).
      #
      # MERGE only the derived keys — never write the whole `updated`
      # snapshot. `updated` reflects the tenant as read at the top of this
      # function; a settings write that committed in between (sync cache
      # update included) would be silently reverted by a full-snapshot
      # write, flipping live routing decisions back to stale values.
      _ =
        ReactiveProxy.SettingsCache.merge_tenant_settings(
          tenant_id,
          derived_attrs,
          updated
        )

      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Initialize the ETS-backed lookup table.

  Called from `ReactiveProxy.Application.start/2` so the table is owned by
  the application supervisor process (long-lived) rather than whichever
  proxy worker happens to call `lookup/1` first. Race-safe: subsequent
  invocations are no-ops.
  """
  @spec init_cache() :: :ok
  def init_cache do
    case :ets.whereis(@ets_table) do
      :undefined ->
        try do
          :ets.new(@ets_table, [
            :named_table,
            :public,
            :set,
            read_concurrency: true,
            write_concurrency: true
          ])

          :ok
        rescue
          # Race: another caller (test setup, restart, ...) won the create.
          ArgumentError -> :ok
        end

      _ref ->
        :ok
    end
  end

  @doc """
  Cache `flags` for `tenant_id` in the ETS-backed lookup table.
  """
  @spec put(binary(), flags()) :: :ok
  def put(tenant_id, %{body_inspection_required: _} = flags)
      when is_binary(tenant_id) do
    ensure_table()
    :ets.insert(@ets_table, {tenant_id, flags})
    :ok
  end

  @doc """
  Look up cached flags for `tenant_id`. Returns `{:ok, flags}` on hit,
  `:error` on miss.
  """
  @spec lookup(binary()) :: {:ok, flags()} | :error
  def lookup(tenant_id) when is_binary(tenant_id) do
    ensure_table()

    case :ets.lookup(@ets_table, tenant_id) do
      [{^tenant_id, flags}] -> {:ok, flags}
      [] -> :error
    end
  end

  @doc """
  Invalidate the cache entry for `tenant_id`.
  """
  @spec invalidate(binary()) :: :ok
  def invalidate(tenant_id) when is_binary(tenant_id) do
    ensure_table()
    :ets.delete(@ets_table, tenant_id)
    :ok
  end

  ## Body-inspection scanning ------------------------------------------------

  # An entity (rule/mock/test) reads the body if any of its conditions,
  # matchers, or assertions has a body-inspection type.
  defp reads_body?(entity) do
    entity
    |> body_inspection_candidates()
    |> Enum.any?(&body_inspection_type?/1)
  end

  defp body_inspection_candidates(entity) do
    [
      get_list(entity, :conditions),
      get_list(entity, :matchers),
      get_list(entity, :assertions),
      # Test.conditions in the Ash schema is a JSONB map. Body matchers may
      # live under a "matchers" or "conditions" key inside it.
      get_nested_list(entity, :conditions, "matchers"),
      get_nested_list(entity, :conditions, "conditions"),
      # Test.conditions / Test.assertions are also frequently stored as a
      # map keyed by matcher name (e.g. `%{"request_body_json" => %{...}}`),
      # where each value is the matcher spec itself. Treat those values as
      # candidates too.
      get_map_values(entity, :conditions),
      get_map_values(entity, :assertions),
      # Test.assertions in the Ash schema is a JSONB map. Inline assertions
      # may live under an "assertions" or "checks" key inside it.
      get_nested_list(entity, :assertions, "assertions"),
      get_nested_list(entity, :assertions, "checks")
    ]
    |> Enum.concat()
  end

  # Return the values of a map field on `entity`, filtering to maps only.
  # Used for the Ash JSONB shape where Test.conditions is a map keyed by
  # matcher name and each value is a matcher spec with its own "type" key.
  defp get_map_values(entity, key) when is_atom(key) do
    case fetch_field(entity, key) do
      %{} = m -> for {_k, v} <- m, is_map(v), do: v
      _ -> []
    end
  end

  defp body_inspection_type?(%{} = entry) do
    type_string(entry) in @body_inspection_types
  end

  defp body_inspection_type?(_), do: false

  ## Shape helpers ----------------------------------------------------------

  # Return a list at `key` (atom or stringified) on `entity`. Nil/non-list
  # values resolve to []. Tolerates plain maps and structs alike.
  defp get_list(entity, key) when is_atom(key) do
    value =
      cond do
        is_map(entity) and Map.has_key?(entity, key) -> Map.get(entity, key)
        is_map(entity) -> Map.get(entity, Atom.to_string(key))
        true -> nil
      end

    List.wrap(value)
  end

  # Return a list at `outer.inner` on `entity` where `outer` is a map. Used
  # for the Ash JSONB shape where Test.conditions is a map containing a
  # "matchers" array.
  defp get_nested_list(entity, outer_key, inner_key)
       when is_atom(outer_key) and is_binary(inner_key) do
    case fetch_field(entity, outer_key) do
      %{} = m ->
        case Map.get(m, inner_key) || Map.get(m, String.to_atom(inner_key)) do
          list when is_list(list) -> list
          _ -> []
        end

      _ ->
        []
    end
  end

  defp fetch_field(entity, key) when is_map(entity) and is_atom(key) do
    Map.get(entity, key) || Map.get(entity, Atom.to_string(key))
  end

  defp fetch_field(_, _), do: nil

  defp type_string(%{} = entry) do
    case Map.get(entry, "type") || Map.get(entry, :type) do
      v when is_binary(v) -> v
      v when is_atom(v) and not is_nil(v) -> Atom.to_string(v)
      _ -> ""
    end
  end

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        try do
          :ets.new(@ets_table, [
            :named_table,
            :public,
            :set,
            read_concurrency: true,
            write_concurrency: true
          ])
        rescue
          # Race: another process won the create. The table now exists; reuse it.
          ArgumentError -> @ets_table
        end

      _ref ->
        @ets_table
    end
  end
end
