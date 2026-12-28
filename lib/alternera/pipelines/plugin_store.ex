defmodule Alternera.Pipelines.PluginStore do
  @moduledoc """
  `Plugin.Provisional.Store` on `Pipelines.Store`: named stores only, a check of
  the name, the keys under `$cache/` refused to a write, and the dry run; and
  a cache container's entries removed by its key (`invalidate/4`).
  """

  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Readable
  alias Alternera.Proxy.Simulated

  # A simulation's run keeps what its requests hand on to later ones under a
  # name no store has (`Simulated.link_store/0`): a script's `remember` and
  # `recall` read and write it, and nothing else of a store works on it.
  @links Simulated.link_store()

  @doc "See `Alternera.Plugin.Provisional.Store.get/3`."
  # The entry as a step sees it (`Store.Readable.plain/2`): a cached
  # response's body kept in a file is not handed out, it shows as nil with
  # its size, and a cache container's replayed edits are plain data.
  def get(tenant, @links, key) do
    case Simulated.link_get(link_tenant(tenant), key) do
      {:ok, value} -> link_entry(%{"state" => "ok", "value" => value})
      :failed -> link_entry(%{"state" => "failed"})
      :wait -> link_entry(%{"state" => "wait"})
      :none -> :miss
      :error -> {:error, :store_unavailable}
    end
  end

  def get(tenant, name, key) do
    with {:ok, ref} <- ref(name),
         {:ok, entry} <- Store.lookup(tenant, ref, key) do
      {:ok, %{entry | value: Readable.plain(entry.kind, entry.value)}}
    end
  end

  @doc "See `Alternera.Plugin.Provisional.Store.put/5`."
  def put(tenant, @links, key, value, opts) do
    case Simulated.link_put(link_tenant(tenant), key, value, opts[:dry_run?] == true) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      :error -> {:error, :store_unavailable}
    end
  end

  def put(tenant, name, key, value, opts) do
    with {:ok, ref} <- ref(name), :ok <- writable(key) do
      if opts[:dry_run?],
        do: preview_put(tenant, ref, key, opts),
        else: Store.put(tenant, ref, key, value, Keyword.delete(opts, :dry_run?))
    end
  end

  @doc "See `Alternera.Plugin.Provisional.Store.update/5`."
  def update(tenant, name, key, mode, opts) do
    with {:ok, ref} <- ref(name), :ok <- writable(key) do
      args = Keyword.delete(opts, :dry_run?)

      result =
        if opts[:dry_run?],
          do: Store.preview_update(tenant, ref, key, mode, args),
          else: Store.update(tenant, ref, key, mode, args)

      with {:ok, value, %{created: created}} <- result, do: {:ok, value, %{created: created}}
    end
  end

  @doc "See `Alternera.Plugin.Provisional.Store.delete/4`."
  def delete(tenant, name, key, opts) do
    with {:ok, ref} <- ref(name) do
      if opts[:dry_run?],
        do: {:ok, match?({:ok, _value, _meta}, Store.get(tenant, ref, key))},
        else: Store.delete(tenant, ref, key)
    end
  end

  @doc "See `Alternera.Plugin.Provisional.Store.entries/3`."
  def entries(tenant, name, opts) do
    with {:ok, ref} <- ref(name), do: Store.entries(tenant, ref, opts)
  end

  @doc "See `Alternera.Plugin.Provisional.Store.valid_name?/1`."
  def valid_name?(name), do: Store.valid_name?(name)

  @doc "See `Alternera.Plugin.Provisional.Store.plain?/1`."
  def plain?(value), do: Store.plain(value) == :ok

  @doc "See `Alternera.Plugin.Provisional.Store.secret?/2`."
  def secret?(tenant, name),
    do: Store.valid_name?(name) and Limits.secret?(tenant, {:named, name})

  @doc """
  See `Alternera.Plugin.Provisional.Store.invalidate/4`. `target` is
  what `Runner.Prepare` gave the step, `%{key: template, ref: ref,
  response?: boolean}`: the container's key template and where it keeps
  its entries. The key is made on the context's view with `inputs` in
  place of what the exchange has (`CacheKey.resolve/3`). A response cache
  keeps one entry per Accept-Encoding, its key followed by a line break
  and the codings (`Runner.response_key/5`): the key is made as the lookup
  makes it, with no codings, and every entry it starts is removed.
  """
  def invalidate(context, %{ref: ref, key: template} = target, inputs, opts)
      when not is_nil(ref) do
    tenant = Map.get(context, :store_tenant) || Map.get(context, :tenant_id)
    view = Map.get(context, :view) || %{}
    response? = Map.get(target, :response?) == true

    {template, inputs} =
      if response?,
        do: {template <> "\n${accept_encoding}", Map.put(inputs, "accept_encoding", "")},
        else: {template, inputs}

    case CacheKey.resolve(template, key_data(view), inputs) do
      :unresolved -> :unresolved
      {:ok, key} when response? -> invalidate_variants(tenant, ref, key, opts)
      {:ok, key} -> invalidate_one(tenant, ref, key, opts)
    end
  end

  def invalidate(_context, _target, _inputs, _opts), do: {:error, :store_no_cache}

  defp invalidate_one(tenant, ref, key, opts) do
    entry_key = CacheKey.entry_key(ref, Keyword.fetch!(opts, :cache), key)

    result =
      if opts[:dry_run?],
        do: {:ok, match?({:ok, _entry}, Store.lookup(tenant, ref, entry_key))},
        else: Store.delete(tenant, ref, entry_key)

    with {:ok, deleted} <- result, do: {:ok, %{deleted: deleted, key: shown(tenant, ref, key)}}
  end

  # `prefix` is the response key with its line break: the key shown is
  # without it.
  defp invalidate_variants(tenant, ref, prefix, opts) do
    key = String.trim_trailing(prefix, "\n")
    prefix = CacheKey.entry_key(ref, Keyword.fetch!(opts, :cache), prefix)

    result =
      if opts[:dry_run?] do
        with {:ok, found, _meta} <- Store.entries(tenant, ref, prefix: prefix, limit: 1),
             do: {:ok, found != []}
      else
        with {:ok, count} <- Store.delete_prefix(tenant, ref, prefix), do: {:ok, count > 0}
      end

    with {:ok, deleted} <- result, do: {:ok, %{deleted: deleted, key: shown(tenant, ref, key)}}
  end

  defp shown(tenant, {:named, _name} = ref, key),
    do: if(Limits.secret?(tenant, ref), do: "[secret]", else: key)

  defp shown(_tenant, _ref, key), do: key

  defp key_data(view) do
    request = Map.get(view, :request) || %{}

    %{
      request: request,
      vars: Map.get(view, :vars) || %{},
      steps: Map.get(view, :steps) || %{},
      input: Map.get(view, :input),
      path_params: Map.get(request, :path_params) || %{},
      tenant_vars: Map.get(view, :tenant_vars)
    }
  end

  defp link_entry(value),
    do: {:ok, %{value: value, kind: :plain, age_s: 0, bytes: :erlang.external_size(value)}}

  # A store's key may name an environment or a run's scope; a simulation's
  # run is the tenant's.
  defp link_tenant(tenant), do: Store.Scope.config_tenant(tenant)

  defp ref(name) do
    if Store.valid_name?(name), do: {:ok, {:named, name}}, else: {:error, :store_invalid_name}
  end

  defp writable(key) do
    if CacheKey.reserved?(key), do: {:error, :store_reserved_key}, else: :ok
  end

  defp preview_put(tenant, ref, key, opts) do
    if opts[:if_absent] && match?({:ok, _value, _meta}, Store.get(tenant, ref, key)),
      do: {:error, :store_key_exists},
      else: :ok
  end
end
