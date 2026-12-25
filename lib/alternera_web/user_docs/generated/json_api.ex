defmodule AlterneraWeb.UserDocs.Generated.JsonApi do
  @moduledoc """
  The `reference-json-api` page of the user guide: every JSON:API route of
  the domains `AlterneraWeb.AshJsonApiRouter` mounts, grouped by domain
  and resource (`AshJsonApi.Resource.Info.routes/1`). Emitted as Markdown at
  compile time and built by `AlterneraWeb.UserDocs`. Contract:
  `specs/039-user-guide-full/contracts/generated-reference.md`.
  """

  alias AlterneraWeb.UserDocs.Generated.Markdown
  alias AlterneraWeb.UserDocs.Omitted

  @domain_titles %{
    Alternera.Accounts => "Accounts",
    Alternera.Proxy => "Proxy",
    Alternera.SSL => "SSL",
    Alternera.Pipelines => "Pipelines",
    Alternera.Testing => "Testing",
    Alternera.Observatory => "Observatory",
    Alternera.Specs => "Specs",
    Alternera.Intakes => "Requests",
    Alternera.Work => "Tasks",
    Alternera.Conversations => "Conversations and documents",
    Alternera.Landscape => "Systems and people",
    Alternera.Alerts => "Alerts",
    Alternera.Mcp => "Operations"
  }

  @doc "The heading a domain renders under."
  @spec domain_title(module()) :: String.t()
  def domain_title(domain) do
    Map.get_lazy(@domain_titles, domain, fn -> domain |> Module.split() |> List.last() end)
  end

  @doc "The complete page, front matter included."
  @spec markdown() :: String.t()
  def markdown do
    domains = AlterneraWeb.AshJsonApiRouter.domains()

    Markdown.front_matter(
      title: "JSON:API routes",
      section: "Reference",
      order: 30,
      summary: "Every JSON:API route by domain and resource."
    ) <>
      """
      The JSON:API is mounted under `/api/json` (and `/api`); every path
      below is relative to that prefix. [The API page](api.md) covers
      authentication and the query conventions; this list is generated from
      the resources' `json_api` blocks. An OpenAPI document of the same
      routes is served at `/api/json/open_api`.

      """ <>
      Enum.map_join(domains, "", &domain_section/1)
  end

  defp domain_section(domain) do
    if Omitted.omitted?({:json_api_domain, domain}), do: "", else: resources_section(domain)
  end

  defp resources_section(domain) do
    # A resource two domains list (Testing.Test) renders under its own.
    resources =
      for resource <- Ash.Domain.Info.resources(domain),
          Ash.Resource.Info.domain(resource) == domain,
          AshJsonApi.Resource in Spark.extensions(resource),
          AshJsonApi.Resource.Info.routes(resource) != [],
          not Omitted.omitted?({:json_api_resource, resource}),
          do: resource

    resources = Enum.sort_by(resources, &AshJsonApi.Resource.Info.type/1)

    case resources do
      [] ->
        ""

      resources ->
        "## #{domain_title(domain)}\n\n" <> Enum.map_join(resources, "", &resource_section/1)
    end
  end

  defp resource_section(resource) do
    type = AshJsonApi.Resource.Info.type(resource)

    rows =
      resource
      |> AshJsonApi.Resource.Info.routes()
      |> Enum.sort_by(&{&1.route, method_order(&1.method)})
      |> Enum.map(fn route ->
        [
          Markdown.code(route.method |> to_string() |> String.upcase()),
          Markdown.code(route.route),
          Markdown.code(route.action),
          route_description(resource, route)
        ]
      end)

    "### #{type}\n\n" <>
      "Resource `#{inspect(resource)}`.\n\n" <>
      Markdown.table(["Method", "Path", "Action", "Description"], rows)
  end

  defp route_description(resource, route) do
    case Ash.Resource.Info.action(resource, route.action) do
      %{description: description} when is_binary(description) and description != "" -> description
      _ -> route_kind(route.type)
    end
  end

  defp route_kind(:index), do: "List records"
  defp route_kind(:get), do: "Fetch one record"
  defp route_kind(:post), do: "Create a record"
  defp route_kind(:patch), do: "Update a record"
  defp route_kind(:delete), do: "Delete a record"

  defp route_kind(other),
    do: other |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp method_order(:get), do: 0
  defp method_order(:post), do: 1
  defp method_order(:patch), do: 2
  defp method_order(:put), do: 3
  defp method_order(:delete), do: 4
  defp method_order(_), do: 5
end
