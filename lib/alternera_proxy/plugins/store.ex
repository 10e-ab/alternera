defmodule AlterneraProxy.Plugins.Store do
  @moduledoc """
  Reads and writes the tenant's pipeline store (spec 062,
  `Pipelines.Store`): named key-value stores shared by every pipeline and script of the
  tenant. A local store, the default kind, is kept in memory on this proxy
  instance and is empty after a restart; a synchronized store keeps one
  value per key across the cluster, a persistent one keeps its entries in
  the database.

      %{"operation" => "get", "store" => "tokens", "key" => "partner", "default" => ""}
      %{"operation" => "put", "store" => "seen", "key" => "${path}", "value" => "${method}", "ttl" => 60}
      %{"operation" => "update", "store" => "counters", "key" => "hits",
        "mode" => "increment", "by" => 1, "create_if_missing" => true}
      %{"operation" => "delete", "store" => "seen", "key" => "${path}"}

  `key` and a text `value` or `default` are templates (`Plugin.Template`);
  a JSON `value` (an object, a list, a number, a boolean) is written as it
  is, and `from`, a location (`Plugin.Location`), writes what it reads.
  `ttl` is in seconds, 0 for never; without one the store's default
  lifetime applies.

    * **get** writes the value to its outputs. A missing key gives the
      `default` when there is one (not written back), else fails with
      `store_key_not_found`.
    * **put** writes; with `if_absent` a key already there fails with
      `store_key_exists`.
    * **update** is atomic: `mode` `replace` writes only an existing key
      (`store_key_not_found` otherwise), `increment` adds `by` to a
      number, `merge` adds an object's fields to a stored object; the last
      two take `create_if_missing` with an `initial` value. A value of the
      wrong type fails with `store_type_mismatch`. Without a `ttl` an
      existing key keeps its expiry.
    * **delete** removes the key; a missing key is not an error
      (`deleted: false`).
    * **list** returns the store's entries, roughly oldest written first, as a
      list of `%{"key", "value", "age"}`: those whose key starts with
      `prefix` (a template) when one is given, at most `limit` (default
      100, up to 1000). `truncated` says more matched. It takes no key.
    * **invalidate** removes the entry a cache container of the same
      pipeline (`cache`, its id) would use: the container's key template
      is resolved on this exchange, with `inputs` (a map of a key
      placeholder, `method`, `path`, `query`, `header.<name>`,
      `var.<name>` …, to a template) in place of what the exchange has. It
      takes no store or key; the runner gives it the container's key and
      store when it prepares the pipeline (`Pipelines.Runner`). A response
      cache (around the Upstream step) keeps an entry per Accept-Encoding
      under its key: the step removes all of them (`deleted` is true when
      it removed any). Outputs `deleted` and `key`.

  A value over the store's limits fails with `store_value_too_large`, a
  new key in a full persistent store that refuses them with `store_full`,
  a bad name, key or value with `store_invalid_value`. All the error types
  can be caught by name in a try.

  ## Outputs

  `value` (the default output: what a get read, an update wrote, the
  entries a list found), `count` and `truncated` (list), `found`
  (get), `age` (get, seconds since the entry was written), `written`
  (put), `created` (update) and `deleted` (delete), written where the To
  list says.

  In a preview, dry run or match test the writes do not happen: the step
  returns the outputs the write would have given and records
  `skipped: "dry_run"`. A get reads the store for real.
  """

  use AlterneraProxy.Plugin,
    id: "store",
    docs: "store/docs/user.md",
    directional: true,
    name: "Store",
    description:
      "Reads, writes, updates (replace, increment, merge, atomically) or deletes a key in one of the tenant's named stores (a local store's entries are kept in memory on this proxy instance; a synchronized or persistent store's are shared by every instance), or invalidates a cache container's entry; a missing key on get fails with store_key_not_found unless a default is given.",
    feature: nil

  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.CacheKey
  alias AlterneraProxy.Pipelines.Store.Limits
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Plugin.Template

  @operations ~w(get put update delete list invalidate)
  @modes ~w(replace increment merge)
  @common ~w(operation store key direction target targets)
  @keys %{
    "get" => ~w(default),
    "put" => ~w(value from ttl if_absent),
    "update" => ~w(mode value from by create_if_missing initial ttl),
    "delete" => ~w(),
    "list" => ~w(prefix limit),
    "invalidate" => ~w(cache inputs)
  }
  @max_template_bytes 8_000
  @max_ttl 31_536_000

  @impl true
  def outputs do
    [
      output("value", "Value", "What a get read, or the value an update wrote", true),
      output("found", "Found", "Whether a get found the key: true or false"),
      output("age", "Age", "Seconds since the entry a get read was written"),
      output("written", "Written", "Whether a put wrote: true"),
      output("created", "Created", "Whether an update created the key: true or false"),
      output("deleted", "Deleted", "Whether a delete or invalidate removed a key: true or false"),
      output("key", "Key", "The cache key an invalidate resolved"),
      output("count", "Count", "How many entries a list returned"),
      output(
        "truncated",
        "Truncated",
        "Whether more entries matched than a list's limit took: true or false"
      )
    ]
  end

  defp output(name, label, description, default? \\ false),
    do: %{
      name: name,
      label: label,
      description: description,
      kind: :value,
      keyed?: false,
      default?: default?
    }

  # -- settings ---------------------------------------------------------------

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {k, v} -> {to_string(k), v} end)

    direction =
      case Location.direction(Map.get(settings, "direction", "request")) do
        {:ok, direction} -> direction
        {:error, _message} -> :request
      end

    with {:ok, operation} <- operation(settings),
         :ok <- known_keys(settings, operation),
         {:ok, store} <- store(settings, operation),
         {:ok, key} <- template(settings, "key", required: operation not in [:list, :invalidate]),
         {:ok, ttl} <- ttl(settings),
         {:ok, op} <- operation_opts(operation, settings, direction),
         {:ok, rows} <- rows(settings, direction) do
      {:ok,
       Map.merge(op, %{
         operation: operation,
         store: store,
         key: key,
         ttl: ttl,
         direction: direction,
         targets: rows
       })}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Store settings must be an object"]}

  defp operation(%{"operation" => op}) when op in @operations,
    do: {:ok, String.to_existing_atom(op)}

  defp operation(%{"operation" => op}),
    do: {:error, "operation #{inspect(op)} is not one of #{Enum.join(@operations, ", ")}"}

  defp operation(_settings),
    do: {:error, "a Store step needs an operation (#{Enum.join(@operations, ", ")})"}

  defp known_keys(settings, operation) do
    allowed = @common ++ Map.fetch!(@keys, Atom.to_string(operation))

    case Map.keys(settings) -- allowed do
      [] ->
        :ok

      unknown ->
        {:error,
         "unknown setting(s) for a Store #{operation}: #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  # An invalidate names a cache container, whose store the runner gives it.
  defp store(settings, :invalidate) do
    case Map.get(settings, "store") do
      nil -> {:ok, nil}
      _store -> {:error, "a Store invalidate takes no store: it names a cache (its id)"}
    end
  end

  defp store(settings, _operation), do: store(settings)

  defp store(%{"store" => name}) when name in [nil, ""],
    do: {:error, "a Store step needs a store name"}

  defp store(%{"store" => name}) do
    if Store.valid_name?(name),
      do: {:ok, name},
      else: {:error, "the store name must be 1 to 64 of A-Z a-z 0-9 _ . -, got #{inspect(name)}"}
  end

  defp store(_settings), do: {:error, "a Store step needs a store name"}

  defp template(settings, field, opts) do
    case Map.get(settings, field) do
      nil ->
        if opts[:required], do: {:error, "a Store step needs a #{field}"}, else: {:ok, nil}

      value when is_binary(value) and value != "" and byte_size(value) <= @max_template_bytes ->
        {:ok, value}

      value when is_binary(value) and value != "" ->
        {:error, "the #{field} is over #{@max_template_bytes} bytes"}

      _other ->
        {:error, "the #{field} must be text (a template)"}
    end
  end

  defp ttl(%{"ttl" => ttl}) when is_integer(ttl) and ttl >= 0 and ttl <= @max_ttl, do: {:ok, ttl}

  defp ttl(%{"ttl" => _ttl}),
    do: {:error, "ttl must be whole seconds from 0 (never expires) to #{@max_ttl}"}

  defp ttl(_settings), do: {:ok, nil}

  defp operation_opts(:get, settings, _direction) do
    with {:ok, default} <- value_source(settings, "default", nil, :request) do
      {:ok, %{default: default}}
    end
  end

  defp operation_opts(:put, settings, direction) do
    with {:ok, source} <- value_source(settings, "value", "from", direction),
         :ok <- present(source, "a Store put needs a value or from"),
         {:ok, if_absent} <- boolean(settings, "if_absent") do
      {:ok, %{source: source, if_absent: if_absent}}
    end
  end

  defp operation_opts(:update, settings, direction) do
    with {:ok, mode} <- mode(settings),
         {:ok, create} <- boolean(settings, "create_if_missing"),
         {:ok, update} <- update_opts(mode, settings, direction) do
      {:ok,
       Map.merge(update, %{
         mode: mode,
         create_if_missing: create,
         initial: Map.get(settings, "initial")
       })}
    end
  end

  defp operation_opts(:delete, _settings, _direction), do: {:ok, %{}}

  defp operation_opts(:invalidate, settings, _direction) do
    with :ok <- no_key(settings) do
      case {Map.get(settings, "cache"), Map.get(settings, "inputs", %{})} do
        {cache, _inputs} when not is_binary(cache) or cache == "" ->
          {:error, "a Store invalidate needs the id of a cache container in this pipeline"}

        {cache, %{} = inputs} ->
          if Enum.all?(inputs, fn {name, value} -> is_binary(name) and is_binary(value) end),
            do: {:ok, %{cache: cache, inputs: inputs}},
            else: {:error, "inputs must be an object of key placeholder to text (a template)"}

        _other ->
          {:error, "inputs must be an object of key placeholder to text (a template)"}
      end
    end
  end

  defp operation_opts(:list, settings, _direction) do
    with {:ok, prefix} <- template(settings, "prefix", required: false) do
      case Map.get(settings, "limit", 100) do
        limit when is_integer(limit) and limit in 1..1000 ->
          {:ok, %{prefix: prefix, limit: limit}}

        _other ->
          {:error, "limit must be a whole number from 1 to 1000"}
      end
    end
  end

  defp no_key(%{"key" => _key}),
    do: {:error, "a Store invalidate takes no key: the cache's own key template makes it"}

  defp no_key(_settings), do: :ok

  defp mode(%{"mode" => mode}) when mode in @modes, do: {:ok, String.to_existing_atom(mode)}

  defp mode(%{"mode" => mode}),
    do: {:error, "mode #{inspect(mode)} is not one of #{Enum.join(@modes, ", ")}"}

  defp mode(_settings), do: {:error, "a Store update needs a mode (#{Enum.join(@modes, ", ")})"}

  defp update_opts(:increment, settings, _direction) do
    case Map.get(settings, "by", 1) do
      by when is_number(by) -> {:ok, %{by: by}}
      _other -> {:error, "by must be a number"}
    end
  end

  defp update_opts(mode, settings, direction) do
    with {:ok, source} <- value_source(settings, "value", "from", direction),
         :ok <- present(source, "a Store #{mode} needs a value or from") do
      {:ok, %{source: source}}
    end
  end

  # `{:template, text}`, `{:json, value}`, `{:from, location}` or nil.
  defp value_source(settings, value_key, from_key, direction) do
    value = Map.get(settings, value_key)
    from = if from_key, do: Map.get(settings, from_key)

    cond do
      value != nil and from != nil ->
        {:error, "a Store step takes #{value_key} or #{from_key}, not both"}

      from != nil ->
        from_source(from, from_key, direction)

      true ->
        literal(value, value_key)
    end
  end

  defp literal(nil, _key), do: {:ok, nil}

  defp literal(value, key) when is_binary(value) and byte_size(value) > @max_template_bytes,
    do: {:error, "the #{key} is over #{@max_template_bytes} bytes"}

  defp literal(value, _key) when is_binary(value), do: {:ok, {:template, value}}

  defp literal(value, key) do
    case Store.plain(value) do
      :ok -> {:ok, {:json, value}}
      {:error, _reason} -> {:error, "the #{key} must be text or JSON"}
    end
  end

  defp from_source(from, from_key, direction) do
    with {:ok, location} <- Location.parse(from),
         :ok <- Location.allowed(location, direction, :read) do
      {:ok, {:from, location}}
    else
      {:error, message} -> {:error, "#{from_key}: #{message}"}
    end
  end

  defp present(nil, message), do: {:error, message}
  defp present(_source, _message), do: :ok

  defp boolean(settings, key) do
    case Map.get(settings, key, false) do
      value when is_boolean(value) -> {:ok, value}
      _other -> {:error, "#{key} must be true or false"}
    end
  end

  defp rows(settings, direction) do
    case Targets.parse(settings, outputs(), direction) do
      {:ok, rows} -> {:ok, rows}
      {:error, message} -> {:error, "Store: " <> message}
    end
  end

  # -- running ----------------------------------------------------------------

  @impl true
  def requirements(_opts), do: [:request, :response]

  @impl true
  def exchange?(_opts), do: true

  @impl true
  def stoppable?(_opts), do: false

  @impl true
  def request(request, opts, context), do: run(request, opts, context)

  @impl true
  def response(response, opts, context), do: run(response, opts, context)

  defp run(message, opts, context) do
    view = Map.get(context, :view) || Location.empty_view()

    with {:ok, tenant} <- tenant(context),
         {:ok, key} <- resolve_key(opts.key, view),
         :ok <- writable(opts.operation, key, opts),
         {:ok, values, summary} <- operate(opts.operation, tenant, key, opts, view, context) do
      summary = Map.merge(%{operation: opts.operation, store: opts.store}, summary)

      case Targets.writes(Map.get(opts, :targets, []), values) do
        [] -> {:cont, message, %{summary: summary, values: values}}
        writes -> {:cont, message, %{summary: summary, values: values, writes: writes}}
      end
    end
  end

  # A pipeline test run's steps use its private store (spec 067,
  # `Store.Scope`): the scoped tenant the runner puts in the context.
  defp tenant(context) do
    case Map.get(context, :store_tenant) || Map.get(context, :tenant_id) do
      tenant when is_binary(tenant) ->
        {:ok, tenant}

      _none ->
        {:error, "store_invalid_value", "the request belongs to no tenant, so it has no stores"}
    end
  end

  # A store outlives the exchange, so a secret reference (a stamp tied to
  # this exchange's token) is refused in its key and values.
  defp resolve(template, view), do: {:ok, Template.resolve(template, view, allow_secret?: false)}

  # A cache container keeps its entries in a named store under `$cache/`
  # (`CacheKey.entry_key/3`): a Store step reads or deletes them, never
  # writes one.
  defp writable(operation, key, opts) when operation in [:put, :update] do
    if CacheKey.reserved?(key),
      do:
        {:error, "store_invalid_value",
         "the key #{inspect(key)} is in the space cache containers keep their entries in " <>
           "store #{opts.store}: keys that start with $cache/ are not written by a Store step"},
      else: :ok
  end

  defp writable(_operation, _key, _opts), do: :ok

  # A list takes no key.
  defp resolve_key(nil, _view), do: {:ok, nil}
  defp resolve_key(template, view), do: resolve(template, view)

  defp operate(:get, tenant, key, opts, view, _context) do
    case Store.get(tenant, {:named, opts.store}, key) do
      {:ok, value, %{age_s: age}} ->
        {:ok, %{"value" => value, "found" => true, "age" => age},
         secret(%{found: true}, tenant, opts)}

      :miss when opts.default != nil ->
        with {:ok, default} <- source_value(opts.default, view) do
          {:ok, %{"value" => default, "found" => false}, %{found: false, defaulted: true}}
        end

      :miss ->
        {:error, "store_key_not_found", "no key #{inspect(key)} in store #{opts.store}"}

      {:error, reason} ->
        store_error(reason, opts, key)
    end
  end

  defp operate(:put, tenant, key, opts, view, context) do
    with {:ok, value} <- source_value(opts.source, view) do
      if dry_run?(context) do
        dry_put(tenant, key, opts)
      else
        case Store.put(tenant, {:named, opts.store}, key, value,
               ttl: opts.ttl,
               if_absent: opts.if_absent
             ) do
          :ok -> {:ok, %{"written" => true}, %{written: true}}
          {:error, reason} -> store_error(reason, opts, key)
        end
      end
    end
  end

  defp operate(:update, tenant, key, opts, view, context) do
    with {:ok, mode} <- mode_value(opts, view) do
      args = [ttl: opts.ttl, create_if_missing: opts.create_if_missing, initial: opts.initial]

      result =
        if dry_run?(context),
          do: Store.preview_update(tenant, {:named, opts.store}, key, mode, args),
          else: Store.update(tenant, {:named, opts.store}, key, mode, args)

      case result do
        {:ok, value, %{created: created}} ->
          {:ok, %{"value" => value, "created" => created}, skipped(%{created: created}, context)}

        {:error, reason} ->
          store_error(reason, opts, key)
      end
    end
  end

  defp operate(:list, tenant, _key, opts, view, _context) do
    prefix =
      case opts.prefix do
        nil -> ""
        template -> Template.resolve(template, view, allow_secret?: false)
      end

    case Store.entries(tenant, {:named, opts.store}, prefix: prefix, limit: opts.limit) do
      {:ok, entries, %{truncated: truncated}} ->
        listed = Enum.map(entries, &%{"key" => &1.key, "value" => &1.value, "age" => &1.age_s})

        {:ok, %{"value" => listed, "count" => length(listed), "truncated" => truncated},
         secret(%{count: length(listed), truncated: truncated}, tenant, opts)}

      {:error, reason} ->
        store_error(reason, opts, prefix)
    end
  end

  # The key the container would use, made on this exchange with the inputs
  # in place of what the exchange has (`Store.CacheKey`). A response cache
  # keeps one entry per Accept-Encoding, its key followed by a line break
  # and the codings (`Runner.response_key/5`): the key is made as the
  # lookup makes it, with no codings, and every entry it starts is removed.
  defp operate(:invalidate, tenant, _key, opts, view, context) do
    case Map.get(opts, :cache_target) do
      %{ref: ref, key: template} = target when not is_nil(ref) ->
        inputs =
          Map.new(opts.inputs, fn {name, value} ->
            {name, Template.resolve(value, view, allow_secret?: false)}
          end)

        response? = Map.get(target, :response?) == true

        {template, inputs} =
          if response?,
            do: {template <> "\n${accept_encoding}", Map.put(inputs, "accept_encoding", "")},
            else: {template, inputs}

        case CacheKey.resolve(template, key_data(view), inputs) do
          :unresolved ->
            {:ok, %{"deleted" => false}, %{deleted: false, reason: "key_unresolved"}}

          {:ok, key} when response? ->
            invalidate_variants(tenant, ref, key, opts, context)

          {:ok, key} ->
            invalidate(tenant, ref, key, opts, context)
        end

      _none ->
        {:error, "store_invalid_value",
         "cache #{inspect(opts.cache)} is not a cache container of this pipeline"}
    end
  end

  defp operate(:delete, tenant, key, opts, _view, context) do
    if dry_run?(context) do
      deleted = match?({:ok, _value, _meta}, Store.get(tenant, {:named, opts.store}, key))
      {:ok, %{"deleted" => deleted}, skipped(%{deleted: deleted}, context)}
    else
      case Store.delete(tenant, {:named, opts.store}, key) do
        {:ok, deleted} -> {:ok, %{"deleted" => deleted}, %{deleted: deleted}}
        {:error, reason} -> store_error(reason, opts, key)
      end
    end
  end

  defp invalidate(tenant, ref, key, opts, context) do
    shown = if match?({:named, _}, ref) and Limits.secret?(tenant, ref), do: "[secret]", else: key
    entry_key = CacheKey.entry_key(ref, opts.cache, key)

    if dry_run?(context) do
      deleted = match?({:ok, _entry}, Store.lookup(tenant, ref, entry_key))

      {:ok, %{"deleted" => deleted, "key" => shown},
       skipped(%{deleted: deleted, key: shown}, context)}
    else
      case Store.delete(tenant, ref, entry_key) do
        {:ok, deleted} ->
          {:ok, %{"deleted" => deleted, "key" => shown}, %{deleted: deleted, key: shown}}

        {:error, reason} ->
          store_error(reason, %{opts | store: opts.cache}, key)
      end
    end
  end

  # `prefix` is the response key with its line break: the `key` output
  # shows it without.
  defp invalidate_variants(tenant, ref, prefix, opts, context) do
    key = String.trim_trailing(prefix, "\n")
    shown = if match?({:named, _}, ref) and Limits.secret?(tenant, ref), do: "[secret]", else: key
    prefix = CacheKey.entry_key(ref, opts.cache, prefix)

    result =
      if dry_run?(context) do
        case Store.entries(tenant, ref, prefix: prefix, limit: 1) do
          {:ok, found, _meta} -> {:ok, found != []}
          {:error, _reason} = error -> error
        end
      else
        with {:ok, count} <- Store.delete_prefix(tenant, ref, prefix), do: {:ok, count > 0}
      end

    case result do
      {:ok, deleted} ->
        {:ok, %{"deleted" => deleted, "key" => shown},
         skipped(%{deleted: deleted, key: shown}, context)}

      {:error, reason} ->
        store_error(reason, %{opts | store: opts.cache}, key)
    end
  end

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

  # A value read from a store marked secret is recorded as a placeholder:
  # the variables the step writes carry the secret mark, and its `value`
  # output is redacted (`Pipelines.StepVars`).
  defp secret(summary, tenant, opts) do
    if Limits.secret?(tenant, {:named, opts.store}) do
      vars =
        for %{to: %{in: :vars, name: name}} <- Map.get(opts, :targets, []),
            into: %{},
            do: {name, StepVars.secret_mark()}

      Map.merge(summary, %{secret_outputs: true, header_vars: vars})
    else
      summary
    end
  end

  # A dry run's put: what the write would have said, the if_absent check
  # included.
  defp dry_put(tenant, key, opts) do
    if opts.if_absent and
         match?({:ok, _value, _meta}, Store.get(tenant, {:named, opts.store}, key)) do
      store_error(:store_key_exists, opts, key)
    else
      {:ok, %{"written" => true}, %{written: true, skipped: "dry_run"}}
    end
  end

  defp skipped(summary, context),
    do: if(dry_run?(context), do: Map.put(summary, :skipped, "dry_run"), else: summary)

  # A dry run skips its writes, unless it has a private store to write to
  # (a pipeline test run, spec 067).
  defp dry_run?(context),
    do: Map.get(context, :dry_run?) == true and is_nil(Map.get(context, :store_tenant))

  defp mode_value(%{mode: :increment, by: by}, _view), do: {:ok, {:increment, by}}

  defp mode_value(%{mode: mode, source: source}, view) do
    with {:ok, value} <- source_value(source, view) do
      case {mode, value} do
        {:merge, %Jason.OrderedObject{values: values}} -> {:ok, {:merge, Map.new(values)}}
        {:merge, %{} = map} when not is_struct(map) -> {:ok, {:merge, map}}
        {:merge, _other} -> {:error, "store_type_mismatch", "a merge needs an object to merge"}
        {:replace, value} -> {:ok, {:replace, value}}
      end
    end
  end

  defp source_value(nil, _view), do: {:ok, nil}
  defp source_value({:json, value}, _view), do: {:ok, value}

  defp source_value({:template, template}, view),
    do: {:ok, Template.resolve(template, view, allow_secret?: false)}

  defp source_value({:from, location}, view) do
    case Location.read(location, view) do
      {:ok, value} ->
        {:ok, value}

      :missing ->
        {:ok, nil}

      {:error, reason} ->
        {:error, "unavailable",
         "the Store step could not read the #{Location.describe(location)}: #{reason}"}
    end
  end

  defp store_error(reason, opts, key) do
    {:error, Atom.to_string(reason), describe_error(reason, opts.store, key)}
  end

  defp describe_error(:store_key_not_found, store, key),
    do: "no key #{inspect(key)} in store #{store}"

  defp describe_error(:store_key_exists, store, key),
    do: "the key #{inspect(key)} is already in store #{store}"

  defp describe_error(:store_value_too_large, store, _key),
    do: "the value is over the limits of store #{store}"

  defp describe_error(:store_full, store, _key),
    do: "store #{store} is full and refuses new keys"

  defp describe_error(:store_invalid_value, store, _key),
    do: "store #{store} cannot hold this key or value (plain data and a non-empty key only)"

  defp describe_error(:store_type_mismatch, store, key),
    do: "the value of #{inspect(key)} in store #{store} is not of the type the update needs"

  defp describe_error(:store_unavailable, store, _key),
    do: "store #{store} did not answer on this instance"

  # -- metadata -----------------------------------------------------------------

  @impl true
  def templates(settings) when is_map(settings) do
    inputs =
      case Map.get(settings, "inputs") do
        %{} = inputs -> for {_name, value} <- inputs, is_binary(value), do: {value, :plain}
        _none -> []
      end

    for(
      field <- ["key", "value", "default", "prefix"],
      value = Map.get(settings, field),
      is_binary(value),
      do: {value, :plain}
    ) ++ inputs
  end

  def templates(_settings), do: []

  @impl true
  def exchange_templates(settings) when is_map(settings) do
    inputs =
      case Map.get(settings, "inputs") do
        %{} = inputs ->
          for {name, value} <- inputs, is_binary(value), do: {"input #{name}", value}

        _none ->
          []
      end

    for(
      field <- ["key", "value", "default", "prefix"],
      value = Map.get(settings, field),
      is_binary(value),
      do: {field, value}
    ) ++ inputs
  end

  def exchange_templates(_settings), do: []

  @impl true
  def settings_schema do
    [
      %{
        key: "operation",
        type: :enum,
        required: true,
        values: @operations,
        description:
          "What the step does: get, put, update or delete one key, list a store's entries, or invalidate a cache container's entry."
      },
      %{
        key: "store",
        type: :string,
        required: false,
        description:
          "The store's name, 1 to 64 of A-Z a-z 0-9 _ . -. Stores are the tenant's, shared by its pipelines and scripts; a local store is kept in memory on this proxy instance. The first write creates one. Every operation but invalidate needs one."
      },
      %{
        key: "cache",
        type: :string,
        required: false,
        description:
          "invalidate: the id of a cache container in this pipeline; the step removes the entry that container would use (for a response cache, around the Upstream step, the entry of every Accept-Encoding)."
      },
      %{
        key: "inputs",
        type: :map,
        required: false,
        description:
          "invalidate: what the container's key reads, as an object of placeholder (method, path, query, header.<name>, var.<name> …) to a template, in place of what this exchange has, e.g. {\"method\": \"GET\", \"path\": \"/customers/${var.id}\"}."
      },
      %{
        key: "key",
        type: :string,
        required: false,
        description:
          "The key, a template (`${path}`, `${var.<name>}`, …); every operation but list needs one. Keys over 1024 bytes are stored under their SHA-256."
      },
      %{
        key: "value",
        type: :string,
        required: false,
        description:
          "put, update replace and merge: the value, a template, or JSON written as it is (merge needs an object). Instead of `from`."
      },
      Location.schema_field(
        "from",
        "put, update replace and merge: the place whose value is written, instead of `value`.",
        false
      ),
      %{
        key: "default",
        type: :string,
        required: false,
        description:
          "get: the value when the key is missing (a template or JSON; not written back). Without it a missing key fails with store_key_not_found."
      },
      %{
        key: "ttl",
        type: :integer,
        required: false,
        range: {0, @max_ttl},
        description:
          "put and update: the entry's lifetime in seconds, 0 for never. Without it a put takes the store's default, an update keeps the current expiry."
      },
      %{
        key: "if_absent",
        type: :boolean,
        required: false,
        description:
          "put: write only when the key is missing; otherwise fail with store_key_exists."
      },
      %{
        key: "mode",
        type: :enum,
        required: false,
        values: @modes,
        description:
          "update: replace (an existing key only), increment (a number, by `by`) or merge (an object's fields into a stored object). Atomic per key."
      },
      %{
        key: "by",
        type: :string,
        required: false,
        description:
          "update increment: the number to add (default 1; may be negative or a decimal)."
      },
      %{
        key: "create_if_missing",
        type: :boolean,
        required: false,
        description:
          "update increment and merge: create a missing key from `initial` (0 or an empty object) instead of failing."
      },
      %{
        key: "initial",
        type: :string,
        required: false,
        description: "update with create_if_missing: the starting value."
      },
      %{
        key: "prefix",
        type: :string,
        required: false,
        description:
          "list: only keys that start with this text, a template. Without it every key."
      },
      %{
        key: "limit",
        type: :integer,
        required: false,
        range: {1, 1000},
        description:
          "list: the most entries returned (default 100), roughly oldest written first; `truncated` says whether more matched."
      },
      Targets.schema_field(outputs(), "`value` is the default output.")
    ]
  end

  @impl true
  def editor, do: {:builtin, :store}

  @impl true
  def describe(%{"operation" => "invalidate", "cache" => cache}) when is_binary(cache),
    do: "Invalidate cache #{cache}"

  def describe(%{"operation" => "list", "store" => store}) when is_binary(store),
    do: "List entries of store #{store}"

  def describe(%{"operation" => op, "store" => store, "key" => key})
      when is_binary(store) and is_binary(key),
      do: "#{String.capitalize(to_string(op))} #{key} in store #{store}"

  def describe(_settings), do: "Reads or writes a store"

  # By operation: a get with no default misses, a put with if_absent finds
  # the key, an update may meet a value of the wrong type (or no key, unless
  # it creates one); any operation may meet a bad name, key or value, a
  # value over the limits, or a store that does not answer.
  @impl true
  def raises(settings) when is_map(settings) do
    own =
      case Map.get(settings, "operation") do
        "get" -> if Map.has_key?(settings, "default"), do: [], else: ["store_key_not_found"]
        "put" -> put_raises(settings)
        "update" -> update_raises(settings)
        _other -> []
      end

    own ++ ["store_invalid_value", "store_value_too_large", "store_unavailable", "unavailable"]
  end

  def raises(_settings), do: []

  defp put_raises(settings) do
    exists = if Map.get(settings, "if_absent") == true, do: ["store_key_exists"], else: []
    exists ++ ["store_full"]
  end

  defp update_raises(settings) do
    missing =
      if Map.get(settings, "create_if_missing") == true, do: [], else: ["store_key_not_found"]

    missing ++ ["store_type_mismatch", "store_full"]
  end
end
