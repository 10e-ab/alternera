defmodule AlterneraWeb.Tests.SimulationFrame do
  @moduledoc """
  What stands around a simulation on its page (`SimulationLive`) and on a
  run's (`SimulationRunLive`): its sections in the sidebar, **Setup** and
  **Runs**; under them its Summary (what a run of the setup would do, worked
  out as the form is edited) or, on a run's page, its latest runs; and the
  strip under the setup that says how the latest run goes or went.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.Components.SidebarSummary, only: [sidebar_summary: 1]

  alias AlterneraWeb.Components.SidebarSummary
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.SimulationLive.Components
  alias AlterneraWeb.SimulationLive.Form
  alias AlterneraWeb.Tests.SimulationParts

  attr :active, :string, required: true, doc: "`setup` or `runs`"
  attr :saved?, :boolean, default: true, doc: "false for a simulation not saved yet"
  attr :running?, :boolean, default: false, doc: "whether one of its runs goes now"

  @doc "The sections, `#simulation-nav`; a pick sends `section`."
  def sections(assigns) do
    ~H"""
    <.side_nav
      id="simulation-nav"
      active={@active}
      label="Simulation sections"
      on_select="section"
    >
      <:tab id="setup" label="Setup" group="" icon="hero-adjustments-horizontal" />
      <:tab
        id="runs"
        label="Runs"
        group=""
        icon="hero-play"
        disabled={not @saved?}
        about={if(not @saved?, do: "it has none before it is saved")}
        pills={
          if(@running?,
            do: [%{id: "running", count: 1, word: "running", class: "alternera-pill-sky"}],
            else: []
          )
        }
      />
    </.side_nav>
    """
  end

  attr :form, :map, required: true
  attr :requests, :map, required: true, doc: "the saved requests by id, with their hosts"
  attr :hosts, :list, required: true, doc: "the allowed hosts (`Simulator.Hosts`)"
  attr :environments, :list, required: true, doc: "`{id, name}`"
  attr :window, :string, default: nil, doc: "the recorded window in words"

  attr :window_seconds, :integer,
    default: nil,
    doc: "how long the recorded window is played; nil when none is"

  attr :links?, :boolean, default: true, doc: "whether the setup is what the page shows"

  @doc "What a run of the setup would do, `#simulation-summary`."
  def summary(assigns) do
    seconds = assigns.window_seconds || Form.seconds(assigns.form)

    assigns =
      assign(assigns,
        seconds: seconds,
        total: seconds && Form.total_to_send(assigns.form, seconds),
        per_second: Form.total_per_second(assigns.form),
        environment:
          Enum.find_value(assigns.environments, "Saved", fn {id, name} ->
            id == assigns.form.environment_id && name
          end),
        warnings: warnings(assigns.form, assigns.requests, assigns.hosts)
      )

    ~H"""
    <.sidebar_summary id="simulation-summary">
      <section>
        <.part title="Settings" to="simulation-settings" link?={@links?} />
        <p>
          <span class="alternera-summary-none">Runs for</span>
          {if @seconds, do: SimulationParts.duration(@seconds), else: "–"}
        </p>
        <p><span class="alternera-summary-none">In</span> {@environment}</p>
        <p>
          <span class="alternera-summary-none">Stops by itself at</span> {@form.stop}% failed
        </p>
      </section>
      <section :if={@window} id="simulation-summary-window">
        <.part title="Recorded window" to="simulation-window" link?={@links?} />
        <p>{@window}</p>
      </section>
      <section id="simulation-summary-sent">
        <.part title="What is sent" to="simulation-sent" link?={@links?} />
        <p :if={@form.sends == [] and is_nil(@window)} class="alternera-summary-none">
          Nothing yet.
        </p>
        <p :if={@form.sends != [] and @total}>
          {SimulationParts.counted(length(@form.sends), "saved request")},
          <b class="font-semibold">{SimulationParts.number(@total)}</b>
          to send, about {SimulationParts.rate(@per_second)}
        </p>
        <p :if={@window_seconds}>What the window recorded, played again</p>
      </section>
      <section id="simulation-summary-answers">
        <.part title="What answers" to="simulation-answers" link?={@links?} />
        <div :for={rule <- @form.rules} class="flex items-center gap-2">
          <span class="min-w-0 flex-1 truncate font-mono" title={Components.host(rule)}>
            {Components.host(rule)}
          </span>
          <.answer kind={rule.answer} />
        </div>
        <div class="flex items-center gap-2">
          <span class="min-w-0 flex-1 truncate">Everything else</span>
          <.answer kind={@form.rest} />
        </div>
        <.alternera_badge
          :if={@warnings > 0}
          id="simulation-summary-warnings"
          color="amber"
          class="mt-1"
        >
          {SimulationParts.counted(@warnings, "warning")}
        </.alternera_badge>
      </section>
    </.sidebar_summary>
    """
  end

  attr :title, :string, required: true
  attr :to, :string, required: true
  attr :link?, :boolean, required: true

  # A part's name, which brings it into view while the setup is shown.
  defp part(assigns) do
    ~H"""
    <h3 class="alternera-summary-heading">
      <%!-- Closes a Summary laid over the page, or it would cover the part. --%>
      <a
        :if={@link?}
        href={"##{@to}"}
        class="hover:underline"
        phx-click={SidebarSummary.close("simulation-summary")}
        data-sidebar-close
      >
        {@title}
      </a>
      <span :if={not @link?}>{@title}</span>
    </h3>
    """
  end

  attr :kind, :string, required: true

  defp answer(assigns) do
    {word, colour} =
      case assigns.kind do
        "mock" -> {"Mock", "sky"}
        "real" -> {"Real system", "orange"}
        "recorded" -> {"Recorded", "indigo"}
        _nothing -> {"Nothing", "gray"}
      end

    assigns = assign(assigns, word: word, colour: colour)

    ~H"""
    <.alternera_badge color={@colour} class="shrink-0">{@word}</.alternera_badge>
    """
  end

  # As many as `Components.warnings/1` draws of what answers.
  defp warnings(form, requests, hosts) do
    not_allowed =
      Enum.count(form.rules, &(&1.answer == "real" and Form.reach(&1, hosts) == :not_allowed))

    length(Form.uncovered(form, requests)) + not_allowed
  end

  attr :runs, :list, required: true, doc: "the latest runs, newest first"
  attr :current, :string, default: nil, doc: "the id of the run the page shows"
  attr :simulation_id, :string, required: true
  attr :timezone, :string, required: true
  attr :tenant_query, :map, required: true

  @doc "A simulation's latest runs, `#simulation-latest`, each a link to its page."
  def latest(assigns) do
    ~H"""
    <.sidebar_summary id="simulation-latest" title="Latest runs" icon="hero-queue-list">
      <div class="-mx-2 flex flex-col gap-0.5">
        <.link
          :for={run <- @runs}
          id={"simulation-latest-#{run.id}"}
          navigate={SimulationParts.run_path(@simulation_id, run.id, @tenant_query)}
          aria-current={run.id == @current && "page"}
          class="alternera-summary-row"
        >
          <span class="flex items-center gap-2">
            <span class="min-w-0 flex-1 truncate font-medium text-gray-900 dark:text-white">
              {FormatHelpers.format_timestamp(run.started_at, @timezone)}
            </span>
          </span>
          <span class="flex flex-wrap items-center gap-x-2 gap-y-1">
            <SimulationParts.run_pill status={run.status} stop_reason={run.stop_reason} />
            <span class="alternera-summary-none">{counts(run)}</span>
          </span>
        </.link>
      </div>
    </.sidebar_summary>
    """
  end

  attr :run, :map, required: true
  attr :simulation_id, :string, required: true
  attr :timezone, :string, required: true
  attr :tenant_query, :map, required: true
  attr :stopping?, :boolean, default: false

  @doc "How the latest run goes, or how it went, `#simulation-latest-run`: the strip under the setup."
  def strip(assigns) do
    ~H"""
    <div
      id="simulation-latest-run"
      class="flex flex-none flex-wrap items-center gap-x-3 gap-y-1.5 border-t border-gray-200 bg-gray-50 px-4 py-1.5 text-xs text-gray-700 dark:border-gray-700 dark:bg-gray-900/40 dark:text-gray-200"
      role="status"
    >
      <b class="font-semibold text-gray-900 dark:text-white">
        {if @run.status == :running, do: "Live run", else: "Latest run"}
      </b>
      <SimulationParts.run_pill status={@run.status} stop_reason={@run.stop_reason} />
      <span>
        {counts(@run)}
        <span class="alternera-summary-none">
          · started {FormatHelpers.format_timestamp(@run.started_at, @timezone)}
        </span>
      </span>
      <span class="ml-auto flex items-center gap-2">
        <.link
          id="simulation-latest-run-open"
          navigate={SimulationParts.run_path(@simulation_id, @run.id, @tenant_query)}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          {if @run.status == :running, do: "Watch", else: "Open"}
        </.link>
        <button
          :if={@run.status == :running}
          type="button"
          id="simulation-latest-run-stop"
          phx-click="stop_run"
          disabled={@stopping?}
          class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
        >
          {if @stopping?, do: "Stopping…", else: "Stop"}
        </button>
      </span>
    </div>
    """
  end

  defp counts(run),
    do:
      "#{SimulationParts.number(run.totals["sent"] || 0)} sent · " <>
        "#{SimulationParts.number(run.totals["failed"] || 0)} failed"
end
