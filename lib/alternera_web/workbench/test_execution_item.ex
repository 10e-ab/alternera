defmodule AlterneraWeb.Workbench.TestExecutionItem do
  @moduledoc """
  A test execution as a Workbench item (`AlterneraWeb.Workbench.Item`),
  keyed `"test-execution:<execution id>"`: what the tests list's Execution
  Details modal shows (not its failure review), in a tab.

  The tab's state is `%{execution, assertion_states, resolved_assertions,
  ignore_globals}`, the assigns the modal keeps beside its execution, read
  once when the tab opens (the execution as the user in the tab's tenant,
  `TestExecutionView.load/3`) and kept while the tab is open, so an
  assertion accepted here still shows as accepted after a switch.

  The component draws `TestExecutionDetails.execution_details/1` with the
  masking scope and the tenant-admin answer the tests list reads, for the
  tab's user and tenant, and handles the same actions the modal does, through
  the same `TestExecutionView` functions: Update assertion to match actual,
  the presence operator, Enable JSON normalization and the ignore fields
  (this test, or tenant-wide for an admin). Its footer's Show in Test opens the
  run in the test's editor, on Executions, as a tab after this one (`Workbench.TestEditorItem`), and
  View Exchange the exchange (`Workbench.ExchangeItem`); the page behind
  stays as it is.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  import AlterneraWeb.NotificationHelpers

  alias Alternera.Testing.TestDisplayMasking
  alias AlterneraWeb.Components.TestExecutionDetails
  alias AlterneraWeb.Live.Shared.TestExecutionView
  alias AlterneraWeb.Workbench

  @log "Workbench.TestExecutionItem"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "test-execution"

  @impl AlterneraWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl AlterneraWeb.Workbench.Item
  def path(id), do: {"/tests/executions/#{id}", []}

  @impl AlterneraWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    case TestExecutionView.load(id, user, tenant_id) do
      {:ok, execution} ->
        {:ok,
         %{
           execution: execution,
           assertion_states: TestExecutionView.assertion_states(execution, []),
           resolved_assertions: MapSet.new(),
           ignore_globals: []
         }}

      {:error, error} ->
        {:error, "not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  @impl AlterneraWeb.Workbench.Item
  def title(%{execution: execution}),
    do: "Execution · " <> (execution.test_name || "deleted test")

  @doc """
  The footer buttons for this tab: Show in Test, and View Exchange when the
  execution names its exchange. `target` is the item component's element.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl AlterneraWeb.Workbench.Item
  def actions(assigns) do
    ~H"""
    <button
      :if={@state.execution.test_id}
      type="button"
      id={Workbench.pane_id("workbench-test-execution-edit-test", @pane)}
      phx-click="edit_test"
      phx-target={@target}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-eye" class="w-4 h-4 mr-1.5" /> Show in Test
    </button>
    <button
      :if={@state.execution.http_exchange_id}
      type="button"
      id={Workbench.pane_id("workbench-test-execution-view-exchange", @pane)}
      phx-click="view_exchange"
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4 mr-1.5" /> View Exchange
    </button>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: user} = assigns
    first? = not Map.has_key?(socket.assigns, :state)

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:state, tab.state)
      |> assign(:current_user, user)
      |> assign(:tenant_id, tab.tenant_id)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:return_to, assigns[:return_to])
      |> assign(:pane, assigns[:pane] || 0)
      |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))

    {:ok, if(first?, do: assign_context(socket, user, tab.tenant_id), else: socket)}
  end

  # What the tests list reads for its viewer, for this tab's tenant: the
  # scope the stored values are shown under and whether "Ignore for all
  # tests" is offered. Read once per mount of the component.
  defp assign_context(socket, user, tenant_id) do
    socket
    |> assign(:masking_scope, TestDisplayMasking.scope(user, tenant_id))
    |> assign(:tenant_admin, TestExecutionView.tenant_admin?(user, tenant_id))
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div
      id={Workbench.item_dom_id(@key, @pane)}
      data-workbench-item={@key}
      class="space-y-4"
    >
      <TestExecutionDetails.execution_details
        execution={@state.execution}
        masking_scope={@masking_scope}
        tenant_id={@tenant_id}
        timezone={@timezone}
        target={@myself}
        assertion_states={@state.assertion_states}
        resolved_assertions={@state.resolved_assertions}
        ignore_globals={@state.ignore_globals}
        tenant_admin={@tenant_admin}
        id_prefix={@dom_prefix <> "wb-"}
      />
    </div>
    """
  end

  @impl Phoenix.LiveComponent
  def handle_event(
        "update_assertion",
        %{"assertion-id" => assertion_id, "actual" => actual},
        socket
      ) do
    socket.assigns.state.execution
    |> TestExecutionView.accept_value(assertion_id, actual, review_opts(socket), @log)
    |> accepted(socket, assertion_id)
  end

  def handle_event(
        "accept_assertion_operator",
        %{"assertion-id" => assertion_id, "operator" => operator},
        socket
      ) do
    socket.assigns.state.execution
    |> TestExecutionView.accept_operator(assertion_id, operator, review_opts(socket), @log)
    |> accepted(socket, assertion_id)
  end

  def handle_event("enable_normalize_json", %{"assertion-id" => assertion_id}, socket) do
    socket.assigns.state.execution
    |> TestExecutionView.enable_normalize_json(assertion_id, review_opts(socket), @log)
    |> accepted(socket, assertion_id)
  end

  # Ignoring a path changes what is compared without settling the assertion:
  # it is re-checked against the saved test instead (as in the modal).
  def handle_event(
        "ignore_assertion_field",
        %{"assertion-id" => assertion_id, "path" => path},
        socket
      ) do
    %{state: state} = socket.assigns

    case TestExecutionView.ignore_fields(
           state.execution,
           assertion_id,
           path,
           review_opts(socket),
           @log
         ) do
      {:ok, test, message} ->
        {:noreply, socket |> put_test(test) |> notify_success(message)}

      {:error, message} ->
        {:noreply, notify_error(socket, message)}
    end
  end

  def handle_event("globally_ignore_assertion_field", %{"path" => path}, socket) do
    %{state: state, current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestExecutionView.ignore_globally(state.execution, path, user, tenant_id, @log) do
      {:ok, %{globals: globals, test: test, message: message}} ->
        execution =
          if test, do: TestExecutionView.put_test(state.execution, test), else: state.execution

        state = %{
          state
          | execution: execution,
            ignore_globals: globals,
            assertion_states: TestExecutionView.assertion_states(execution, globals)
        }

        {:noreply, socket |> put_state(state) |> notify_success(message)}

      {:error, message} ->
        {:noreply, notify_error(socket, message)}
    end
  end

  # The response body's Raw, Prettify and nested-JSON controls, on the
  # recorded response already in the tab.
  def handle_event(event, params, socket)
      when event in [
             "prettify_body",
             "show_raw_body",
             "expand_nested_json",
             "collapse_nested_json"
           ] do
    %{state: state, tenant_id: tenant_id} = socket.assigns

    case TestExecutionView.body_event(event, params, state.execution, tenant_id, @log) do
      {:ok, payload} -> {:noreply, push_event(socket, "update_body_display", payload)}
      :none -> {:noreply, socket}
      {:error, message} -> {:noreply, notify_error(socket, message)}
    end
  end

  # Show in Test: this run in the test's editor, as a tab of its own in this
  # tab's tenant.
  def handle_event("edit_test", _params, socket) do
    case socket.assigns.state.execution.test_id do
      nil ->
        Logger.warning("[#{@log}] edit_test on an execution whose test is gone; ignored")
        {:noreply, socket}

      test_id ->
        key = "test:#{test_id}?run=#{socket.assigns.state.execution.id}"
        send(self(), {:workbench_open, key, socket.assigns.tenant_id})
        {:noreply, socket}
    end
  end

  # View Exchange: the exchange, as a tab of its own after this one, in
  # this tab's tenant.
  def handle_event("view_exchange", _params, socket) do
    case socket.assigns.state.execution.http_exchange_id do
      nil ->
        Logger.warning("[#{@log}] view_exchange on an execution with no exchange; ignored")
        {:noreply, socket}

      exchange_id ->
        send(self(), {:workbench_open, "exchange:" <> exchange_id, socket.assigns.tenant_id})
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's test " <>
        "execution does not offer it"
    )

    {:noreply, socket}
  end

  # An accepted value, operator or normalization: the tab follows the saved
  # test (a second accept built from the stale copy would undo the first)
  # and the assertion counts as settled.
  defp accepted({:ok, test, message}, socket, assertion_id) do
    socket = put_test(socket, test)
    state = socket.assigns.state
    state = %{state | resolved_assertions: MapSet.put(state.resolved_assertions, assertion_id)}

    {:noreply, socket |> put_state(state) |> notify_success(message)}
  end

  defp accepted({:error, message}, socket, _assertion_id),
    do: {:noreply, notify_error(socket, message)}

  # The saved test, and the failed assertions re-checked against it.
  defp put_test(socket, test) do
    state = socket.assigns.state
    execution = TestExecutionView.put_test(state.execution, test)

    put_state(socket, %{
      state
      | execution: execution,
        assertion_states: TestExecutionView.assertion_states(execution, state.ignore_globals)
    })
  end

  defp put_state(socket, state) do
    send(self(), {:workbench_item_state, socket.assigns.key, state})
    assign(socket, :state, state)
  end

  # `Testing.Review`'s options, as the tests list passes them.
  defp review_opts(socket),
    do: [
      actor: socket.assigns.current_user,
      tenant: socket.assigns.tenant_id,
      context: %{change_origin: self()}
    ]
end
