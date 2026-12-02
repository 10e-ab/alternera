defmodule AlterneraProxy.Plugin.Test.Host do
  @moduledoc """
  A `AlterneraProxy.Plugin.Host` for a plugin's own project, where there is no
  proxy to ask. It is the SDK's default, so a plugin's tests need no setup; the
  proxy names its own host in its config, which replaces it.

  Tenant variables are a plain map of name to value in the template data's
  `:tenant_vars`. A plain reference resolves to its value and raises
  `AlterneraProxy.Plugin.UnresolvedVariableError` when the map does not hold it.
  A secret reference stays as it was written, which is what a step sees in the
  proxy too, and raises under `allow_secret?: false`. No method is allowed, the
  limits are the proxy's defaults, an error's map is its own fields, and the
  stores and caches live in the calling process: a test starts empty and sees
  its own writes.

  The values a step reads by reference (`Plugin.Secret.values/4`) are the
  ones `AlterneraProxy.Plugin.Test.stub_tenant_vars/1` set in the calling
  process.

  Nothing leaves the process. An outbound call (`Plugin.Provisional.Outbound`)
  goes to the function `AlterneraProxy.Plugin.Test.stub_outbound/1` set in the
  calling process, and fails `unavailable` without one. A recorded exchange's
  body is its `:request_body` or `:response_body`. Fingerprints are keyed with
  a fixed test key, and a saved body copy keeps 64 KiB, as the proxy's does.
  A step's flow checks (`Plugin.Provisional.Checks`) see each condition's
  shape only, no cache setting is wrong and no cache key reads the body. A
  rate (`Plugin.Provisional.Rate`) is counted in the calling process too.
  A store is secret when `AlterneraProxy.Plugin.Test.secret_store/2` named
  it, and a cache target to invalidate is `%{store: name, key: key}`.
  Credentials (`Plugin.Provisional.Credentials`) come from the function
  `AlterneraProxy.Plugin.Test.stub_authorization/1` set, and none apply
  without one. The signed-in caller (`Plugin.Provisional.Identity`) is the
  one `AlterneraProxy.Plugin.Test.sign_in/1` set, anonymous without one, and
  a signed assertion is `test-assertion.` and its claims as `key=value` pairs.
  A response cache (`Plugin.Provisional.ResponseCache`) keys an entry by
  the request's method and URL, whatever its key says, looks up GET and HEAD
  only, and keeps what `AlterneraProxy.Plugin.Test.ResponseCacheFill`
  observed in the calling process; a dry run reads and never fills, and a
  response is kept when its status is one the cache keeps. Stored files
  (`Plugin.Provisional.Files`) live in the calling process, or in the
  process it was started from (`$callers`), so a task a test starts sees
  them; the uploader is the user id given. A resource's records
  (`resource_get/3`) are the ones `AlterneraProxy.Plugin.Test.stub_resources/1`
  set in the calling process; a name it did not set is an unknown resource.
  """

  @behaviour AlterneraProxy.Plugin.Host

  alias AlterneraProxy.Plugin.UnresolvedVariableError

  @ref ~r/\{\{(secret\.)?([A-Z0-9_]+)\}\}/

  @impl true
  def tenant_var_references?(text), do: Regex.match?(@ref, text)

  @impl true
  def resolve_tenant_vars!(text, scope, opts, literal) do
    @ref
    |> Regex.split(text, include_captures: true)
    |> Enum.map_join(fn part ->
      case Regex.run(@ref, part) do
        [^part, "", name] -> value!(:plain, name, scope, opts)
        [^part, _secret, name] -> value!(:secret, name, scope, opts)
        _text -> literal.(part)
      end
    end)
  end

  @impl true
  def allowed_methods(_request), do: ""

  @impl true
  def in_memory_hold_max_bytes, do: 16_777_216

  @impl true
  def inline_threshold_bytes, do: 65_536

  # No budget: every claim finds room.
  @impl true
  def claim_held_bytes(_input_bytes, _factor), do: {:ok, nil}

  @impl true
  def release_held_bytes(_claim), do: :ok

  # No disk: a step's spool keeps its bytes in memory and gives them back
  # inline; outside a body phase that spools there is none.
  @impl true
  def open_body_spool(nil, _name), do: {:error, "no body spool outside a body phase that spools"}
  def open_body_spool(_spool, _name), do: {:ok, {:test_spool, []}}

  @impl true
  def write_body_spool({:test_spool, acc}, bytes), do: {:ok, {:test_spool, [acc, bytes]}}

  @impl true
  def close_body_spool({:test_spool, acc}), do: {:ok, {:inline, IO.iodata_to_binary(acc)}}

  @impl true
  def discard_body_spool(_spool), do: :ok

  @impl true
  def remove_body_spool(_spool, _name), do: :ok

  @impl true
  def claim_refusal(:size, phase) when phase in [:request, :request_body],
    do: %{type: "body_too_large", status: 413}

  def claim_refusal(:size, _phase), do: %{type: "body_too_large", status: 502}

  def claim_refusal(:busy, phase) when phase in [:request, :request_body],
    do: %{type: "memory_limit", status: 503, retry_after_ms: 2_000}

  def claim_refusal(:busy, _phase), do: %{type: "memory_limit", status: 502}

  @impl true
  def allowed_method_list(_request), do: []

  @impl true
  def tenant_var_value(:plain, name, scope, _opts) do
    case scope do
      %{^name => value} -> {:ok, value}
      _none -> {:error, "variable {{#{name}}} is not defined"}
    end
  end

  def tenant_var_value(:secret, name, _scope, opts) do
    if Keyword.get(opts, :allow_secret?, true),
      do: {:ok, "{{secret.#{name}}}"},
      else: {:error, "a secret reference ({{secret.#{name}}}) cannot be used here"}
  end

  @impl true
  def read_timeout_ms(_tenant_id), do: 60_000

  @impl true
  def script_cache_max_entries(_tenant_id), do: 256

  @impl true
  def error_map(%_{} = error), do: error |> Map.from_struct() |> error_map()
  def error_map(%{} = error), do: Map.new(error, fn {key, value} -> {to_string(key), value} end)

  @impl true
  def store_get(tenant, name, key) do
    case stored(tenant, name) do
      %{^key => value} -> {:ok, %{value: value, bytes: :erlang.external_size(value), age_s: 0}}
      _none -> :miss
    end
  end

  @impl true
  def store_put(tenant, name, key, value, opts) do
    held = stored(tenant, name)

    cond do
      opts[:if_absent] && is_map_key(held, key) -> {:error, :store_key_exists}
      opts[:dry_run?] -> :ok
      true -> store(tenant, name, Map.put(held, key, value))
    end
  end

  @impl true
  def store_update(tenant, name, key, mode, opts) do
    held = stored(tenant, name)

    case {held, opts[:create_if_missing]} do
      {%{^key => value}, _create} ->
        updated(tenant, name, key, apply_mode(mode, value), opts, false)

      {_none, true} ->
        updated(tenant, name, key, apply_mode(mode, opts[:initial]), opts, true)

      _none ->
        {:error, :store_key_not_found}
    end
  end

  @impl true
  def store_delete(tenant, name, key, opts) do
    held = stored(tenant, name)
    unless opts[:dry_run?], do: store(tenant, name, Map.delete(held, key))
    {:ok, is_map_key(held, key)}
  end

  @impl true
  def store_entries(tenant, name, opts) do
    prefix = Keyword.get(opts, :prefix, "")
    limit = Keyword.get(opts, :limit, 100)

    matching =
      tenant
      |> stored(name)
      |> Enum.filter(fn {key, _value} -> String.starts_with?(key, prefix) end)
      |> Enum.sort()

    entries =
      matching
      |> Enum.take(limit)
      |> Enum.map(fn {key, value} -> %{key: key, value: value, age_s: 0} end)

    {:ok, entries, %{truncated: length(matching) > limit}}
  end

  @name ~r/\A[A-Za-z0-9_.-]{1,64}\z/

  @impl true
  def store_valid_name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @impl true
  def store_plain?(value)
      when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
      do: true

  def store_plain?(list) when is_list(list), do: Enum.all?(list, &store_plain?/1)

  def store_plain?(%Jason.OrderedObject{values: values}),
    do: Enum.all?(values, fn {key, value} -> is_binary(key) and store_plain?(value) end)

  def store_plain?(%{} = map) when not is_struct(map),
    do: Enum.all?(map, fn {key, value} -> is_binary(key) and store_plain?(value) end)

  def store_plain?(_value), do: false

  # A store `Plugin.Test.secret_store/2` named.
  @impl true
  def store_secret?(tenant, name),
    do: MapSet.member?(Process.get({__MODULE__, :secret_stores}, MapSet.new()), {tenant, name})

  @doc false
  def put_secret_store(tenant, name) do
    stores = Process.get({__MODULE__, :secret_stores}, MapSet.new())
    Process.put({__MODULE__, :secret_stores}, MapSet.put(stores, {tenant, name}))
  end

  # A cache target here is `%{store: name, key: key}`: the entry is that
  # key of that store, or `inputs["key"]` when given; nothing is resolved
  # on the exchange. A secret store's key shows as "[secret]", and any
  # other target is `:store_no_cache`, as the proxy answers.
  @impl true
  def store_invalidate(context, %{store: name, key: key}, inputs, opts) do
    tenant = Map.get(context, :store_tenant) || Map.get(context, :tenant_id)
    key = Map.get(inputs, "key", key)

    {:ok, deleted} = store_delete(tenant, name, key, opts)
    shown = if store_secret?(tenant, name), do: "[secret]", else: key
    {:ok, %{deleted: deleted, key: shown}}
  end

  def store_invalidate(_context, _target, _inputs, _opts), do: {:error, :store_no_cache}

  @impl true
  def cache_get(name, key) do
    case cached(name) do
      %{^key => value} -> {:ok, value}
      _none -> :miss
    end
  end

  @impl true
  def cache_put(name, key, value, max_entries) do
    held = cached(name)
    held = if map_size(held) >= max_entries, do: %{}, else: held
    Process.put({__MODULE__, :cache, name}, Map.put(held, key, value))
    :ok
  end

  @impl true
  def outbound_call(request, context, opts) do
    case Process.get({__MODULE__, :outbound}) do
      stub when is_function(stub, 3) ->
        stub.(request, context, opts)

      nil ->
        {:error, "unavailable",
         "no outbound call is stubbed in this test (Plugin.Test.stub_outbound/1)"}
    end
  end

  @impl true
  def recorded_body(exchange, side) do
    field = Map.fetch!(%{request: :request_body, response: :response_body}, side)

    case Map.get(exchange, field) do
      body when is_binary(body) -> {:ok, body}
      nil -> {:error, :none}
    end
  end

  @impl true
  def fingerprint_key, do: "alternera-plugin-test-fingerprint-key"

  @impl true
  def saved_body_max_bytes, do: 65_536

  @impl true
  def max_header_size_bytes, do: 8192

  @impl true
  def condition_errors(conditions, _side) do
    conditions
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {%{"type" => type}, _index} when is_binary(type) -> []
      {%{}, index} -> ["condition #{index}: a condition needs a type"]
      {_other, index} -> ["condition #{index}: a condition must be an object"]
    end)
  end

  @impl true
  def cache_settings_errors(_settings), do: []

  @impl true
  def cache_key_reads_body?(_key), do: false

  # The test host looks entries up by method and URL
  # (`response_cache_look_up/3`), not by the key: the key stays as it is.
  @impl true
  def response_cache_key_template(key), do: key

  @doc false
  def put_tenant_vars(vars) when is_map(vars), do: Process.put({__MODULE__, :tenant_vars}, vars)

  # A tenant's values by reference (`Plugin.Secret.values/4`): what
  # `Plugin.Test.stub_tenant_vars/1` set in the calling process, `NAME`
  # and `secret.NAME` keys, whatever the tenant.
  @impl true
  def tenant_var_values(_tenant_id, %{plain: plain, secret: secret}) do
    vars = Process.get({__MODULE__, :tenant_vars}, %{})
    keys = plain ++ Enum.map(secret, &("secret." <> &1))

    Enum.reduce(keys, {%{}, []}, fn key, {values, errors} ->
      case vars do
        %{^key => value} -> {Map.put(values, key, value), errors}
        _none -> {values, errors ++ ["variable {{#{key}}} is not defined"]}
      end
    end)
  end

  # `tenant_var_values/2` as a plugin host reads them: every reference
  # resolved, or why not. The stub is never unreadable.
  @impl true
  def read_tenant_vars(tenant_id, refs) do
    case tenant_var_values(tenant_id, refs) do
      {values, []} -> {:ok, values}
      {_values, reasons} -> {:error, reasons}
    end
  end

  # The names of what `Plugin.Test.stub_tenant_vars/1` set in the calling
  # process (`Plugin.Secret.names/1`), whatever the tenant.
  @impl true
  def tenant_var_names(_tenant_id) do
    keys = Process.get({__MODULE__, :tenant_vars}, %{}) |> Map.keys()

    %{
      plain: keys |> Enum.reject(&String.starts_with?(&1, "secret.")) |> Enum.sort(),
      secret:
        keys
        |> Enum.flat_map(fn
          "secret." <> name -> [name]
          _plain -> []
        end)
        |> Enum.sort()
    }
  end

  @doc false
  def put_outbound_stub(stub) when is_function(stub, 3),
    do: Process.put({__MODULE__, :outbound}, stub)

  @impl true
  def authorization(context, target_url, request_url) do
    case Process.get({__MODULE__, :authorization}) do
      stub when is_function(stub, 3) ->
        stub.(context, target_url, request_url)

      nil ->
        {:error, "no credentials are stubbed in this test (Plugin.Test.stub_authorization/1)"}
    end
  end

  # A step's own call (`Credentials.for_call/3`) asks the same stub, with no
  # request URL; a token request is no answer for a call.
  @impl true
  def call_authorization(context, url, _opts) do
    case authorization(context, url, nil) do
      {:ok, %{value: value, profile: profile} = answer} ->
        {:ok, %{value: value, profile: profile, outbound_us: Map.get(answer, :outbound_us, 0)}}

      {:token_request, profile} ->
        {:error, "the exchange is auth profile #{inspect(profile)}'s own token request"}

      error ->
        error
    end
  end

  # The context's `:test_secrets` stand in for the tenant's secrets.
  @impl true
  def reveal_secret(name, context) do
    case Map.get(context, :test_secrets, %{}) do
      %{^name => value} -> {:ok, value}
      _none -> {:error, "variable {{secret.#{name}}} is not defined"}
    end
  end

  # A stamped reference is `{{secret.NAME.TOKEN}}` here as in the proxy.
  @impl true
  def unstamp(text),
    do: Regex.replace(~r/\{\{secret\.([A-Z0-9_]+)\.[A-Za-z0-9_-]{22}\}\}/, text, "{{secret.\\1}}")

  @impl true
  def body_inspect_max_bytes(_tenant_id), do: nil

  # The stand-in has no tenants: a slug names the tenant whose id it is.
  @impl true
  def tenant_id_for_slug(slug), do: {:ok, slug}

  @doc false
  def put_authorization_stub(stub) when is_function(stub, 3),
    do: Process.put({__MODULE__, :authorization}, stub)

  # The caller `Plugin.Test.sign_in/1` set, its subject in `"sub"`.
  @impl true
  def caller_claims(_context, audience, lifetime_seconds) do
    case Process.get({__MODULE__, :caller}) do
      nil ->
        :anonymous

      subject ->
        {:ok, %{"sub" => subject, "aud" => audience, "lifetime" => lifetime_seconds}}
    end
  end

  @impl true
  def sign_caller(_context, claims) do
    text = claims |> Enum.sort() |> Enum.map_join(";", fn {key, value} -> "#{key}=#{value}" end)
    {:ok, "test-assertion." <> text}
  end

  @doc false
  def put_caller(subject) when is_binary(subject) or is_nil(subject),
    do: Process.put({__MODULE__, :caller}, subject)

  # The records `Plugin.Test.stub_resources/1` set in the calling process,
  # by resource name and key (the key as text, as the proxy compares it).
  @impl true
  def resource_get(_tenant_id, name, key) do
    case Process.get({__MODULE__, :resources}, %{}) do
      %{^name => records} ->
        case Map.fetch(records, to_string(key)) do
          {:ok, record} -> {:ok, record}
          :error -> :not_found
        end

      _none ->
        {:error, :unknown_resource}
    end
  end

  # The actions `Plugin.Test.stub_resource_actions/1` set in the calling
  # process: a function of the input per resource name and action. A stub
  # writes nothing, so it runs on a dry run too.
  @impl true
  def resource_run(_tenant_id, name, action, input, _opts) do
    case Process.get({__MODULE__, :resource_actions}, %{}) do
      %{^name => %{^action => fun}} -> fun.(input)
      %{^name => actions} -> {:error, {:unknown_action, Map.keys(actions)}}
      _none -> {:error, :unknown_resource}
    end
  end

  @doc false
  def put_resource_actions(actions) when is_map(actions),
    do: Process.put({__MODULE__, :resource_actions}, actions)

  @doc false
  def put_resources(resources) when is_map(resources) do
    resources =
      Map.new(resources, fn {name, records} ->
        {name, Map.new(records, fn {key, record} -> {to_string(key), record} end)}
      end)

    Process.put({__MODULE__, :resources}, resources)
  end

  defp cached(name), do: Process.get({__MODULE__, :cache, name}, %{})

  # The proxy's counter, in the calling process: a key's theoretical arrival
  # time, in monotonic microseconds (generic cell rate).
  @impl true
  def rate_check(tenant, bucket, key, %{requests: n, per_seconds: s, burst: burst}) do
    now = System.monotonic_time(:microsecond)
    interval = div(s * 1_000_000, n)
    tolerance = interval * (burst - 1)
    slot = {__MODULE__, :rate, tenant, bucket, key}
    tat = max(Process.get(slot, now), now)

    if tat - tolerance <= now do
      Process.put(slot, tat + interval)
      :ok
    else
      {:refuse, max(div(tat - tolerance - now + 999, 1000), 1)}
    end
  end

  # The proxy's request rules as far as they need no condition language:
  # GET or HEAD, no `Authorization` unless `cache_authorized`, a HEAD that
  # misses never fills, a preview (its played step included) only looks.
  # `skip_lookup_when` and `store_when` are not evaluated here, and the key
  # is the method and URL, not the cache's own grammar.
  @impl true
  def response_cache_look_up(cache, view, context) do
    request = Map.get(view, :request) || %{}
    method = request |> Map.get(:method, "GET") |> to_string() |> String.upcase()
    key = "#{method} #{Map.get(request, :url)}"

    cond do
      method not in ["GET", "HEAD"] ->
        {:bypass, "method", %{status: "bypass", reason: "method"}}

      authorized?(request) and not cache.response.cache_authorized ->
        {:bypass, "authorization", %{status: "bypass", reason: "authorization"}}

      true ->
        look_up_key(cache, method, key, context)
    end
  end

  # A request the cache may answer: a hit, a miss that fills, or one that
  # does not (`response_cache_look_up/3`).
  defp look_up_key(cache, method, key, context) do
    cond do
      entry = Process.get({__MODULE__, :response_cache, key}) ->
        answer = Map.merge(%{trailers: [], content_type: nil}, entry)
        {:hit, answer, %{status: "hit", key: key, age_s: 0}}

      Map.get(context, :dry_run?) == true or Map.get(context, :play?) == true ->
        {:miss, "dry_run", %{status: "miss", key: key, skipped_write: "dry_run"}}

      method == "HEAD" ->
        {:miss, "head", %{status: "miss", key: key, skipped_write: "head"}}

      cache.on_miss == "fail" ->
        {:miss, "miss", %{status: "miss", key: key, skipped_write: "miss"}}

      true ->
        {:fill, %{key: key, cache: cache}, %{status: "miss", key: key}}
    end
  end

  @impl true
  def response_cache_keep(%{key: key, cache: cache}, view, _arrived) do
    status = view |> Map.get(:response, %{}) |> Map.get(:status)

    if status in cache.response.statuses,
      do:
        {:keep, {AlterneraProxy.Plugin.Test.ResponseCacheFill, %{key: key, status: status}},
         %{status: "miss", kept: true}},
      else: {:bypass, "status", %{status: "bypass", reason: "status"}}
  end

  @impl true
  def response_cache_give_up(_fill), do: :ok

  defp authorized?(request) do
    request
    |> Map.get(:headers, %{})
    |> Enum.any?(fn {name, _value} -> String.downcase(to_string(name)) == "authorization" end)
  end

  @doc false
  # What `Test.ResponseCacheFill` keeps, under its key.
  def put_response(key, response), do: Process.put({__MODULE__, :response_cache, key}, response)

  defp stored(tenant, name), do: Process.get({__MODULE__, tenant, name}, %{})

  defp store(tenant, name, held) do
    Process.put({__MODULE__, tenant, name}, held)
    :ok
  end

  defp updated(tenant, name, key, value, opts, created) do
    unless opts[:dry_run?], do: store(tenant, name, Map.put(stored(tenant, name), key, value))
    {:ok, value, %{created: created}}
  end

  defp apply_mode({:replace, value}, _held), do: value
  defp apply_mode({:increment, by}, held), do: (held || 0) + by
  defp apply_mode({:merge, map}, held), do: Map.merge(held || %{}, map)

  defp value!(kind, name, scope, opts) do
    case tenant_var_value(kind, name, scope, opts) do
      {:ok, value} -> value
      {:error, message} -> raise UnresolvedVariableError, message: message
    end
  end

  # JSON is YAML (1.2): the stand-in writes it, with no YAML library.
  @impl true
  def write_yaml(map) do
    case Jason.encode(map, pretty: true) do
      {:ok, text} -> {:ok, text <> "\n"}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  @files {__MODULE__, :files}

  @impl true
  def plugin_file_put(tenant_id, plugin_id, bytes, meta, opts) do
    files = files()
    digest = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
    key = {tenant_id, plugin_id, digest}

    used =
      for {{^tenant_id, ^plugin_id, _d}, file} <- files, reduce: 0, do: (sum -> sum + file.size)

    limit = Keyword.get(opts, :max_tenant_bytes)

    cond do
      Map.has_key?(files, key) ->
        {:ok, %{digest: digest, size: byte_size(bytes), new?: false}}

      is_integer(limit) and used + byte_size(bytes) > limit ->
        {:error, :quota, %{used: used, limit: limit}}

      true ->
        file = %{
          digest: digest,
          size: byte_size(bytes),
          meta: meta,
          bytes: bytes,
          uploaded_by: Keyword.get(opts, :uploaded_by),
          inserted_at: DateTime.utc_now()
        }

        Process.put(@files, Map.put(files, key, file))
        {:ok, %{digest: digest, size: byte_size(bytes), new?: true}}
    end
  end

  @impl true
  def plugin_files_used(tenant_id, plugin_id) do
    {:ok,
     for({{^tenant_id, ^plugin_id, _d}, file} <- files(), reduce: 0, do: (sum -> sum + file.size))}
  end

  @impl true
  def plugin_files_list(tenant_id, plugin_id) do
    {:ok,
     for {{^tenant_id, ^plugin_id, _d}, file} <- files() do
       file |> Map.delete(:bytes) |> Map.put(:used_in, [])
     end
     |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})}
  end

  # The stand-in has no pipelines to refer to its files, so it keeps them.
  @impl true
  def plugin_files_reclaim(_tenant_id), do: {:ok, %{removed: 0, bytes: 0}}

  @impl true
  def plugin_file_get(tenant_id, plugin_id, digest, what) do
    found =
      Enum.find_value(files(), fn
        {{tenant, ^plugin_id, ^digest}, file} when tenant_id in [nil, tenant] -> file
        _other -> nil
      end)

    case {found, what} do
      {nil, _what} -> :not_found
      {file, :bytes} -> {:ok, file.bytes}
      {file, :info} -> {:ok, Map.delete(file, :bytes)}
    end
  end

  defp files do
    [self() | Process.get(:"$callers", [])]
    |> Enum.find_value(%{}, fn pid ->
      if pid == self() do
        Process.get(@files)
      else
        case Process.info(pid, :dictionary) do
          {:dictionary, dict} -> List.keyfind(dict, @files, 0) |> then(&(&1 && elem(&1, 1)))
          nil -> nil
        end
      end
    end)
  end
end
