defmodule AlterneraWeb.AlertsLive do
  @moduledoc """
  Alerts, `/alerts` (plan 072 phase 6, `alerts-page.html`): what has gone
  wrong or is about to, what it is about, who has it, and how it ended.

  An alert is about one or more things (`Alerts.About`): systems, a
  pipeline, an API, a client, a host nobody has named. The search, the
  state (All, Open, Over) and the window (7 or 30 days) narrow one list;
  the figures, the three graphs and the table all follow it. The graphs
  are filters too: a day's bar, a thing it is about or what raised them
  narrows the list to it, and a second click lets go; so does a chip in
  the About column. "What they are about" counts an alert once for each
  thing it is about, and its kinds (Everything, Systems, Pipelines, APIs
  and clients, Hosts not named) narrow the bars, not the list. Everything
  is in the URL (`q`, `state`, `days`, `day`, `about`, `kind`, `raiser`),
  so a narrowed list can be linked and saved as a bookmark.

  Configure alerts, `/alerts/rules`, is `AlterneraWeb.AlertRulesLive`.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Alerts.{About, Book, Rules, SolvedBefore}
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  # Categorical colours for the systems in the graphs, in order; the other
  # kinds take one colour each.
  @palette ~w(#2563eb #0d9488 #ea580c #7c3aed #db2777 #65a30d)
  @kind_colours %{
    "pipeline" => "#4f46e5",
    "api" => "#0891b2",
    "client" => "#0891b2",
    "host" => "#9ca3af"
  }
  @kinds [
    {"all", "Everything"},
    {"system", "Systems"},
    {"pipeline", "Pipelines"},
    {"api", "APIs and clients"},
    {"host", "Hosts, not named"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    socket = assign(socket, :handles_alert_messages, true)
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    if connected?(socket) and tenant_id do
      Phoenix.PubSub.subscribe(Alternera.PubSub, Book.topic(tenant_id))
    end

    {:ok,
     socket
     |> assign(:page_title, "Alerts")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:alerts, [])
     |> assign(:list_error, nil)
     |> assign(:entries_count, nil)
     |> assign(:filter, %{})}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filter = %{
      "q" => params["q"] || "",
      "state" => if(params["state"] in ~w(open over), do: params["state"], else: "all"),
      "days" => if(params["days"] == "7", do: 7, else: 30),
      "day" => params["day"],
      "about" => params["about"],
      "kind" =>
        if(params["kind"] in ~w(system pipeline api host), do: params["kind"], else: "all"),
      "raiser" => params["raiser"]
    }

    socket = assign(socket, :filter, filter)

    {:noreply, load(socket)}
  end

  @impl true
  def handle_event("find", %{"q" => text}, socket),
    do: {:noreply, push_patch(socket, to: filter_path(socket, %{"q" => text}))}

  @impl true
  def handle_info({:alert, _id}, socket), do: {:noreply, load(socket)}

  # ── loading ─────────────────────────────────────────────────────────

  defp load(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user, filter: filter} = socket.assigns

    case Book.list(tenant_id, user, days: filter["days"]) do
      {:ok, alerts} ->
        assign(socket,
          alerts: alerts,
          list_error: nil,
          entries_count: entries_count(tenant_id, user)
        )

      {:error, error} ->
        Logger.error("Alerts: listing the alerts of #{tenant_id} failed: #{inspect(error)}")
        assign(socket, alerts: [], list_error: "The alerts could not be read.")
    end
  end

  defp entries_count(tenant_id, user) do
    case SolvedBefore.list(tenant_id, user) do
      {:ok, entries} -> Enum.count(entries, &(&1.state == :published))
      {:error, _error} -> nil
    end
  end

  # ── the list, narrowed ──────────────────────────────────────────────

  @doc false
  def narrowed(alerts, filter, opts \\ []) do
    skip = Keyword.get(opts, :skip, [])

    alerts
    |> then(&if(:state in skip, do: &1, else: by_state(&1, filter["state"])))
    |> by_words(filter["q"])
    |> then(&if(:day in skip, do: &1, else: by_day(&1, filter["day"])))
    |> then(&if(:about in skip, do: &1, else: by_about(&1, filter["about"])))
    |> then(&if(:raiser in skip, do: &1, else: by_raiser(&1, filter["raiser"])))
  end

  defp by_state(alerts, "open"), do: Enum.filter(alerts, &(&1.state == :open))
  defp by_state(alerts, "over"), do: Enum.filter(alerts, &(&1.state == :over))
  defp by_state(alerts, _all), do: alerts

  defp by_words(alerts, ""), do: alerts
  defp by_words(alerts, nil), do: alerts

  defp by_words(alerts, text) do
    words = text |> String.downcase() |> String.split(~r/\s+/, trim: true)

    Enum.filter(alerts, fn alert ->
      hay =
        [
          alert.title,
          alert.summary,
          alert.raised_by,
          alert.holder && to_string(alert.holder.email),
          Book.label(alert),
          raiser_label(alert)
          | Enum.flat_map(alert.about, &[&1["name"], About.kind_word(&1["kind"])])
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> String.downcase()

      Enum.all?(words, &String.contains?(hay, &1))
    end)
  end

  defp by_day(alerts, nil), do: alerts
  defp by_day(alerts, day), do: Enum.filter(alerts, &(day_of(&1) == day))

  defp by_about(alerts, nil), do: alerts
  defp by_about(alerts, ref), do: Enum.filter(alerts, &(ref in &1.about_refs))

  defp by_raiser(alerts, nil), do: alerts
  defp by_raiser(alerts, raiser), do: Enum.filter(alerts, &(raiser_key(&1) == raiser))

  defp day_of(alert), do: alert.opened_at |> DateTime.to_date() |> Date.to_iso8601()

  @doc false
  def raiser_key(%{raised_by_kind: :watch, rule: rule}), do: "watch:" <> (rule || "")
  def raiser_key(%{raised_by_kind: kind}), do: to_string(kind)

  @doc false
  def raiser_label(%{raised_by_kind: :watch, rule: "own:" <> _}), do: "One of your own rules"

  def raiser_label(%{raised_by_kind: :watch, rule: rule}) do
    case Rules.get(rule) do
      %{what: what} -> what
      nil -> "Alternera's watching"
    end
  end

  def raiser_label(%{raised_by_kind: :pipeline}), do: "A pipeline's own alert"
  def raiser_label(%{raised_by_kind: :assistant}), do: "The assistant"
  def raiser_label(_alert), do: "Raised by hand"

  defp raised_by(%{raised_by_kind: :pipeline, raised_by: name}), do: "The pipeline #{name}"
  defp raised_by(%{raised_by_kind: :watch}), do: "Alternera"
  defp raised_by(%{raised_by_kind: :assistant}), do: "The assistant"
  defp raised_by(%{raised_by: by}) when is_binary(by), do: by
  defp raised_by(_alert), do: "-"

  # ── figures ─────────────────────────────────────────────────────────

  defp figures(alerts, days) do
    over = Enum.filter(alerts, &(&1.state == :over))
    by_themselves = Enum.count(over, &by_itself?/1)

    typical =
      case over |> Enum.map(&Book.lasted/1) |> Enum.sort() do
        [] -> nil
        list -> Enum.at(list, div(length(list), 2))
      end

    [
      {"open now", Enum.count(alerts, &(&1.state == :open)) |> to_string()},
      {"that nobody has",
       Enum.count(alerts, &(&1.state == :open and is_nil(&1.holder_id))) |> to_string()},
      {"raised in #{days} days", length(alerts) |> to_string()},
      {"ended by themselves",
       if(over == [], do: "-", else: "#{by_themselves} of #{length(over)}")},
      {"typical time until over", if(typical, do: Book.say_duration(typical), else: "-")}
    ]
  end

  defp by_itself?(%{ended_how: how}) when is_binary(how),
    do:
      String.starts_with?(how, "Closed by itself") or
        String.starts_with?(how, "Closed by its pipeline")

  defp by_itself?(_alert), do: false

  # A colour for each thing, by ref: the systems from the palette, the
  # other kinds one colour each.
  defp colours(alerts) do
    things = alerts |> Enum.flat_map(& &1.about) |> About.distinct()

    systems =
      things
      |> Enum.filter(&(&1["kind"] == "system"))
      |> Enum.sort_by(& &1["name"])
      |> Enum.with_index()
      |> Map.new(fn {thing, i} ->
        {About.ref(thing), {thing["name"], Enum.at(@palette, rem(i, length(@palette)))}}
      end)

    things
    |> Enum.reject(&(&1["kind"] == "system"))
    |> Map.new(&{About.ref(&1), {&1["name"], Map.get(@kind_colours, &1["kind"], "#6b7280")}})
    |> Map.merge(systems)
  end

  # What a day's block is coloured by: its first system, else its first thing.
  defp first_thing(alert),
    do: Enum.find(alert.about, &(&1["kind"] == "system")) || List.first(alert.about)

  defp block_colour(alert, colours) do
    case first_thing(alert) do
      nil -> "#6b7280"
      thing -> colours |> Map.get(About.ref(thing), {"", "#6b7280"}) |> elem(1)
    end
  end

  # The legend: each system, then one entry per other kind.
  defp legend(colours, alerts) do
    firsts = alerts |> Enum.map(&first_thing/1) |> Enum.reject(&is_nil/1) |> About.distinct()

    firsts
    |> Enum.map(fn thing ->
      if thing["kind"] == "system",
        do: {thing["name"], colours |> Map.get(About.ref(thing), {"", "#6b7280"}) |> elem(1)},
        else:
          {String.capitalize(About.kind_word(thing["kind"])),
           Map.get(@kind_colours, thing["kind"], "#6b7280")}
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # "What they are about": each thing with the alerts about it; an alert
  # counts once for each thing it is about. `kind` narrows the bars.
  defp about_bars(alerts, kind) do
    all =
      alerts
      |> Enum.flat_map(& &1.about)
      |> Enum.group_by(&About.ref/1)
      |> Enum.map(fn {ref, list} -> {ref, hd(list), length(list)} end)
      |> Enum.sort_by(fn {_ref, thing, n} -> {-n, thing["name"]} end)

    kinds = all |> Enum.map(fn {_ref, thing, _n} -> kind_group(thing["kind"]) end) |> MapSet.new()

    shown =
      Enum.filter(all, fn {_ref, thing, _n} ->
        kind == "all" or kind_group(thing["kind"]) == kind
      end)

    {shown, Enum.filter(@kinds, fn {k, _label} -> k == "all" or MapSet.member?(kinds, k) end)}
  end

  defp kind_group("client"), do: "api"
  defp kind_group(kind), do: kind

  # One column per day of the window, oldest first: [{iso_date, [alert]}].
  defp per_day(alerts, days) do
    today = Date.utc_today()
    grouped = Enum.group_by(alerts, &day_of/1)

    for back <- (days - 1)..0//-1 do
      date = today |> Date.add(-back) |> Date.to_iso8601()
      {date, Map.get(grouped, date, [])}
    end
  end

  defp bars(alerts, key_fun, label_fun) do
    alerts
    |> Enum.group_by(key_fun)
    |> Enum.map(fn {key, list} -> {key, label_fun.(hd(list)), length(list)} end)
    |> Enum.sort_by(fn {_key, label, n} -> {-n, label} end)
  end

  defp say_when(%DateTime{} = at) do
    days = Date.diff(Date.utc_today(), DateTime.to_date(at))

    case days do
      0 -> "Today"
      1 -> "Yesterday"
      n -> "#{n} days ago"
    end
  end

  defp state_pill(%{state: :over}), do: {"gray", "Over"}

  defp state_pill(%{quiet_until: %DateTime{} = until} = _alert) do
    if DateTime.compare(until, DateTime.utc_now()) == :gt,
      do: {"amber", "Quiet"},
      else: {"orange", "Open"}
  end

  defp state_pill(_alert), do: {"orange", "Open"}

  defp lasted(%{state: :over} = alert), do: Book.say_duration(Book.lasted(alert))
  defp lasted(alert), do: Book.say_duration(Book.lasted(alert)) <> " so far"

  defp holder(%{holder: %{email: email}}, user) do
    if to_string(email) == to_string(user.email), do: "You", else: to_string(email)
  end

  defp holder(_alert, _user), do: nil

  defp under(%{state: :over, ended_how: how}) when is_binary(how), do: how

  defp under(%{quiet_until: %DateTime{} = until, state: :open}) do
    if DateTime.compare(until, DateTime.utc_now()) == :gt,
      do: "Quiet until #{Calendar.strftime(until, "%-d %b %H:%M")}",
      else: nil
  end

  defp under(%{summary: summary}) when is_binary(summary), do: summary
  defp under(_alert), do: nil

  # ── paths ───────────────────────────────────────────────────────────

  defp filter_path(socket, changes) do
    params =
      socket.assigns.filter
      |> Map.merge(changes)
      |> Enum.reject(fn {k, v} ->
        v in [nil, ""] or (k in ["state", "kind"] and v == "all") or (k == "days" and v == 30)
      end)
      |> Map.new(fn {k, v} -> {k, to_string(v)} end)

    SystemsComponents.href(socket.assigns.tenant_query, "/alerts", params)
  end

  # A graph's filter: a second click on the same value lets go.
  defp toggle(socket, key, value),
    do:
      filter_path(socket, %{key => if(socket.assigns.filter[key] == value, do: nil, else: value)})

  defp href(tenant_query, path), do: SystemsComponents.href(tenant_query, path)

  # ── rendering ───────────────────────────────────────────────────────

  @impl true

  def render(assigns) do
    shown = narrowed(assigns.alerts, assigns.filter)
    colours = colours(assigns.alerts)
    graph_base = narrowed(assigns.alerts, assigns.filter, skip: [:day, :about, :raiser])

    {about_bars, kinds} =
      about_bars(narrowed(assigns.alerts, assigns.filter, skip: [:about]), assigns.filter["kind"])

    day_alerts = narrowed(assigns.alerts, assigns.filter, skip: [:day])

    assigns =
      assign(assigns,
        shown: shown,
        colours: colours,
        figures:
          figures(
            narrowed(assigns.alerts, assigns.filter, skip: [:state]),
            assigns.filter["days"]
          ),
        days: per_day(day_alerts, assigns.filter["days"]),
        legend: legend(colours, day_alerts),
        about_bars: about_bars,
        kinds: kinds,
        about_name: about_name(assigns.alerts, assigns.filter["about"]),
        by_raiser:
          bars(
            narrowed(assigns.alerts, assigns.filter, skip: [:raiser]),
            &raiser_key/1,
            &raiser_label/1
          ),
        graph_base: graph_base
      )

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
      current_uri={href(@tenant_query, "/alerts")}
      active_section={:alerts}
    >
      <div class="alternera-page" id="alerts-page">
        <div class="alternera-page-titlebar">
          <div>
            <div class="flex items-center gap-2">
              <h1 class="alternera-page-title">Alerts</h1>
              <.help_link topic={:alerts} />
            </div>
            <p class="alternera-page-lede">
              What has gone wrong or is about to, what it is about, who has it, and how it ended.
            </p>
          </div>
          <div class="alternera-page-actions">
            <.link
              id="alerts-rules-link"
              class="alternera-btn alternera-btn-secondary"
              navigate={href(@tenant_query, "/alerts/rules")}
            >
              Configure alerts
            </.link>
          </div>
        </div>

        <AlterneraWeb.SolvedBeforeLive.book_switch
          active={:alerts}
          alerts={Enum.count(@alerts, &(&1.state == :open))}
          entries={@entries_count}
          tenant_query={@tenant_query}
        />

        <div class="alternera-page-toolbar">
          <form id="alerts-find" phx-change="find" phx-submit="find" class="grow">
            <input
              class="alternera-input w-full"
              type="search"
              name="q"
              value={@filter["q"]}
              placeholder="Search alerts: a word, a system, a pipeline, an API, a client, a host, a person"
              aria-label="Search alerts"
              phx-debounce="250"
            />
          </form>
          <div class="alternera-segmented" role="group" aria-label="State">
            <.link
              :for={{value, label} <- [{"all", "All"}, {"open", "Open"}, {"over", "Over"}]}
              id={"alerts-state-#{value}"}
              class="alternera-segment px-3"
              style="text-decoration:none"
              patch={filter_path(assigns_socket(assigns), %{"state" => value})}
              aria-pressed={to_string(@filter["state"] == value)}
            >
              {label}
            </.link>
          </div>
          <div class="alternera-segmented" role="group" aria-label="Window">
            <.link
              :for={days <- [7, 30]}
              id={"alerts-days-#{days}"}
              class="alternera-segment px-3"
              style="text-decoration:none"
              patch={filter_path(assigns_socket(assigns), %{"days" => days, "day" => nil})}
              aria-pressed={to_string(@filter["days"] == days)}
            >
              {days} days
            </.link>
          </div>
        </div>

        <div
          :if={@filter["about"] || @filter["day"] || @filter["raiser"]}
          class="alternera-filter-chips"
          id="alerts-filters"
        >
          <span :if={@filter["about"]} class="alternera-filter-chip" id="alerts-filter-about">
            About: {@about_name}
            <.link
              patch={filter_path(assigns_socket(assigns), %{"about" => nil})}
              aria-label={"Remove the filter About: #{@about_name}"}
            >
              <.icon name="hero-x-mark-mini" class="w-3.5 h-3.5" />
            </.link>
          </span>
          <span :if={@filter["day"]} class="alternera-filter-chip" id="alerts-filter-day">
            Day: {@filter["day"]}
            <.link
              patch={filter_path(assigns_socket(assigns), %{"day" => nil})}
              aria-label={"Remove the filter Day: #{@filter["day"]}"}
            >
              <.icon name="hero-x-mark-mini" class="w-3.5 h-3.5" />
            </.link>
          </span>
          <span :if={@filter["raiser"]} class="alternera-filter-chip" id="alerts-filter-raiser">
            Raised by: {raiser_name(@filter["raiser"])}
            <.link
              patch={filter_path(assigns_socket(assigns), %{"raiser" => nil})}
              aria-label={"Remove the filter Raised by: #{raiser_name(@filter["raiser"])}"}
            >
              <.icon name="hero-x-mark-mini" class="w-3.5 h-3.5" />
            </.link>
          </span>
        </div>

        <.callout :if={@list_error} kind={:error} id="alerts-error">{@list_error}</.callout>

        <div class="alternera-alert-figures" id="alerts-figures">
          <div :for={{label, value} <- @figures} class="alternera-card">
            <b>{value}</b><span>{label}</span>
          </div>
        </div>

        <div class="alternera-alert-graphs">
          <div class="alternera-card p-4" id="alerts-per-day">
            <h4 class="alternera-group-label">Raised per day</h4>
            <div
              class="alternera-day-bars"
              role="group"
              aria-label="Alerts raised per day; a day narrows the list"
            >
              <.link
                :for={{date, list} <- @days}
                patch={toggle(assigns_socket(assigns), "day", date)}
                class="alternera-day"
                data-dim={to_string(@filter["day"] != nil and @filter["day"] != date)}
                aria-pressed={to_string(@filter["day"] == date)}
                title={"#{date}: #{length(list)} raised"}
                aria-label={"#{date}: #{length(list)} raised"}
              >
                <span
                  :for={alert <- list}
                  class="alternera-day-block"
                  style={"background:#{block_colour(alert, @colours)}"}
                />
              </.link>
            </div>
            <div class="alternera-chart-axis" aria-hidden="true">
              <span>{@filter["days"]} days ago</span><span>today</span>
            </div>
            <div class="alternera-legend">
              <span :for={{name, colour} <- @legend}>
                <i style={"background:#{colour}"}></i>{name}
              </span>
              <span class="alternera-page-note">
                {if @filter["day"],
                  do: "Showing #{@filter["day"]}; click it again to see every day",
                  else: "Click a bar to see that day"}
              </span>
            </div>
          </div>

          <div class="alternera-card p-4" id="alerts-by">
            <h4 class="alternera-group-label">What they are about</h4>
            <div
              :if={length(@kinds) > 2}
              class="alternera-kinds"
              role="group"
              aria-label="Kind of thing"
              id="alerts-kinds"
            >
              <.link
                :for={{kind, label} <- @kinds}
                id={"alerts-kind-#{kind}"}
                patch={filter_path(assigns_socket(assigns), %{"kind" => kind})}
                aria-pressed={to_string(@filter["kind"] == kind)}
              >
                {label}
              </.link>
            </div>
            <div class="alternera-hbars alternera-hbars-wide" id="alerts-by-about">
              <.link
                :for={{ref, thing, n} <- @about_bars}
                patch={toggle(assigns_socket(assigns), "about", ref)}
                class="alternera-hbar"
                title={thing["name"]}
                data-dim={to_string(@filter["about"] != nil and @filter["about"] != ref)}
                aria-pressed={to_string(@filter["about"] == ref)}
              >
                <span>
                  {thing["name"]}<em :if={thing["kind"] != "system"}>{About.kind_word(thing["kind"])}</em>
                </span>
                <i style={"width:#{bar_width(n, @about_bars)}%;background:#{elem(Map.get(@colours, ref, {"", "#6b7280"}), 1)}"}></i>
                <b>{n}</b>
              </.link>
              <p :if={@about_bars == []} class="alternera-page-note">Nothing raised.</p>
            </div>
            <h4 class="alternera-group-label mt-4">What raises them</h4>
            <div class="alternera-hbars" id="alerts-by-raiser">
              <.link
                :for={{key, label, n} <- @by_raiser}
                patch={toggle(assigns_socket(assigns), "raiser", key)}
                class="alternera-hbar"
                data-dim={to_string(@filter["raiser"] != nil and @filter["raiser"] != key)}
                aria-pressed={to_string(@filter["raiser"] == key)}
              >
                <span>{label}</span>
                <i style={"width:#{bar_width(n, @by_raiser)}%"} class="alternera-hbar-neutral"></i>
                <b>{n}</b>
              </.link>
              <p :if={@by_raiser == []} class="alternera-page-note">Nothing raised.</p>
            </div>
          </div>
        </div>

        <div class="alternera-card" style="overflow-x:auto">
          <table class="alternera-table" id="alerts-table">
            <thead>
              <tr class="whitespace-nowrap">
                <th>Alert</th>
                <th>About</th>
                <th>Raised by</th>
                <th>When</th>
                <th>Lasted</th>
                <th>State</th>
                <th>Who has it</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@shown == []}>
                <td colspan="7" class="alternera-page-note" id="alerts-empty">
                  {if @alerts == [],
                    do: "No alerts in the last #{@filter["days"]} days.",
                    else: "No alert matches. Clear the search or a filter."}
                </td>
              </tr>
              <tr
                :for={alert <- @shown}
                id={"alert-#{alert.id}"}
                class="alternera-alerts-row"
                data-state={alert.state}
              >
                <td style="min-width:16rem">
                  <.link
                    navigate={href(@tenant_query, "/alerts/#{Book.label(alert)}")}
                    class="alternera-row-link"
                  >
                    <b>{alert.title}</b>
                  </.link>
                  <small :if={under(alert)} class="block alternera-page-note">{under(alert)}</small>
                </td>
                <td>
                  <.about_things
                    things={alert.about}
                    pressed={@filter["about"]}
                    patch={&toggle(assigns_socket(assigns), "about", &1)}
                  />
                  <div :if={About.unnamed_host?(alert.about)} class="alternera-about-name">
                    <span>No system has this host.</span>
                    <.link navigate={href(@tenant_query, "/systems")} class="alternera-link">
                      Name it
                    </.link>
                  </div>
                </td>
                <td>{raised_by(alert)}</td>
                <td class="whitespace-nowrap">{say_when(alert.opened_at)}</td>
                <td class="whitespace-nowrap">{lasted(alert)}</td>
                <td>
                  <% {colour, words} = state_pill(alert) %>
                  <span class={"alternera-pill alternera-pill-#{colour}"}>{words}</span>
                </td>
                <td class="whitespace-nowrap">
                  <%= cond do %>
                    <% holder(alert, @current_user) -> %>
                      {holder(alert, @current_user)}
                    <% alert.state == :open -> %>
                      <.link
                        navigate={href(@tenant_query, "/alerts/#{Book.label(alert)}")}
                        class="alternera-btn alternera-btn-outline alternera-btn-xs"
                      >
                        I have it
                      </.link>
                    <% true -> %>
                      <span class="alternera-page-note">Nobody</span>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <p class="alternera-page-note mt-3" id="alerts-count">
          {length(@shown)} of {length(@alerts)} alerts in the last {@filter["days"]} days
        </p>
      </div>
    </Layouts.app>
    """
  end

  @doc """
  The things an alert is about, as chips: a host nobody has named is
  dashed and says so. With `patch` (a function of a ref) a chip narrows
  a list; with `link` (a function of a thing, nil for none) it opens the
  thing's page.
  """
  attr :things, :list, required: true
  attr :pressed, :string, default: nil
  attr :patch, :any, default: nil
  attr :link, :any, default: nil
  attr :id, :string, default: nil

  def about_things(assigns) do
    ~H"""
    <div class="alternera-about-things" id={@id}>
      <%= for thing <- @things do %>
        <% ref = About.ref(thing) %>
        <% target = @link && @link.(thing) %>
        <%= cond do %>
          <% @patch -> %>
            <.link
              patch={@patch.(ref)}
              class="alternera-about-thing"
              data-kind={thing["kind"]}
              aria-pressed={to_string(@pressed == ref)}
              title={"#{String.capitalize(About.kind_word(thing["kind"]))}: show only the alerts about #{thing["name"]}"}
            >
              <span>{thing["name"]}</span><em :if={thing["kind"] != "system"}>{About.kind_word(
                thing["kind"]
              )}</em>
            </.link>
          <% target -> %>
            <.link navigate={target} class="alternera-about-thing" data-kind={thing["kind"]}>
              <span>{thing["name"]}</span><em :if={thing["kind"] != "system"}>{About.kind_word(
                thing["kind"]
              )}</em>
            </.link>
          <% true -> %>
            <span class="alternera-about-thing" data-kind={thing["kind"]}>
              <span>{thing["name"]}</span><em :if={thing["kind"] != "system"}>{About.kind_word(
                thing["kind"]
              )}</em>
            </span>
        <% end %>
      <% end %>
    </div>
    """
  end

  # The name of the thing the list is narrowed to.
  defp about_name(_alerts, nil), do: nil

  defp about_name(alerts, ref) do
    Enum.find_value(alerts, ref, fn alert ->
      Enum.find_value(alert.about, &(About.ref(&1) == ref && &1["name"]))
    end)
  end

  defp raiser_name("watch:own:" <> _), do: "One of your own rules"
  defp raiser_name("watch:" <> rule), do: raiser_label(%{raised_by_kind: :watch, rule: rule})
  defp raiser_name("pipeline"), do: raiser_label(%{raised_by_kind: :pipeline})
  defp raiser_name("assistant"), do: raiser_label(%{raised_by_kind: :assistant})
  defp raiser_name(_kind), do: raiser_label(%{})

  defp bar_width(_n, []), do: 0

  defp bar_width(n, bars) do
    max = bars |> Enum.map(&elem(&1, 2)) |> Enum.max()
    round(n * 100 / max(max, 1))
  end

  # `filter_path/2` reads the socket's assigns only: a stand-in built from the render's assigns.
  defp assigns_socket(assigns),
    do: %{assigns: %{filter: assigns.filter, tenant_query: assigns.tenant_query}}
end
