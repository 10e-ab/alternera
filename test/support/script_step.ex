defmodule AlterneraProxy.ScriptStep do
  @moduledoc """
  Runs a Script step in a test the way the runner runs one: through
  `Plugin.CallAdapter` with the step's signature, its own body in the view's slot
  for its phase. `init/1` prepares settings as `Plugins.Script.init/1` does
  and keeps them beside the opts, so `run/4` can derive the signature.

  `run/4` gives the result as the runner then holds it, for a body phase:
  `{:ok, new_body, summary}` or `{:ok, new_body, summary, extras}`, the
  step's write of its own whole body applied, its other writes in
  `extras.writes`, its content type in `extras.content_type`, its outputs
  in `extras.values` when they are more than the new body. Any other
  result, and a head phase's, comes back as `Plugin.CallAdapter` gave it.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugins.Script

  @doc "Prepared settings, the settings kept beside them under `:settings`."
  def init(settings) do
    with {:ok, opts} <- Script.init(settings), do: {:ok, Map.put(opts, :settings, settings)}
  end

  @doc "`init/1`, raising on settings it refuses."
  def init!(settings) do
    {:ok, opts} = init(settings)
    opts
  end

  @doc """
  Runs the step on `message` (a body, or nil in a head phase) in
  `context.phase`; `limits` replace the sandbox's heap and time limits.
  """
  def run(message, %{settings: settings} = opts, context, limits \\ []) do
    # A body phase is the step's own body's.
    phase =
      case Map.get(context, :phase, :response_body) do
        body when body in [:request_body, :response_body] -> Location.own_body(opts.direction)
        head -> head
      end

    adapter = CallAdapter.extras(Script, settings)

    context =
      context
      |> Map.put(:phase, phase)
      |> Map.put(:script_limits, limits)
      |> Map.put(:view, with_message(Map.get(context, :view), phase, message))

    message = message || %{headers: %{}}

    Script
    |> CallAdapter.run(phase, message, Map.delete(opts, :settings), adapter, context)
    |> held(phase)
  end

  @doc "The phases the step runs in (`Plugin.CallAdapter.requirements/3`)."
  def requirements(%{settings: settings} = opts),
    do:
      CallAdapter.requirements(
        Script,
        Map.delete(opts, :settings),
        CallAdapter.extras(Script, settings)
      )

  @doc "A flag of the step (`Plugin.CallAdapter.flag/4`): `:exchange?`, `:keeps_request_body?`, …"
  def flag(name, %{settings: settings} = opts),
    do:
      CallAdapter.flag(
        Script,
        name,
        Map.delete(opts, :settings),
        CallAdapter.extras(Script, settings)
      )

  @doc """
  The step's stream start, as the runner calls it
  (`CallAdapter.stream_init/3`), its view in `context`.
  """
  def stream_init(%{settings: settings} = opts, context) do
    context =
      context
      |> Map.put(:adapter, CallAdapter.extras(Script, settings))
      |> Map.put_new(:view, Location.empty_view())

    CallAdapter.stream_init(Script, Map.delete(opts, :settings), context)
  end

  defp with_message(view, phase, body) when phase in [:request_body, :response_body] do
    view = view || Location.empty_view()
    if Map.get(view, phase) == nil, do: Map.put(view, phase, body), else: view
  end

  defp with_message(view, _phase, _message), do: view

  # The own whole body written, as the runner writes it.
  defp held({:ok, body, summary, extras}, phase) when phase in [:request_body, :response_body] do
    {own, writes} =
      Enum.split_with(Map.get(extras, :writes, []), fn {location, _value} ->
        location == %{in: phase, path: nil}
      end)

    new_body =
      case List.last(own) do
        {_location, value} -> value
        nil -> body
      end

    extras =
      extras
      |> Map.put(:writes, writes)
      |> then(&if(&1.writes == [], do: Map.delete(&1, :writes), else: &1))
      |> then(fn extras ->
        if Map.get(extras, :values) == %{"body" => new_body},
          do: Map.delete(extras, :values),
          else: extras
      end)

    if extras == %{}, do: {:ok, new_body, summary}, else: {:ok, new_body, summary, extras}
  end

  defp held(result, _phase), do: result
end
