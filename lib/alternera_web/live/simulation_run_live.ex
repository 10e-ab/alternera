defmodule AlterneraWeb.SimulationRunLive do
  @moduledoc """
  One run of a simulation, `/tests/simulations/:id/runs/:run_id`: how far it
  has come, what it sent and what answered (`Testing.SimulationRun`).

  While the run goes, its process sends the page its result every second
  (`Simulator.subscribe/1`). The page subscribes before it reads the row, so
  it misses no result, and reads the row again when it hears nothing for a
  while: the run's node may be gone. A run that is over is drawn from its row
  alone.

  `/tests/simulations/find/runs/:run_id` finds the simulation of a run and
  goes to its page: an exchange knows its run alone.

  For those who may run simulations (`SimulationParts.check/3`).
  """

  use AlterneraWeb, :live_view

  require Ash.Query
  require Logger

  import AlterneraWeb.SimulationRunLive.Chart, only: [chart: 1]
  import AlterneraWeb.Tests.SimulationParts

  alias Alternera.Accounts.MemberName
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SimulationRunLive.Result
  alias AlterneraWeb.SimulationRunLive.Tables
  alias AlterneraWeb.Tests.SimulationFrame

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @quiet_ms 15_000

  # The runs the sidebar lists; Runs has them all.
  @latest_shown 8

  @events %{
    "stop" => "stop this run",
    "run_again" => "start a simulation",
    "filter" => "read this run",
    "toggle" => "read this run",
    "section" => "open a simulation"
  }

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Run")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(run: nil, heard_at: nil, stopping: false, refused: nil, unread?: false)
     |> assign(:latest, [])
     |> assign(text: "", only_failed: false, only_slower: false, open: MapSet.new())}
  end

  @impl true
  def handle_params(%{"id" => "find", "run_id" => run_id}, _uri, socket) do
    %{current_user: user, tenant_id: tenant_id, tenant_query: query} = socket.assigns

    with :ok <- check(user, tenant_id, "see a simulation's run"),
         {:ok, run_id} <- cast(run_id),
         {:ok, %{simulation_id: id}} when is_binary(id) <-
           Ash.get(SimulationRun, run_id, [error?: false] ++ opts(socket)) do
      {:noreply, push_navigate(socket, to: run_path(id, run_id, query))}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, socket |> put_flash(:error, message) |> push_navigate(to: list_path(query))}

      other ->
        Logger.warning("Run #{inspect(run_id)} was not found in #{tenant_id}: #{inspect(other)}")

        {:noreply,
         socket
         |> put_flash(:error, "The run is gone. Its simulation may have been deleted.")
         |> push_navigate(to: list_path(query))}
    end
  end

  def handle_params(%{"id" => id, "run_id" => run_id}, _uri, socket) do
    %{current_user: user, tenant_id: tenant_id, tenant_query: query} = socket.assigns

    with :ok <- check(user, tenant_id, "see a simulation's run"),
         {:ok, id} <- cast(id),
         {:ok, run_id} <- cast(run_id),
         :ok <- subscribe(socket, run_id),
         {:ok, run} <- read(socket, id, run_id) do
      {:noreply, socket |> show(run) |> load_latest() |> listen()}
    else
      {:error, message} ->
        {:noreply, socket |> put_flash(:error, message) |> push_navigate(to: list_path(query))}

      :error ->
        Logger.warning(
          "Run #{inspect(run_id)} of simulation #{inspect(id)} in #{tenant_id} is not there"
        )

        {:noreply,
         socket
         |> put_flash(:error, "There is no such run in this tenant.")
         |> push_navigate(to: list_path(query))}
    end
  end

  # `cast/1` also takes any 16 bytes for a raw uuid.
  defp cast(id) when byte_size(id) == 36, do: Ecto.UUID.cast(id)
  defp cast(_id), do: :error

  defp subscribe(socket, run_id) do
    with true <- connected?(socket), {:error, reason} <- Simulator.subscribe(run_id) do
      # The row is read again every few seconds all the same.
      Logger.error("The page of run #{run_id} does not follow it: #{inspect(reason)}")
    end

    :ok
  end

  defp read(socket, id, run_id) do
    SimulationRun
    |> Ash.Query.filter(id == ^run_id and simulation_id == ^id)
    |> Ash.Query.load([:simulation, :started_by])
    |> Ash.read_one(opts(socket))
    |> case do
      {:ok, %SimulationRun{simulation: %Simulation{}} = run} ->
        {:ok, run}

      {:ok, _none} ->
        :error

      {:error, error} ->
        Logger.error("Run #{run_id} was not read: #{inspect(error)}")
        {:error, "The run could not be read."}
    end
  end

  defp opts(socket), do: [actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id]

  defp show(socket, run) do
    assign(socket,
      run: run,
      unread?: false,
      page_title: "Run of #{run.simulation.name}",
      sent: Result.sent(run),
      answers: Result.answers(run)
    )
  end

  # The simulation's newest runs, for the sidebar, without their setups. Read
  # when the page's own run begins or ends.
  defp load_latest(%{assigns: %{run: run}} = socket) do
    query = Ash.Query.select(SimulationRun, [:id, :status, :stop_reason, :started_at, :totals])

    case SimulationRun.list_for(
           run.simulation_id,
           opts(socket) ++ [query: query, page: [limit: @latest_shown]]
         ) do
      {:ok, %{results: rows}} ->
        assign(socket, :latest, rows)

      {:error, error} ->
        Logger.error(
          "The runs of simulation #{run.simulation_id} were not read: #{inspect(error)}"
        )

        socket
    end
  end

  # The page's run as it is now, among them or, an older one, after them.
  defp with_current(latest, run) do
    if Enum.any?(latest, &(&1.id == run.id)),
      do: Enum.map(latest, &if(&1.id == run.id, do: run, else: &1)),
      else: latest ++ [run]
  end

  # Asks for a look at the row when the run has been quiet, or stops
  # listening once it is over.
  defp listen(%{assigns: %{run: %{status: :running}}} = socket) do
    if connected?(socket), do: Process.send_after(self(), :quiet?, @quiet_ms)
    assign(socket, :heard_at, now())
  end

  defp listen(%{assigns: %{run: run}} = socket) do
    if connected?(socket), do: Simulator.unsubscribe(run.id)
    assign(socket, :stopping, false)
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def handle_info(
        {:simulation_run, id, result},
        %{assigns: %{run: %{id: id, status: :running} = run}} = socket
      ) do
    socket = socket |> show(struct(run, result)) |> assign(:heard_at, now())

    {:noreply,
     if(result.status == :running, do: socket, else: socket |> load_latest() |> listen())}
  end

  def handle_info(:quiet?, %{assigns: %{run: %{status: :running}}} = socket) do
    quiet_ms = now() - socket.assigns.heard_at

    if quiet_ms >= @quiet_ms do
      {:noreply, reread(socket)}
    else
      Process.send_after(self(), :quiet?, @quiet_ms - quiet_ms)
      {:noreply, socket}
    end
  end

  # A result sent before the row said the run was over, among others.
  def handle_info(_message, socket), do: {:noreply, socket}

  defp reread(%{assigns: %{run: run, tenant_query: query}} = socket) do
    case read(socket, run.simulation_id, run.id) do
      {:ok, run} ->
        socket |> show(run) |> load_latest() |> listen()

      # It may be going all the same: the page stays, and tries again.
      {:error, _logged} ->
        socket |> assign(:unread?, true) |> listen()

      :error ->
        socket
        |> put_flash(:error, "The run is gone.")
        |> push_navigate(to: list_path(query))
    end
  end

  @impl true
  def handle_event(event, params, socket) when is_map_key(@events, event) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case check(user, tenant_id, @events[event]) do
      :ok -> event(event, params, socket)
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp event("stop", _params, %{assigns: %{run: %{status: :running} = run}} = socket) do
    case Simulator.stop(run, person(socket.assigns.current_user)) do
      :ok ->
        # The run's last result follows, and says how it ended.
        {:noreply, assign(socket, stopping: true, refused: nil)}

      {:error, :not_running} ->
        Logger.warning("Run #{run.id} was not stopped: it is not running")
        socket = reread(socket)

        refused =
          if socket.assigns.run.status == :running,
            do: {"Not stopped", ["The run does not answer. It may be over already."]}

        {:noreply, assign(socket, :refused, refused)}
    end
  end

  defp event("run_again", _params, %{assigns: %{run: %{status: status} = run}} = socket)
       when status != :running do
    with {:ok, simulation} <- Ash.get(Simulation, run.simulation_id, opts(socket)),
         {:ok, new} <- Simulator.start(simulation, socket.assigns.current_user) do
      path = run_path(run.simulation_id, new.id, socket.assigns.tenant_query)
      {:noreply, push_navigate(socket, to: path)}
    else
      {:error, messages} when is_list(messages) ->
        Logger.warning("Simulation #{run.simulation_id} was not started: #{inspect(messages)}")
        {:noreply, assign(socket, :refused, {"Not started", messages})}

      {:error, error} ->
        Logger.error("Simulation #{run.simulation_id} was not read: #{inspect(error)}")

        {:noreply,
         assign(socket, :refused, {"Not started", ["The simulation could not be read."]})}
    end
  end

  # The run ended, or began to, under an open page.
  defp event(event, _params, socket) when event in ["stop", "run_again"], do: {:noreply, socket}

  defp event("section", %{"tab" => tab}, socket) when tab in ~w(setup runs) do
    %{run: run, tenant_query: query} = socket.assigns
    {:noreply, push_navigate(socket, to: section_path(run.simulation_id, tab, query))}
  end

  defp event("section", _params, socket), do: {:noreply, socket}

  defp event("filter", params, socket) do
    text = if is_binary(params["text"]), do: String.slice(params["text"], 0, 200), else: ""

    {:noreply,
     assign(socket,
       text: text,
       only_failed: params["only_failed"] == "true",
       only_slower: params["only_slower"] == "true"
     )}
  end

  defp event("toggle", %{"row" => id}, socket) do
    open = socket.assigns.open

    cond do
      MapSet.member?(open, id) ->
        {:noreply, assign(socket, :open, MapSet.delete(open, id))}

      Enum.any?(socket.assigns.sent, &(&1.id == id)) ->
        {:noreply, assign(socket, :open, MapSet.put(open, id))}

      true ->
        {:noreply, socket}
    end
  end

  defp event("toggle", _params, socket), do: {:noreply, socket}

  defp person(user), do: MemberName.shown(user)

  # ---- Drawing -------------------------------------------------------------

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
      current_uri={list_path(@tenant_query)}
      active_section={:tests}
    >
      <:sections :if={@run} title={@run.simulation.name} kind="Simulation">
        <SimulationFrame.sections
          active="runs"
          running?={@run.status == :running or Enum.any?(@latest, &(&1.status == :running))}
        />
        <SimulationFrame.latest
          runs={with_current(@latest, @run)}
          current={@run.id}
          simulation_id={@run.simulation_id}
          timezone={@timezone}
          tenant_query={@tenant_query}
        />
      </:sections>
      <:heading
        :let={crumbs}
        :if={@run}
        crumbs={[
          {"Simulations", list_path(@tenant_query)},
          {@run.simulation.name, simulation_path(@run.simulation_id, @tenant_query)}
        ]}
      >
        <.page_heading
          id="run"
          title={"Run of #{moment(@run.started_at, @timezone)}"}
          crumbs={crumbs}
        >
          <.help_link topic={:simulation_run} />
          <.run_pill id="run-status" status={@run.status} stop_reason={@run.stop_reason} />
          <.outcome_pill id="run-outcome" status={@run.status} totals={@run.totals} />
        </.page_heading>
      </:heading>
      <:lede :if={@run}>
        <p id="run-started">{started(@run)}</p>
        <% playback = Result.playback(@run) %>
        <p :if={playback} id="run-playback">{playback}</p>
      </:lede>
      <:actions :if={@run}>
        <.alternera_button
          :if={@run.status == :running}
          id="run-stop"
          size="small"
          variant="danger"
          phx-click="stop"
          busy
          spinning={@stopping}
          disabled={@stopping}
        >
          Stop
        </.alternera_button>
        <.link
          id="run-monitor"
          navigate={monitor_path(assigns).(%{})}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          Show in the monitor
        </.link>
        <.alternera_button
          :if={@run.status != :running}
          id="run-again"
          size="small"
          phx-click="run_again"
          busy
        >
          Run again
        </.alternera_button>
      </:actions>
      <div :if={@run} id="simulation-run" class="space-y-5">
        <.callout :if={@refused} kind={:error} id="run-refused" role="alert">
          <:title>{elem(@refused, 0)}</:title>
          <p :for={message <- elem(@refused, 1)}>{message}</p>
        </.callout>
        <.callout :if={@unread?} kind={:warning} id="run-unread" role="status">
          The run could not be read just now, so what is shown may be old. The page tries again by
          itself.
        </.callout>
        <% ending = Result.ending(@run) %>
        <.callout :if={ending} kind={:warning} id="run-ending" role="status">
          <:title>{elem(ending, 0)}</:title>
          {elem(ending, 1)}
        </.callout>
        <% recorder = Result.recorder(@run) %>
        <.callout :if={recorder} kind={:info} id="run-recorder" role="status">
          <:title>{recorder}</:title>
          Response times from then are longer than the systems’ own.
        </.callout>

        <.callout
          :if={Result.loader(@run).unread?}
          kind={:warning}
          id="run-window-unread"
          role="status"
        >
          <:title>The run ended before the recorded window was read to its end</:title>
          The requests that were not read were not sent, and are not counted as planned.
        </.callout>

        <dl
          id="run-figures"
          class="alternera-card grid gap-x-6 gap-y-4 p-4 [grid-template-columns:repeat(auto-fit,minmax(210px,1fr))]"
        >
          <div :for={tile <- Result.tiles(@run, ends(@run, @timezone))} id={"figure-#{tile.id}"}>
            <dt class="text-sm font-semibold text-gray-900 dark:text-white">{tile.label}</dt>
            <dd class="mt-1 text-xl font-semibold tabular-nums text-gray-900 dark:text-white">
              {tile.value}
            </dd>
            <dd class="mt-1 text-xs text-gray-600 dark:text-gray-300">{tile.detail}</dd>
          </div>
        </dl>

        <.chart run={@run} />

        <form
          id="run-filter"
          phx-change="filter"
          phx-submit="filter"
          class="alternera-card flex flex-wrap items-center gap-x-5 gap-y-3 px-4 py-3"
        >
          <input
            type="search"
            id="run-filter-text"
            name="text"
            value={@text}
            phx-debounce="200"
            autocomplete="off"
            aria-label="Filter by name or host"
            placeholder="Filter by name or host, such as orders"
            class="alternera-input min-w-0 flex-1 basis-72"
          />
          <label class="flex cursor-pointer items-center gap-2 text-sm text-gray-700 dark:text-gray-200">
            <input
              type="checkbox"
              id="run-filter-failed"
              name="only_failed"
              value="true"
              checked={@only_failed}
              class="alternera-check"
            /> Only with failures
          </label>
          <label
            :if={Result.window(@run)}
            class="flex cursor-pointer items-center gap-2 text-sm text-gray-700 dark:text-gray-200"
          >
            <input
              type="checkbox"
              id="run-filter-slower"
              name="only_slower"
              value="true"
              checked={@only_slower}
              class="alternera-check"
            /> Only slower than recorded
          </label>
        </form>

        <Tables.sent
          rows={Result.filter_sent(@sent, @text, @only_failed, @only_slower)}
          open={@open}
          monitor={monitor_path(assigns)}
          window?={Result.window(@run) != nil}
          tenant_query={@tenant_query}
        />
        <Tables.links rows={Result.links(@run)} />
        <Tables.answers rows={Result.filter_answers(@answers, @text, @only_failed, @only_slower)} />
        <Tables.sent_from rows={Result.sent_from(@run)} />

        <p class="text-xs text-gray-600 dark:text-gray-300">
          Median: half of the requests were faster. Slowest 5%: 95 of 100 requests were faster than this. {if Result.window(
                                                                                                                @run
                                                                                                              ),
                                                                                                              do:
                                                                                                                "Recorded to now: the time the same requests took when they were recorded, then the time in this run."}
        </p>
      </div>
    </Layouts.app>
    """
  end

  defp monitor_path(%{run: run, timezone: timezone, tenant_query: query}),
    do: &Result.monitor_path(run, timezone, Map.merge(query, &1))

  defp started(run) do
    by = if match?(%{email: _}, run.started_by), do: " by #{person(run.started_by)}"

    ended =
      if run.status != :running, do: ", ended after #{duration(Result.elapsed_s(run))}"

    from =
      case Enum.count(Result.sent_from(run), & &1.load_node?) do
        0 -> nil
        count -> " from #{counted(count, "load node")}"
      end

    "Started#{by} in #{run.setup["environment"]}#{from}#{ended}"
  end

  defp ends(%{status: :running} = run, timezone) do
    ends_at = DateTime.add(run.started_at, Result.duration_s(run), :second)
    "Ends #{clock(ends_at, timezone)}"
  end

  defp ends(%{finished_at: nil}, _timezone), do: "Ended"
  defp ends(run, timezone), do: "Ended #{clock(run.finished_at, timezone)}"

  # The time alone where the day is today's.
  defp clock(at, timezone),
    do: at |> moment(timezone) |> String.replace_prefix("today ", "")

  defp moment(at, timezone) do
    {day, time} = local(at, timezone)
    now = DateTime.utc_now()

    cond do
      day == elem(local(now, timezone), 0) -> "today #{time}"
      day == elem(local(DateTime.add(now, -1, :day), timezone), 0) -> "yesterday #{time}"
      true -> "#{day} #{time}"
    end
  end

  defp local(at, timezone) do
    [day, time] = at |> FormatHelpers.format_timestamp(timezone) |> String.split(" ")
    {day, String.slice(time, 0, 5)}
  end
end
