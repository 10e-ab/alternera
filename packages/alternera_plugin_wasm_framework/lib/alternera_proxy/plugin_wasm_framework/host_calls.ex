defmodule AlterneraProxy.PluginWasmFramework.HostCalls do
  @moduledoc """
  The host functions a language step's guest calls through
  `alternera.host_call`, served in the process that runs the step
  (`Runtime.call/5`), each through the plugin SDK only:
  `Plugin.Provisional.Store`, `Plugin.Provisional.Reads` (over
  `Plugin.Host`) and `Plugin.Provisional.Calls`.

  An operation's argument is a JSON array of its positional arguments, as
  a script passes them, and its answer a JSON array of what it returns:

  | Operation | Arguments | Answer |
  |---|---|---|
  | `store.get` | store, key, default? | `[value]`: the value, the default or null |
  | `store.put` | store, key, value, opts? | `[true]`, or `[false, "store_key_exists"]` with `if_absent` |
  | `store.update` | store, key, opts | `[value]`, or `[false, "store_key_not_found"]` |
  | `store.delete` | store, key | `[deleted]` |
  | `store.list` | store, opts? | `[entries, truncated]`, each entry `{key, value, age}` |
  | `tenant.var` | name | `[value]` |
  | `tenant.secret` | name | `["{{secret.NAME}}"]`: the reference, never the value |
  | `pipeline.call` | name, inputs? | `[result, exchange]`: the callee's result (true when it has none) and the `req`, `res` and `vars` the script reads from then on |
  | `log` | message | `[]` |

  The store options and their checks are Script's (`ttl`, `if_absent`;
  `mode`, `value`, `by`, `create_if_missing`, `initial`; `prefix`,
  `limit`), and so are the failures: a miss or a failed condition is an
  answer, anything else an error of the store's type
  (`store_value_too_large`, `store_full`, `store_invalid_value`,
  `store_type_mismatch`, `store_unavailable`) that the guest raises in
  the script, so a script may catch it, and that fails the step with that
  type when it does not. A store value read that is larger than the
  call's memory limit is refused with `store_value_too_large` before it
  is copied in.

  A value read from a store the tenant marked secret (`get`, `list`, the
  value `update` returns) is noted (`Plugin.Provisional.SecretReads`): the step then marks
  every place it wrote as secret, and scrubs or withholds the texts of
  its failures, as Script does.

  `pipeline.call` runs the pipeline in this process with the runner's
  handle (`Calls`), within the call's deadline, and is refused after it:
  the callee gets the exchange as the step got it plus what earlier calls
  wrote, never the script's own edits. A body the callee changed becomes
  the step's own body from then on (what `body_read` gives). Its failure
  is an error of the callee's type, scrubbed of what the run read.

  A module uploaded into a step (`uses` set) names its own parameters in
  the first argument of a store, `pipeline.call`, `tenant.var` or
  `tenant.secret` call; `Uses.translate/3` turns them into the names its
  step binds and refuses what the module did not declare (`not_declared`)
  or the step did not bind (`not_bound`), before anything is read.

  `log` writes the message, scrubbed of what the run read from secret
  stores and cut to 1024 bytes, to the proxy's log at info with the
  tenant, pipeline and step; at most 50 lines a run, the rest are
  dropped and counted. It is the guest's only way out: its standard
  streams go nowhere (both runtimes give it an empty WASI context).
  """

  require Logger

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Provisional.Calls
  alias AlterneraProxy.Plugin.Provisional.Reads
  alias AlterneraProxy.Plugin.Provisional.SecretReads
  alias AlterneraProxy.Plugin.Provisional.Store
  alias AlterneraProxy.PluginWasmFramework.Uses

  @max_log_bytes 1024
  @max_log_lines 50
  @max_list 1000

  defstruct access: nil,
            tenant_vars: nil,
            marks: SecretReads.new(),
            calls: nil,
            called?: false,
            call_error: nil,
            after_call: nil,
            bodies: %{request: nil, response: nil},
            own: :request,
            max_value_bytes: nil,
            deadline: nil,
            context: %{},
            logged: 0,
            dropped_logs: 0,
            files: %{},
            uses: nil

  @typedoc """
  A run's host state: what it may reach (`access`, the store tenant and
  whether writes are a dry run; `tenant_vars`, the scope its variables
  resolve in), what it read from secret stores (`marks`), the pipeline
  calls (`calls`, a `Calls` handle or nil; `after_call`, what the step
  makes of a call's reply for the script), the bodies `body_read` gives
  (`bodies`, by side, a binary, a `Plugin.Body` handle or nil; `own`, the
  side a call's body replaces), the files those reads keep open (`files`,
  closed by `close/1`) and its log count.
  """
  @type t :: %__MODULE__{}

  @doc "The host state for one run."
  @spec new(keyword()) :: t()
  def new(fields), do: struct!(__MODULE__, fields)

  @doc "Serves `op` with its JSON `arg` (`Runtime.host/0`'s `call`)."
  @spec call(String.t(), binary(), t()) ::
          {{:ok, iodata()} | {:error, String.t(), String.t()}, t()}
  def call(op, arg, state) do
    case Jason.decode(arg) do
      {:ok, args} when is_list(args) ->
        case translate(op, args, state.uses) do
          {:ok, args} -> op |> serve(args, state) |> answer(state)
          {:error, type, message} -> {{:error, type, message}, state}
        end

      _other ->
        {{:error, "invalid_argument", "#{op}: the argument is not a JSON array"}, state}
    end
  end

  # A module uploaded into a step reaches only what it declares, by its
  # own parameter names, which its step's bindings turn into real ones.
  defp translate(_op, args, nil), do: {:ok, args}
  defp translate(op, args, uses), do: Uses.translate(op, args, uses)

  defp answer({:ok, values, state}, _state) do
    case Jason.encode_to_iodata(values) do
      {:ok, json} -> {{:ok, json}, state}
      {:error, error} -> {{:error, "invalid_result", Exception.message(error)}, state}
    end
  end

  defp answer({:error, type, message, state}, _state),
    do: {{:error, type, SecretReads.scrub(message, state.marks)}, state}

  # A check of an argument that failed before anything was read.
  defp answer({:error, type, message}, state), do: answer({:error, type, message, state}, state)

  @doc """
  Serves `body_read` (`Runtime.host/0`'s `body`): a range of a held body,
  or `:none` when the step holds none or it cannot be read (logged).
  """
  @spec body(:request | :response, non_neg_integer(), non_neg_integer(), t()) ::
          {binary() | :none, t()}
  def body(which, offset, len, state) do
    case Map.get(state.bodies, which) do
      nil -> {:none, state}
      body -> slice(body, offset, len, state)
    end
  end

  defp slice(body, offset, len, state) when is_binary(body) do
    if offset >= byte_size(body),
      do: {<<>>, state},
      else: {binary_part(body, offset, min(len, byte_size(body) - offset)), state}
  end

  defp slice({:inline, body}, offset, len, state), do: slice(body, offset, len, state)

  defp slice({:file, _path, size}, offset, len, state) when offset >= size or len == 0,
    do: {<<>>, state}

  # A body held in a file is read by range, so a script that reads a part
  # of it never loads the rest; the file stays open for the run
  # (`close/1`).
  defp slice({:file, path, size}, offset, len, state) do
    with {:ok, file, state} <- open(path, state),
         {:ok, bytes} <- :file.pread(file, offset, min(len, size - offset)) do
      {bytes, state}
    else
      :eof ->
        {<<>>, state}

      {:error, reason} ->
        Logger.error("A language step could not read its body #{path}: #{inspect(reason)}")
        {:none, state}
    end
  end

  defp open(path, state) do
    case Map.fetch(state.files, path) do
      {:ok, file} ->
        {:ok, file, state}

      :error ->
        with {:ok, file} <- :file.open(path, [:read, :raw, :binary]),
             do: {:ok, file, put_in(state.files[path], file)}
    end
  end

  @doc "Closes the files the run's body reads opened."
  @spec close(t()) :: :ok
  def close(state) do
    Enum.each(state.files, fn {_path, file} -> :file.close(file) end)
  end

  @doc "The body `which` as the run left it: after a `pipeline.call` it is the callee's."
  @spec held_body(t(), :request | :response) :: binary() | Body.t() | nil
  def held_body(state, which), do: Map.get(state.bodies, which)

  ## The stores

  defp serve("store.get", [store, key | rest], state) do
    with {:ok, access} <- access(state, "get"),
         :ok <- store_name(store),
         {:ok, key} <- key(key) do
      case Store.get(access.tenant_id, store, key) do
        {:ok, %{value: value, bytes: bytes}} ->
          if too_large?(state, max(bytes, :erlang.external_size(value))),
            do:
              error(
                "store_value_too_large",
                "the value of #{key} is larger than the script may hold",
                state
              ),
            else: {:ok, [value], note_secret(state, access, store, value)}

        :miss ->
          {:ok, [List.first(rest)], state}

        {:error, reason} ->
          store_error(reason, "store.get", store, state)
      end
    end
  end

  defp serve("store.put", [store, key, value | rest], state) do
    with {:ok, access} <- access(state, "put"),
         :ok <- store_name(store),
         {:ok, key} <- key(key),
         {:ok, opts} <- opts(List.first(rest)),
         {:ok, ttl} <- ttl(opts) do
      result =
        Store.put(access.tenant_id, store, key, plain(value),
          ttl: ttl,
          if_absent: Map.get(opts, "if_absent") == true,
          dry_run?: access.dry_run?
        )

      case result do
        :ok -> {:ok, [true], state}
        {:error, :store_key_exists} -> {:ok, [false, "store_key_exists"], state}
        {:error, reason} -> store_error(reason, "store.put", store, state)
      end
    end
  end

  defp serve("store.update", [store, key, opts | _rest], state) do
    with {:ok, access} <- access(state, "update"),
         :ok <- store_name(store),
         {:ok, key} <- key(key),
         {:ok, opts} <- opts(opts),
         {:ok, ttl} <- ttl(opts),
         {:ok, mode} <- mode(opts) do
      args = [
        ttl: ttl,
        create_if_missing: Map.get(opts, "create_if_missing") == true,
        initial: plain(Map.get(opts, "initial")),
        dry_run?: access.dry_run?
      ]

      case Store.update(access.tenant_id, store, key, mode, args) do
        {:ok, value, _meta} -> {:ok, [value], note_secret(state, access, store, value)}
        {:error, :store_key_not_found} -> {:ok, [false, "store_key_not_found"], state}
        {:error, reason} -> store_error(reason, "store.update", store, state)
      end
    end
  end

  defp serve("store.delete", [store, key | _rest], state) do
    with {:ok, access} <- access(state, "delete"),
         :ok <- store_name(store),
         {:ok, key} <- key(key) do
      case Store.delete(access.tenant_id, store, key, dry_run?: access.dry_run?) do
        {:ok, deleted} -> {:ok, [deleted], state}
        {:error, reason} -> store_error(reason, "store.delete", store, state)
      end
    end
  end

  defp serve("store.list", [store | rest], state) do
    with {:ok, access} <- access(state, "list"),
         :ok <- store_name(store),
         {:ok, opts} <- opts(List.first(rest)),
         {:ok, prefix} <- list_prefix(Map.get(opts, "prefix")),
         {:ok, limit} <- list_limit(Map.get(opts, "limit", 100)) do
      case Store.entries(access.tenant_id, store, prefix: prefix, limit: limit) do
        {:ok, entries, %{truncated: truncated}} ->
          if too_large?(state, Enum.sum(Enum.map(entries, &:erlang.external_size(&1.value)))) do
            error(
              "store_value_too_large",
              "the entries listed are larger than the script may hold",
              state
            )
          else
            listed =
              Enum.map(entries, &%{"key" => &1.key, "value" => &1.value, "age" => &1.age_s})

            read = Enum.map(entries, &[&1.key, &1.value])
            {:ok, [listed, truncated], note_secret(state, access, store, read)}
          end

        {:error, reason} ->
          store_error(reason, "store.list", store, state)
      end
    end
  end

  ## Tenant variables

  defp serve("tenant.var", [name | _rest], state) when is_binary(name),
    do: tenant_value(:plain, name, state)

  defp serve("tenant.secret", [name | _rest], state) when is_binary(name),
    do: tenant_value(:secret, name, state)

  ## Pipeline calls

  defp serve("pipeline.call", [name | rest], state) when is_binary(name) do
    inputs =
      case rest do
        [%{} = inputs | _] -> plain(inputs)
        _none -> %{}
      end

    pipeline_call(name, inputs, state)
  end

  ## Logging

  defp serve("log", [message | _rest], state) do
    text = if is_binary(message), do: message, else: inspect(message)

    if state.logged >= @max_log_lines do
      {:ok, [], %{state | dropped_logs: state.dropped_logs + 1}}
    else
      text = text |> SecretReads.scrub(state.marks) |> cut(@max_log_bytes)

      Logger.info(
        "Language step #{Map.get(state.context, :step)} of pipeline " <>
          "#{inspect(Map.get(state.context, :pipeline_name))}, tenant " <>
          "#{Map.get(state.context, :tenant_id)}: #{text}"
      )

      {:ok, [], %{state | logged: state.logged + 1}}
    end
  end

  defp serve(op, args, state)
       when op in ~w(store.get store.put store.update store.delete store.list tenant.var tenant.secret pipeline.call log),
       do:
         error(
           "invalid_argument",
           "#{op}: unexpected arguments #{inspect(args, limit: 3)}",
           state
         )

  defp serve(op, _args, state),
    do: error("unknown_operation", "#{op} is not a host operation", state)

  defp error(type, message, state), do: {:error, type, message, state}

  defp access(%{access: %{tenant_id: tenant} = access}, _op) when is_binary(tenant),
    do: {:ok, Map.put_new(access, :dry_run?, false)}

  defp access(_state, op),
    do:
      {:error, "store_invalid_value",
       "store.#{op}: this script runs for no tenant, so it has no stores"}

  # A value too large to copy into the guest: the call's memory limit.
  defp too_large?(%{max_value_bytes: nil}, _bytes), do: false
  defp too_large?(%{max_value_bytes: max}, bytes), do: bytes > max

  defp note_secret(state, access, store, value),
    do: %{state | marks: SecretReads.note(state.marks, access.tenant_id, store, value)}

  defp store_name(name) when is_binary(name), do: :ok

  defp store_name(name),
    do: {:error, "store_invalid_value", "a store name is text, got #{inspect(name, limit: 3)}"}

  defp key(key) when is_binary(key) and key != "", do: {:ok, key}
  defp key(key) when is_integer(key), do: {:ok, Integer.to_string(key)}
  defp key(_key), do: {:error, "store_invalid_value", "a store key must be non-empty text"}

  defp opts(nil), do: {:ok, %{}}
  defp opts(%{} = opts), do: {:ok, opts}
  defp opts(_other), do: {:error, "store_invalid_value", "the options must be an object"}

  defp ttl(opts) do
    case Map.get(opts, "ttl") do
      nil -> {:ok, nil}
      ttl when is_integer(ttl) and ttl >= 0 -> {:ok, ttl}
      ttl when is_float(ttl) and ttl >= 0 and trunc(ttl) == ttl -> {:ok, trunc(ttl)}
      _other -> {:error, "store_invalid_value", "ttl must be whole seconds, 0 for never"}
    end
  end

  defp mode(opts) do
    case Map.get(opts, "mode") do
      "replace" ->
        {:ok, {:replace, plain(Map.get(opts, "value"))}}

      "increment" ->
        case Map.get(opts, "by", 1) do
          by when is_number(by) -> {:ok, {:increment, by}}
          _other -> {:error, "store_type_mismatch", "by must be a number"}
        end

      "merge" ->
        {:ok, {:merge, plain(Map.get(opts, "value"))}}

      other ->
        {:error, "store_invalid_value",
         "mode must be replace, increment or merge, got #{inspect(other)}"}
    end
  end

  defp list_prefix(nil), do: {:ok, ""}
  defp list_prefix(prefix) when is_binary(prefix), do: {:ok, prefix}
  defp list_prefix(_prefix), do: {:error, "store_invalid_value", "prefix must be text"}

  defp list_limit(n) when is_integer(n) and n in 1..@max_list, do: {:ok, n}

  defp list_limit(_n),
    do: {:error, "store_invalid_value", "limit must be a whole number from 1 to #{@max_list}"}

  defp store_error(:store_reserved_key, call, _store, state),
    do:
      error(
        "store_invalid_value",
        "#{call}: keys that start with $cache/ hold cache entries and are not written by a script",
        state
      )

  defp store_error(:store_invalid_name, _call, store, state),
    do:
      error(
        "store_invalid_value",
        "the store name must be 1 to 64 of A-Z a-z 0-9 _ . -, got #{inspect(store)}",
        state
      )

  defp store_error(reason, call, _store, state),
    do: error(Atom.to_string(reason), "#{call}: #{describe(reason)}", state)

  defp describe(:store_value_too_large), do: "the value is over the store's limits"
  defp describe(:store_full), do: "the store is full and takes no new keys"
  defp describe(:store_invalid_value), do: "the store cannot hold this key or value"
  defp describe(:store_type_mismatch), do: "the stored value is not of the type the update needs"
  defp describe(:store_unavailable), do: "the store did not answer on this instance"
  defp describe(reason), do: Atom.to_string(reason)

  # Objects as maps: a store merges and compares them by key.
  defp plain(%Jason.OrderedObject{values: values}),
    do: Map.new(values, fn {key, value} -> {key, plain(value)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  defp tenant_value(kind, name, state) do
    case Reads.tenant_var(kind, name, state.tenant_vars, allow_secret?: true) do
      {:ok, value} -> {:ok, [value], state}
      {:error, message} -> error("unresolved_variable", message, state)
    end
  end

  # Within the run's deadline, with the runner's handle; the reply becomes
  # the exchange the script reads from then on (`after_call`).
  defp pipeline_call(_name, _inputs, %{calls: nil} = state),
    do: error("unavailable", "pipeline.call is not available in this step", state)

  defp pipeline_call(name, inputs, state) do
    left = state.deadline - System.monotonic_time(:millisecond)

    if left <= 0 do
      error("timeout", "the step's time is spent: no pipeline call after its deadline", state)
    else
      case Calls.call(state.calls, {name, inputs}, left) do
        {{:ok, reply}, calls} ->
          {exchange, body} = state.after_call.(reply)
          state = %{state | calls: calls, called?: true, call_error: nil}
          state = if body, do: put_in(state.bodies[state.own], body), else: state
          {:ok, [call_result(Map.get(reply, :result)), exchange], state}

        {{:error, type, message}, calls} ->
          type = SecretReads.scrub_type(type, state.marks)
          message = SecretReads.scrub(message, state.marks)
          state = %{state | calls: calls, called?: true, call_error: {type, message}}
          error(type, message, state)
      end
    end
  end

  # A callee with no result answers true; any other result, false
  # included, as it is.
  defp call_result(nil), do: true
  defp call_result(result), do: result

  defp cut(text, max) when byte_size(text) <= max, do: text

  defp cut(text, max) do
    # On a character boundary: a cut through a UTF-8 sequence would leave
    # bytes the log cannot show.
    text
    |> binary_part(0, max)
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
    |> Kernel.<>("…")
  end
end
