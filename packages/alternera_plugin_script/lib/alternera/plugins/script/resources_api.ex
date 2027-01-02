defmodule Alternera.Plugins.Script.ResourcesApi do
  @moduledoc """
  Lua's `resources` table (spec 069): a resource record read by its lookup
  key from a Script step, as the Resource lookup step reads it.

      resources.get("finance.vat_code", req.json.vat_code)  -- table or nil
      resources.run("finance.exchange_rate", "convert", {amount = "100", from = "SEK", to = "EUR"})

  The record is a table of its public attributes (decimals and dates as
  text). A key with no record, or a nil or empty key, is `nil`: a script
  handles a miss inline. Any other failure (an unknown resource, one
  without a lookup key, a licence that does not include resources, a read
  that failed) stops the script with `{:resource_error, "resource_error",
  message}`, which the step fails with as an error of type
  `resource_error`, so a try can catch it by name (`Plugins.Script`).

  `resources.run(resource, action, input)` runs one of the resource's
  generic actions, one its `expose api:` opens (a conversion, a day's
  rates stored), with `input`, a table of argument to value, and answers
  what the action returns as a table (decimals and dates as text). It goes
  through `Alternera.Plugin.Host.resource_run/5`, as the system, in
  the same tenant; an action that refuses the input stops the script with
  a `resource_error` that says why. In a preview or dry run an action that
  may write (one the resource does not list in `read_only_actions`) is not
  run and answers `nil`: a preview stores nothing.

  It reads through `Alternera.Plugin.Host.resource_get/3`, in the
  tenant the step runs for (the exchange's own, never a pipeline test
  run's private store tenant); the host checks the licence. A record
  larger than the script's string cap is refused before it is turned
  into Lua.

  The resource and action names are the script's own text and reach the
  node log on a failure, so they are checked first: a name that is not
  1 to 128 of `A-Z a-z 0-9 _ . -` is refused with a `resource_error` and
  neither asks the host nor logs. A run may fail 10 calls; after that
  every call in the run is refused the same way, so a `pcall` loop cannot
  write the log full.
  """

  require Logger

  alias Alternera.Plugin.Host
  alias Alternera.Plugins.Script.Limits
  alias Alternera.Plugins.Script.LogText
  alias Alternera.Plugins.Script.Lua

  @access :resources_access
  @failures :resources_failures

  # Calls of one run that may fail, each logged once (here and by the
  # host), before the rest of the run's calls are refused unasked.
  @max_failures 10

  @name ~r/\A[A-Za-z0-9_.\-]{1,128}\z/

  @doc "Adds the `resources` table to a prepared state."
  @spec install(tuple()) :: tuple()
  def install(st) do
    {get, st} = :luerl.encode(&__MODULE__.lua_get/2, st)
    {run, st} = :luerl.encode(&__MODULE__.lua_run/2, st)
    {table, st} = :luerl_heap.alloc_table([{"get", get}, {"run", run}], st)
    {:ok, st} = :luerl.set_table_keys(["resources"], table, st)
    put_access(st, nil)
  end

  @doc """
  Sets the tenant one run reads in, and whether it is a dry run:
  `%{tenant_id: id, dry_run?: boolean}` or nil (no tenant).
  """
  @spec put_access(tuple(), map() | nil) :: tuple()
  def put_access(st, access),
    do: :luerl.put_private(@failures, 0, :luerl.put_private(@access, access, st))

  @doc false
  def lua_get([name, key | _rest], st) when is_binary(name) do
    tenant = tenant!(st)
    allowed!("resources.get", name, "a resource", st)

    case key(key) do
      nil -> {[nil], st}
      :invalid -> raise_error("resources.get: the key must be text or a number", st)
      key -> read(tenant, name, key, st)
    end
  end

  def lua_get(_args, st), do: raise_error("expects resources.get(resource, key)", st)

  @doc false
  def lua_run([name, action | rest], st) when is_binary(name) and is_binary(action) do
    tenant = tenant!(st)
    allowed!("resources.run", name, "a resource", st)
    allowed!("resources.run", action, "an action", st)

    input =
      case rest do
        [] -> %{}
        [nil | _] -> %{}
        [table | _] -> input(table, st)
      end

    case Host.resource_run(tenant, name, action, input, dry_run?: dry_run?(st)) do
      {:ok, :not_run} ->
        {[nil], st}

      {:ok, result} ->
        {lua, st} = Lua.to_lua(result, st, Lua.markers(st))
        {[lua], st}

      {:error, reason} ->
        Logger.warning(
          "Lua resources.run of #{name} #{action} in tenant #{tenant} failed: " <>
            LogText.safe(inspect(reason))
        )

        raise_error("resources.run: #{describe_run(reason, name, action)}", failed(st))
    end
  end

  def lua_run(_args, st), do: raise_error("expects resources.run(resource, action, input)", st)

  defp input(table, st) do
    max = Limits.cap(st) || 16_777_216

    case table |> Lua.from_lua(st, Lua.markers(st), max, nulls: :nested) |> plain() do
      %{} = map -> map
      [] -> %{}
      _other -> raise_error("resources.run: the input must be a table of argument to value", st)
    end
  rescue
    ArgumentError -> raise_error("resources.run: the input must be plain data", st)
  catch
    {:too_large, _bytes} ->
      raise_error("resources.run: the input is larger than the script may build", st)
  end

  defp plain(%Jason.OrderedObject{values: values}),
    do: Map.new(values, fn {k, v} -> {k, plain(v)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  defp describe_run({:unknown_action, open}, name, action),
    do:
      "#{name} has no action #{action} open to pipelines" <>
        if(open == [], do: "", else: " (open: #{Enum.join(open, ", ")})")

  defp describe_run({:invalid, message}, _name, action), do: "#{action}: #{message}"
  defp describe_run(reason, name, _action), do: describe(reason, name)

  defp read(tenant, name, key, st) do
    case Host.resource_get(tenant, name, key) do
      {:ok, record} ->
        cap = Limits.cap(st)

        if cap && :erlang.external_size(record) > cap,
          do:
            raise_error(
              "resources.get: the #{name} record is larger than the script may hold",
              st
            )

        {lua, st} = Lua.to_lua(record, st, Lua.markers(st))
        {[lua], st}

      :not_found ->
        {[nil], st}

      {:error, reason} ->
        Logger.warning(
          "Lua resources.get of #{name} in tenant #{tenant} failed: " <>
            LogText.safe(inspect(reason))
        )

        raise_error("resources.get: #{describe(reason, name)}", failed(st))
    end
  end

  # A name the script wrote is checked before it reaches the host or the
  # log, and a run that has used up its failures asks the host no more.
  # Neither is logged: the script hears it as a `resource_error`.
  defp allowed!(call, name, what, st) do
    cond do
      not Regex.match?(@name, name) ->
        raise_error(
          "#{call}: #{what} name is 1 to 128 letters, digits, `_`, `.` or `-`",
          st
        )

      failures(st) >= @max_failures ->
        raise_error(
          "#{call}: #{@max_failures} resource calls of this run failed; it makes no more",
          st
        )

      true ->
        :ok
    end
  end

  defp failures(st), do: :luerl.get_private(@failures, st)

  # `pcall` goes on with the state the error carries, so the count is kept
  # in the state raised with.
  defp failed(st), do: :luerl.put_private(@failures, failures(st) + 1, st)

  defp dry_run?(st) do
    case :luerl.get_private(@access, st) do
      %{dry_run?: true} -> true
      _other -> false
    end
  end

  defp tenant!(st) do
    case :luerl.get_private(@access, st) do
      %{tenant_id: tenant} when is_binary(tenant) ->
        tenant

      _none ->
        raise_error("resources: this script runs for no tenant, so it has no resources", st)
    end
  end

  defp key(nil), do: nil
  defp key(""), do: nil
  defp key(key) when is_binary(key), do: key
  defp key(key) when is_integer(key), do: Integer.to_string(key)
  defp key(key) when is_float(key) and trunc(key) == key, do: Integer.to_string(trunc(key))
  defp key(key) when is_float(key), do: Float.to_string(key)
  defp key(_key), do: :invalid

  defp describe(:unknown_resource, name), do: "no resource #{name} in this build"

  defp describe(:no_lookup_key, name),
    do: "resource #{name} has no lookup key, so its records cannot be looked up"

  defp describe(:unlicensed, _name), do: "the licence does not include resources"
  defp describe(:unsupported, _name), do: "this host does not serve resources"
  defp describe(_reason, name), do: "the #{name} call failed"

  defp raise_error(message, st),
    do: :luerl_lib.lua_error({:resource_error, "resource_error", message}, st)
end
