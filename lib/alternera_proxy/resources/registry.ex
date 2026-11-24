defmodule AlterneraProxy.Resources.Registry do
  @moduledoc """
  The resources this build hosts: one entry per resource of every resource
  package listed under `config :alternera_proxy, :resource_domains` (spec 069,
  research R6), in the order the packages are listed.

  The list is read at compile time, like `Pipelines.PluginRegistry`'s
  `:plugins`: the router and the user guide are built from it, so a release
  whose runtime list differs is refused at boot (`check_build!/1`).
  `check_configured!/1` refuses a module that is not a resource package, one
  written against another major of the resource contract, and a package id
  or a resource name that is taken. `AlterneraProxy.Application` runs both.
  """

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.UI.Check

  @configured Application.compile_env(:alternera_proxy, :resource_domains, [])

  @typedoc "A hosted resource; see `data-model.md` § Registry entry."
  @type entry :: %{
          name: String.t(),
          package_id: String.t(),
          resource_id: String.t(),
          module: module(),
          domain: module(),
          label: String.t(),
          description: String.t() | nil,
          list_fields: [atom()],
          lookup_key: atom() | nil,
          expose: %{api: [atom()], mcp: [atom()]},
          screen: module() | nil,
          ui: AlterneraProxy.Resource.Info.ui(),
          cache: %{ttl_ms: pos_integer()} | nil,
          version_module: module()
        }

  @doc "The resource domains this build was compiled with, in order."
  @spec domains() :: [module()]
  def domains, do: @configured

  @doc "Every hosted resource, packages in configured order, resources in domain order."
  @spec all() :: [entry()]
  def all do
    case :persistent_term.get({__MODULE__, :entries}, nil) do
      nil ->
        entries = entries(@configured)
        :persistent_term.put({__MODULE__, :entries}, entries)
        entries

      entries ->
        entries
    end
  end

  @doc ~s|The entry for `"<package id>.<resource id>"`, or `nil`.|
  @spec get(String.t()) :: entry() | nil
  def get(name) when is_binary(name), do: Enum.find(all(), &(&1.name == name))

  @doc "The entries `domains` hold; `all/0` is this for the configured domains."
  @spec entries([module()]) :: [entry()]
  def entries(domains) do
    for domain <- domains, resource <- resources(domain), do: entry(domain, resource)
  end

  @doc """
  Checks the configured domains (by default `:resource_domains` at run
  time). Raises on a module that is not a resource package, one written
  against another major of the resource contract, a package id or
  resource name used twice, or a declared UI module that is not the kind
  its declaration needs (`AlterneraProxy.Resource.UI.Check`).
  """
  @spec check_configured!([module()]) :: :ok
  def check_configured!(domains \\ configured()) do
    Enum.each(domains, &check_package!/1)

    ids = Enum.map(domains, & &1.__resource_package__().id)

    case ids -- Enum.uniq(ids) do
      [] ->
        :ok

      taken ->
        raise ArgumentError,
              "resource packages under :alternera_proxy, :resource_domains reuse the package ids " <>
                inspect(Enum.uniq(taken))
    end

    names = domains |> entries() |> Enum.map(& &1.name)

    case names -- Enum.uniq(names) do
      [] ->
        :ok

      taken ->
        raise ArgumentError,
              "resource packages under :alternera_proxy, :resource_domains reuse the resource names " <>
                inspect(Enum.uniq(taken))
    end
  end

  @doc """
  Checks that the runtime `:resource_domains` are the ones this build was
  compiled with. Raises on a difference.
  """
  @spec check_build!([module()]) :: :ok
  def check_build!(runtime \\ configured()) do
    # Through Enum.to_list/1: compared to the compile-time list directly, the
    # type checker narrows the argument to that list's type.
    if Enum.to_list(runtime) == @configured do
      :ok
    else
      raise ArgumentError,
            "resource packages configured under :alternera_proxy, :resource_domains differ from " <>
              "the ones this build was compiled with (#{inspect(runtime)} against " <>
              "#{inspect(@configured)}); set the key in config/plugins.exs and rebuild"
    end
  end

  defp check_package!(domain) do
    check_contract!(domain)

    case Check.problems(domain) do
      [] ->
        :ok

      problems ->
        raise ArgumentError,
              "the UI of resource package #{inspect(domain)} does not hold together:\n  " <>
                Enum.join(problems, "\n  ")
    end
  end

  defp check_contract!(domain) do
    unless Code.ensure_loaded?(domain) and function_exported?(domain, :__resource_package__, 0) do
      raise ArgumentError,
            "#{inspect(domain)} under :alternera_proxy, :resource_domains is not a resource " <>
              "package (use AlterneraProxy.Resource.Domain)"
    end

    current = AlterneraProxy.Resource.sdk_version()

    case domain.__resource_package__() do
      %{sdk: ^current} ->
        :ok

      %{sdk: other} ->
        raise ArgumentError,
              "#{inspect(domain)} is written against resource contract #{other}; this proxy " <>
                "implements #{current}"
    end
  end

  defp resources(domain),
    do: domain |> Ash.Domain.Info.resources() |> Enum.filter(&Info.resource?/1)

  defp entry(domain, resource) do
    %{package_id: package, resource_id: id} = Info.identity(resource)

    %{
      name: "#{package}.#{id}",
      package_id: package,
      resource_id: id,
      module: resource,
      domain: domain,
      label: Info.label(resource),
      description: Info.description(resource),
      list_fields: Info.list_fields(resource),
      lookup_key: Info.lookup_key(resource),
      expose: %{api: Info.expose_api(resource), mcp: Info.expose_mcp(resource)},
      screen: Info.screen(resource),
      ui: Info.ui(resource),
      cache: Info.cache(resource),
      version_module: AshPaperTrail.Resource.Info.version_resource(resource)
    }
  end

  defp configured, do: Application.get_env(:alternera_proxy, :resource_domains, [])
end
