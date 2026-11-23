defmodule AlterneraProxy.Plugins.Script.ResourcesApi do
  @moduledoc """
  Lua's `resources` table (spec 069): a resource record read by its lookup
  key from a Script step, as the Resource lookup step reads it.

      resources.get("finance.vat_code", req.json.vat_code)  -- table or nil

  The record is a table of its public attributes (decimals and dates as
  text). A key with no record, or a nil or empty key, is `nil`: a script
  handles a miss inline. Any other failure (an unknown resource, one
  without a lookup key, a licence that does not include resources, a read
  that failed) stops the script with `{:resource_error, "resource_error",
  message}`, which the step fails with as an error of type
  `resource_error`, so a try can catch it by name (`Plugins.Script`).

  It reads through `AlterneraProxy.Plugin.Host.resource_get/3`, in the
  tenant the step runs for (the exchange's own, never a pipeline test
  run's private store tenant); the host checks the licence. A record
  larger than the script's string cap is refused before it is turned
  into Lua.
  """

  require Logger

  alias AlterneraProxy.Plugin.Host
  alias AlterneraProxy.Plugins.Script.Limits
  alias AlterneraProxy.Plugins.Script.Lua

  @access :resources_access

  @doc "Adds the `resources` table to a prepared state."
  @spec install(tuple()) :: tuple()
  def install(st) do
    {get, st} = :luerl.encode(&__MODULE__.lua_get/2, st)
    {table, st} = :luerl_heap.alloc_table([{"get", get}], st)
    {:ok, st} = :luerl.set_table_keys(["resources"], table, st)
    put_access(st, nil)
  end

  @doc "Sets the tenant one run reads in: `%{tenant_id: id}` or nil (no tenant)."
  @spec put_access(tuple(), map() | nil) :: tuple()
  def put_access(st, access), do: :luerl.put_private(@access, access, st)

  @doc false
  def lua_get([name, key | _rest], st) when is_binary(name) do
    tenant = tenant!(st)

    case key(key) do
      nil -> {[nil], st}
      :invalid -> raise_error("resources.get: the key must be text or a number", st)
      key -> read(tenant, name, key, st)
    end
  end

  def lua_get(_args, st), do: raise_error("expects resources.get(resource, key)", st)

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
          "Lua resources.get of #{name} in tenant #{tenant} failed: #{inspect(reason)}"
        )

        raise_error("resources.get: #{describe(reason, name)}", st)
    end
  end

  defp tenant!(st) do
    case :luerl.get_private(@access, st) do
      %{tenant_id: tenant} when is_binary(tenant) ->
        tenant

      _none ->
        raise_error("resources.get: this script runs for no tenant, so it has no resources", st)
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
  defp describe(_reason, name), do: "the #{name} lookup failed"

  defp raise_error(message, st),
    do: :luerl_lib.lua_error({:resource_error, "resource_error", message}, st)
end
