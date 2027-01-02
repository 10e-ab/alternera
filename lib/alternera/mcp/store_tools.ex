defmodule Alternera.Mcp.StoreTools do
  @moduledoc """
  MCP tools for the pipeline store (spec 062, `Pipelines.Store`): list
  the current tenant's stores, read, delete and clear entries, and set a
  store's limits, secret flag and kind (`Pipelines.StoreConfig`).

  Entries live in memory on one proxy instance: every answer names the
  instance (`InstanceIdentity.id/0`) and says so, since another instance
  behind the same load balancer holds other entries, unless the store is
  synchronized (one value per key across the cluster) or persistent (in
  the database). Store configs are in the database and shared.

  Each environment has stores of its own (`Store.Scope.environment/2`):
  the entry tools take an `environment_id`, the default environment's
  stores without one. Store settings are the tenant's, shared by every
  environment.

  A value from a store marked secret is never returned: only its kind and
  size. Every other value is returned as JSON-ready data
  (`Store.Readable.json/2`), a cache container's `$cache/` entry included.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.ErrorMessage
  alias Alternera.InstanceIdentity
  alias Alternera.Licensing
  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Readable
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Testing.Environment

  @per_instance "Entries are kept in memory on this proxy instance only, and are lost when it restarts."
  @synchronized "A synchronized store: one value per key across the cluster's instances, kept in memory on the instance that owns the key and lost when it restarts."
  @persistent "A persistent store: its entries are in the database, shared by every instance and kept through restarts."
  @list_note "A local store keeps its entries in memory on this proxy instance only, and loses them when it restarts. Each store's own note says how its entries are kept."

  json_api do
    type "store-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/stores", :list_stores
      route :patch, "/stores/:store", :update_store_config
      route :get, "/stores/:store/keys", :list_store_keys
      route :get, "/stores/:store/entries/:key", :get_store_entry

      route :delete, "/stores/:store/entries/:key", :delete_store_entry,
        query_params: [:environment_id]

      route :post, "/stores/:store/clear", :clear_store
    end
  end

  actions do
    action :list_stores, :map do
      description "The tenant's stores with counters, settings and how each keeps its entries."

      argument :environment_id, :string, description: "Default environment if omitted"
      run fn input, context -> list_stores(input.arguments, context) end
    end

    action :get_store_entry, :map do
      description "One key of a named store: value (never a secret store's), kind, size, age, TTL."

      argument :store, :string, allow_nil?: false, description: "Store name"
      argument :key, :string, allow_nil?: false, description: "The key"
      argument :environment_id, :string, description: "Default environment if omitted"
      run fn input, context -> get_entry(input.arguments, context) end
    end

    action :list_store_keys, :map do
      description "A named store's keys, oldest first, with sizes and lifetimes."

      argument :store, :string, allow_nil?: false, description: "Store name"

      argument :limit, :integer do
        description "Keys per page (1-1000)"
        default 100
        constraints min: 1, max: 1000
      end

      argument :after, :integer, description: "Previous page's numeric `next` (local store)"

      argument :cursor, :string,
        description: "Previous page's text `next` (synchronized or persistent store)"

      argument :environment_id, :string, description: "Default environment if omitted"
      run fn input, context -> list_keys(input.arguments, context) end
    end

    action :delete_store_entry, :map do
      description "Delete one key of a named store (a local store: this instance only)."

      argument :store, :string, allow_nil?: false, description: "Store name"
      argument :key, :string, allow_nil?: false, description: "The key"
      argument :environment_id, :string, description: "Default environment if omitted"
      run fn input, context -> delete_entry(input.arguments, context) end
    end

    action :clear_store, :map do
      description "Delete every key of a named store (a local store: this instance only)."

      argument :store, :string, allow_nil?: false, description: "Store name"
      argument :environment_id, :string, description: "Default environment if omitted"
      run fn input, context -> clear(input.arguments, context) end
    end

    action :update_store_config, :map do
      description "Set a store's limits, secret flag and kind. Only the arguments passed change; null resets a limit to the tenant default."

      argument :store, :string, allow_nil?: false, description: "Store name"

      argument :default_ttl_seconds, :integer,
        description: "Lifetime of a new entry; 0 never expires"

      argument :max_entries, :integer,
        description: "Most entries; the least recently read go first"

      argument :max_value_bytes, :integer, description: "Largest value a step may write"
      argument :max_bytes, :integer, description: "Memory budget of the store"
      argument :secret, :boolean, description: "Never record or show its values"
      argument :description, :string, description: "What the store is for (max 500 characters)"

      argument :kind, :atom,
        constraints: [one_of: [:local, :synchronized, :persistent]],
        description:
          "local: in memory on each instance; synchronized: one value per key across the cluster, in memory (synchronized_store licence); persistent: in the database, kept through restarts (persistent_store licence)"

      argument :on_unavailable, :atom,
        constraints: [one_of: [:fail, :local]],
        description:
          "Synchronized store whose key owner is unreachable: fail (store_unavailable) or local (keep the key here until the owner is back)"

      argument :when_full, :atom,
        constraints: [one_of: [:refuse, :evict]],
        description:
          "Persistent store at max_entries or max_bytes: refuse a new key (store_full) or evict those expiring soonest, then the oldest"

      argument :reads, :atom,
        constraints: [one_of: [:memory, :database]],
        description: "Persistent store: read from memory or the database"

      argument :during_outage, :atom,
        constraints: [one_of: [:refuse, :read_only, :read_write]],
        description: "Persistent store in a database outage"

      argument :read_cache_ms, :integer,
        constraints: [min: 0, max: 60_000],
        description:
          "Persistent store: ms an instance may answer a read from its own copy (0: always the database)"

      run fn input, context -> update_config(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_stores, :get_store_entry, :list_store_keys]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:delete_store_entry, :clear_store, :update_store_config]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # -- reads --

  defp list_stores(arguments, context) do
    with {:ok, config_tenant} <- tenant(context),
         {:ok, tenant} <- store_key(config_tenant, arguments),
         {:ok, configs} <- configs(config_tenant) do
      live = Store.list_stores(tenant)

      named =
        for %{ref: {:named, name}, stats: stats} <- live, into: %{} do
          {name, stats}
        end

      names = Enum.sort(Enum.uniq(Map.keys(named) ++ Map.keys(configs)))

      private =
        for %{ref: {:private, pipeline_id, _version, container_id}, stats: stats} <- live do
          %{pipeline_id: pipeline_id, container_id: container_id, stats: stats}
        end

      {:ok,
       %{
         instance: InstanceIdentity.id(),
         note: @list_note,
         tenant: Store.tenant_stats(tenant),
         stores:
           Enum.map(names, fn name ->
             config = Map.get(configs, name)
             stats = store_stats(tenant, name, Map.get(named, name), config)
             store_summary(name, stats, config, note(tenant, {:named, name}))
           end),
         cache_containers: private
       }}
    end
  end

  # A synchronized or persistent store's counts are the cluster's, not
  # this instance's.
  defp store_stats(tenant, name, _here, %{kind: kind}) when kind != :local,
    do: Store.stats(tenant, {:named, name})

  defp store_stats(_tenant, _name, here, _config), do: here

  defp store_summary(name, stats, config, note) do
    %{
      name: name,
      note: note,
      stats:
        stats ||
          %{entries: 0, bytes: 0, disk_bytes: 0, evictions: 0, hits: 0, misses: 0, bypasses: 0},
      config: config && config_map(config)
    }
  end

  defp get_entry(%{store: store, key: key} = arguments, context) do
    with {:ok, config_tenant} <- tenant(context),
         {:ok, tenant} <- store_key(config_tenant, arguments),
         {:ok, ref} <- ref(store) do
      secret? = Limits.secret?(tenant, ref)

      case Store.lookup(tenant, ref, key) do
        {:ok, entry} ->
          base = %{
            instance: InstanceIdentity.id(),
            store: store,
            key: key,
            found: true,
            kind: entry.kind,
            bytes: entry.bytes,
            age_s: entry.age_s
          }

          {:ok,
           if(secret?,
             do: Map.put(base, :secret, true),
             else: Map.put(base, :value, Readable.json(entry.kind, entry.value))
           )}

        :miss ->
          {:ok,
           %{
             instance: InstanceIdentity.id(),
             store: store,
             key: key,
             found: false,
             note: note(tenant, ref)
           }}

        {:error, reason} ->
          {:error, "Cannot read #{store}: #{reason}"}
      end
    end
  end

  defp list_keys(arguments, context) do
    with {:ok, config_tenant} <- tenant(context),
         {:ok, tenant} <- store_key(config_tenant, arguments),
         {:ok, ref} <- ref(arguments.store) do
      page =
        Store.list_keys(tenant, ref,
          limit: arguments[:limit] || 100,
          after: arguments[:cursor] || arguments[:after] || 0
        )

      {:ok, Map.merge(page, %{instance: InstanceIdentity.id(), store: arguments.store})}
    end
  end

  # -- writes --

  defp delete_entry(%{store: store, key: key} = arguments, context) do
    with {:ok, config_tenant} <- tenant(context),
         {:ok, tenant} <- store_key(config_tenant, arguments),
         {:ok, ref} <- ref(store) do
      case Store.delete(tenant, ref, key) do
        {:ok, deleted} ->
          {:ok,
           %{
             instance: InstanceIdentity.id(),
             store: store,
             key: key,
             deleted: deleted,
             note: note(tenant, ref)
           }}

        {:error, reason} ->
          write_error("delete a store entry", reason)
      end
    end
  end

  defp clear(%{store: store} = arguments, context) do
    with {:ok, config_tenant} <- tenant(context),
         {:ok, tenant} <- store_key(config_tenant, arguments),
         {:ok, ref} <- ref(store) do
      case Store.clear(tenant, ref) do
        {:ok, count} ->
          {:ok,
           %{
             instance: InstanceIdentity.id(),
             store: store,
             deleted: count,
             note: note(tenant, ref)
           }}

        {:error, reason} ->
          write_error("clear a store", reason)
      end
    end
  end

  @config_fields [
    :default_ttl_seconds,
    :max_entries,
    :max_value_bytes,
    :max_bytes,
    :secret,
    :description,
    :kind,
    :on_unavailable,
    :when_full,
    :reads,
    :during_outage,
    :read_cache_ms
  ]

  defp update_config(arguments, context) do
    with {:ok, tenant} <- tenant(context),
         {:ok, _ref} <- ref(arguments.store),
         :ok <- kind_licensed(arguments) do
      attrs = Map.take(arguments, @config_fields)
      actor = Map.get(context, :actor)
      opts = [actor: actor, tenant: tenant]

      # Only the arguments passed change: an existing row is updated, not
      # replaced (the upsert action writes every field).
      result =
        case StoreConfig.get_by_name(tenant, arguments.store, opts) do
          {:ok, config} ->
            if secret_refused?(config, attrs, actor, tenant),
              do: {:refused, :secret},
              else: write_config(config, tenant, arguments.store, attrs, opts)

          {:error, error} ->
            {:error, error}
        end

      case result do
        {:ok, config} ->
          {:ok, %{store: arguments.store, config: config_map(config)}}

        {:refused, :secret} ->
          Logger.warning(
            "update_store_config refused in tenant #{tenant}: the secret mark of store " <>
              "#{arguments.store} is a tenant admin's to change"
          )

          {:error,
           "Only a tenant admin changes whether store #{arguments.store} is secret. " <>
             "Leave `secret` out to change its other settings."}

        {:error, error} ->
          ErrorLog.log("update store config", error)

          {:error,
           "Failed to update the settings of store #{arguments.store}: #{ErrorMessage.human(error)}"}
      end
    end
  end

  defp write_config(nil, tenant, store, attrs, opts),
    do: StoreConfig.upsert(tenant, store, attrs, opts)

  defp write_config(config, _tenant, _store, attrs, opts),
    do: StoreConfig.update(config, attrs, opts)

  # Whether the call moves the store's secret mark and the caller is below
  # tenant admin: the StoreConfig policy refuses that write
  # (`StoreConfig.ChangesSecret`), and this says why in words. The
  # system actor passes, as it passes the policy.
  defp secret_refused?(config, attrs, actor, tenant) do
    stored = is_map(config) and config.secret == true

    case attrs do
      %{secret: secret} ->
        wanted = secret == true

        wanted != stored and
          not (match?(%{system: true}, actor) or
                 EffectiveRole.at_least?(actor, tenant, :tenant_admin))

      _not_given ->
        false
    end
  end

  # The tools may run as the system actor, which the StoreConfig policy
  # lets through: the licence is checked here too. Setting the defaults
  # back is never gated.
  @persistent_defaults [
    when_full: :refuse,
    reads: :memory,
    during_outage: :read_only,
    read_cache_ms: 1_000
  ]
  defp kind_licensed(arguments) do
    synchronized? =
      arguments[:kind] == :synchronized or arguments[:on_unavailable] not in [nil, :fail]

    persistent? =
      arguments[:kind] == :persistent or
        Enum.any?(@persistent_defaults, fn {field, default} ->
          arguments[field] not in [nil, default]
        end)

    cond do
      synchronized? and not Licensing.feature_enabled?(:synchronized_store) ->
        refuse_unlicensed("synchronized", :synchronized_store)

      persistent? and not Licensing.feature_enabled?(:persistent_store) ->
        refuse_unlicensed("persistent", :persistent_store)

      true ->
        :ok
    end
  end

  defp refuse_unlicensed(kind, feature) do
    Logger.warning("update_store_config refused: a #{kind} store needs the #{feature} licence")

    {:error,
     FeatureNotLicensed.exception(
       feature: feature,
       sentence: "A #{kind} store needs the #{feature} licence"
     )}
  end

  # -- helpers --

  defp tenant(context) do
    case Map.get(context, :tenant) do
      tenant when is_binary(tenant) ->
        {:ok, tenant}

      _none ->
        Logger.warning("Store tool called without a tenant")
        {:error, "Stores belong to a tenant; this call has none"}
    end
  end

  # The store key of the environment the call names (`Store.Scope`): the
  # tenant's own without one, and a refusal for an id that is not one of
  # the tenant's environments.
  defp store_key(tenant, arguments) do
    case Map.get(arguments, :environment_id) do
      nil ->
        {:ok, tenant}

      environment_id ->
        # The read is the tenant's: another tenant's environment is not found.
        case Ash.get(Environment, environment_id, tenant: tenant, authorize?: false) do
          {:ok, _environment} ->
            {:ok, Scope.environment(tenant, environment_id)}

          {:error, error} ->
            Logger.warning(
              "Store tool: environment #{environment_id} not read: #{inspect(error)}"
            )

            {:error, "Environment #{environment_id} was not found"}
        end
    end
  end

  defp ref(name) do
    if Store.valid_name?(name),
      do: {:ok, {:named, name}},
      else: {:error, "A store name is 1 to 64 of A-Z a-z 0-9 _ . -, got #{inspect(name)}"}
  end

  defp configs(tenant) do
    case StoreConfig.list_for_tenant(tenant, authorize?: false, tenant: tenant) do
      {:ok, rows} ->
        {:ok, Map.new(rows, &{&1.name, &1})}

      {:error, error} ->
        ErrorLog.log("list store configs", error)
        {:error, "Failed to read the store settings: #{ErrorMessage.human(error)}"}
    end
  end

  defp config_map(config), do: Map.take(config, @config_fields)

  defp note(tenant, ref) do
    case Limits.mode(tenant, ref) do
      :local -> @per_instance
      {:synchronized, _on_unavailable} -> @synchronized
      {:persistent, _settings} -> @persistent
    end
  end

  defp write_error(what, reason) do
    Logger.error("Store tool could not #{what}: #{inspect(reason)}")
    {:error, "Could not #{what}: #{reason}"}
  end
end
