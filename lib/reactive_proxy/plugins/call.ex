defmodule ReactiveProxy.Plugins.Call do
  @moduledoc """
  Runs another pipeline of the tenant on the current exchange.

      %{"pipeline_id" => "0192…"}

  The runner runs the call itself (`Pipelines.Runner`): the called
  pipeline's Before, own Implementation steps and After, in that order
  (its Continue or Upstream is skipped), in the direction of the current
  phase, also when the call sits in a catch or On error, on the current
  message and exchange, so what it
  writes (the message, variables) is there for the steps after the call.
  A called step that reads no body and writes only variables
  (`Plugin.neutral?/1`) runs in the first phase the Call step runs in on
  that side of the exchange, once: a Call reached first in the body phase
  (inside a choice that waits for the body) runs it there. The called pipeline's host pattern, conditions, priority, On error and
  deadline do not apply to a call; it runs on the caller's budget, and its
  failures are the calling step's (its error policy, the enclosing try,
  the caller's On error). A disabled or deleted callee fails with
  `not_found`; calls nest at most `Runner.max_call_depth/0` deep, a deeper
  one fails with `depth_exceeded`. Cycles are allowed.

  The id is kept, so renaming the callee does not break the call; exports
  carry the callee's name next to it and imports remap it
  (`ExportImport`). Deleting a pipeline another one calls is refused.
  """

  use ReactiveProxy.Plugin,
    id: "call",
    name: "Call pipeline",
    description:
      "Runs another pipeline's Before, own Implementation steps and After (its Continue or Upstream is skipped) on the current exchange, in the current phase; its failures are this step's.",
    feature: nil

  @impl true
  def init(%{"pipeline_id" => id} = settings) when is_binary(id) do
    case {String.trim(id), Map.keys(settings) -- ["pipeline_id", "pipeline_name"]} do
      {"", _keys} ->
        {:error, ["a call names the pipeline it runs (pipeline_id)"]}

      {id, []} ->
        {:ok, %{pipeline_id: id}}

      {_id, unknown} ->
        {:error, ["unknown Call setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"]}
    end
  end

  def init(%{} = _settings), do: {:error, ["a call names the pipeline it runs (pipeline_id)"]}
  def init(_settings), do: {:error, ["Call settings must be an object"]}

  # Every phase: the callee's steps decide what runs; the runner asks the
  # callee whether a phase is needed (`Runner.needs_phase?/2`).
  @impl true
  def requirements(_opts), do: [:request, :request_body, :response, :response_body]

  @impl true
  def stoppable?(_opts), do: true

  @impl true
  def calls(%{pipeline_id: id}), do: [id]

  # The runner runs a call itself (`Runner.call_pipeline`); these phases
  # are never called by it and leave the message as it is.
  @impl true
  def request(request, _opts, _context), do: {:cont, request}

  @impl true
  def response(response, _opts, _context), do: {:cont, response}

  @impl true
  def request_body(body, _opts, _context), do: {:ok, body, %{}}

  @impl true
  def response_body(body, _opts, _context), do: {:ok, body, %{}}

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.CallEditor

  @impl true
  def settings_schema do
    [
      %{
        key: "pipeline_id",
        type: :string,
        required: true,
        description: "The id of the pipeline to run (a pipeline of the same tenant)."
      }
    ]
  end

  @impl true
  def describe(%{"pipeline_name" => name}) when is_binary(name), do: "Calls #{name}"
  def describe(%{"pipeline_id" => id}) when is_binary(id), do: "Calls pipeline #{id}"
  def describe(_settings), do: "Calls a pipeline"
end
