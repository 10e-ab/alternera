defmodule Mix.Tasks.Alternera.Surfaces do
  @shortdoc "Lists which of the API, MCP and UI reach each resource action"

  @moduledoc """
  Prints the inventory of the product's surfaces as Markdown
  (`AlterneraWeb.SurfaceInventory`): per Ash domain and resource, each
  action with its JSON:API routes, the MCP tools and the LiveViews that
  reach it, then the MCP tools by module and the plain controller routes
  under `/api`.

      mix alternera.surfaces
      mix alternera.surfaces --summary
      mix alternera.surfaces --gaps
      mix alternera.surfaces --domain Specs

  `--summary` prints the counts alone, `--gaps` only the actions a tool or
  a LiveView reaches and no JSON:API route does, `--domain` one domain.
  What reaches an action is worked out from the compiled code and can miss
  a call or name one never made; the module's documentation says how.
  """

  use Boundary, classify_to: AlterneraWeb

  use Mix.Task

  alias AlterneraWeb.SurfaceInventory

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [summary: :boolean, gaps: :boolean, domain: :string])

    if rest != [] or invalid != [],
      do: Mix.raise("unknown arguments #{inspect(rest ++ invalid)}\n\n" <> @moduledoc)

    Mix.Task.run("app.config")

    actions = Enum.filter(SurfaceInventory.actions(), &shown?(&1, opts))

    summary(actions)

    unless opts[:summary] do
      actions(actions)

      unless opts[:gaps] || opts[:domain] do
        tools()
        controllers()
      end
    end
  end

  defp shown?(row, opts) do
    (is_nil(opts[:domain]) or short(row.domain) == opts[:domain]) and
      (!opts[:gaps] or (row.routes == [] and (row.tools != [] or row.live_views != [])))
  end

  defp summary(actions) do
    line("# Surface inventory\n")
    line("MCP tools: #{length(SurfaceInventory.tools())}. ")
    line("Plain controller routes under /api: #{length(SurfaceInventory.controller_routes())}.\n")

    line(
      "| Domain | Routed | Resources | Actions | with a route | reached by MCP | MCP, no route |"
    )

    line("|---|---|---|---|---|---|---|")

    for {domain, rows} <- Enum.group_by(actions, & &1.domain) do
      cells = [
        short(domain),
        if(domain in SurfaceInventory.routed_domains(), do: "yes", else: "no"),
        rows |> Enum.uniq_by(& &1.resource) |> length(),
        length(rows),
        Enum.count(rows, &(&1.routes != [])),
        Enum.count(rows, &(&1.tools != [])),
        Enum.count(rows, &(&1.tools != [] and &1.routes == []))
      ]

      line("| " <> Enum.join(cells, " | ") <> " |")
    end
  end

  defp actions(actions) do
    for {domain, rows} <- Enum.group_by(actions, & &1.domain) do
      line("\n## #{short(domain)}")

      for {resource, rows} <- Enum.group_by(rows, & &1.resource) do
        line("\n### #{short(resource)}\n")
        line("| Action | Type | API routes | MCP tools | LiveViews |")
        line("|---|---|---|---|---|")

        for row <- rows do
          line(
            "| `#{row.action}` | #{row.type} | #{Enum.join(row.routes, "<br>")} | " <>
              "#{Enum.join(row.tools, ", ")} | #{Enum.map_join(row.live_views, ", ", &short/1)} |"
          )
        end
      end
    end
  end

  defp tools do
    line("\n## MCP tools by module\n")

    for {module, tools} <- Enum.group_by(SurfaceInventory.tools(), & &1.module),
        do:
          line("- #{short(module)} (#{length(tools)}): #{Enum.map_join(tools, ", ", & &1.name)}")
  end

  defp controllers do
    line("\n## Plain controller routes\n")

    for {verb, path, controller, action} <- SurfaceInventory.controller_routes(),
        do: line("- #{verb} #{path} (#{short(controller)}.#{action})")
  end

  defp short(module) do
    case Module.split(module) do
      [_root] -> inspect(module)
      [_root | rest] -> Enum.join(rest, ".")
    end
  end

  defp line(text), do: Mix.shell().info(text)
end
