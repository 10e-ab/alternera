defmodule Alternera.Pipelines.Store.Limits do
  @moduledoc """
  The limits a write to the pipeline store obeys (spec 062, FR-003, Q11),
  resolved per store from four layers, the first that sets a value
  winning:

    1. the overrides of the caller: a cache container's `limits`;
    2. the store's `Pipelines.StoreConfig` row, when an admin set one;
    3. the tenant's `store` settings group (`Settings.store_settings/1`);
    4. `Settings.Defaults`.

  The tenant's caps (`tenant_max_bytes`, `tenant_max_entries`) bound
  every store's own: a store or container asking for more gets the cap.

  Resolution runs in the caller's process, never in a `Store.Writer`, so
  the database reads it may do happen where the request is (and where a
  test's sandbox is). The StoreConfig rows of a tenant are cached in ETS
  for #{30} seconds; `invalidate/1`, called by every change to a row,
  drops them at once on this instance and, through PubSub
  (`broadcast_invalidate/1`, heard by `Store.Ring`), on the others, so a
  store's `kind` does not route a key two ways for long.

  `mode/2` reads the same cache: whether a store is local, synchronized or
  persistent.
  """

  require Logger

  alias Alternera.KeptReads
  alias Alternera.Licensing
  alias Alternera.Pipelines.Store.Persistent
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Proxy.DatabaseHealth.Waiting
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.StepWait

  @table :pipeline_store_limits
  @config_ttl_ms 30_000
  @failure_ttl_ms 5_000

  @enforce_keys [
    :ttl_ms,
    :max_entries,
    :max_value_bytes,
    :max_bytes,
    :tenant_max_bytes,
    :tenant_max_entries
  ]
  defstruct [
    :ttl_ms,
    :max_entries,
    :max_value_bytes,
    :max_bytes,
    :tenant_max_bytes,
    :tenant_max_entries,
    secret: false
  ]

  @typedoc "`ttl_ms` is `:infinity` for a store whose entries never expire."
  @type t :: %__MODULE__{
          ttl_ms: pos_integer() | :infinity,
          max_entries: pos_integer(),
          max_value_bytes: pos_integer(),
          max_bytes: pos_integer(),
          tenant_max_bytes: pos_integer(),
          tenant_max_entries: pos_integer(),
          secret: boolean()
        }

  @doc "Creates the cache table. Called once from `Application.start/2`."
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    end

    :ok
  end

  @doc """
  The limits built from the defaults with `overrides` on top, no database
  read: what tests use, and the base of `resolve/3`. Overrides use the
  struct's keys (`ttl_ms`, `max_entries`, …); a `ttl_ms` of 0 means never
  expires.
  """
  @spec new(map()) :: t()
  def new(overrides) when is_map(overrides) do
    base = %__MODULE__{
      ttl_ms: Defaults.store_default_ttl_seconds() * 1000,
      max_entries: Defaults.store_max_entries(),
      max_value_bytes: Defaults.store_max_value_bytes(),
      max_bytes: Defaults.store_tenant_max_bytes(),
      tenant_max_bytes: Defaults.store_tenant_max_bytes(),
      tenant_max_entries: Defaults.store_tenant_max_entries()
    }

    base
    |> struct(Map.take(overrides, Map.keys(base)))
    |> normalise_ttl()
    |> clamp()
  end

  @doc """
  The limits of `store_ref` in `tenant_id`, with a cache container's
  `overrides` (string or atom keys `ttl`, `max_entries`,
  `max_value_bytes`, `max_bytes`; `ttl` in seconds) on top.
  """
  @spec resolve(binary(), term(), map()) :: t()
  def resolve(tenant_id, store_ref, overrides \\ %{}) do
    # A pipeline test run's scoped tenant obeys its tenant's limits.
    tenant_id = Scope.config_tenant(tenant_id)
    settings = Settings.store_settings(tenant_id)
    config = config_for(tenant_id, store_ref)

    pick = fn key, config_key, settings_value ->
      first_set([override(overrides, key), config_value(config, config_key), settings_value])
    end

    %__MODULE__{
      ttl_ms: seconds_to_ms(pick.(:ttl, :default_ttl_seconds, settings.default_ttl_seconds)),
      max_entries: pick.(:max_entries, :max_entries, settings.max_entries),
      max_value_bytes: pick.(:max_value_bytes, :max_value_bytes, settings.max_value_bytes),
      max_bytes: pick.(:max_bytes, :max_bytes, settings.tenant_max_bytes),
      tenant_max_bytes: settings.tenant_max_bytes,
      tenant_max_entries: settings.tenant_max_entries,
      secret: secret_config?(config)
    }
    |> normalise_ttl()
    |> clamp()
  end

  @doc "Whether the named store is marked secret (R14)."
  @spec secret?(binary(), term()) :: boolean()
  def secret?(tenant_id, store_ref),
    do: secret_config?(config_for(Scope.config_tenant(tenant_id), store_ref))

  # A store whose configs could not be read counts as secret: the flag
  # fails closed, so a value an admin marked secret is never shown or
  # recorded because the database was briefly unreachable.
  defp secret_config?(:unavailable), do: true
  defp secret_config?(%{secret: true}), do: true
  defp secret_config?(_config), do: false

  @doc "Drops this instance's cached StoreConfig rows of `tenant_id`."
  @spec invalidate(binary()) :: :ok
  def invalidate(tenant_id) do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, tenant_id)
    :ok
  end

  @invalidate_topic "pipeline_store_configs"

  @doc "The PubSub topic `broadcast_invalidate/1` uses."
  def invalidate_topic, do: @invalidate_topic

  @doc """
  Drops the cached rows of `tenant_id` here and asks every other node to
  drop theirs (`Store.Ring` listens): what a change to a row calls, after
  it commits. The message names this node, whose `Store.Ring` ignores it:
  its copy is dropped already, and a second drop arriving later would
  throw away the rows read again since.
  """
  @spec broadcast_invalidate(binary()) :: :ok
  def broadcast_invalidate(tenant_id) do
    invalidate(tenant_id)

    Phoenix.PubSub.broadcast_from(
      Alternera.PubSub,
      self(),
      @invalidate_topic,
      {:store_configs_changed, tenant_id, node()}
    )
  end

  @typedoc """
  How a store's entries are kept: `:local` on each instance; one owner
  per key across the cluster, with what to do while that owner is out of
  reach; or in the database, with what to do when the store is full and
  how long an instance may answer a read from its own copy.
  """
  @type mode ::
          :local
          | {:synchronized, :fail | :local}
          | {:persistent, Persistent.settings()}

  @doc """
  The mode of `store_ref`. Only a named store with a `StoreConfig` row of
  kind `:synchronized` is synchronized, and only while the
  `synchronized_store` licence is on; likewise kind `:persistent` and the
  `persistent_store` licence. A lapse makes the store local again (a
  persistent store's rows stay in the database, unread, until it is
  persistent again). A cache container's own entries, a pipeline test
  run's scoped tenant and a store whose rows cannot be read are local.
  """
  @spec mode(binary(), term()) :: mode()
  def mode(tenant_id, {:named, _name} = store_ref) when is_binary(tenant_id) do
    if Scope.scoped?(tenant_id) do
      :local
    else
      # An environment's store key has its tenant's settings.
      case config_for(Scope.config_tenant(tenant_id), store_ref) do
        %{kind: :synchronized, on_unavailable: on_unavailable} ->
          if Licensing.feature_enabled?(:synchronized_store),
            do: {:synchronized, on_unavailable},
            else: :local

        %{kind: :persistent} = config ->
          if Licensing.feature_enabled?(:persistent_store),
            do:
              {:persistent,
               Map.take(config, [:when_full, :reads, :during_outage, :read_cache_ms])},
            else: :local

        _local_none_or_unavailable ->
          :local
      end
    end
  end

  def mode(_tenant_id, _store_ref), do: :local

  # The StoreConfig row of a named store, through the cache: a row, nil
  # (no row) or `:unavailable` (the rows could not be read). A private
  # (cache container) store has none.
  defp config_for(tenant_id, {:named, name}) do
    case configs(tenant_id) do
      :unavailable -> :unavailable
      configs -> Map.get(configs, name)
    end
  end

  defp config_for(_tenant_id, _store_ref), do: nil

  defp configs(tenant_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, tenant_id) do
      [{^tenant_id, :unavailable, at}] when now - at < @failure_ttl_ms -> :unavailable
      [{^tenant_id, configs, at}] when is_map(configs) and now - at < @config_ttl_ms -> configs
      [{^tenant_id, stale, _at}] -> load(tenant_id, now, stale)
      [] -> load(tenant_id, now, :unavailable)
    end
  end

  # A failed read keeps the last good copy when there is one (its limits
  # and secret flags were right a moment ago), else answers `:unavailable`.
  # Either way the failure is remembered for #{@failure_ttl_ms} ms, so an
  # outage does not send every write to the database and the log.
  defp load(tenant_id, now, previous) do
    rows =
      StepWait.run(fn ->
        read = fn ->
          KeptReads.read({:stores, tenant_id}, fn ->
            StoreConfig.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id)
          end)
        end

        # With a copy to go on with, nobody waits for a database that is away.
        case if(is_map(previous),
               do: Waiting.ask_patiently(read, 0),
               else: Waiting.ask_patiently(read)
             ) do
          {:answer, answer} -> answer
          {:failed, reason} -> {:error, reason}
        end
      end)

    case rows do
      {:ok, rows} ->
        configs = Map.new(rows, &{&1.name, &1})
        :ets.insert(@table, {tenant_id, configs, now})
        configs

      {:error, error} ->
        Logger.error(
          "Pipeline store: could not read the store configs of tenant #{tenant_id} " <>
            "(#{if is_map(previous), do: "keeping the last copy", else: "treating its stores as secret"}): " <>
            inspect(error)
        )

        if is_map(previous) do
          # Served again for the failure's few seconds, then read anew.
          :ets.insert(@table, {tenant_id, previous, now - @config_ttl_ms + @failure_ttl_ms})
          previous
        else
          :ets.insert(@table, {tenant_id, :unavailable, now})
          :unavailable
        end
    end
  end

  defp config_value(%{} = config, key), do: Map.get(config, key)
  defp config_value(_none_or_unavailable, _key), do: nil

  defp override(overrides, key) do
    case Map.get(overrides, key, Map.get(overrides, Atom.to_string(key))) do
      value when is_integer(value) -> value
      _other -> nil
    end
  end

  defp first_set(values), do: Enum.find(values, &is_integer/1)

  defp seconds_to_ms(0), do: 0
  defp seconds_to_ms(seconds), do: seconds * 1000

  defp normalise_ttl(%{ttl_ms: 0} = limits), do: %{limits | ttl_ms: :infinity}
  defp normalise_ttl(limits), do: limits

  defp clamp(limits) do
    %{
      limits
      | max_entries: min(limits.max_entries, limits.tenant_max_entries),
        max_bytes: min(limits.max_bytes, limits.tenant_max_bytes),
        max_value_bytes: min(limits.max_value_bytes, limits.tenant_max_bytes)
    }
  end
end
