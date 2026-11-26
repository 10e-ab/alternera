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

  @doc """
  The LiveComponent replacing the generated page, or `nil`: `ui`'s `screen`,
  else the section's own `screen` option.
  """
  @spec screen(module() | map()) :: module() | nil
  def screen(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:alternera_resource, :ui], :screen, nil) ||
      opt(resource, :screen, nil)
  end

  @typedoc "What `ui/1` returns: the resource's own UI, by kind."
  @type ui :: %{
          screen: module() | nil,
          form: module() | nil,
          cells: %{atom() => module()},
          fields: %{atom() => module()},
          panels: [AlterneraProxy.Resource.Extension.Panel.t()],
          actions: [AlterneraProxy.Resource.Extension.Action.t()],
          views: [AlterneraProxy.Resource.Extension.View.t()],
          workbench_items: [AlterneraProxy.Resource.Extension.Surface.t()]
        }

  @doc "The resource's own UI, from `alternera_resource`'s `ui` section."
  @spec ui(module() | map()) :: ui()
  def ui(resource) do
    entities = Spark.Dsl.Extension.get_entities(resource, [:alternera_resource, :ui])
    of = fn struct -> Enum.filter(entities, &is_struct(&1, struct)) end

    %{
      screen: screen(resource),
      form: Spark.Dsl.Extension.get_opt(resource, [:alternera_resource, :ui], :form, nil),
      cells: Map.new(of.(AlterneraProxy.Resource.Extension.Cell), &{&1.field, &1.module}),
      fields: Map.new(of.(AlterneraProxy.Resource.Extension.Field), &{&1.attribute, &1.module}),
      panels: of.(AlterneraProxy.Resource.Extension.Panel),
      actions: of.(AlterneraProxy.Resource.Extension.Action),
      views: of.(AlterneraProxy.Resource.Extension.View),
      workbench_items: of.(AlterneraProxy.Resource.Extension.Surface)
    }
  end

  @doc """
  A package's own pages and Workbench items, from its domain's
  `alternera_ui` section: `%{pages: [...], workbench_items: [...]}`.
  """
  @spec package_ui(module()) :: %{
          pages: [AlterneraProxy.Resource.Extension.Surface.t()],
          workbench_items: [AlterneraProxy.Resource.Extension.Surface.t()]
        }
  def package_ui(domain) do
    entities = Spark.Dsl.Extension.get_entities(domain, [:alternera_ui])

    %{
      pages: Enum.filter(entities, &(&1.kind == :page)),
      workbench_items: Enum.filter(entities, &(&1.kind == :workbench_item))
    }
  end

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

  @route_kinds [:index, :get, :post, :patch, :delete]

  @doc "The JSON:API route kinds in `expose api:` (`:index`, `:get`, `:post`, `:patch`, `:delete`)."
  @spec expose_routes(module() | map()) :: [atom()]
  def expose_routes(resource), do: Enum.filter(expose_api(resource), &(&1 in @route_kinds))

  @doc "The generic actions in `expose api:`, each served as a route of its own."
  @spec expose_api_actions(module() | map()) :: [atom()]
  def expose_api_actions(resource), do: Enum.reject(expose_api(resource), &(&1 in @route_kinds))

  @doc "The generic actions that change nothing (`read_only_actions`)."
  @spec read_only_actions(module() | map()) :: [atom()]
  def read_only_actions(resource), do: opt(resource, :read_only_actions, []) || []

  @doc "The action names exposed to the MCP tools."
  @spec expose_mcp(module() | map()) :: [atom()]
  def expose_mcp(resource), do: Keyword.get(opt(resource, :expose, []) || [], :mcp, [])

  @typedoc "A reference named by its destination's lookup key (`Transformers.AddReferenceKeys`)."
  @type reference_key :: %{
          relationship: atom(),
          attribute: atom(),
          destination: module(),
          key: atom(),
          field: atom(),
          type: term(),
          constraints: keyword()
        }

  @doc """
  The `belongs_to` references whose destination has a lookup key, each
  with `field`, the calculation and argument (`<relationship>_<key>`) that
  name the record by that key outside the proxy in place of `attribute`.
  """
  @spec reference_keys(module()) :: [reference_key()]
  def reference_keys(resource),
    do: Spark.Dsl.Extension.get_persisted(resource, :alternera_reference_keys, [])

  defp opt(resource, name, default),
    do: Spark.Dsl.Extension.get_opt(resource, [:alternera_resource], name, default)
end
