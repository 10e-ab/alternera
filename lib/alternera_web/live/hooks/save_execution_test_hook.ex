defmodule AlterneraWeb.Live.Hooks.SaveExecutionTestHook do
  @moduledoc """
  **Save as test** on a pipeline execution wherever one is shown outside
  its flow: the expanded row of the Pipelines page's Executions tab and of
  Search's pipeline executions, and each pipeline's card in the Pipeline
  Executions modal (the monitor's, Search's, the Pipelines page's) and its
  Workbench tab
  (`PipelineExecutionComponents.save_test_button/1`). The flow's own
  Executions tab has its own (`FlowTestActions.save_execution/3`).

  Those rows are drawn by function components that do not know the signed
  in user, inside LiveComponents that cannot read the LiveView's assigns,
  so the button sends its event untargeted and this hook answers it in
  whichever LiveView the page is: `AlterneraWeb.LiveUserAuth` attaches
  it on every signed-in page, `WorkbenchLive` on itself. The event carries
  the execution's exchange, its pipeline and its tenant; the role is read
  for that tenant (`SavePipelineTest.save/6`, `TestWriteAccess`), so a
  tenant the user may not write tests in is refused, never trusted.

  The test belongs to the execution's pipeline: a test of a pipeline a step
  called on the exchange is a call test
  (`PipelineTests.save_from_exchange/5`). Saved, a notification links to
  the test in its flow; refused, it says why.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  require Logger

  alias AlterneraWeb.Components.SavePipelineTest
  alias AlterneraWeb.OfflineGuard

  @event "save_execution_test"

  @doc "The event the button sends."
  def event, do: @event

  @doc "Attaches the hook on a connected mount; a disconnected one has no events."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    if connected?(socket),
      do: attach_hook(socket, :save_execution_test, :handle_event, &handle_event/3),
      else: socket
  end

  defp handle_event(
         @event,
         %{"exchange" => exchange_id, "pipeline" => pipeline_id, "tenant" => tenant_id},
         socket
       )
       when is_binary(exchange_id) and is_binary(pipeline_id) and is_binary(tenant_id) do
    user = socket.assigns[:current_user]
    source = "SaveExecutionTest #{inspect(socket.view)}"

    save = fn ->
      {:noreply,
       SavePipelineTest.save(socket, exchange_id, pipeline_id, user, tenant_id, source: source)}
    end

    # A hook runs outside the page's own `handle_event/3`, and its guard.
    {:noreply, socket} = OfflineGuard.event(socket, save)
    {:halt, socket}
  end

  defp handle_event(@event, params, socket) do
    Logger.warning("SaveExecutionTest: malformed event #{inspect(Map.keys(params))}")
    {:halt, socket}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}
end
