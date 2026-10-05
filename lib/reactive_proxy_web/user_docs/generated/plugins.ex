defmodule ReactiveProxyWeb.UserDocs.Generated.Plugins do
  @moduledoc """
  The `reference-plugins` page of the user guide: every plugin installed in
  `ReactiveProxy.Plugins`, with its id, display name, description, licence
  feature and the phases it implements — emitted as Markdown at compile time
  and built by `ReactiveProxyWeb.UserDocs` like a written page.

  It lists `ReactiveProxy.Plugins.all/0`, not `available/0`: the page is
  compiled once for every installation, so a gated plugin gets a ` [pro]`
  heading, which the Free edition leaves out and the licensable edition
  shows with a badge.
  """

  alias ReactiveProxyWeb.UserDocs.Generated.Markdown

  # The order a step's phases run in for one exchange.
  @phases [
    {:request, 3, "request head"},
    {:request_body, 3, "request body"},
    {:response, 3, "response head"},
    {:response_body, 3, "response body"}
  ]

  @doc "The complete page, front matter included."
  @spec markdown() :: String.t()
  def markdown do
    Markdown.front_matter(
      title: "Plugins",
      section: "Reference",
      order: 50,
      summary: "Every plugin a pipeline step can use, with its id and what it changes."
    ) <>
      """
      A pipeline step names a plugin by its id and holds that plugin's
      settings; see [Pipelines](pipelines.md) for how steps run. The plugin
      checks a step's settings on every write, from the editor, the JSON:API,
      MCP or an import, and a step it refuses is not saved. The id is what
      an exported pipeline and the `steps` field of the APIs carry.

      A plugin runs in the phases listed for it, and a step only in those
      its settings ask for: a Rewrite or Transform step runs on the side its
      `direction` names. A body phase runs only on a body the proxy can hold
      within the tenant's limits.

      """ <> Enum.map_join(ReactiveProxy.Plugins.all(), "\n", &section/1)
  end

  @doc "The phases `plugin` implements, in the order they run (e.g. `[\"request head\"]`)."
  @spec phases(module()) :: [String.t()]
  def phases(plugin) do
    Code.ensure_compiled!(plugin)
    for {fun, arity, label} <- @phases, function_exported?(plugin, fun, arity), do: label
  end

  defp section(plugin) do
    meta = plugin.__plugin__()
    marker = if meta.feature, do: " [pro]", else: ""
    feature = if meta.feature, do: Markdown.code(meta.feature), else: "none"

    "## #{meta.name}#{marker}\n\n" <>
      meta.description <>
      "\n\n" <>
      Markdown.table(["Id", "Licence feature", "Phases"], [
        [Markdown.code(meta.id), feature, Enum.join(phases(plugin), ", ")]
      ])
  end
end
