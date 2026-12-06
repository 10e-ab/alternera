defmodule AlterneraWeb.UserDocs.ResourcePages do
  @moduledoc """
  The pages resource packages (spec 069) bring to the user guide, one per
  package, slug `resource-<package id>`, in the Resource packages section
  and gated by the `resources` licence.

  A page is the package's own written page, when its domain declares one
  (`use Alternera.Resource.Domain, docs: "…"`, embedded in
  `__resource_package__/0`), followed by a reference generated from the
  definitions: per resource its fields (type, limits, required, unique,
  description), lookup key, references, lookup cache, REST routes and MCP
  actions. A package without a written page gets the reference alone,
  under front matter generated here. The written page follows the rules of
  every written page, with `section: Resource packages`; it cannot name
  `licensed`, which the page always is.

  Each resource's reference opens with an h3 of its label.
  `UserDocs.resource_path/1`, which the resource's screen links to, names
  the first heading of that label:
  the written page's own section on the resource when it has one (the
  reference's heading then gets the `-1` id), else the reference.
  """

  alias Alternera.Resource.Info, as: SdkInfo
  alias Alternera.Resources.Registry
  alias AlterneraWeb.UserDocs.{Builder, Page}
  alias AlterneraWeb.UserDocs.Generated.Markdown
  alias Ash.Resource.Info, as: ResourceInfo

  @section "Resource packages"
  @route_kinds [:index, :get, :post, :patch, :delete]

  @doc "The slug of package `package_id`'s page."
  @spec slug(String.t()) :: String.t()
  def slug(package_id), do: "resource-" <> package_id

  @doc "The pages of the packages of `domains`, in their order."
  @spec pages([module()]) :: [Page.t()]
  def pages(domains) do
    domains
    |> Registry.entries()
    |> Enum.chunk_by(& &1.package_id)
    |> Enum.with_index()
    |> Enum.map(fn {[first | _] = entries, index} -> page(first.domain, entries, index) end)
  end

  # ---- The page ----------------------------------------------------------------

  defp page(domain, entries, index) do
    %{id: id, docs: docs} = domain.__resource_package__()
    slug = slug(id)
    reference = reference(entries)

    page =
      case docs do
        nil ->
          Builder.build_page_from_string(
            slug,
            generated_front_matter(id, entries, index) <> reference
          )

        written ->
          written = String.replace(written, "\r\n", "\n")

          %{
            Builder.build_plugin_page(slug, gated(written, slug) <> "\n" <> reference)
            | external: Page.external_module?(domain)
          }
      end

    if page.section != @section do
      raise ArgumentError, "resource package page #{slug}: section must be #{inspect(@section)}"
    end

    page
  end

  defp generated_front_matter(id, entries, index) do
    Markdown.front_matter(
      title: "#{package_title(id)} resources",
      section: @section,
      order: 100 + index,
      summary:
        "The resources the #{id} package defines: " <>
          Enum.map_join(entries, ", ", & &1.label) <> "."
    )
    |> String.replace("---\n", "---\nlicensed: resources\n", global: false)
  end

  defp package_title(id), do: id |> String.replace("_", " ") |> String.capitalize()

  # The page is gated by the licence whatever its front matter says: one
  # that names `licensed` itself is refused.
  defp gated(markdown, slug) do
    if markdown =~ ~r/\A---\n(?:(?!---\n).*\n)*licensed:/ do
      raise ArgumentError,
            "resource package page #{slug}: the resources licence gates it, so the page cannot name `licensed`"
    end

    String.replace(markdown, "---\n", "---\nlicensed: resources\n", global: false)
  end

  # ---- The reference -----------------------------------------------------------

  defp reference(entries) do
    """
    ## Reference

    What the definitions say about each resource of this package: its
    fields, what makes a record unique, what it refers to, and where it is
    reachable. Every record belongs to one tenant; see
    [Resources](resources.md) for the page, history and CSV.

    """ <> Enum.map_join(entries, "\n", &resource/1)
  end

  defp resource(entry) do
    module = entry.module

    "### #{entry.label}\n\n" <>
      Markdown.code(entry.name) <>
      if(entry.description, do: ": #{entry.description}", else: "") <>
      "\n\n" <>
      Markdown.table(
        ["Field", "Type", "Required", "Description"],
        Enum.map(fields(module), &field_row(&1, module))
      ) <>
      facts(entry)
  end

  # Public attributes, the primary key first.
  defp fields(module) do
    [pk] = ResourceInfo.primary_key(module)

    module
    |> ResourceInfo.public_attributes()
    |> Enum.sort_by(&(&1.name != pk))
  end

  defp field_row(attribute, module) do
    reference = Enum.find(belongs_to(module), &(&1.source_attribute == attribute.name))

    type =
      case reference do
        nil -> type_text(attribute)
        rel -> "reference to #{label_of(rel.destination)}"
      end

    [
      Markdown.code(attribute.name),
      type,
      if(attribute.allow_nil? or attribute.primary_key?, do: "no", else: "yes"),
      # A reference's attribute is declared by its `belongs_to`, which is
      # where its description sits.
      attribute.description || (reference && reference.description) || ""
    ]
  end

  defp type_text(attribute) do
    base = Markdown.type_name(attribute.type, [])
    limits = limits(attribute.constraints || [])
    if limits == [], do: base, else: base <> " (" <> Enum.join(limits, ", ") <> ")"
  end

  defp limits(constraints) do
    Enum.flat_map(constraints, fn
      {:min, value} when not is_nil(value) ->
        ["at least #{value}"]

      {:max, value} when not is_nil(value) ->
        ["at most #{value}"]

      {:min_length, value} when not is_nil(value) ->
        ["at least #{value} characters"]

      {:max_length, value} when not is_nil(value) ->
        ["at most #{value} characters"]

      {:match, %Regex{} = regex} ->
        ["matching " <> Markdown.code(Regex.source(regex))]

      # How Spark stores a `match:` regex in compiled DSL.
      {:match, {Spark.Regex, :cache, [source | _]}} ->
        ["matching " <> Markdown.code(source)]

      {:one_of, values} when is_list(values) ->
        ["one of " <> Enum.map_join(values, ", ", &Markdown.code/1)]

      _other ->
        []
    end)
  end

  defp facts(entry) do
    module = entry.module

    [
      {"Lookup key", lookup_text(entry)},
      {"Unique", unique_text(module)},
      {"Refers to", refers_text(module)},
      {"Lookups cached", cache_text(entry.cache)},
      {"REST", rest_text(entry)},
      {"MCP actions", mcp_text(entry)}
    ]
    |> Enum.map_join("", fn {label, text} -> "- **#{label}:** #{text}\n" end)
  end

  defp lookup_text(%{lookup_key: nil}),
    do: "none, so a pipeline or a script cannot look its records up"

  defp lookup_text(%{lookup_key: key}),
    do: Markdown.code(key) <> ": a Resource lookup step, Lua and a CSV import find a record by it"

  defp unique_text(module) do
    module
    |> ResourceInfo.identities()
    |> Enum.reject(&(&1.name == :alternera_tenant_key))
    |> case do
      [] -> "nothing beyond the id"
      identities -> Enum.map_join(identities, "; ", &keys_text(&1.keys)) <> " within the tenant"
    end
  end

  defp keys_text(keys), do: Enum.map_join(keys, " with ", &Markdown.code/1)

  defp refers_text(module) do
    case belongs_to(module) do
      [] ->
        "nothing"

      rels ->
        Enum.map_join(rels, "; ", fn rel ->
          "#{label_of(rel.destination)} by #{Markdown.code(rel.source_attribute)}"
        end) <> ", within the tenant; a record others refer to cannot be deleted"
    end
  end

  defp cache_text(nil), do: "no, each lookup reads the database"

  defp cache_text(%{ttl_ms: ms}),
    do: "yes, for at most #{div(ms, 1000)} seconds; a change reaches every node at once"

  defp rest_text(%{expose: %{api: []}}), do: "none"

  defp rest_text(entry) do
    # The base once, then the methods: a full path per route is wider than
    # the page. `DocsLive` fills `/tenants/{tenant}` with the reader's
    # current tenant, in code as in links, so the path can be copied as is.
    base =
      "/api/json/tenants/#{Builder.tenant_placeholder()}/resources/" <>
        "#{entry.package_id}/#{entry.resource_id}"

    routes =
      @route_kinds
      |> Enum.filter(&(&1 in entry.expose.api))
      |> Enum.map_join(", ", fn
        :index -> Markdown.code("GET")
        :get -> Markdown.code("GET /{id}")
        :post -> Markdown.code("POST")
        :patch -> Markdown.code("PATCH /{id}")
        :delete -> Markdown.code("DELETE /{id}")
      end)

    # The API takes an API key, not the browser's session, so a link to a
    # route itself would answer 401; Swagger UI, opened at the resource's
    # tag, is where the reader authorizes and tries them.
    "#{routes} on #{Markdown.code(base)}; " <>
      "[try them in the API browser](/api/json/swaggerui#/#{entry.name})"
  end

  defp mcp_text(%{expose: %{mcp: []}}), do: "none"
  defp mcp_text(entry), do: Enum.map_join(entry.expose.mcp, ", ", &Markdown.code/1)

  defp belongs_to(module),
    do: module |> ResourceInfo.relationships() |> Enum.filter(&(&1.type == :belongs_to))

  defp label_of(module), do: SdkInfo.label(module) || inspect(module)
end
