defmodule Alternera.Plugins.PluginHost do
  @moduledoc """
  The proxy's side of `Alternera.Plugin.Host`: tenant variables from
  `Pipelines.TenantVars`, allowed methods from `Pipelines.AllowedMethods`, the
  in-memory limit from `Settings.Defaults`, a body read's claim from
  `Pipelines.BodyClaim`, the reads of
  `Plugin.Provisional.Reads`, the caches of `Pipelines.PluginCache`, a step's
  call out through `Pipelines.OutboundCall`, a recorded body through
  `Proxy.RecordedBody`, and the saved-output fingerprint key and copy limit of
  `Pipelines.SavedStepOutputs` and `Pipelines.ExchangeSnapshot`, and a
  step's flow checks with `Pipelines.FlowCheck`'s conditions and cache
  settings and `Store.CacheKey`, a step's rate on
  `Proxy.ClientLimits.Rate`, a stamped secret reference unstamped by
  `Pipelines.WireSecrets`, the tenant's `body_inspect_max_bytes`, a request's credentials from the tenant's auth
  profiles (`PluginHost.Credentials`), the signed-in client's assertion
  (`PluginHost.Identity`), and a Response cache step's lookup and fill
  (`Store.ResponseLookup`, `Store.FillObserver`), and the tenant a plugin
  host entry names by slug (`Accounts.Tenant`, read once the repo runs;
  a disabled tenant's hosts do not start), and a resource record by its
  lookup key from `Resources.Cache`, once the licence includes resources. It sits in the Plugins boundary, which reaches
  the auth profiles of `Testing`.
  """

  @behaviour Alternera.Plugin.Host

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Pipelines.AllowedMethods
  alias Alternera.Pipelines.BodyClaim
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Pipelines.PluginCache
  alias Alternera.Pipelines.PluginStore
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.SavedStepOutputs
  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Pipelines.Store.FillObserver
  alias Alternera.Pipelines.Store.ResponseLookup
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Pipelines.YamlSource
  alias Alternera.Plugins.PluginHost.Credentials
  alias Alternera.Plugins.PluginHost.Identity
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.ClientLimits.Rate
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.Streaming.Http1Head
  alias Alternera.Resource.Info, as: ResourceInfo
  alias Alternera.Resources.Cache, as: ResourceCache
  alias Alternera.Resources.Records, as: ResourceRecords
  alias Alternera.Resources.Registry, as: ResourceRegistry
  alias Alternera.Settings
  alias Alternera.Settings.Defaults

  @impl true
  defdelegate tenant_var_references?(text), to: TenantVars, as: :references?

  @impl true
  defdelegate resolve_tenant_vars!(text, scope, opts, literal), to: TenantVars, as: :resolve!

  @impl true
  def allowed_methods(request),
    do: request |> AllowedMethods.for_request() |> AllowedMethods.header_value()

  @impl true
  defdelegate in_memory_hold_max_bytes, to: Defaults

  @impl true
  defdelegate inline_threshold_bytes, to: Alternera.BodyStorage, as: :inline_threshold

  # A JSON path read of a spooled body, and a Script call, claim as a step
  # that loads its bodies does (`Pipelines.BodyClaim`), waiting for room
  # what is left of the wait the runner gave the step's task
  # (`BodyClaim.wait_left/0`).
  @impl true
  def claim_held_bytes(input_bytes, factor) do
    case BodyClaim.claim(input_bytes, BodyClaim.wait_left(), factor) do
      {:ok, claim} -> {:ok, claim}
      {:error, refusal} -> {:error, refusal.kind, BodyClaim.message(refusal, "the step")}
    end
  end

  @impl true
  defdelegate release_held_bytes(claim), to: BodyClaim, as: :release

  # A body step's own spool (`Proxy.BodySpool.open_edited/2`).
  @impl true
  defdelegate open_body_spool(spool, name), to: BodySpool, as: :open_edited

  @impl true
  defdelegate write_body_spool(spool, bytes), to: BodySpool, as: :write_edited

  @impl true
  defdelegate close_body_spool(spool), to: BodySpool, as: :close_edited

  @impl true
  defdelegate discard_body_spool(spool), to: BodySpool, as: :discard

  @impl true
  defdelegate remove_body_spool(spool, name), to: BodySpool, as: :remove_edited

  @impl true
  defdelegate claim_refusal(kind, phase), to: BodyClaim, as: :answer

  @impl true
  defdelegate allowed_method_list(request), to: AllowedMethods, as: :for_request

  @impl true
  defdelegate tenant_var_value(kind, name, scope, opts), to: TenantVars, as: :value

  # The one place a plugin gets a secret's value: a field declared
  # `reveal: true` (`Plugin.Secret.reveal/3`), which wraps it.
  @impl true
  def reveal_secret(name, context) do
    scope =
      case Map.get(context, :tenant_id) do
        nil -> nil
        tenant_id -> TenantVars.scope(tenant_id, TenantVars.context_environment(context))
      end

    case TenantVars.secret_value(name, scope) do
      {:ok, value} -> {:ok, value}
      :unknown -> {:error, "variable {{secret.#{name}}} is not defined"}
      {:error, message} -> {:error, message}
    end
  end

  # Every value a text references, for a field declared `reveal: true`
  # whose text goes out whole with its values (`Plugin.Secret.values/4`):
  # in the scope a step of the tenant resolves in, secrets decrypted.
  @impl true
  def tenant_var_values(tenant_id, refs),
    do: values_in(TenantVars.scope(tenant_id, TenantVars.environment(nil)), refs)

  # The same for a plugin host's own routes (`PluginHosts.variable_values/2`),
  # which stops a host whose variable is gone: a read that failed says so
  # rather than look like no variables.
  @impl true
  def read_tenant_vars(tenant_id, refs) do
    case TenantVars.fetch_scope(tenant_id, TenantVars.environment(nil)) do
      {:ok, scope} ->
        case values_in(scope, refs) do
          {values, []} -> {:ok, values}
          {_values, reasons} -> {:error, reasons}
        end

      :error ->
        :unreadable
    end
  end

  defp values_in(scope, %{plain: plain, secret: secret}) do
    plain_values =
      Enum.map(plain, fn name -> {name, TenantVars.value(:plain, name, scope)} end)

    secret_values =
      Enum.map(secret, fn name ->
        result =
          case TenantVars.secret_value(name, scope) do
            {:ok, value} -> {:ok, value}
            :unknown -> TenantVars.value(:secret, name, scope)
            {:error, message} -> {:error, message}
          end

        {"secret." <> name, result}
      end)

    Enum.reduce(plain_values ++ secret_values, {%{}, []}, fn
      {key, {:ok, value}}, {values, errors} -> {Map.put(values, key, value), errors}
      {_key, {:error, message}}, {values, errors} -> {values, errors ++ [message]}
    end)
  end

  # The names of the variables a step of the tenant resolves against, from
  # the records' keys: no value is read or decrypted.
  @impl true
  def tenant_var_names(tenant_id), do: TenantVars.names(tenant_id)

  @impl true
  def read_timeout_ms(nil), do: Defaults.pool_defaults()[:read_timeout_ms]
  def read_timeout_ms(tenant_id), do: Settings.get_pool_setting(tenant_id, :read_timeout_ms)

  @impl true
  def script_cache_max_entries(nil), do: Defaults.script_cache_max_entries()
  def script_cache_max_entries(tenant_id), do: Settings.get_script_cache_max_entries(tenant_id)

  @impl true
  defdelegate error_map(error), to: Error, as: :to_map

  @impl true
  defdelegate plugin_file_put(tenant_id, plugin_id, bytes, meta, opts),
    to: Alternera.Plugins.PluginFiles,
    as: :put

  @impl true
  defdelegate plugin_file_get(tenant_id, plugin_id, digest, what),
    to: Alternera.Plugins.PluginFiles,
    as: :get

  @impl true
  defdelegate plugin_files_used(tenant_id, plugin_id),
    to: Alternera.Plugins.PluginFiles,
    as: :used_bytes

  @impl true
  defdelegate plugin_files_list(tenant_id, plugin_id),
    to: Alternera.Plugins.PluginFiles,
    as: :list

  @impl true
  defdelegate plugin_files_reclaim(tenant_id),
    to: Alternera.PluginFileCleanup,
    as: :run

  @impl true
  defdelegate store_get(tenant, name, key), to: PluginStore, as: :get

  @impl true
  defdelegate store_put(tenant, name, key, value, opts), to: PluginStore, as: :put

  @impl true
  defdelegate store_update(tenant, name, key, mode, opts), to: PluginStore, as: :update

  @impl true
  defdelegate store_delete(tenant, name, key, opts), to: PluginStore, as: :delete

  @impl true
  defdelegate store_entries(tenant, name, opts), to: PluginStore, as: :entries

  @impl true
  defdelegate store_valid_name?(name), to: PluginStore, as: :valid_name?

  @impl true
  defdelegate store_plain?(value), to: PluginStore, as: :plain?

  @impl true
  defdelegate store_secret?(tenant, name), to: PluginStore, as: :secret?

  @impl true
  defdelegate store_invalidate(context, target, inputs, opts), to: PluginStore, as: :invalidate

  @impl true
  defdelegate cache_get(name, key), to: PluginCache, as: :get

  @impl true
  defdelegate cache_put(name, key, value, max_entries), to: PluginCache, as: :put

  @impl true
  defdelegate outbound_call(request, context, opts), to: OutboundCall, as: :request

  # The key is a template resolved from the request (`${header.x-client}`), so
  # its size is the client's choice and each one is a row kept until its rate
  # window has passed. Past this length the row holds the key's digest.
  @max_rate_key_bytes 256

  defp bounded_rate_key(key) when is_binary(key) and byte_size(key) > @max_rate_key_bytes,
    do: {:sha256, :crypto.hash(:sha256, key)}

  defp bounded_rate_key(key), do: key

  # How many keys one Rate limit step may hold rows for on a node before
  # its new keys pass uncounted (`Rate.bounded_key/4`); the client limits
  # config's `:step_rate_max_keys` changes it.
  @max_step_rate_keys 100_000

  defp max_step_rate_keys do
    :alternera
    |> Application.get_env(:client_limits, [])
    |> Keyword.get(:step_rate_max_keys, @max_step_rate_keys)
  end

  # A step's rate (`Plugin.Provisional.Rate`), on the counter a usage
  # plan's rate uses, keyed apart under the tenant and the step's bucket,
  # the number of its keys bounded.
  @impl true
  def rate_check(tenant_id, bucket, key, rate) do
    case Rate.bounded_key({tenant_id, bucket, bounded_rate_key(key)}, max_step_rate_keys()) do
      :uncounted -> :ok
      key -> step_rate(Rate.check(key, rate, Rate.now()))
    end
  end

  defp step_rate(checked) do
    case checked do
      {:ok, _state} -> :ok
      {:refuse, retry_ms, _state} -> {:refuse, retry_ms}
    end
  end

  @impl true
  defdelegate authorization(context, target_url, request_url), to: Credentials

  @impl true
  defdelegate call_authorization(context, url, opts), to: Credentials, as: :for_call

  @impl true
  defdelegate unstamp(text), to: WireSecrets

  @impl true
  def body_inspect_max_bytes(nil), do: nil
  def body_inspect_max_bytes(tenant_id), do: Settings.get_body_inspect_max_bytes(tenant_id)

  # Plugin host packages start before the repo: until it runs this
  # answers `:not_started`, which is no error, and the caller asks again.
  # A disabled tenant's hosts do not start until it is enabled.
  @impl true
  def tenant_id_for_slug(slug) do
    if Process.whereis(Alternera.Repo) == nil,
      do: {:error, :not_started},
      else: read_tenant_by_slug(slug)
  end

  defp read_tenant_by_slug(slug) do
    case Tenant
         |> Ash.Query.filter(slug == ^slug)
         |> Ash.Query.select([:id, :disabled])
         |> Ash.read_one(authorize?: false) do
      {:ok, %Tenant{disabled: true}} ->
        {:error, :disabled}

      {:ok, %Tenant{id: id}} ->
        {:ok, id}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error("Plugin hosts: looking up tenant #{inspect(slug)} failed: #{inspect(error)}")
        {:error, error}
    end
  rescue
    error ->
      Logger.error(
        "Plugin hosts: looking up tenant #{inspect(slug)} raised: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, error}
  catch
    :exit, reason ->
      Logger.error("Plugin hosts: looking up tenant #{inspect(slug)} exited: #{inspect(reason)}")
      {:error, {:exit, reason}}
  end

  @impl true
  defdelegate client_claims(context, audience, lifetime_seconds), to: Identity

  @impl true
  defdelegate sign_client_identity(context, claims), to: Identity

  @impl true
  def recorded_body(exchange, side) do
    case RecordedBody.read(exchange, side) do
      {:ok, body} -> {:ok, body}
      {:error, :none} -> {:error, :none}
      {:error, reason} -> {:error, RecordedBody.describe(reason)}
    end
  end

  @impl true
  defdelegate fingerprint_key, to: SavedStepOutputs

  @impl true
  defdelegate saved_body_max_bytes, to: ExchangeSnapshot, as: :max_body_size

  @impl true
  defdelegate max_header_size_bytes, to: Http1Head

  @impl true
  defdelegate condition_errors(conditions, side), to: FlowCheck, as: :condition_list_errors

  @impl true
  defdelegate cache_settings_errors(settings), to: FlowCheck

  @impl true
  defdelegate cache_key_reads_body?(key), to: CacheKey, as: :reads_body?

  @impl true
  defdelegate response_cache_key_template(key), to: ResponseLookup, as: :key_template

  # A Response cache step's lookup (`Plugin.Provisional.ResponseCache`),
  # the one a cache around Upstream does (`Store.ResponseLookup`): the
  # cache is named by the step's place and the pipeline's cache version,
  # and a pipeline test without a store of its own does not use it.
  @impl true
  def response_cache_look_up(cache, view, context) do
    cache = %{
      cache
      | id: Map.get(context, :step),
        path: Map.get(context, :path),
        version: Map.get(context, :cache_version) || "0"
    }

    if Map.get(context, :test_run?) == true and Map.get(context, :store_private?) != true do
      {:bypass, "test_run", ResponseLookup.step_info({:bypass, "test_run"}, %{})}
    else
      request = view |> Map.get(:request) |> Kernel.||(%{}) |> with_owner(context)
      {decision, info} = ResponseLookup.decide(cache, request, lookup_facts(cache, view, context))
      looked_up(decision, info, cache)
    end
  end

  # The process that leads a flight is the hold's owner (`Hold.owner/1`,
  # the exchange's process), not whichever process ran `call/3`.
  defp with_owner(request, %{owner: owner}) when is_pid(owner),
    do: Map.put(request, :pipeline_owner, owner)

  defp with_owner(request, _context), do: request

  # What the exchange says around the request, as `ResponseLookup.decide/3`
  # reads it: a pipeline test's private store is read and written, a
  # preview without one only looks, the step it plays included (`play?`
  # runs a step for real, but a preview never fills the live cache).
  defp lookup_facts(cache, view, context) do
    request = Map.get(view, :request) || %{}
    tenant = Map.get(context, :tenant_id) || Map.get(request, :tenant_id)
    private? = Map.get(context, :store_private?) == true

    %{
      tenant: tenant,
      store_tenant: Map.get(context, :store_tenant) || tenant,
      ref: ResponseLookup.ref(cache, Map.get(context, :pipeline_id)),
      vars: Map.get(view, :vars) || %{},
      steps: Map.get(view, :steps) || %{},
      environment: TenantVars.context_environment(context),
      dry_run?:
        (Map.get(context, :dry_run?) == true or Map.get(context, :play?) == true) and
          not private?,
      ignore_cache?: Map.get(context, :ignore_cache?) == true
    }
  end

  defp looked_up(decision, info, cache) do
    shown = ResponseLookup.step_info(decision, info)

    case decision do
      {:hit, entry} -> {:hit, ResponseLookup.hit_answer(entry, cache), shown}
      {:response_fill, fill} -> {:fill, %{fill: fill, cache: cache}, shown}
      {:bypass, reason} when is_map_key(info, :missed) -> {:miss, reason, shown}
      {:bypass, reason} -> {:bypass, reason, shown}
    end
  end

  # At the step's Close: the response rules and `store_when` against the
  # exchange there. A kept fill carries the head the Close saw when a step
  # above the Close changed it, else the entry keeps the head the door
  # opens the copy with (the upstream's, its header names in their case).
  @impl true
  def response_cache_keep(%{fill: fill, cache: cache}, view, {status, headers}) do
    response = Map.get(view, :response) || %{}
    exchange = %{request: Map.get(view, :request) || %{}, vars: Map.get(view, :vars) || %{}}

    case ResponseLookup.refusal(cache, response, exchange) do
      nil ->
        shown = if fill.reason, do: "bypass", else: "miss"

        fill =
          if Map.get(response, :status) == status and Map.get(response, :headers) == headers,
            do: fill,
            else: Map.put(fill, :head, head(response))

        {:keep, FillObserver.new(fill), %{status: shown, kept: true}}

      reason ->
        ResponseLookup.give_up(fill, true)
        {:bypass, reason, %{status: "bypass", reason: reason}}
    end
  end

  @impl true
  def response_cache_give_up(%{fill: fill}), do: ResponseLookup.give_up(fill, false)

  # A resource record by its lookup key (spec 069): `Resources.Cache` reads
  # as the system, so the licence is checked here, for the Lua module and the
  # Resource lookup step alike (the step fails `resource_error` on a refusal).
  # The cache logs a failed read; a refusal is logged here.
  @impl true
  def resource_get(tenant_id, name, key) do
    case Alternera.Resources.availability() do
      :ok ->
        ResourceCache.lookup(tenant_id, name, key)

      {:error, :unlicensed} ->
        Logger.warning(
          "Resource lookup of #{name} in tenant #{tenant_id} refused: the licence does not include resources"
        )

        {:error, :unlicensed}

      # The licence gained the feature after boot; the step reports it as
      # unlicensed, the log says why.
      {:error, :restart_needed} ->
        Logger.warning(
          "Resource lookup of #{name} in tenant #{tenant_id} refused: resources were licensed after this node started, and the resource repo starts only at boot"
        )

        {:error, :unlicensed}
    end
  end

  # A resource's generic action on the pipeline's behalf (Lua
  # `resources.run`): only the ones its `expose api:` opens, run as the
  # system in the exchange's tenant, as a pipeline lookup reads. A write
  # (`ExchangeRate.record_rates`) is broadcast like any other
  # (`Resources.Records.run_action/4`). On a dry run an action not in the
  # resource's `read_only_actions` is not run (`{:ok, :not_run}`): a
  # preview stores nothing.
  @impl true
  def resource_run(tenant_id, name, action, input, opts) do
    with :ok <- resources_available(tenant_id, name),
         %{} = entry <- ResourceRegistry.get(name) || {:error, :unknown_resource},
         {:ok, action_name} <- open_action(entry, action),
         :run <- dry_run_check(entry, action_name, opts) do
      entry
      |> ResourceRecords.run_action(
        %{tenant_id: tenant_id, actor: %{system: true}},
        action_name,
        input
      )
      |> case do
        {:ok, result} ->
          {:ok, jsonable(result)}

        {:error, error} ->
          {:error,
           {:invalid,
            error
            |> ResourceRecords.field_errors(entry.module)
            |> Enum.map_join("; ", fn
              %{field: nil, message: message} -> message
              %{field: field, message: message} -> "#{field}: #{message}"
            end)}}
      end
    else
      {:ok, :not_run} = not_run ->
        Logger.info(
          "Resource action #{name}.#{action} in tenant #{tenant_id}: not run on a dry run"
        )

        not_run

      {:error, :unknown_resource} = error ->
        Logger.warning(
          "Resource action #{name}.#{action} in tenant #{tenant_id}: no such resource"
        )

        error

      {:error, _} = error ->
        error
    end
  end

  defp resources_available(tenant_id, name) do
    case Alternera.Resources.availability() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Resource action on #{name} in tenant #{tenant_id} refused: resources are #{reason}"
        )

        {:error, :unlicensed}
    end
  end

  defp dry_run_check(entry, action_name, opts) do
    if Keyword.get(opts, :dry_run?, false) and
         action_name not in ResourceInfo.read_only_actions(entry.module),
       do: {:ok, :not_run},
       else: :run
  end

  defp open_action(entry, action) do
    open = ResourceInfo.expose_api_actions(entry.module)

    case Enum.find(open, &(Atom.to_string(&1) == action)) do
      nil ->
        Logger.warning("Resource action #{entry.name}.#{action}: not open to pipelines")
        {:error, {:unknown_action, Enum.map(open, &Atom.to_string/1)}}

      name ->
        {:ok, name}
    end
  end

  defp jsonable(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp jsonable(%Date{} = value), do: Date.to_iso8601(value)
  defp jsonable(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp jsonable(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp jsonable(%Time{} = value), do: Time.to_iso8601(value)
  defp jsonable(%Ash.CiString{} = value), do: Ash.CiString.value(value)

  # A struct with no plain form here: its text, said so in the log, since
  # a script that reads it gets no value it can use.
  defp jsonable(%module{} = value) do
    Logger.warning(
      "Resource action result: no plain form for #{inspect(module)}, passed as its inspect text"
    )

    inspect(value)
  end

  defp jsonable(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {to_string(k), jsonable(v)} end)

  defp jsonable(value) when is_list(value), do: Enum.map(value, &jsonable/1)

  defp jsonable(value) when is_atom(value) and not is_boolean(value) and not is_nil(value),
    do: Atom.to_string(value)

  defp jsonable(value), do: value

  # `YamlSource.write/1` logs, then raises, on a map it cannot write.
  @impl true
  def write_yaml(map) do
    {:ok, YamlSource.write(map)}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp head(response) do
    headers =
      for {name, value} <- Map.get(response, :headers) || [],
          value <- List.wrap(value),
          do: {to_string(name), to_string(value)}

    %{status: Map.get(response, :status), headers: headers}
  end
end
