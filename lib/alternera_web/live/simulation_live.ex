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

  A recorded window is not part of the form: `Simulator.Recording` copies
  and removes it at once, and tells the page how the copy goes
  (`follow_window/2`). What the rows and rules mean for the window
  (`Simulator.Outline`) is asked again when they change, not when the page
  is drawn.

  Everyone who may replay may use it (`Tests.SimulationParts.check/3`), asked
  again by every event.
  """
  use AlterneraWeb, :live_view

  require Ash.Query
  require Logger

  import AlterneraWeb.SimulationLive.Components
  import AlterneraWeb.SimulationLive.RecordedDialogs, only: [answer_dialog: 1, made: 1]
  import AlterneraWeb.SimulationLive.Window

  alias Alternera.Accounts.MemberName
  alias Alternera.ErrorMessage
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Testing.SavedRequest
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Hosts
  alias Alternera.Testing.Simulator.Outline
  alias Alternera.Testing.Simulator.OutsideSteps
  alias Alternera.Testing.Simulator.Recording
  alias Alternera.Testing.Test
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Components.ReplaySaved
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SimulationLive.Form
  alias AlterneraWeb.SimulationLive.FromRecorded
  alias AlterneraWeb.SimulationLive.RecordedDialogs
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.Tests.SimulationFrame
  alias AlterneraWeb.Tests.SimulationParts

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @runs_shown 25
  @sections ~w(setup runs)
  @refresh_ms 5_000

  @draft_salt "simulation draft"
  @draft_max_age_s 86_400

  # What the form stores of a simulation: the rest is the window's, which the
  # copy writes.
  @stored [
    :name,
    :environment_id,
    :duration_seconds,
    :send_rows,
    :answer_rules,
    :rest_mock_ids,
    :allowed_steps,
    :stop_at_failed_percent,
    :playback_speed,
    :repeat,
    :rest_volume,
    :rest_pipeline_id,
    :rest_time_factor,
    :sequence_header,
    :correlation_headers
  ]

  # What the condition editor's selects write.
  @condition_fields ~w(field negate value)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    if connected?(socket) do
      Hosts.subscribe()
      Process.send_after(self(), :load_nodes, @refresh_ms)
    end

    {:ok,
     socket
     |> assign(:page_title, "Simulation")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(simulation: nil, form: nil, open_rule: nil, dialog: nil)
     |> assign(made: [], may_record?: false)
     |> assign(tried?: false, problems: nil, refresh: nil)
     |> assign(opened: nil, stale?: false, steps_of: nil)
     |> assign(typed: %{from: "", to: ""}, choosing?: false, window_problems: nil)
     |> assign(outline: nil, outline_of: nil, outline_waits?: false, watching: nil)
     |> assign(outline_running: nil, outline_state: nil)
     |> assign(:load_nodes, load_nodes())
     |> assign(section: "setup", latest_run: nil, stopping: nil)
     |> assign(:runs, %{rows: [], page: 0, more?: false, error: nil})}
  end

  # The cluster's load nodes. A test sets another, to name some.
  defp load_nodes,
    do: Application.get_env(:alternera, :simulation_load_nodes, &Simulator.load_nodes/0).()

  # -- loading ---------------------------------------------------------------

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    %{current_user: user, tenant_id: tenant_id, simulation: shown} = socket.assigns
    socket = assign(socket, :section, section(id, params["simulation_tab"]))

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

  # One not saved yet has no runs.
  defp section("new", _tab), do: "setup"
  defp section(_id, tab) when tab in @sections, do: tab
  defp section(_id, _none), do: "setup"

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
        read?: read,
        tenant_query: socket.assigns.tenant_query
      },
      requests: requests,
      mocks: mocks,
      made: [],
      may_record?: may_record?(user, tenant_id),
      hosts: Hosts.load(tenant_id),
      clients: ClientCondition.options(tenant_id, user),
      unread: Enum.filter([requests_unread, mocks_unread], & &1),
      typed: typed(simulation, socket.assigns.timezone),
      choosing?: false,
      window_problems: nil
    )
    |> watch()
    |> put_form(form)
  end

  # Whether recorded traffic may become saved requests and mocks here.
  defp may_record?(user, tenant_id),
    do: ReplaySaved.offered?(tenant_id) and ReplaySaved.allowed?(user, tenant_id)

  # Hears how the copy of the simulation's window goes, once it is saved.
  defp watch(%{assigns: %{simulation: %{id: id}, watching: watching}} = socket)
       when id != watching do
    if connected?(socket) do
      with {:error, reason} <- Recording.subscribe(id) do
        Logger.error("The page of simulation #{id} does not follow its copy: #{inspect(reason)}")
      end

      assign(socket, :watching, id)
    else
      socket
    end
  end

  defp watch(socket), do: socket

  # The window's ends as its two fields hold them: the window it has, or the
  # last hour.
  defp typed(%{recorded_from: %DateTime{} = from, recorded_to: %DateTime{} = to}, timezone),
    do: typed(from, to, timezone)

  defp typed(_no_window, timezone) do
    now = DateTime.utc_now()
    typed(DateTime.add(now, -3600, :second), now, timezone)
  end

  defp typed(from, to, timezone) do
    %{
      from: FilterHelpers.format_datetime_local(from, timezone),
      to: FilterHelpers.format_datetime_local(to, timezone)
    }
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
        answered = answered(socket, saved)
        {Map.new(saved, &{&1.id, saved_request(&1, answered)}), nil}

      {:error, error} ->
        Logger.error("The saved requests of a simulation were not read: #{inspect(error)}")
        {%{}, "The saved requests could not be read, so they are shown as deleted."}
    end
  end

  # The exchanges they were saved from that still have an answer.
  defp answered(socket, saved) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    saved
    |> Enum.map(& &1.source_exchange_id)
    |> Enum.reject(&is_nil/1)
    |> FromRecorded.answered(user, tenant_id)
  end

  # The host alone of its URL: the rest can hold a credential.
  defp saved_request(saved, answered) do
    host =
      case SavedRequest.content(saved) do
        {:ok, %{url: url}} -> URI.parse(url).host
        {:error, _logged} -> nil
      end

    %{
      name: saved.name,
      method: saved.method,
      host: if(host != "", do: host),
      sendable?: sendable?(saved),
      from_recording?: saved.source_exchange_id != nil,
      recorded?: saved.source_exchange_id in answered
    }
  end

  # Whether this node serves the door the request was recorded at.
  defp sendable?(saved), do: ReplayExecutor.listening?(saved.direction)

  defp mocks(socket) do
    Test
    |> Ash.Query.filter(type == :mock)
    |> Ash.Query.select([:id, :name, :type, :enabled, :conditions])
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
    do: %{
      id: test.id,
      name: test.name || "Unnamed mock",
      enabled: test.enabled == true,
      # It answers nothing, and a run with it does not start.
      silent?: test.conditions in [nil, %{}, []]
    }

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
        socket
        |> assign(:runs, %{runs | rows: rows, more?: more?, error: nil})
        |> put_latest_run(if(page == 0, do: {:ok, rows}, else: newest_run(socket)))
        |> follow()

      {:error, error} ->
        Logger.error("The runs of simulation #{simulation.id} were not read: #{inspect(error)}")
        socket |> assign(:runs, %{runs | error: "The runs could not be read."}) |> follow()
    end
  end

  # The strip under the setup shows the newest, whichever page the list is on.
  defp put_latest_run(socket, {:ok, rows}) do
    latest = List.first(rows)
    stopping = socket.assigns.stopping

    assign(socket,
      latest_run: latest,
      stopping: if(latest && latest.status == :running && latest.id == stopping, do: stopping)
    )
  end

  # Kept as it was, and read again with the list while it goes.
  defp put_latest_run(socket, :error), do: socket

  defp newest_run(%{assigns: %{simulation: simulation}} = socket) do
    query = Ash.Query.select(SimulationRun, [:id, :status, :stop_reason, :started_at, :totals])

    case SimulationRun.list_for(simulation.id, opts(socket) ++ [query: query, page: [limit: 1]]) do
      {:ok, %{results: rows}} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "The newest run of simulation #{simulation.id} was not read: #{inspect(error)}"
        )

        :error
    end
  end

  # Read again while one goes, on the list or as the newest, or after a read
  # that failed. One timer at a time.
  defp follow(socket) do
    %{runs: runs, latest_run: latest} = socket.assigns
    going? = Enum.any?([latest | runs.rows], &match?(%{status: :running}, &1))
    if socket.assigns.refresh, do: Process.cancel_timer(socket.assigns.refresh)

    timer =
      if connected?(socket) and (runs.error != nil or going?),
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
    |> put_outline(form)
  end

  # What the rows and rules mean for the window, asked when they changed.
  #
  # The outline is three grouping queries over the window's copy, which can
  # hold millions of rows, so a task makes it (`start_async/3`) and the page
  # shows the outline it has until the task answers. `outline_of` is what the
  # page wants the outline of, `outline_running` what the task was given. One
  # task goes at a time: what changes while it goes waits for it to end, and
  # the newest is asked then (`handle_async/3`), so typing does not pile
  # queries up on the database, and an answer that is no longer the wanted
  # one is never shown.
  defp put_outline(%{assigns: %{simulation: %Simulation{} = simulation}} = socket, form) do
    with true <- Recording.ready?(simulation),
         {:ok, working} <- Form.working(form) do
      of = {simulation.id, simulation.recorded_from, simulation.recorded_to, working}

      cond do
        of == socket.assigns.outline_of ->
          assign(socket, :outline_waits?, false)

        same_window?(of, socket.assigns.outline_of) ->
          socket |> assign(outline_of: of, outline_waits?: false) |> build_outline()

        # Another window's outline says nothing of this one.
        true ->
          socket |> assign(outline: nil, outline_of: of, outline_waits?: false) |> build_outline()
      end
    else
      # A task that still goes is left to end: nobody wants its answer.
      false ->
        assign(socket, outline: nil, outline_of: nil, outline_state: nil, outline_waits?: false)

      :error ->
        assign(socket, :outline_waits?, socket.assigns.outline != nil)
    end
  end

  defp put_outline(socket, _form), do: socket

  defp same_window?({id, from, to, _working}, {id, from, to, _before}), do: true
  defp same_window?(_of, _before), do: false

  # Starts the task for what is wanted, unless one goes: that one's end does.
  defp build_outline(%{assigns: %{outline_running: nil, outline_of: of}} = socket) do
    {id, _from, _to, working} = of
    # Plain data alone: the task holds neither the socket nor its assigns.
    asked = Map.put(working, :id, id)
    make = outline_maker()

    socket
    |> assign(outline_running: of, outline_state: :building)
    |> start_async(:outline, fn -> make.(asked) end)
  end

  defp build_outline(socket), do: assign(socket, :outline_state, :building)

  # What makes an outline. A test sets another, to hold one back or fail it.
  defp outline_maker,
    do: Application.get_env(:alternera, :simulation_outline_maker, &Outline.build/1)

  @impl true
  def handle_async(:outline, result, socket) do
    %{outline_running: ran, outline_of: wanted} = socket.assigns
    socket = assign(socket, :outline_running, nil)

    case result do
      {:exit, reason} ->
        Logger.error(
          "The outline of simulation #{elem(ran, 0)} was not made: " <>
            Exception.format_exit(reason)
        )

      {:ok, _outline} ->
        :ok
    end

    {:noreply, outline_made(socket, result, ran, wanted)}
  end

  # The dialog may have been closed while the search went, and opened again:
  # one that has not searched yet takes no result of the one before it.
  def handle_async(:recorded, result, socket) do
    case {socket.assigns.dialog, result} do
      {%{kind: :requests, recorded: %{state: :loading}}, {:ok, {:ok, found}}} ->
        {:noreply, put_recorded(socket, Map.put(found, :state, :ready))}

      {%{kind: :requests, recorded: %{state: :loading}}, failed} ->
        # An error answer is logged where the search failed.
        with {:exit, reason} <- failed do
          Logger.error("A search of recorded traffic ended: #{Exception.format_exit(reason)}")
        end

        {:noreply, put_recorded(socket, %{state: :failed, rows: []})}

      _closed ->
        {:noreply, socket}
    end
  end

  # The window was removed while the task went.
  defp outline_made(socket, _result, _ran, nil), do: socket

  defp outline_made(socket, {:ok, outline}, wanted, wanted),
    do: assign(socket, outline: outline, outline_state: nil)

  # The outline the page has stays, and says that it is an older one.
  defp outline_made(socket, {:exit, _logged}, wanted, wanted),
    do: assign(socket, :outline_state, :failed)

  # The rows or rules changed while it went: the newest is asked now, and
  # this answer, of what they were, is not shown.
  defp outline_made(socket, _result, _ran, _wanted), do: build_outline(socket)

  defp opts(socket), do: [actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id]

  # -- events ----------------------------------------------------------------

  @impl true
  def handle_event(event, params, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    what =
      case event do
        "start" -> "start a simulation"
        "stop_run" -> "stop a run"
        "section" -> "open a simulation"
        _edit -> "change a simulation"
      end

    case SimulationParts.check(user, tenant_id, what) do
      :ok -> {:noreply, event(event, params, socket)}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp event("change", params, socket),
    do: socket |> put_typed(params) |> put_form(posted(socket, params))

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
          {"Not saved", Form.problems(form)}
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

        # One that goes was perhaps started elsewhere: Watch takes Start's place.
        socket |> load_runs() |> assign(:problems, {"Not started", messages})
    end
  end

  defp event("section", %{"tab" => tab}, %{assigns: %{simulation: %{id: id}}} = socket)
       when tab in @sections,
       do:
         push_patch(socket,
           to: SimulationParts.section_path(id, tab, socket.assigns.tenant_query)
         )

  # One not saved yet is its setup alone.
  defp event("section", _params, socket), do: socket

  defp event("stop_run", _params, %{assigns: %{latest_run: %{status: :running} = run}} = socket) do
    case Simulator.stop(run, MemberName.shown(socket.assigns.current_user)) do
      :ok ->
        # The list is read again every few seconds, and says how it ended.
        assign(socket, :stopping, run.id)

      {:error, :not_running} ->
        Logger.warning("Run #{run.id} was not stopped: it is not running")
        load_runs(socket)
    end
  end

  # It ended under an open page.
  defp event("stop_run", _params, socket), do: socket

  defp event("discard", _params, %{assigns: %{simulation: nil}} = socket), do: open(socket, nil)
  defp event("discard", params, socket), do: event("reload", params, socket)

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
         # A draft signed before the form had a field has the field as new.
         kept = Map.merge(Form.new(), draft.form),
         form = Form.put(kept, params, known(put_steps(socket, kept))),
         true <- draft.changed? or not Form.same?(form, kept),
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
        all =
          Enum.map(
            saved,
            &%{id: &1.id, name: &1.name, method: &1.method, sendable?: sendable?(&1)}
          )

        assign(socket, :dialog, %{
          kind: :requests,
          tab: "saved",
          find: "",
          all: all,
          recorded: if(socket.assigns.may_record?, do: searched())
        })

      {:error, error} ->
        Logger.error("The saved requests were not listed: #{inspect(error)}")
        put_flash(socket, :error, "The saved requests could not be read.")
    end
  end

  defp event("add_request", %{"id" => id}, socket) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %SavedRequest{} = saved} <-
           SavedRequest |> Ash.Query.filter(id == ^id) |> Ash.read_one(opts(socket)) do
      add_request(socket, saved)
    else
      other ->
        Logger.warning("Saved request #{inspect(id)} was not added: #{inspect(other)}")
        put_flash(socket, :error, "That saved request is gone.")
    end
  end

  defp event(
         "requests_tab",
         %{"tab" => tab},
         %{assigns: %{dialog: %{kind: :requests, recorded: %{} = recorded} = dialog}} = socket
       )
       when tab in ["saved", "recorded"] do
    socket = assign(socket, :dialog, %{dialog | tab: tab})
    if tab == "recorded" and recorded.state == nil, do: search_recorded(socket), else: socket
  end

  defp event(
         "find_recorded",
         %{"find" => find, "hours" => hours},
         %{assigns: %{dialog: %{kind: :requests, recorded: %{}}}} = socket
       )
       when is_binary(find) do
    if FromRecorded.range?(hours),
      do: socket |> put_recorded(%{find: find, hours: hours, chosen: nil}) |> search_recorded(),
      else: socket
  end

  # An empty id takes the choice back.
  defp event(
         "choose_recorded",
         %{"id" => id},
         %{assigns: %{dialog: %{kind: :requests, recorded: %{rows: rows}}}} = socket
       ) do
    case Enum.find(rows, &(&1.id == id)) do
      nil -> put_recorded(socket, %{chosen: nil, error: nil})
      row -> put_recorded(socket, %{chosen: id, name: FromRecorded.name(row), error: nil})
    end
  end

  defp event(
         "save_recorded",
         %{"name" => name},
         %{assigns: %{dialog: %{kind: :requests, recorded: %{chosen: id}}}} = socket
       )
       when is_binary(name) and is_binary(id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    if may_record?(user, tenant_id) do
      case FromRecorded.save(id, name, user, tenant_id) do
        {:ok, saved, redacted?} ->
          socket |> add_request(saved) |> say_redacted(redacted?)

        {:error, message} ->
          put_recorded(socket, %{name: name, error: message})
      end
    else
      refuse_recorded(socket)
    end
  end

  defp event("open_answers", params, socket) do
    %{form: form, requests: requests, current_user: user, tenant_id: tenant_id} = socket.assigns

    with {:may, true} <- {:may, may_record?(user, tenant_id)},
         %{} = place <- uncovered(socket, params),
         sent = Form.sent_to(form, requests, place),
         {:ok, [_ | _] = answers} <- FromRecorded.answers(sent, user, tenant_id) do
      assign(socket, :dialog, %{
        kind: :answers,
        answers: Enum.uniq_by(answers, &{&1.method, &1.path}),
        names: Map.new(answers, &{&1.saved_request_id, mock_name(&1)}),
        reach: "path",
        without: length(sent) - length(answers),
        error: nil
      })
    else
      {:may, false} -> refuse_recorded(socket)
      # A rule covers it since.
      nil -> socket
      {:ok, []} -> put_flash(socket, :error, "The recorded answer is no longer stored.")
      {:error, message} -> put_flash(socket, :error, message)
    end
  end

  defp event("change_answer", params, %{assigns: %{dialog: %{kind: :answers}}} = socket),
    do: assign(socket, :dialog, answer_posted(socket.assigns.dialog, params))

  defp event("create_mocks", params, %{assigns: %{dialog: %{kind: :answers}}} = socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    dialog = answer_posted(socket.assigns.dialog, params)

    if may_record?(user, tenant_id),
      do: create_mocks(assign(socket, :dialog, dialog), RecordedDialogs.rows(dialog)),
      else: refuse_recorded(socket)
  end

  defp event("add_rule_for", params, socket) do
    case uncovered(socket, params) do
      nil ->
        socket

      %{host: host, method: method} ->
        conditions =
          if method,
            do: %{"0" => %{"type" => "method", "operator" => "equals", "value" => method}},
            else: %{}

        {form, key} = Form.add_rule(socket.assigns.form, host, conditions, [])
        socket |> assign(:open_rule, key) |> put_form(form)
    end
  end

  defp event("remove_request", %{"key" => key}, socket),
    do: put_form(socket, Form.remove_request(socket.assigns.form, key))

  defp event("add_rule", _params, socket) do
    {form, key} = Form.add_rule(socket.assigns.form)
    socket |> assign(:open_rule, key) |> put_form(form)
  end

  defp event("add_recorded", _params, socket) do
    {form, key} = Form.add_recorded(socket.assigns.form)
    socket |> assign(:open_rule, key) |> put_form(form)
  end

  defp event("choose_window", _params, socket), do: assign(socket, :choosing?, true)

  defp event("cancel_window", _params, socket),
    do: assign(socket, choosing?: false, window_problems: nil)

  defp event("copy_window", _params, %{assigns: %{simulation: %Simulation{} = shown}} = socket) do
    %{typed: typed, timezone: timezone, current_user: user} = socket.assigns

    with {:ok, from} <- moment(typed.from, timezone, "starts"),
         {:ok, to} <- moment(typed.to, timezone, "ends"),
         {:ok, simulation} <- fetch(socket, shown.id),
         {:ok, simulation} <- Recording.copy(simulation, from, to, user) do
      socket |> assign(choosing?: false, window_problems: nil) |> follow_window(simulation)
    else
      {:error, messages} ->
        messages = List.wrap(messages)

        Logger.warning(
          "The window of simulation #{shown.id} was not copied: #{Enum.join(messages, " ")}"
        )

        assign(socket, :window_problems, messages)
    end
  end

  defp event("remove_window", _params, %{assigns: %{simulation: %Simulation{} = shown}} = socket) do
    with {:ok, simulation} <- fetch(socket, shown.id),
         {:ok, simulation} <- Recording.clear(simulation, socket.assigns.current_user) do
      socket
      |> assign(choosing?: false, window_problems: nil)
      |> assign(:typed, typed(simulation, socket.assigns.timezone))
      |> follow_window(simulation)
      |> put_flash(:info, "The window was removed.")
    else
      {:error, messages} ->
        messages = List.wrap(messages)

        Logger.warning(
          "The window of simulation #{shown.id} was not removed: #{Enum.join(messages, " ")}"
        )

        assign(socket, :problems, {"Not removed", messages})
    end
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

  # -- from recorded traffic -------------------------------------------------

  # A search of recorded traffic not made yet: `state` is then `:loading`,
  # `:ready` or `:failed`. `chosen` is the exchange that is being named.
  defp searched do
    %{
      find: "",
      hours: "1",
      state: nil,
      rows: [],
      among: "",
      partial?: false,
      chosen: nil,
      name: "",
      error: nil
    }
  end

  defp put_recorded(socket, changes),
    do:
      update(socket, :dialog, fn dialog ->
        %{dialog | recorded: Map.merge(dialog.recorded, changes)}
      end)

  # In a task: a day of traffic takes its time. Only the last one asked for
  # is answered to (`start_async/3`). The rows there are stay until it is.
  defp search_recorded(socket) do
    %{current_user: user, tenant_id: tenant_id, dialog: %{recorded: recorded}} = socket.assigns
    %{find: find, hours: hours} = recorded

    socket
    |> put_recorded(%{state: :loading})
    |> start_async(:recorded, fn -> FromRecorded.list(find, hours, user, tenant_id) end)
  end

  defp add_request(socket, saved) do
    answered = answered(socket, [saved])

    socket
    |> assign(:dialog, nil)
    |> update(:requests, &Map.put(&1, saved.id, saved_request(saved, answered)))
    |> put_form(
      Form.add_request(socket.assigns.form, saved.id, pipeline_of(saved, known(socket)))
    )
  end

  defp say_redacted(socket, false), do: socket

  defp say_redacted(socket, true) do
    put_flash(
      socket,
      :info,
      "The request was saved. A value in it was redacted when it was recorded, and is sent as the redaction mark: open it in Replay to give the real one."
    )
  end

  defp refuse_recorded(socket) do
    Logger.warning(
      "Refused to use recorded traffic in a simulation of tenant #{socket.assigns.tenant_id}"
    )

    socket
    |> assign(dialog: nil, may_record?: false)
    |> put_flash(:error, "Requests and mocks cannot be made in this tenant, or not by you.")
  end

  # What the button named, if no rule covers it still.
  defp uncovered(socket, params) do
    socket.assigns.form
    |> Form.uncovered(socket.assigns.requests)
    |> Enum.find(&(&1.host == params["host"] and &1.method == params["method"]))
  end

  defp mock_name(answer), do: String.slice(answer.request, 0, 185) <> " (simulation)"

  defp answer_posted(dialog, params) do
    names = if is_map(params["names"]), do: params["names"], else: %{}

    %{
      dialog
      | names: Map.new(dialog.names, fn {id, name} -> {id, text(names[id], name)} end),
        reach: if(params["reach"] in ["path", "host"], do: params["reach"], else: dialog.reach)
    }
  end

  defp text(text, _before) when is_binary(text), do: text
  defp text(_none, before), do: before

  # One at a time, each with its rule: one that fails leaves the others made.
  defp create_mocks(socket, []), do: assign(socket, :dialog, nil)

  defp create_mocks(socket, [answer | rest]) do
    %{current_user: user, tenant_id: tenant_id, dialog: dialog} = socket.assigns
    reach = if dialog.reach == "host", do: :host, else: :path
    name = dialog.names[answer.saved_request_id]

    case FromRecorded.create_mock(answer, name, reach, {user, tenant_id}) do
      {:ok, mock} ->
        conditions = FromRecorded.conditions(answer, reach)
        {form, _key} = Form.add_rule(socket.assigns.form, answer.host, conditions, [mock.id])

        socket
        |> update(:mocks, &Map.put(&1, mock.id, mock(mock)))
        |> update(:made, &(&1 ++ [%{id: mock.id, name: mock.name}]))
        |> assign(:dialog, %{dialog | answers: List.delete(dialog.answers, answer)})
        |> put_form(form)
        |> create_mocks(rest)

      {:error, message} ->
        assign(socket, :dialog, %{dialog | error: "#{name} was not created. #{message}"})
    end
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

  defp put_typed(socket, %{"window" => %{} = window}) do
    typed = socket.assigns.typed

    assign(socket, :typed, %{
      from: if(is_binary(window["from"]), do: window["from"], else: typed.from),
      to: if(is_binary(window["to"]), do: window["to"], else: typed.to)
    })
  end

  defp put_typed(socket, _params), do: socket

  defp moment(text, timezone, ends) do
    case DatetimeHelpers.parse_datetime(text, timezone) do
      %DateTime{} = at -> {:ok, at}
      nil -> {:error, "Give the date and time the window #{ends}."}
    end
  end

  # The simulation as the copy of its window left it. The copy writes the
  # window alone, so a page whose simulation is otherwise as it was opened
  # stays one that can be saved; one saved by someone else meanwhile does not.
  defp follow_window(socket, simulation) do
    %{simulation: shown, form: form, baseline: baseline} = socket.assigns
    ours? = same?(socket, shown) and Map.take(simulation, @stored) == Map.take(shown, @stored)
    socket = assign(socket, :simulation, simulation)

    if ours? do
      # The first copy says that the recording answers what no rule matches.
      rest = Form.of(simulation).rest
      follows? = simulation.rest_answer != shown.rest_answer
      form = if follows? and form.rest == baseline.rest, do: %{form | rest: rest}, else: form
      baseline = if follows?, do: %{baseline | rest: rest}, else: baseline

      socket |> assign(opened: version(simulation), baseline: baseline) |> put_form(form)
    else
      put_form(socket, form)
    end
  end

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
      made: [],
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

  # Load nodes come and go under an open page.
  def handle_info(:load_nodes, socket) do
    Process.send_after(self(), :load_nodes, @refresh_ms)
    nodes = load_nodes()

    if nodes == socket.assigns.load_nodes,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :load_nodes, nodes)}
  end

  def handle_info({:simulator_hosts_changed, tenant_id}, socket) do
    if tenant_id == socket.assigns.tenant_id,
      do: {:noreply, assign(socket, :hosts, Hosts.load(tenant_id))},
      else: {:noreply, socket}
  end

  # How far the copy has come is told, not saved.
  def handle_info(
        {:simulation_recording, id, %{"status" => "copying", "copied" => _count} = recording},
        %{assigns: %{simulation: %Simulation{id: id} = simulation}} = socket
      ) do
    if Recording.copying?(simulation),
      do: {:noreply, assign(socket, :simulation, %{simulation | recording: recording})},
      else: {:noreply, socket}
  end

  def handle_info(
        {:simulation_recording, id, _recording},
        %{assigns: %{simulation: %Simulation{id: id}}} = socket
      ) do
    case fetch(socket, id) do
      {:ok, %Simulation{} = simulation} -> {:noreply, follow_window(socket, simulation)}
      # Said by `fetch/2`. The page stays as it is.
      {:error, _logged} -> {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # -- drawing ---------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:workspace}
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
      fill
    >
      <:sections :if={@form} title={@page_title} kind="Simulation">
        <SimulationFrame.sections
          active={@section}
          saved?={@simulation != nil}
          running?={@latest_run != nil and @latest_run.status == :running}
        />
        <SimulationFrame.summary
          form={@form}
          requests={@requests}
          hosts={@hosts}
          environments={@environments}
          window={window_words(@simulation, @timezone)}
          window_seconds={window_seconds(@simulation, @form)}
          links?={@section == "setup"}
        />
      </:sections>
      <:heading
        :let={crumbs}
        :if={@form}
        crumbs={[
          {"Tests", SystemsComponents.href(@tenant_query, "/tests")},
          {"Simulations", SimulationParts.list_path(@tenant_query)}
        ]}
      >
        <.page_heading
          id="simulation"
          title={@page_title}
          crumbs={crumbs}
        >
          <.help_link topic={:simulation} />
          <SimulationParts.run_pill
            :if={running(@latest_run)}
            id="simulation-running"
            status={:running}
          />
        </.page_heading>
      </:heading>
      <:actions :if={@form}>
        <span
          :if={why_not_start(assigns) && !running(@latest_run)}
          id="simulation-start-why"
          class="text-sm text-gray-600 dark:text-gray-300"
        >
          {why_not_start(assigns)}
        </span>
        <.link
          :if={running(@latest_run)}
          id="simulation-watch"
          navigate={SimulationParts.run_path(@simulation.id, running(@latest_run).id, @tenant_query)}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          Watch the run
        </.link>
        <.alternera_button
          :if={!running(@latest_run)}
          id="simulation-start"
          size="small"
          phx-click="start"
          phx-disable-with="Starting…"
          disabled={why_not_start(assigns) != nil}
          aria-describedby={why_not_start(assigns) && "simulation-start-why"}
        >
          Start
        </.alternera_button>
      </:actions>
      <div
        :if={@form}
        id="simulation-page"
        class="alternera-page-fill-scroll space-y-5 bg-gray-50 px-4 py-4 sm:px-6 dark:bg-gray-900"
      >
        <% shown_errors = if @tried?, do: @errors, else: Form.typing_errors(@errors) %>
        <% window? = @simulation != nil and @simulation.recorded_from != nil %>
        <% ready? = @simulation != nil and Recording.ready?(@simulation) %>
        <% played =
          if ready? and Form.plays?(@form),
            do: Form.played(@form, Recording.window_us(@simulation) / 1_000_000) %>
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
          class={["space-y-5", @section != "setup" && "hidden"]}
        >
          <input type="hidden" id="simulation-draft" name="draft" value={draft(assigns)} />
          <.settings
            form={@form}
            errors={shown_errors}
            environments={@environments}
            plays?={ready? and Form.plays?(@form)}
            load_nodes={@load_nodes}
          />
          <.window
            simulation={@simulation}
            form={@form}
            errors={shown_errors}
            typed={@typed}
            choosing?={@choosing?}
            problems={@window_problems}
            timezone={@timezone}
          />
          <.warnings
            form={@form}
            requests={@requests}
            hosts={@hosts}
            may_record?={@may_record?}
          />
          <.made made={@made} tenant_query={@tenant_query} />
          <.sent
            form={@form}
            errors={shown_errors}
            requests={@requests}
            prepare={@prepare}
            seconds={played && elem(played, 1)}
          >
            <:recorded :if={window? or @form.recorded != []}>
              <.recorded_rows
                form={@form}
                errors={shown_errors}
                prepare={@prepare}
                clients={@clients}
                open={@open_rule}
                outline={@outline}
                ready?={ready?}
                seconds={played && elem(played, 1)}
              />
            </:recorded>
          </.sent>
          <.answers
            form={@form}
            errors={shown_errors}
            mocks={@mocks}
            hosts={@hosts}
            prepare={@prepare}
            clients={@clients}
            open={@open_rule}
            window?={window?}
            tenant_query={@tenant_query}
          />
          <.outline
            :if={@outline || @outline_state == :building}
            outline={@outline}
            form={@form}
            clients={@clients}
            waits?={@outline_waits?}
            state={@outline_state}
          />
          <.problems :if={ready?} recording={@simulation.recording} outline={@outline} />
          <.outside_steps steps={@steps} ticked={@form.steps} tenant_query={@tenant_query} />
        </form>

        <.runs
          :if={@simulation && @section == "runs"}
          runs={@runs}
          simulation_id={@simulation.id}
          timezone={@timezone}
          tenant_query={@tenant_query}
        />
      </div>
      <SimulationFrame.strip
        :if={@form && @section == "setup" && @latest_run}
        run={@latest_run}
        simulation_id={@simulation.id}
        timezone={@timezone}
        tenant_query={@tenant_query}
        stopping?={@stopping == @latest_run.id}
      />
      <div :if={@form && @section == "setup"} id="simulation-foot" class="alternera-page-foot">
        <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-xs text-gray-600 dark:text-gray-300">
          <span :if={@changed?} id="simulation-unsaved" class="alternera-pill alternera-pill-amber">
            Unsaved changes
          </span>
          <span :if={@simulation == nil}>Not saved yet</span>
          <span :if={@simulation} id="simulation-saved-at">
            Saved {FormatHelpers.format_timestamp(@simulation.updated_at, @timezone)}
          </span>
          <span :if={@changed? and @latest_run != nil and @latest_run.status == :running}>
            · the run that goes keeps the setup it started with
          </span>
        </div>
        <div class="ml-auto flex items-center gap-2">
          <.alternera_button
            :if={@changed?}
            id="simulation-discard"
            variant="danger-outline"
            phx-click="discard"
            data-confirm="Discard the changes you made on this page?"
          >
            Discard
          </.alternera_button>
          <.alternera_button
            id="simulation-save"
            type="submit"
            form="simulation-form"
            phx-disable-with="Saving…"
          >
            Save
          </.alternera_button>
        </div>
      </div>

      <.request_dialog
        :if={match?(%{kind: :requests}, @dialog)}
        dialog={@dialog}
        timezone={@timezone}
        tenant_query={@tenant_query}
      />
      <.answer_dialog :if={match?(%{kind: :answers}, @dialog)} dialog={@dialog} />
      <.mock_dialog
        :if={match?(%{kind: :mocks}, @dialog)}
        dialog={@dialog}
        tenant_query={@tenant_query}
      />
    </Layouts.app>
    """
  end

  # The recorded window it holds a copy of, in words; nil without one.
  defp window_words(
         %{recorded_from: %DateTime{} = from, recorded_to: %DateTime{} = to},
         timezone
       ),
       do:
         "#{FormatHelpers.format_timestamp(from, timezone)} to " <>
           FormatHelpers.format_timestamp(to, timezone)

  defp window_words(_no_window, _timezone), do: nil

  # How long the window is played, once it is copied and something of it is.
  defp window_seconds(nil, _form), do: nil

  defp window_seconds(simulation, form) do
    with true <- Recording.ready?(simulation) and Form.plays?(form),
         {_pass, seconds} <- Form.played(form, Recording.window_us(simulation) / 1_000_000) do
      seconds
    else
      _not_played -> nil
    end
  end

  # The run that goes: a simulation has one at most, and it is the newest.
  defp running(%{status: :running} = run), do: run
  defp running(_ended_or_none), do: nil

  defp why_not_start(%{simulation: nil}), do: "Save it before you start it"
  defp why_not_start(%{changed?: true}), do: "Save your changes before you start"
  defp why_not_start(_assigns), do: nil
end
