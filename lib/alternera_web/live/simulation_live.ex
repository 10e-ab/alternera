defmodule AlterneraWeb.SimulationLive do
  @moduledoc """
  A simulation's page, `/tests/simulations/:id` (`new` for one not saved
  yet): what it sends and how much, what answers, and its runs.

  The page edits a `SimulationLive.Form` and saves it whole
  (`Testing.Simulation`). Start runs what is saved, so it waits for the
  changes to be. `Simulator.start/2` says what else keeps a run from
  starting.

  A saved request's URL, headers and body can hold credentials. The page
  reads the URL for its host and lets go of the rest (`saved_request/1`), so
  neither the browser nor the page's process holds it.

  What the page was opened from is remembered (`version/1`). One saved by
  someone else since is neither overwritten by Save nor run by Start.

  A page that lost its connection is mounted again, without what was not
  saved. The form therefore carries itself, signed (`draft`), and the browser
  posts it back (`"recover"`): the fields alone would not do, as an added row
  has none in a page that does not know it.

  Everyone who may replay may use it (`Tests.SimulationParts.check/3`), asked
  again by every event.
  """
  use AlterneraWeb, :live_view

  require Ash.Query
  require Logger

  import AlterneraWeb.Components.RecordPage, only: [page_crumbs: 1]
  import AlterneraWeb.SimulationLive.Components

  alias Alternera.ErrorMessage
  alias Alternera.Testing.SavedRequest
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Hosts
  alias Alternera.Testing.Simulator.OutsideSteps
  alias Alternera.Testing.Test
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SimulationLive.Form
  alias AlterneraWeb.Tests.SimulationParts

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @runs_shown 25
  @refresh_ms 5_000

  @draft_salt "simulation draft"
  @draft_max_age_s 86_400

  # What the condition editor's selects write.
  @condition_fields ~w(field negate value)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    if connected?(socket), do: Hosts.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Simulation")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(simulation: nil, form: nil, open_rule: nil, dialog: nil)
     |> assign(tried?: false, problems: nil, refresh: nil)
     |> assign(opened: nil, stale?: false, steps_of: nil)
     |> assign(:runs, %{rows: [], page: 0, more?: false, error: nil})}
  end

  # -- loading ---------------------------------------------------------------

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    %{current_user: user, tenant_id: tenant_id, simulation: shown} = socket.assigns

    with :ok <- SimulationParts.check(user, tenant_id, "open a simulation"),
         {:ok, simulation} <- fetch(socket, id) do
      # The address of one just saved: the form is as it was.
      if shown && shown.id == id,
        do: {:noreply, load_runs(socket)},
        else: {:noreply, socket |> open(simulation) |> load_runs()}
    else
      {:error, message} ->
        {:noreply,
         socket
         |> put_flash(:error, message)
         |> push_navigate(to: SimulationParts.list_path(socket.assigns.tenant_query))}
    end
  end

  defp fetch(_socket, "new"), do: {:ok, nil}

  defp fetch(socket, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %Simulation{} = simulation} <-
           Simulation |> Ash.Query.filter(id == ^id) |> Ash.read_one(opts(socket)) do
      {:ok, simulation}
    else
      {:error, error} ->
        Logger.error("Simulation #{inspect(id)} was not read: #{inspect(error)}")
        {:error, "The simulation could not be read."}

      _none ->
        Logger.warning("Simulation #{inspect(id)} is not in tenant #{socket.assigns.tenant_id}")
        {:error, "There is no such simulation in this tenant."}
    end
  end

  defp open(socket, simulation) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    stages = EnvironmentTag.stages(tenant_id, user)
    saved_id = Enum.find_value(stages, &(&1.builtin && &1.id))
    form = if simulation, do: Form.of(simulation, saved_id), else: Form.new()

    environments =
      stages |> Enum.reject(& &1.builtin) |> EnvironmentTag.select_options(form.environment_id)

    {requests, requests_unread} = requests(socket, form.sends)
    {mocks, mocks_unread} = mocks(socket)

    {read, pipelines} =
      case ReplayPrepared.read_pipelines(user, tenant_id) do
        {:ok, pipelines} -> {true, pipelines}
        :error -> {false, []}
      end

    socket
    |> assign(
      simulation: simulation,
      opened: version(simulation),
      stale?: false,
      tried?: false,
      page_title: if(simulation, do: simulation.name, else: "New simulation"),
      baseline: form,
      saved_id: saved_id,
      steps_of: nil,
      environments: [{"", "Saved"} | environments],
      prepare: %{
        offered?: ReplayPrepared.offered?(tenant_id),
        may?: ReplayPrepared.may_prepare?(user, tenant_id),
        pipelines: pipelines,
        read?: read
      },
      requests: requests,
      mocks: mocks,
      hosts: Hosts.load(tenant_id),
      clients: ClientCondition.options(tenant_id, user),
      unread: Enum.filter([requests_unread, mocks_unread], & &1)
    )
    |> put_form(form)
  end

  # What tells one save of it from another. A deleted environment is taken
  # out of it without one.
  defp version(nil), do: nil
  defp version(simulation), do: {simulation.updated_at, simulation.environment_id}

  # Read for each environment the form is set to: it says which versions of
  # the pipelines run.
  defp put_steps(%{assigns: %{steps_of: {:environment, id}}} = socket, %{environment_id: id}),
    do: socket

  defp put_steps(socket, %{environment_id: id}) do
    environment_id = if id == "", do: socket.assigns.saved_id, else: id

    steps =
      case OutsideSteps.list(socket.assigns.tenant_id, environment_id) do
        {:ok, steps} -> steps
        :error -> :unread
      end

    assign(socket, steps: steps, steps_of: {:environment, id})
  end

  defp requests(_socket, []), do: {%{}, nil}

  defp requests(socket, sends) do
    ids = sends |> Enum.map(& &1.saved_request_id) |> Enum.uniq()

    case SavedRequest |> Ash.Query.filter(id in ^ids) |> Ash.read(opts(socket)) do
      {:ok, saved} ->
        {Map.new(saved, &{&1.id, saved_request(&1)}), nil}

      {:error, error} ->
        Logger.error("The saved requests of a simulation were not read: #{inspect(error)}")
        {%{}, "The saved requests could not be read, so they are shown as deleted."}
    end
  end

  # The host alone of its URL: the rest can hold a credential.
  defp saved_request(saved) do
    host =
      case SavedRequest.content(saved) do
        {:ok, %{url: url}} -> URI.parse(url).host
        {:error, _logged} -> nil
      end

    %{name: saved.name, method: saved.method, host: if(host != "", do: host)}
  end

  defp mocks(socket) do
    Test
    |> Ash.Query.filter(type == :mock)
    |> Ash.Query.select([:id, :name, :type, :enabled])
    |> Ash.Query.sort(name: :asc, id: :asc)
    |> Ash.read(opts(socket))
    |> case do
      {:ok, mocks} ->
        {Map.new(mocks, &{&1.id, mock(&1)}), nil}

      {:error, error} ->
        Logger.error("The mocks of #{socket.assigns.tenant_id} were not read: #{inspect(error)}")
        {%{}, "The mocks could not be read, so they are shown as deleted."}
    end
  end

  defp mock(test),
    do: %{id: test.id, name: test.name || "Unnamed mock", enabled: test.enabled == true}

  # Without a run's setup and series: the list shows neither.
  defp load_runs(%{assigns: %{simulation: nil}} = socket), do: socket

  defp load_runs(socket) do
    %{simulation: simulation, runs: %{page: page} = runs} = socket.assigns

    query =
      Ash.Query.select(SimulationRun, [:id, :status, :stop_reason, :started_at, :totals])

    options =
      opts(socket) ++
        [
          query: query,
          load: [:started_by],
          page: [limit: @runs_shown, offset: page * @runs_shown]
        ]

    case SimulationRun.list_for(simulation.id, options) do
      {:ok, %{results: rows, more?: more?}} ->
        socket |> assign(:runs, %{runs | rows: rows, more?: more?, error: nil}) |> follow()

      {:error, error} ->
        Logger.error("The runs of simulation #{simulation.id} were not read: #{inspect(error)}")
        socket |> assign(:runs, %{runs | error: "The runs could not be read."}) |> follow()
    end
  end

  # Read again while one goes, or after a read that failed. One timer at a time.
  defp follow(socket) do
    %{runs: runs} = socket.assigns
    if socket.assigns.refresh, do: Process.cancel_timer(socket.assigns.refresh)

    timer =
      if connected?(socket) and (runs.error || Enum.any?(runs.rows, &(&1.status == :running))),
        do: Process.send_after(self(), :refresh_runs, @refresh_ms)

    assign(socket, :refresh, timer)
  end

  defp put_form(socket, form) do
    socket
    |> put_steps(form)
    |> assign(
      # What the last Save or Start said was about the form before.
      problems: nil,
      form: form,
      errors: Form.errors(form),
      changed?: not Form.same?(form, socket.assigns.baseline)
    )
  end

  defp opts(socket), do: [actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id]

  # -- events ----------------------------------------------------------------

  @impl true
  def handle_event(event, params, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    what = if event == "start", do: "start a simulation", else: "change a simulation"

    case SimulationParts.check(user, tenant_id, what) do
      :ok -> {:noreply, event(event, params, socket)}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp event("change", params, socket), do: put_form(socket, posted(socket, params))

  defp event("save", params, socket) do
    form = posted(socket, params)
    socket = socket |> assign(:tried?, true) |> put_form(form)

    case Form.attrs(form, step_keys(socket)) do
      {:ok, attrs} ->
        save(socket, attrs)

      {:error, _errors} ->
        assign(
          socket,
          :problems,
          {"Not saved", ["Some of the fields need another value. Each says what."]}
        )
    end
  end

  defp event("start", _params, %{assigns: %{simulation: %{}, changed?: false}} = socket) do
    with {:ok, simulation} <- fetch(socket, socket.assigns.simulation.id),
         {:same, true, _simulation} <- {:same, same?(socket, simulation), simulation},
         {:ok, run} <- Simulator.start(simulation, socket.assigns.current_user) do
      push_navigate(socket,
        to: SimulationParts.run_path(simulation.id, run.id, socket.assigns.tenant_query)
      )
    else
      {:same, false, simulation} ->
        Logger.warning("Simulation #{simulation.id} was not started: it was saved since")

        socket
        |> open(simulation)
        |> assign(
          :problems,
          {"Not started",
           [
             "The simulation was changed after you opened it. This page now shows it as it is: look it over, then start it."
           ]}
        )

      {:error, messages} ->
        messages = List.wrap(messages)

        Logger.warning(
          "Simulation #{socket.assigns.simulation.id} was not started: #{Enum.join(messages, " ")}"
        )

        assign(socket, :problems, {"Not started", messages})
    end
  end

  # What is saved, in place of what is on the page.
  defp event("reload", _params, %{assigns: %{simulation: %{id: id}}} = socket) do
    case fetch(socket, id) do
      {:ok, simulation} -> open(socket, simulation)
      {:error, message} -> assign(socket, :problems, {"Not loaded", [message]})
    end
  end

  defp event("recover", params, socket) do
    %{form: fresh, simulation: simulation} = socket.assigns

    with {:ok, draft} <- read_draft(socket, params["draft"]),
         true <- draft.simulation_id == (simulation && simulation.id),
         form =
           Form.put(draft.form, params, known(put_steps(socket, draft.form))),
         true <- draft.changed? or not Form.same?(form, draft.form),
         false <- Form.same?(form, fresh) do
      {requests, unread} = requests(socket, form.sends)

      socket
      |> assign(requests: requests, opened: draft.opened, open_rule: draft.open_rule)
      |> update(:unread, &Enum.uniq(&1 ++ List.wrap(unread)))
      |> put_form(form)
    else
      {:error, reason} ->
        Logger.warning("What was on a simulation's page was not restored: #{inspect(reason)}")
        put_flash(socket, :error, "The changes you had not saved could not be restored.")

      # Nothing was changed on it, or it is what is saved.
      _nothing_to_restore ->
        socket
    end
  end

  defp event("open_requests", _params, socket) do
    case SavedRequest.list(opts(socket)) do
      {:ok, saved} ->
        all = Enum.map(saved, &%{id: &1.id, name: &1.name, method: &1.method})
        assign(socket, :dialog, %{kind: :requests, find: "", all: all})

      {:error, error} ->
        Logger.error("The saved requests were not listed: #{inspect(error)}")
        put_flash(socket, :error, "The saved requests could not be read.")
    end
  end

  defp event("add_request", %{"id" => id}, socket) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %SavedRequest{} = saved} <-
           SavedRequest |> Ash.Query.filter(id == ^id) |> Ash.read_one(opts(socket)) do
      socket
      |> assign(:dialog, nil)
      |> update(:requests, &Map.put(&1, saved.id, saved_request(saved)))
      |> put_form(
        Form.add_request(socket.assigns.form, saved.id, pipeline_of(saved, known(socket)))
      )
    else
      other ->
        Logger.warning("Saved request #{inspect(id)} was not added: #{inspect(other)}")
        put_flash(socket, :error, "That saved request is gone.")
    end
  end

  defp event("remove_request", %{"key" => key}, socket),
    do: put_form(socket, Form.remove_request(socket.assigns.form, key))

  defp event("add_rule", _params, socket) do
    {form, key} = Form.add_rule(socket.assigns.form)
    socket |> assign(:open_rule, key) |> put_form(form)
  end

  defp event("remove_rule", %{"key" => key}, socket),
    do: put_form(socket, Form.remove_rule(socket.assigns.form, key))

  defp event("move_rule", %{"key" => key, "way" => way}, socket) when way in ["up", "down"] do
    way = if way == "up", do: :up, else: :down
    put_form(socket, Form.move_rule(socket.assigns.form, key, way))
  end

  defp event("edit_rule", %{"key" => key}, socket),
    do: assign(socket, :open_rule, if(socket.assigns.open_rule != key, do: key))

  # The host field and the condition editor name no rule: they are the open one's.
  defp event("set_host_mode", %{"mode" => mode}, socket) when mode in ["any", "pattern"],
    do: change_rule(socket, &%{&1 | any_host: mode == "any"})

  defp event("add_condition", %{"condition_type" => type}, socket) do
    if List.keymember?(Form.condition_types(), type, 1),
      do: change_rule(socket, &Form.add_condition(&1, type)),
      else: socket
  end

  defp event("remove_condition", %{"key" => key}, socket),
    do: change_rule(socket, &%{&1 | conditions: Map.delete(&1.conditions, key)})

  defp event("update_condition", %{"client_condition" => %{}} = params, socket) do
    {key, value} = ClientCondition.changed(params)
    put_condition(socket, key, "value", value)
  end

  defp event("update_condition", %{"key" => key, "field" => field, "value" => value}, socket)
       when field in ["value", "pattern"],
       do: put_condition(socket, key, field, value)

  defp event("update_condition_operator", params, socket) do
    case Enum.find(params, fn {name, _value} -> String.starts_with?(name, "operator_") end) do
      {"operator_" <> key, value} -> put_condition(socket, key, "operator", value)
      nil -> socket
    end
  end

  defp event(
         "update_condition_field",
         %{"_target" => ["condition", key, field]} = params,
         socket
       )
       when field in @condition_fields do
    case get_in(params, ["condition", key, field]) do
      value when field == "negate" and value in ["true", "false"] ->
        change_rule(socket, &Form.put_condition(&1, key, "negate", value == "true"))

      value ->
        put_condition(socket, key, field, value)
    end
  end

  defp event("open_mocks", %{"key" => key}, socket) do
    if key == "rest" or Form.rule(socket.assigns.form, key) do
      {mocks, unread} = mocks(socket)
      chosen = socket.assigns.form |> Form.mock_ids(key) |> Enum.filter(&is_map_key(mocks, &1))
      all = mocks |> Map.values() |> Enum.sort_by(&{String.downcase(&1.name), &1.id})

      if unread,
        do: put_flash(socket, :error, "The mocks could not be read."),
        else:
          assign(socket,
            mocks: mocks,
            dialog: %{kind: :mocks, key: key, find: "", all: all, chosen: chosen}
          )
    else
      socket
    end
  end

  defp event(
         "toggle_mock",
         %{"id" => id},
         %{assigns: %{dialog: %{kind: :mocks} = dialog}} = socket
       ) do
    chosen =
      cond do
        id in dialog.chosen -> List.delete(dialog.chosen, id)
        is_map_key(socket.assigns.mocks, id) -> dialog.chosen ++ [id]
        true -> dialog.chosen
      end

    assign(socket, :dialog, %{dialog | chosen: chosen})
  end

  defp event("use_mocks", _params, %{assigns: %{dialog: %{kind: :mocks} = dialog}} = socket) do
    socket
    |> assign(:dialog, nil)
    |> put_form(Form.put_mock_ids(socket.assigns.form, dialog.key, dialog.chosen))
  end

  defp event("find", %{"find" => find}, %{assigns: %{dialog: %{} = dialog}} = socket)
       when is_binary(find),
       do: assign(socket, :dialog, %{dialog | find: find})

  defp event("close_dialog", _params, socket), do: assign(socket, :dialog, nil)

  defp event("runs_page", %{"way" => way}, socket) do
    page = socket.assigns.runs.page

    page =
      case way do
        "older" when socket.assigns.runs.more? -> page + 1
        "newer" -> max(page - 1, 0)
        _other -> page
      end

    socket |> update(:runs, &%{&1 | page: page}) |> load_runs()
  end

  defp event(event, _params, socket) do
    Logger.warning("SimulationLive ignored the event #{inspect(event)}")
    socket
  end

  # The form as the browser keeps it, for a page mounted again.
  defp draft(assigns) do
    Phoenix.Token.sign(AlterneraWeb.Endpoint, @draft_salt, %{
      user_id: assigns.current_user.id,
      tenant_id: assigns.tenant_id,
      simulation_id: assigns.simulation && assigns.simulation.id,
      opened: assigns.opened,
      open_rule: assigns.open_rule,
      changed?: assigns.changed?,
      form: assigns.form
    })
  end

  defp read_draft(socket, token) do
    %{current_user: %{id: user_id}, tenant_id: tenant_id} = socket.assigns

    case Phoenix.Token.verify(AlterneraWeb.Endpoint, @draft_salt, token,
           max_age: @draft_max_age_s
         ) do
      {:ok, %{user_id: ^user_id, tenant_id: ^tenant_id} = draft} -> {:ok, draft}
      {:ok, _anothers} -> {:error, :of_another_user_or_tenant}
      {:error, reason} -> {:error, reason}
    end
  end

  defp same?(socket, simulation), do: version(simulation) == socket.assigns.opened

  defp posted(socket, params), do: Form.put(socket.assigns.form, params, known(socket))

  # What a form can be posted with.
  defp known(%{assigns: assigns} = socket) do
    %{
      environments: Enum.map(assigns.environments, &elem(&1, 0)),
      pipelines:
        if(assigns.prepare.offered? and assigns.prepare.may?,
          do: Enum.map(assigns.prepare.pipelines, & &1.id),
          else: []
        ),
      steps: if(assigns.steps == :unread, do: [], else: step_keys(socket))
    }
  end

  defp step_keys(%{assigns: %{steps: :unread}}), do: :unread
  defp step_keys(%{assigns: %{steps: steps}}), do: Enum.map(steps, & &1.key)

  # The pipeline Replay prepares it with, where it can be chosen here.
  defp pipeline_of(%{mode: :prepared, pipeline_id: id}, %{pipelines: pipelines}),
    do: if(id in pipelines, do: id, else: "")

  defp pipeline_of(_as_recorded, _known), do: ""

  defp change_rule(socket, fun),
    do: put_form(socket, Form.update_rule(socket.assigns.form, socket.assigns.open_rule, fun))

  defp put_condition(socket, key, field, value) when is_binary(value),
    do: change_rule(socket, &Form.put_condition(&1, key, field, value))

  defp put_condition(socket, _key, _field, _value), do: socket

  # -- saving ----------------------------------------------------------------

  defp save(%{assigns: %{simulation: nil}} = socket, attrs) do
    case Simulation.create(Map.put(attrs, :tenant_id, socket.assigns.tenant_id), opts(socket)) do
      {:ok, simulation} ->
        socket
        |> saved(simulation)
        |> push_patch(
          to: SimulationParts.simulation_path(simulation.id, socket.assigns.tenant_query)
        )

      {:error, error} ->
        not_saved(socket, error)
    end
  end

  # Read again: it may be gone since, or saved by someone else.
  defp save(socket, attrs) do
    with {:ok, simulation} <- fetch(socket, socket.assigns.simulation.id),
         true <- same?(socket, simulation),
         {:ok, simulation} <- Simulation.update(simulation, attrs, opts(socket)) do
      saved(socket, simulation)
    else
      false ->
        Logger.warning(
          "Simulation #{socket.assigns.simulation.id} was not saved: it was saved since"
        )

        assign(socket,
          stale?: true,
          problems:
            {"Not saved",
             [
               "The simulation was changed after you opened it, and saving would undo that. " <>
                 "Load what is saved, then make your changes again."
             ]}
        )

      {:error, message} when is_binary(message) ->
        assign(socket, :problems, {"Not saved", [message]})

      {:error, error} ->
        not_saved(socket, error)
    end
  end

  defp saved(socket, simulation) do
    # Without the steps that were gone, so they are not shown as ticked.
    form = %{socket.assigns.form | steps: simulation.allowed_steps}

    socket
    |> assign(
      simulation: simulation,
      opened: version(simulation),
      stale?: false,
      page_title: simulation.name,
      baseline: form,
      tried?: false
    )
    |> put_form(form)
    |> put_flash(:info, "The simulation was saved.")
  end

  defp not_saved(socket, error) do
    Logger.warning("A simulation was not saved: #{ErrorMessage.detailed(error)}")

    message =
      if name_taken?(error),
        do: "Another simulation has this name. Give it one of its own.",
        else: ErrorMessage.human(error)

    assign(socket, :problems, {"Not saved", [message]})
  end

  defp name_taken?(%{errors: errors}) when is_list(errors) do
    Enum.any?(errors, fn error ->
      match?(%{private_vars: [_ | _]}, error) and error.private_vars[:constraint_type] == :unique
    end)
  end

  defp name_taken?(_error), do: false

  # -- messages --------------------------------------------------------------

  @impl true
  def handle_info(:refresh_runs, socket), do: {:noreply, load_runs(socket)}

  def handle_info({:simulator_hosts_changed, tenant_id}, socket) do
    if tenant_id == socket.assigns.tenant_id,
      do: {:noreply, assign(socket, :hosts, Hosts.load(tenant_id))},
      else: {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # -- drawing ---------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={SimulationParts.list_path(@tenant_query)}
      active_section={:tests}
    >
      <div :if={@form} id="simulation-page" class="space-y-5">
        <% shown_errors = if @tried?, do: @errors, else: Form.typing_errors(@errors) %>
        <div>
          <.page_crumbs items={[
            {"Simulations", SimulationParts.list_path(@tenant_query)},
            {@page_title, nil}
          ]} />
          <div class="flex flex-wrap items-start justify-between gap-3">
            <h1 class="min-w-0 break-words text-2xl font-bold text-gray-900 dark:text-white">
              {@page_title} <.help_link topic={:simulation} />
            </h1>
            <div class="flex flex-wrap items-center gap-2">
              <span
                :if={why_not_start(assigns)}
                id="simulation-start-why"
                class="text-sm text-gray-600 dark:text-gray-300"
              >
                {why_not_start(assigns)}
              </span>
              <.alternera_button
                id="simulation-save"
                type="submit"
                variant="secondary"
                form="simulation-form"
                phx-disable-with="Saving…"
              >
                Save
              </.alternera_button>
              <.alternera_button
                id="simulation-start"
                phx-click="start"
                phx-disable-with="Starting…"
                disabled={why_not_start(assigns) != nil}
                aria-describedby={why_not_start(assigns) && "simulation-start-why"}
              >
                Start
              </.alternera_button>
            </div>
          </div>
        </div>

        <div
          :if={@changed?}
          id="simulation-unsaved-guard"
          phx-hook="UnsavedGuard"
          data-message="This simulation has unsaved changes. Leave anyway?"
          class="hidden"
        >
        </div>

        <.callout :if={@problems} kind={:error} id="simulation-problems" role="alert">
          <:title>{elem(@problems, 0)}</:title>
          <ul class="space-y-1">
            <li :for={message <- elem(@problems, 1)}>{message}</li>
          </ul>
          <.alternera_button
            :if={@stale?}
            id="simulation-reload"
            variant="secondary"
            size="sm"
            class="mt-3"
            phx-click="reload"
            data-confirm="Load what is saved? The changes you made on this page are lost."
          >
            Load what is saved
          </.alternera_button>
        </.callout>
        <.callout :if={@unread != []} kind={:error} id="simulation-unread">
          <p :for={message <- @unread}>{message}</p>
        </.callout>

        <form
          id="simulation-form"
          phx-change="change"
          phx-submit="save"
          phx-auto-recover="recover"
          autocomplete="off"
          class="space-y-5"
        >
          <input type="hidden" id="simulation-draft" name="draft" value={draft(assigns)} />
          <.settings form={@form} errors={shown_errors} environments={@environments} />
          <.warnings form={@form} requests={@requests} hosts={@hosts} />
          <.sent form={@form} errors={shown_errors} requests={@requests} prepare={@prepare} />
          <.answers
            form={@form}
            errors={shown_errors}
            mocks={@mocks}
            hosts={@hosts}
            prepare={@prepare}
            clients={@clients}
            open={@open_rule}
          />
          <.outside_steps steps={@steps} ticked={@form.steps} tenant_query={@tenant_query} />
        </form>

        <.runs
          :if={@simulation}
          runs={@runs}
          simulation_id={@simulation.id}
          timezone={@timezone}
          tenant_query={@tenant_query}
        />
      </div>

      <.request_dialog :if={match?(%{kind: :requests}, @dialog)} dialog={@dialog} />
      <.mock_dialog :if={match?(%{kind: :mocks}, @dialog)} dialog={@dialog} />
    </Layouts.app>
    """
  end

  defp why_not_start(%{simulation: nil}), do: "Save it before you start it"
  defp why_not_start(%{changed?: true}), do: "Save your changes before you start"
  defp why_not_start(_assigns), do: nil
end
