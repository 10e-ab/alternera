defmodule Alternera.Plugins.Script.StoreApi do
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
  `store_invalid_value`, `store_type_mismatch`, `store_unavailable`, and
  `store_refused` for a call the run may not make, `put_access/2`) stop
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
  the value `update` returns) is noted in the state, in a
  `Plugin.Provisional.SecretReads` kept under a private key
  (`secret_reads/1`): the script may have put it anywhere it writes, so
  the step records every place it wrote as the Store step records a secret
  (`Plugins.Script`), and a failure's message is scrubbed of its text
  strings (`scrub/2`, `Script.Lua`). The rules are the SDK module's.
  """

  alias Alternera.Plugin.Provisional.SecretReads
  alias Alternera.Plugin.Provisional.Store
  alias Alternera.Plugins.Script.Limits
  alias Alternera.Plugins.Script.Lua

  @access :store_access
  @secret_reads :store_secret_reads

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

    st =
      Enum.reduce(
        [remember: &__MODULE__.lua_remember/2, recall: &__MODULE__.lua_recall/2],
        st,
        fn {name, fun}, st ->
          {fun, st} = :luerl.encode(fun, st)
          {:ok, st} = :luerl.set_table_keys([Atom.to_string(name)], fun, st)
          st
        end
      )

    put_access(st, nil)
  end

  # -- a simulation's linked requests ----------------------------------------

  # The store a simulation's run keeps what its requests hand on to later
  # ones in. No tenant's store has this name: `$` is not in a store's name.
  @links "$simulation"

  @doc false
  # `remember(name, recorded, value)`: in a simulation's run, keeps `value`
  # for the later requests that `recall` it under `name` and the recorded
  # value. A nil `value` says that this request made none. Outside a run it
  # does nothing. A script that read a secret store may not: the value would
  # come back from `recall` unmarked.
  def lua_remember([name, recorded | rest], st) when is_binary(name) do
    case link_key(name, recorded, "remember", st) do
      nil ->
        {[false], st}

      key ->
        access = access!(st, "put")

        if secret_read?(st) do
          raise_error(
            :store_refused,
            "remember: this script read a store marked secret, and a remembered value is not kept secret",
            st
          )
        end

        value = rest |> List.first() |> from_lua(st, true)

        case Store.put(access.tenant_id, @links, key, value, dry_run?: access.dry_run?) do
          :ok -> {[true], st}
          {:error, reason} -> store_error(reason, "remember", @links, st)
        end
    end
  end

  def lua_remember(_args, st), do: usage("remember(name, recorded, value)", st)

  @doc false
  # `recall(name, recorded)`: the value an earlier request of the run
  # remembered, or `recorded` itself when none makes it (and outside a run).
  # When the request that makes it failed, this one is not sent: the script
  # stops with `simulation_skipped`. While that request is on its way it
  # stops with `simulation_wait`, and the run starts the pipeline again when
  # the request is over.
  def lua_recall([name, recorded | _rest], st) when is_binary(name) do
    with key when is_binary(key) <- link_key(name, recorded, "recall", st),
         access = access!(st, "get"),
         {:ok, %{value: %{} = found}} <- Store.get(access.tenant_id, @links, key) do
      case found do
        %{"state" => "ok", "value" => value} ->
          to_lua(value, st)

        %{"state" => "wait"} ->
          raise_error(
            :simulation_wait,
            "the request that makes #{name} #{link_text(recorded)} is on its way",
            st
          )

        _failed ->
          raise_error(
            :simulation_skipped,
            "the request that would have made #{name} #{link_text(recorded)} failed",
            st
          )
      end
    else
      {:error, reason} -> store_error(reason, "recall", @links, st)
      _none -> {[recorded], st}
    end
  end

  def lua_recall(_args, st), do: usage("recall(name, recorded)", st)

  # What a saved request's script meets first: nothing was recorded for it.
  defp fixed_text(nil),
    do: ". A saved request has no recorded answer: give a fixed text, such as \"latest\""

  defp fixed_text(_recorded), do: ""

  # `vars.simulation` is the request's place in a run, which the run sets and
  # signs (`Pipelines.PreparedRequest`); nil outside a run. In a run a
  # recorded value that is neither text nor a number is a mistake of the
  # script, such as a field the recorded answer does not have.
  defp link_key(name, recorded, call, st) do
    case :luerl.get_table_keys(["vars", "simulation"], st) do
      {:ok, place, _st} when is_binary(place) and place != "" ->
        cond do
          # The key's separator: a name with one would be read as another name.
          name == "" or String.contains?(name, "|") ->
            raise_error(
              :store_invalid_value,
              "#{call}: the name must not be empty or contain |, got #{inspect(name)}",
              st
            )

          is_binary(recorded) or is_number(recorded) ->
            Enum.join([place, name, link_text(recorded)], "|")

          true ->
            raise_error(
              :store_invalid_value,
              "#{call}: the recorded value of #{name} must be text or a number, got #{inspect(recorded)}#{fixed_text(recorded)}",
              st
            )
        end

      _outside_a_run ->
        nil
    end
  end

  defp link_text(recorded) when is_float(recorded) and trunc(recorded) == recorded,
    do: Integer.to_string(trunc(recorded))

  defp link_text(recorded), do: to_string(recorded)

  @doc """
  Sets what one run may reach: `%{tenant_id, dry_run?}` or nil (no tenant).
  Two keys narrow it, both off unless given: `read_only?: true` refuses
  `put`, `update` and `delete`, and `secret_stores?: false` refuses a read
  of a store the tenant marked secret (`get`, `list`), each with a
  `store_refused` error. A mock's response script runs with both
  (`Testing.MockScript`): it is written by a developer, below the tenant
  admin who writes the pipelines that keep stores, and what it reads
  becomes a response the author is shown.
  """
  @spec put_access(tuple(), map() | nil) :: tuple()
  # Each run starts with nothing read from a secret store: the state is
  # cached per source and reused (`Script.Cache`).
  def put_access(st, access) do
    st = :luerl.put_private(@access, access, st)
    :luerl.put_private(@secret_reads, SecretReads.new(), st)
  end

  @doc """
  What this run read from stores marked secret (`Plugin.Provisional.SecretReads`),
  on a state `put_access/2` prepared.
  """
  @spec secret_reads(tuple()) :: SecretReads.t()
  def secret_reads(st), do: :luerl.get_private(@secret_reads, st)

  @doc "Whether this run read a value from a store marked secret."
  @spec secret_read?(tuple()) :: boolean()
  def secret_read?(st), do: SecretReads.read?(secret_reads(st))

  @doc """
  `to` with what `from` read from secret stores (`secret_reads/1`): a
  record script's state put back to the one after its setup keeps them,
  so its result is still scrubbed of them.
  """
  @spec carry_secrets(tuple(), tuple()) :: tuple()
  def carry_secrets(from, to), do: :luerl.put_private(@secret_reads, secret_reads(from), to)

  @doc "`message` scrubbed of what this run read from secret stores (`SecretReads.scrub/2`)."
  @spec scrub(String.t(), tuple()) :: String.t()
  def scrub(message, st) when is_binary(message), do: SecretReads.scrub(message, secret_reads(st))

  @doc "A `fail()` type scrubbed of what this run read from secret stores (`SecretReads.scrub_type/2`)."
  @spec scrub_type(String.t(), tuple()) :: String.t()
  def scrub_type(type, st) when is_binary(type),
    do: SecretReads.scrub_type(type, secret_reads(st))

  @doc """
  A Lua error's message, withheld after a read from a store marked secret
  (`SecretReads.withhold/2`).
  """
  @spec withhold(String.t(), tuple()) :: String.t()
  def withhold(message, st), do: SecretReads.withhold(message, secret_reads(st))

  @doc "What this run read from secret stores, for a message scrubbed where the state is not at hand."
  @spec scrubbed(tuple()) :: SecretReads.texts()
  def scrubbed(st), do: SecretReads.texts(secret_reads(st))

  # -- the Lua functions ----------------------------------------------------

  @doc false
  def lua_get([store, key | rest], st) do
    access = access!(st, "get")
    readable!(access, store, "get", st)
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
    value = from_lua(value, st, true)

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
    readable!(access, store, "list", st)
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

  @writes ~w(put update delete)

  defp access!(st, op) do
    case :luerl.get_private(@access, st) do
      %{read_only?: true, tenant_id: tenant} when is_binary(tenant) and op in @writes ->
        raise_error(
          :store_refused,
          "store.#{op}: this script may read stores, not write them",
          st
        )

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

  # A read of a store marked secret, refused where the run may not read one
  # (`put_access/2`'s `secret_stores?: false`).
  defp readable!(%{secret_stores?: false} = access, store, op, st) when is_binary(store) do
    if Store.secret?(access.tenant_id, store),
      do:
        raise_error(
          :store_refused,
          "store.#{op}: #{store} is marked secret, and this script may not read it",
          st
        )

    :ok
  end

  defp readable!(_access, _store, _op, _st), do: :ok

  # A value just read: noted for the step's record (`secret_read?/1`), with
  # its text strings for a failure's message (`scrub/2`), when its store is
  # marked secret (`SecretReads.note/4`).
  defp note_secret(st, access, store, value) do
    reads = SecretReads.note(secret_reads(st), access.tenant_id, store, value)
    :luerl.put_private(@secret_reads, reads, st)
  end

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
    case from_lua(table, st, :nested) do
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

  # A value is data: a name written without a value (`{ note = nil }`) is a
  # null in it. In an options table it is an option not given.
  defp from_lua(value, st, nulls) do
    value
    |> Lua.from_lua(st, Lua.markers(st), Limits.cap(st) || 16_777_216, nulls: nulls)
    |> plain()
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
