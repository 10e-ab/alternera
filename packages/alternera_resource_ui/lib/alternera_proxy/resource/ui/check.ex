defmodule AlterneraProxy.Resource.UI.Check do
  @moduledoc """
  Whether a package's declared UI modules are what their declarations
  say: each one compiled, `use AlterneraProxy.Resource.UI` with the kind its
  place needs, at a contract version the proxy speaks; each handler exports
  `handle_action/4`, each `visible` function exists. The SDK's verifier
  cannot see this (a module named in a declaration compiles later), so the
  proxy checks it at boot and the contract kit in a package's tests.
  """

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.UI

  @doc "The problems with `domain`'s UI declarations, as sentences; `[]` when none."
  @spec problems(module()) :: [String.t()]
  def problems(domain) do
    package = Info.package_ui(domain)

    package_problems =
      for surface <- package.pages ++ package.workbench_items,
          problem <- kind(surface.module, [:surface], "#{surface.kind} #{inspect(surface.id)}"),
          do: "#{inspect(domain)}: #{problem}"

    resource_problems =
      for resource <- Ash.Domain.Info.resources(domain),
          Spark.Dsl.is?(resource, Ash.Resource),
          problem <- resource_problems(resource),
          do: "#{inspect(resource)}: #{problem}"

    package_problems ++ resource_problems
  end

  @doc false
  def resource_problems(resource) do
    ui = Info.ui(resource)

    Enum.concat([
      if(ui.screen, do: kind(ui.screen, [:surface], "screen"), else: []),
      if(ui.form, do: kind(ui.form, [:component], "form"), else: []),
      Enum.flat_map(ui.cells, fn {f, m} -> kind(m, [:slot], "cell #{inspect(f)}") end),
      Enum.flat_map(ui.fields, fn {f, m} -> kind(m, [:slot], "field #{inspect(f)}") end),
      Enum.flat_map(ui.panels, &kind(&1.module, [:component], "panel #{inspect(&1.id)}")),
      Enum.flat_map(ui.views, &kind(&1.module, [:component], "view #{inspect(&1.id)}")),
      Enum.flat_map(
        ui.workbench_items,
        &kind(&1.module, [:surface], "workbench_item #{inspect(&1.id)}")
      ),
      Enum.flat_map(ui.actions, &action_problems/1)
    ])
  end

  defp action_problems(action) do
    handler =
      if action.handler,
        do: kind(action.handler, [:handler], "action #{inspect(action.id)}'s handler"),
        else: []

    visible =
      case action.visible do
        {module, function} ->
          if Code.ensure_loaded?(module) and function_exported?(module, function, 2),
            do: [],
            else: [
              "action #{inspect(action.id)}'s visible: #{inspect(module)}.#{function}/2 does not exist"
            ]

        nil ->
          []
      end

    handler ++ visible
  end

  defp kind(module, kinds, what) do
    case UI.kind(module) do
      {:ok, %{kind: kind, version: version}} ->
        cond do
          kind not in kinds ->
            [
              "#{what}: #{inspect(module)} is a #{kind}, it must be " <>
                Enum.map_join(kinds, " or ", &"`use AlterneraProxy.Resource.UI, #{inspect(&1)}`")
            ]

          version > UI.version() ->
            [
              "#{what}: #{inspect(module)} needs contract version #{version}, the proxy speaks #{UI.version()}"
            ]

          kind == :handler and not function_exported?(module, :handle_action, 4) ->
            ["#{what}: #{inspect(module)} does not define handle_action/4"]

          true ->
            []
        end

      :error ->
        [
          "#{what}: #{inspect(module)} does not exist or does not " <>
            "`use AlterneraProxy.Resource.UI`"
        ]
    end
  end
end
