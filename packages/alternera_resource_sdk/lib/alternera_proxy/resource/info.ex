defmodule AlterneraProxy.Resource.Info do
  @moduledoc "Reads a resource's `alternera_resource` section and its identity."

  use Spark.InfoGenerator,
    extension: AlterneraProxy.Resource.Extension,
    sections: [:alternera_resource]

  @tenant_attribute :tenant_id

  @doc "The attribute every resource is scoped by: `:tenant_id`."
  @spec tenant_attribute() :: atom()
  def tenant_attribute, do: @tenant_attribute

  @doc "Whether the module is a resource of a resource package."
  @spec resource?(module()) :: boolean()
  def resource?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :__alternera_resource__, 0)
  end

  @doc "`%{package_id, resource_id, table, schema}` as `use AlterneraProxy.Resource` set them."
  @spec identity(module()) :: map()
  def identity(resource), do: resource.__alternera_resource__()

  @doc ~s|The resource's full name, `"<package id>.<resource id>"`.|
  @spec name(module()) :: String.t()
  def name(resource) do
    %{package_id: package, resource_id: id} = identity(resource)
    "#{package}.#{id}"
  end

  @doc "The display label."
  @spec label(module() | map()) :: String.t() | nil
  def label(resource), do: opt(resource, :label, nil)

  @doc "The one-sentence description, or `nil`."
  @spec description(module() | map()) :: String.t() | nil
  def description(resource), do: opt(resource, :description, nil)

  @doc "The grid columns, in order."
  @spec list_fields(module() | map()) :: [atom()]
  def list_fields(resource), do: opt(resource, :list_fields, []) || []

  @doc "The lookup key attribute, or `nil`."
  @spec lookup_key(module() | map()) :: atom() | nil
  def lookup_key(resource), do: opt(resource, :lookup_key, nil)

  @doc "The LiveComponent replacing the generated grid, or `nil`."
  @spec screen(module() | map()) :: module() | nil
  def screen(resource), do: opt(resource, :screen, nil)

  @default_cache_ttl_ms 60_000

  @doc """
  The lookup cache: `nil` when off, `%{ttl_ms: n}` when on (`cache true`
  means 60 000 ms). A setting the contract refuses reads as `nil`.
  """
  @spec cache(module() | map()) :: %{ttl_ms: pos_integer()} | nil
  def cache(resource) do
    case opt(resource, :cache, false) do
      true -> %{ttl_ms: @default_cache_ttl_ms}
      [ttl_ms: ttl] when is_integer(ttl) and ttl > 0 -> %{ttl_ms: ttl}
      _ -> nil
    end
  end

  @doc "The exposed JSON:API routes."
  @spec expose_api(module() | map()) :: [atom()]
  def expose_api(resource), do: Keyword.get(opt(resource, :expose, []) || [], :api, [])

  @doc "The action names exposed to the MCP tools."
  @spec expose_mcp(module() | map()) :: [atom()]
  def expose_mcp(resource), do: Keyword.get(opt(resource, :expose, []) || [], :mcp, [])

  defp opt(resource, name, default),
    do: Spark.Dsl.Extension.get_opt(resource, [:alternera_resource], name, default)
end
