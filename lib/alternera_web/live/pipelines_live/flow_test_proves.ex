defmodule AlterneraWeb.PipelinesLive.FlowTestProves do
  @moduledoc """
  **Proves**, in the panel of a test on the flow (`FlowTestsPanel`): the
  scenarios the test is linked to, each a link to it, and a way to add one.

  A pipeline's own test is linked to scenarios of specs
  (`Specs.ScenarioTest`), and only those of a spec that links to the pipeline
  are offered. A test that a request's draft holds is named on the request's
  own scenario changes instead, until the request is built: those are shown,
  and named on the request's page. A pipeline that no spec links to has no
  section.
  """

  use AlterneraWeb, :html

  require Logger

  alias Alternera.Intakes.Submissions
  alias Alternera.Specs.Library
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState

  @typedoc """
  A test's id (a string) to the scenarios it proves, and those that may be
  added: each `%{id, text, of, href}`, `of` saying where it is. `:error` when
  they could not be read.
  """
  @type t :: %{by_test: %{String.t() => [map()]}, choices: [map()]} | :error

  @doc "What the flow's tests prove, read as `user`; a failed read is logged where it was made."
  @spec read(FlowState.t(), [map()], term()) :: t()
  def read(_state, [], _user), do: %{by_test: %{}, choices: []}

  def read(state, _list, user) do
    %{pipeline: pipeline, tenant_id: tenant_id} = state

    with {:ok, %{scenarios: scenarios, by_test: by_test}} <-
           Library.proved_for_pipeline(tenant_id, user, to_string(pipeline.id)),
         {:ok, on_request} <- on_request(FlowRequestDraft.request_id(state), tenant_id, user) do
      choices = Enum.map(scenarios, &of_spec(&1, tenant_id))
      by_id = Map.new(choices, &{&1.id, &1})

      linked =
        Map.new(by_test, fn {test_id, ids} ->
          # In the specs' order, whatever order they were linked in.
          {test_id, for(%{id: id} <- choices, id in ids, do: by_id[id])}
        end)

      %{by_test: Map.merge(linked, on_request, fn _test, a, b -> a ++ b end), choices: choices}
    else
      {:error, _logged} -> :error
    end
  end

  @doc "Read again after a link, with the form closed."
  @spec reread(FlowState.t(), term()) :: FlowState.t()
  def reread(%{tests: %{list: list} = tests} = state, user),
    do: %{state | tests: Map.merge(tests, %{proves: read(state, list, user), proving: nil})}

  @doc "Opens the form that adds a scenario to the test `id`, or closes it."
  @spec toggle(FlowState.t(), String.t()) :: FlowState.t()
  def toggle(%{tests: %{} = tests} = state, id),
    do: %{state | tests: Map.put(tests, :proving, if(tests[:proving] != id, do: id))}

  def toggle(state, _id), do: state

  defp of_spec(scenario, tenant_id) do
    params = [section: "features", scenario: scenario.id, tenant_id: tenant_id]

    %{
      id: scenario.id,
      text: scenario.text,
      of: "#{scenario.spec} · #{scenario.feature}",
      href: ~p"/specs/#{scenario.spec_id}?#{params}"
    }
  end

  # The scenario changes of the draft's request, by the tests they name.
  defp on_request(nil, _tenant_id, _user), do: {:ok, %{}}

  defp on_request(id, tenant_id, user) do
    case Submissions.get(tenant_id, user, id) do
      {:ok, %{scenario_changes: rows} = request} ->
        pairs =
          for row <- List.wrap(rows), test_id <- List.wrap(row["test_ids"]) do
            params = [tab: "features", at: "request-scenario-#{row["id"]}", tenant_id: tenant_id]

            {test_id,
             %{
               id: row["id"],
               text: row["text"],
               of: Enum.join([request.title | List.wrap(row["feature"])], " · "),
               href: ~p"/requests/#{id}?#{params}"
             }}
          end

        {:ok, Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))}

      {:ok, nil} ->
        {:ok, %{}}

      {:error, error} ->
        Logger.error(
          "Pipeline flow: the scenarios of request #{id} were not read: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :test, :map, required: true
  attr :tests, :map, required: true
  attr :can_write?, :boolean, required: true
  attr :target, :any, default: nil

  @doc "The section; nothing for a pipeline that no spec links to."
  def section(%{tests: %{proves: %{} = proves}} = assigns) do
    test_id = to_string(assigns.test.id)
    linked = Map.get(proves.by_test, test_id, [])
    taken = Enum.map(linked, & &1.id)
    left = Enum.reject(proves.choices, &(&1.id in taken))

    assigns =
      assign(assigns,
        test_id: test_id,
        linked: linked,
        left: left,
        on_draft?: assigns.test.request_draft_id != nil,
        shown?: linked != [] or proves.choices != [] or assigns.test.request_draft_id != nil,
        open?: linked == [] or assigns.tests[:proving] == test_id
      )

    ~H"""
    <section :if={@shown?} id={"#{@id}-test-proves"} class="space-y-2">
      <h3 class="alternera-flow-details-heading">Proves</h3>
      <p :if={@linked == []} class="text-xs text-gray-600 dark:text-gray-300">
        No scenario yet.<span :if={@on_draft?}> Name the test on a scenario of the request, on
          its Features tab.</span>
      </p>
      <ul :if={@linked != []} class="space-y-2">
        <li :for={scenario <- @linked} id={"#{@id}-test-proves-#{scenario.id}"}>
          <.link navigate={scenario.href} class="alternera-open-link">{scenario.text}</.link>
          <span class="block text-xs text-gray-500 dark:text-gray-400">{scenario.of}</span>
        </li>
      </ul>
      <%= if @can_write? and @left != [] do %>
        <.alternera_button
          :if={@linked != []}
          id={"#{@id}-test-prove-open"}
          variant="outline"
          size="xs"
          phx-click="flow_test_prove_open"
          phx-value-id={@test_id}
          phx-target={@target}
          aria-expanded={to_string(@open?)}
        >
          {if @open?, do: "Cancel", else: "Add another scenario"}
        </.alternera_button>
        <form
          :if={@open?}
          id={"#{@id}-test-prove-form"}
          phx-submit="flow_test_prove"
          phx-target={@target}
          class="flex items-end gap-1.5"
        >
          <input type="hidden" name="test" value={@test_id} />
          <div class="min-w-0 flex-1">
            <.input
              id={"#{@id}-test-prove-scenario"}
              type="select"
              name="scenario"
              label="Scenario it proves"
              value=""
              prompt="Choose a scenario"
              options={grouped(@left)}
              control_size="xs"
              required
            />
          </div>
          <.alternera_button type="submit" variant="secondary" size="xs" id={"#{@id}-test-prove"}>
            Add
          </.alternera_button>
        </form>
      <% end %>
    </section>
    """
  end

  def section(%{tests: %{proves: :error}} = assigns) do
    ~H"""
    <section id={"#{@id}-test-proves"} class="space-y-2">
      <h3 class="alternera-flow-details-heading">Proves</h3>
      <p class="text-xs text-gray-600 dark:text-gray-300">
        The scenarios could not be read. Open the page again to try once more.
      </p>
    </section>
    """
  end

  def section(assigns), do: ~H""

  # One group per spec and feature, in the order they were read.
  defp grouped(scenarios) do
    for [%{of: of} | _] = group <- Enum.chunk_by(scenarios, & &1.of),
        do: {of, Enum.map(group, &{&1.text, &1.id})}
  end
end
