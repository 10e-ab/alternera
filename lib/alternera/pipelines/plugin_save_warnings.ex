defmodule Alternera.Pipelines.PluginSaveWarnings do
  @moduledoc """
  The warnings plugins give about their steps when a pipeline is saved
  (`c:Alternera.Plugin.save_warnings/2`): what only the plugin's
  outside world can tell, such as a Camel plugin host's check of the routes
  a step holds. Each enabled step whose settings (with the direction its
  section gives them, as the runner prepares them) its plugin's `init/1`
  takes is asked, all at once, and a step that has not answered within
  6 s gives a warning saying so instead of holding the save up. A draft
  checked on every edit leaves these checks out
  (`Pipelines.Validation`'s `plugin_checks: false`).

  A warning starts "Step <id>:", so the Text layout marks the step's line.
  """

  require Logger

  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Plugin

  @timeout_ms 6_000

  @doc "The warnings for the steps among `lists` (sections by name), for `tenant_id`."
  @spec warnings(%{String.t() => list()}, term()) :: [String.t()]
  def warnings(lists, tenant_id) do
    steps = steps(lists)

    steps
    |> Task.async_stream(
      fn {id, module, settings} ->
        {id, Plugin.save_warnings(module, settings, %{tenant_id: tenant_id})}
      end,
      # All at once, so the timeout, counted from each task's start,
      # bounds the whole save rather than each of several rounds.
      max_concurrency: max(length(steps), 1),
      timeout: @timeout_ms,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Enum.zip(steps)
    |> Enum.flat_map(fn
      {{:ok, {id, warnings}}, _step} ->
        Enum.map(warnings, &"Step #{id}: #{&1}")

      {{:exit, reason}, {id, module, _settings}} ->
        Logger.warning(
          "#{inspect(module)} save warnings for step #{id} gave no answer: #{inspect(reason)}"
        )

        ["Step #{id}: could not be checked within #{div(@timeout_ms, 1000)} s"]
    end)
  end

  defp steps(lists) do
    for section <- Flow.keys(),
        {node, _path} <- Node.flatten(Flow.get(lists, section), section, skip_disabled: true),
        is_map(node),
        Node.type(node) == :step,
        not Node.disabled?(node),
        plugin = Node.step_kind(node),
        is_binary(plugin),
        {:ok, module} <- [PluginRegistry.fetch(plugin)],
        function_exported?(module, :save_warnings, 2),
        # Stored steps name no direction: the section gives it, as the
        # runner does, or a plugin that needs one refuses them here.
        settings = Flow.with_section_direction(Node.settings(node), section),
        match?({:ok, _opts}, module.init(settings)),
        do: {Node.id(node) || plugin, module, settings}
  end
end
