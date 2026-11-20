defmodule AlterneraProxy.Plugins.Script.StoreApi do
  @moduledoc """
  Lua's `store` table (spec 062, contracts/lua-store.md): the pipeline
  store (`Pipelines.Store`) from a Script step, with the Store step's
  semantics in Lua style.

      store.get(s, k [, default])        -- value, default or nil
      store.put(s, k, v [, opts])        -- true, or false, "store_key_exists"
      store.update(s, k, opts)           -- new value, or false, "store_key_not_found"
      store.delete(s, k)                 -- true or false
      store.list(s [, opts])             -- {{key, value, age}, ...}, truncated

  `opts`: `ttl` (seconds, 0 never), `if_absent` (put); `mode` (`replace`,
  `increment`, `merge`), `value`, `by`, `create_if_missing`, `initial`,
  `ttl` (update); `prefix`, `limit` (list: at most 1000, default 100,
  roughly oldest written first; the second value says more matched).

  A miss is nil and a failed condition is `false, err`: a script handles
  them inline. Real failures (`store_value_too_large`, `store_full`,
  `store_invalid_value`, `store_type_mismatch`, `store_unavailable`) stop
  the script with `{:store_error, type, message}`, which the step fails
  with as an error of that type, so a try can catch it by name
  (`Plugins.Script`).

  The calls run in the script's sandbox process: a read is an ETS read, a
  write a call to the tenant's `Store.Writer`, both inside the script's
  time limit. In a preview, dry run or match test the writes return what
  they would have returned and write nothing. A value read that is larger
  than the script's string cap is refused with `store_value_too_large`
  before it is turned into Lua.

  A value read from a store the tenant marked secret (`get`, `list`, and
  the value `update` returns) is noted in the state (`secret_read?/1`):
  the script may have put it anywhere it writes, so the step records
  every place it wrote as the Store step records a secret
  (`Plugins.Script`). The text strings in such a value are kept in the
  state too, so a failure's message can be scrubbed of them (`scrub/2`,
  `Script.Lua`).
  """

  alias AlterneraProxy.Plugin.Provisional.Store
  alias AlterneraProxy.Plugins.Script.Limits
  alias AlterneraProxy.Plugins.Script.Lua

  @access :store_access
  @secret_read :store_secret_read
  @secret_texts :store_secret_texts
  @secret_value "[secret store value]"
  # Shorter strings read from a secret store are not replaced in a
  # message: a value of a letter or two would garble every word holding it.
  @min_scrubbed_bytes 4
  # The most texts a run keeps for `scrub/2`; past it a message is withheld
  # whole, so a record script that reads a large secret store per record
  # neither grows the state without bound nor leaks what was not kept.
  @max_scrubbed_texts 1000

  @doc "Adds the `store` table to a prepared state."
  @spec install(tuple()) :: tuple()
  def install(st) do
    {entries, st} =
      Enum.map_reduce(
        [
          get: &__MODULE__.lua_get/2,
          put: &__MODULE__.lua_put/2,
          update: &__MODULE__.lua_update/2,
          delete: &__MODULE__.lua_delete/2,
          list: &__MODULE__.lua_list/2
        ],
        st,
        fn {name, fun}, st ->
          {fun, st} = :luerl.encode(fun, st)
          {{Atom.to_string(name), fun}, st}
        end
      )

    {table, st} = :luerl_heap.alloc_table(entries, st)
    {:ok, st} = :luerl.set_table_keys(["store"], table, st)
    put_access(st, nil)
  end

  @doc "Sets what one run may reach: `%{tenant_id, dry_run?}` or nil (no tenant)."
  @spec put_access(tuple(), map() | nil) :: tuple()
  # Each run starts with nothing read from a secret store: the state is
  # cached per source and reused (`Script.Cache`).
  def put_access(st, access) do
    st = :luerl.put_private(@access, access, st)
    st = :luerl.put_private(@secret_read, false, st)
    :luerl.put_private(@secret_texts, MapSet.new(), st)
  end

  @doc "Whether this run read a value from a store marked secret."
  @spec secret_read?(tuple()) :: boolean()
  def secret_read?(st), do: :luerl.get_private(@secret_read, st) == true

  @doc """
  `to` with what `from` read from secret stores (`secret_read?/1`,
  `scrubbed/1`): a record script's state put back to the one after its
  setup keeps them, so its result is still scrubbed of them.
  """
  @spec carry_secrets(tuple(), tuple()) :: tuple()
  def carry_secrets(from, to) do
    to = :luerl.put_private(@secret_read, secret_read?(from), to)
    :luerl.put_private(@secret_texts, scrubbed(from), to)
  end

  @doc "What a value from a secret store is shown as: `[secret store value]`."
  @spec secret_placeholder() :: String.t()
  def secret_placeholder, do: @secret_value

  @doc """
  `message` with every text this run read from a store marked secret
  replaced by `secret_placeholder/0`, the longest where two overlap; as it
  is when the run read none. The texts are the strings of at least
  #{@min_scrubbed_bytes} bytes in a value, at any depth, the keys of its
  objects and, for `list`, the entries' keys; not numbers or booleans,
  and not a value the script changed before it reached the message. A run
  that read more than #{@max_scrubbed_texts} of them gets a placeholder for
  the whole message instead.
  """
  @spec scrub(String.t(), tuple()) :: String.t()
  def scrub(message, st) when is_binary(message), do: scrub_with(message, scrubbed(st))

  @typedoc """
  What `scrub/2` replaces, taken out of the state (`scrubbed/1`) for a
  message the run's process does not see: the texts the run read from a
  store marked secret, or `:overflow` past #{@max_scrubbed_texts} of them.
  """
  @type scrubbed :: MapSet.t(String.t()) | :overflow

  @doc "What this run read from a store marked secret, for `scrub_with/2` elsewhere."
  @spec scrubbed(tuple()) :: scrubbed()
  def scrubbed(st), do: :luerl.get_private(@secret_texts, st) || MapSet.new()

  @doc "`scrub/2` with the texts `scrubbed/1` took out of a run's state."
  @spec scrub_with(String.t(), scrubbed()) :: String.t()
  def scrub_with(_message, :overflow),
    do: "the message is withheld: it may hold values read from a secret store"

  def scrub_with(message, texts) when is_binary(message) do
    if MapSet.size(texts) == 0,
      do: message,
      else: String.replace(message, MapSet.to_list(texts), @secret_value)
  end

  # -- the Lua functions ----------------------------------------------------

  @doc false
  def lua_get([store, key | rest], st) do
    access = access!(st, "get")
    default = List.first(rest)

    case Store.get(access.tenant_id, store, key!(key, st)) do
      {:ok, %{value: value, bytes: stored}} ->
        # The value handed over, which the host may give in another form
        # than it keeps (a cache container's entry as plain data), is what
        # the script holds: measured as `lua_list` measures its entries,
        # and only when there is a cap to measure it against.
        cap = Limits.cap(st)

        if cap && max(stored, :erlang.external_size(value)) > cap,
          do:
            raise_error(
              :store_value_too_large,
              "the value of #{key} is larger than the script may hold",
              st
            )

        to_lua(value, note_secret(st, access, store, value))

      :miss ->
        {[default], st}

      {:error, reason} ->
        store_error(reason, "store.get", store, st)
    end
  end

  def lua_get(_args, st), do: usage("store.get(store, key [, default])", st)

  @doc false
  def lua_put([store, key, value | rest], st) do
    access = access!(st, "put")
    key = key!(key, st)
    opts = opts!(List.first(rest), st)
    value = from_lua(value, st)

    result =
      Store.put(access.tenant_id, store, key, value,
        ttl: ttl!(opts, st),
        if_absent: Map.get(opts, "if_absent") == true,
        dry_run?: access.dry_run?
      )

    case result do
      :ok -> {[true], st}
      {:error, :store_key_exists} -> {[false, "store_key_exists"], st}
      {:error, reason} -> store_error(reason, "store.put", store, st)
    end
  end

  def lua_put(_args, st), do: usage("store.put(store, key, value [, opts])", st)

  @doc false
  def lua_update([store, key, opts | _rest], st) do
    access = access!(st, "update")
    key = key!(key, st)
    opts = opts!(opts, st)
    mode = mode!(opts, st)

    args = [
      ttl: ttl!(opts, st),
      create_if_missing: Map.get(opts, "create_if_missing") == true,
      initial: Map.get(opts, "initial"),
      dry_run?: access.dry_run?
    ]

    case Store.update(access.tenant_id, store, key, mode, args) do
      {:ok, value, _meta} -> to_lua(value, note_secret(st, access, store, value))
      {:error, :store_key_not_found} -> {[false, "store_key_not_found"], st}
      {:error, reason} -> store_error(reason, "store.update", store, st)
    end
  end

  def lua_update(_args, st), do: usage("store.update(store, key, {mode = …})", st)

  @doc false
  def lua_delete([store, key | _rest], st) do
    access = access!(st, "delete")
    key = key!(key, st)

    case Store.delete(access.tenant_id, store, key, dry_run?: access.dry_run?) do
      {:ok, deleted} -> {[deleted], st}
      {:error, reason} -> store_error(reason, "store.delete", store, st)
    end
  end

  def lua_delete(_args, st), do: usage("store.delete(store, key)", st)

  @doc false
  def lua_list([store | rest], st) do
    access = access!(st, "list")
    opts = opts!(List.first(rest), st)

    prefix = list_prefix!(Map.get(opts, "prefix"), st)
    limit = list_limit!(Map.get(opts, "limit", 100), st)

    case Store.entries(access.tenant_id, store, prefix: prefix, limit: limit) do
      {:ok, entries, %{truncated: truncated}} ->
        bytes = Enum.sum(Enum.map(entries, &:erlang.external_size(&1.value)))

        if bytes > (Limits.cap(st) || bytes),
          do:
            raise_error(
              :store_value_too_large,
              "the entries listed are larger than the script may hold",
              st
            )

        listed = Enum.map(entries, &%{"key" => &1.key, "value" => &1.value, "age" => &1.age_s})

        {[lua], st} =
          to_lua(listed, note_secret(st, access, store, Enum.map(entries, &[&1.key, &1.value])))

        {[lua, truncated], st}

      {:error, reason} ->
        store_error(reason, "store.list", store, st)
    end
  end

  def lua_list(_args, st), do: usage("store.list(store [, {prefix = …, limit = …}])", st)

  defp list_prefix!(nil, _st), do: ""
  defp list_prefix!(prefix, _st) when is_binary(prefix), do: prefix
  defp list_prefix!(_prefix, st), do: raise_error(:store_invalid_value, "prefix must be text", st)

  defp list_limit!(n, _st) when is_integer(n) and n in 1..1000, do: n

  defp list_limit!(n, _st) when is_float(n) and n >= 1 and n <= 1000 and trunc(n) == n,
    do: trunc(n)

  defp list_limit!(_n, st),
    do: raise_error(:store_invalid_value, "limit must be a whole number from 1 to 1000", st)

  # -- helpers ----------------------------------------------------------------

  defp access!(st, op) do
    case :luerl.get_private(@access, st) do
      %{tenant_id: tenant} = access when is_binary(tenant) ->
        Map.put_new(access, :dry_run?, false)

      _none ->
        raise_error(
          :store_invalid_value,
          "store.#{op}: this script runs for no tenant, so it has no stores",
          st
        )
    end
  end

  # The value just read came from a store marked secret: noted for the
  # step's record (`secret_read?/1`), with its text strings for a failure's
  # message (`scrub/2`).
  defp note_secret(st, access, store, value) do
    if Store.secret?(access.tenant_id, store) do
      st = :luerl.put_private(@secret_read, true, st)
      texts = add_texts(:luerl.get_private(@secret_texts, st), value)
      :luerl.put_private(@secret_texts, texts, st)
    else
      st
    end
  end

  @doc """
  The error type a script gave `fail()`, or `"failed"` (its default) when
  the type holds a text this run read from a store marked secret, or the
  run read more than #{@max_scrubbed_texts} of them: a type is matched by
  name, so it cannot hold a placeholder, and keeping it would show the
  value.
  """
  @spec scrub_type(String.t(), tuple()) :: String.t()
  def scrub_type(type, st) when is_binary(type), do: scrub_type_with(type, scrubbed(st))

  @doc "`scrub_type/2` with the texts `scrubbed/1` took out of a run's state."
  @spec scrub_type_with(String.t(), scrubbed()) :: String.t()
  def scrub_type_with(_type, :overflow), do: "failed"

  def scrub_type_with(type, texts) when is_binary(type),
    do: if(Enum.any?(texts, &String.contains?(type, &1)), do: "failed", else: type)

  defp add_texts(:overflow, _value), do: :overflow

  defp add_texts(texts, value) do
    texts = value |> texts() |> Enum.into(texts)
    if MapSet.size(texts) > @max_scrubbed_texts, do: :overflow, else: texts
  end

  defp texts(text) when is_binary(text) and byte_size(text) >= @min_scrubbed_bytes, do: [text]

  defp texts(%Jason.OrderedObject{values: values}),
    do: Enum.flat_map(values, fn {key, value} -> texts(key) ++ texts(value) end)

  defp texts(%{} = map) when not is_struct(map),
    do: Enum.flat_map(map, fn {key, value} -> texts(key) ++ texts(value) end)

  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(_value), do: []

  defp key!(key, _st) when is_binary(key) and key != "", do: key
  defp key!(key, _st) when is_integer(key), do: Integer.to_string(key)

  defp key!(_key, st),
    do: raise_error(:store_invalid_value, "a store key must be non-empty text", st)

  # Keys under `$cache/` hold cache containers' entries: a script reads or
  # deletes them, never writes one.
  defp store_error(:store_reserved_key, call, _store, st) do
    raise_error(
      :store_invalid_value,
      "#{call}: keys that start with $cache/ hold cache entries and are not written by a script",
      st
    )
  end

  defp store_error(:store_invalid_name, _call, store, st) do
    raise_error(
      :store_invalid_value,
      "the store name must be 1 to 64 of A-Z a-z 0-9 _ . -, got #{inspect(store)}",
      st
    )
  end

  defp store_error(reason, call, _store, st),
    do: raise_error(reason, "#{call}: #{describe(reason)}", st)

  defp opts!(nil, _st), do: %{}

  defp opts!(table, st) do
    case from_lua(table, st) do
      %{} = map when not is_struct(map) -> map
      _other -> raise_error(:store_invalid_value, "the options must be a table", st)
    end
  end

  defp ttl!(opts, st) do
    case Map.get(opts, "ttl") do
      nil -> nil
      ttl when is_integer(ttl) and ttl >= 0 -> ttl
      ttl when is_float(ttl) and ttl >= 0 and trunc(ttl) == ttl -> trunc(ttl)
      _other -> raise_error(:store_invalid_value, "ttl must be whole seconds, 0 for never", st)
    end
  end

  defp mode!(opts, st) do
    case Map.get(opts, "mode") do
      "replace" ->
        {:replace, Map.get(opts, "value")}

      "increment" ->
        {:increment, number!(Map.get(opts, "by", 1), st)}

      "merge" ->
        {:merge, Map.get(opts, "value")}

      other ->
        raise_error(
          :store_invalid_value,
          "mode must be replace, increment or merge, got #{inspect(other)}",
          st
        )
    end
  end

  defp number!(n, _st) when is_number(n), do: n
  defp number!(_n, st), do: raise_error(:store_type_mismatch, "by must be a number", st)

  defp from_lua(value, st) do
    value |> Lua.from_lua(st, Lua.markers(st), Limits.cap(st) || 16_777_216) |> plain()
  rescue
    ArgumentError ->
      raise_error(:store_invalid_value, "the value cannot be stored (plain data only)", st)
  catch
    {:too_large, _bytes} ->
      raise_error(:store_value_too_large, "the value is larger than the script may build", st)
  end

  # Objects as maps: the store merges and compares them by key.
  defp plain(%Jason.OrderedObject{values: values}),
    do: Map.new(values, fn {k, v} -> {k, plain(v)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  defp to_lua(value, st) do
    {lua, st} = Lua.to_lua(value, st, Lua.markers(st))
    {[lua], st}
  end

  defp usage(signature, st), do: raise_error(:store_invalid_value, "expects #{signature}", st)

  defp raise_error(reason, message, st),
    do: :luerl_lib.lua_error({:store_error, Atom.to_string(reason), message}, st)

  defp describe(:store_value_too_large), do: "the value is over the store's limits"
  defp describe(:store_full), do: "the store is full and refuses new keys"
  defp describe(:store_invalid_value), do: "the store cannot hold this key or value"
  defp describe(:store_type_mismatch), do: "the stored value is not of the type the update needs"
  defp describe(:store_unavailable), do: "the store did not answer on this instance"
  defp describe(reason), do: Atom.to_string(reason)
end
