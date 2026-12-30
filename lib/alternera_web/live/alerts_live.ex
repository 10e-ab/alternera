defmodule AlterneraWeb.AlertsLive do
  @moduledoc """
  Alerts, `/alerts` (plan 072 phase 6, `alerts-page.html`): what has gone
  wrong or is about to, what it is about, who has it, and how it ended.

  The page is laid out as the other list pages are (Live, Pipelines,
  Tests): a title bar, the tab strip it shares with Rules
  (`AlertRulesLive`) and Solved before (`SolvedBeforeLive`), a
  collapsible card "Alerts in the selected time range" with the figures
  and three graphs, the filter panel, and the table.

  An alert is about one or more things (`Alerts.About`): systems, a
  pipeline, an API, a client, a host nobody has named. The filter (a
  search, the state, the time range, what it is about, who has it) narrows
  one list; the figures, the graphs and the table all follow it. The time
  range is Live's control (`Filters.RangeSelect`, last 30 days by
  default): the alerts opened in its window are read (`Book.list/3` with
  `from` and `to`), and ‹ › step the window back and forth. The graphs are
  filters too: a day's bar, a thing it is about or what raised them
  narrows the list to it, and a second click lets go; so does a chip in
  the About column. "What they are about" counts an alert once for each
  thing it is about, and its kinds (Everything, Systems, Pipelines, APIs
  and clients, Hosts not named) narrow the bars, not the list. Everything
  but the open or folded cards is in the URL (`q`, `state`, `range`, `at`,
  `from`, `to`, `about`, `holder`, `day`, `kind`, `raiser`), so a narrowed
  list can be linked and saved as a bookmark.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.ListTabs, only: [list_tabs: 1]
  import AlterneraWeb.Components.QuickFilters, only: [in_use: 3, quick_filters: 1]

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{About, Book, Rules, Settings, SolvedBefore}
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.Systems
  alias Alternera.LocalTime
  alias AlterneraWeb.CollapsedParams
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
  on_mount AlterneraWeb.Components.ListTabs

  # The time range a page opens on: "Last 30 days" of
  # `FilterHelpers.time_range_options/0`.
  @default_range 43_200
  # The stats panel, collapsed, is in the address.
  @collapsed [stats_collapsed: "alerts_stats_collapsed"]
  # The most day columns "Raised per day" draws; a longer custom window
  # shows its last days.
  @max_day_columns 62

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
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:alerts, [])
     |> assign(:list_error, nil)
     |> assign(:tab_counts, %{alerts: nil, rules: nil, entries: nil})
     |> assign(:stats_collapsed, false)
     |> assign(:filter, %{})
     |> assign(time_range: @default_range, time_anchor: nil, date_from: "", date_to: "")
     |> assign(:filter_errors, %{})
     |> assign(picked_about: nil, picked_holder: nil)
     |> assign(:window, nil)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    timezone = socket.assigns.timezone

    filter = %{
      "q" => params["q"] || "",
      "state" => if(params["state"] in ~w(open over), do: params["state"], else: "all"),
      "day" => params["day"],
      "about" => present(params["about"]),
      "holder" => present(params["holder"]),
      "kind" =>
        if(params["kind"] in ~w(system pipeline api host), do: params["kind"], else: "all"),
      "raiser" => params["raiser"]
    }

    time_range = DatetimeHelpers.parse_time_range(params["range"], @default_range)

    {date_from, date_to} =
      if time_range == :custom,
        do: FilterHelpers.default_custom_date_range(params["from"], params["to"], timezone),
        else: {"", ""}

    filter_errors =
      if time_range == :custom,
        do: FilterHelpers.validate_date_range_fields(%{}, date_from, date_to),
        else: %{}

    time_anchor = Periods.parse_anchor(time_range, params["at"], timezone)

    # A panel collapsed or opened patches the address too: the list is read
    # again only when what it shows changed.
    loaded_for = {filter, time_range, time_anchor, date_from, date_to}

    socket =
      socket
      |> assign(:filter, filter)
      |> assign(:time_range, time_range)
      |> assign(:time_anchor, time_anchor)
      |> assign(date_from: date_from, date_to: date_to, filter_errors: filter_errors)
      |> CollapsedParams.assign_from(params, uri, @collapsed)

    {:noreply,
     if(socket.assigns[:loaded_for] == loaded_for,
       do: socket,
       else: socket |> assign(:loaded_for, loaded_for) |> load()
     )}
  end

  @impl true
  # The filter panel: a time range picked (`""` is the option naming an
  # earlier window ‹ › stepped to, which keeps the range and its anchor;
  # "custom" opens From and To), a custom range's dates, or the fields.
  def handle_event("filters", %{"_target" => ["time_range"]} = params, socket) do
    case params["time_range"] do
      "" ->
        {:noreply, socket}

      "custom" ->
        {date_from, date_to} =
          FilterHelpers.default_custom_date_range(
            socket.assigns.date_from,
            socket.assigns.date_to,
            socket.assigns.timezone
          )

        {:noreply,
         push_patch(socket,
           to: time_path(socket, %{range: :custom, anchor: nil, from: date_from, to: date_to})
         )}

      value ->
        range = DatetimeHelpers.parse_time_range(value, @default_range)
        {:noreply, push_patch(socket, to: time_path(socket, %{range: range, anchor: nil}))}
    end
  end

  def handle_event("filters", %{"_target" => [field]} = params, socket)
      when field in ["date_from", "date_to"] do
    dates = %{
      from: params["date_from"] || socket.assigns.date_from,
      to: params["date_to"] || socket.assigns.date_to
    }

    {:noreply, push_patch(socket, to: time_path(socket, dates))}
  end

  def handle_event("filters", %{"filters" => fields}, socket) do
    changes =
      fields
      |> Map.take(~w(q state about holder))
      |> Map.new(fn {key, value} -> {key, present(value)} end)

    {:noreply, push_patch(socket, to: filter_path(socket, changes))}
  end

  # The sidebar's quick filters set the panel's State and Who has it.
  def handle_event("show_only", %{"kind" => kind}, socket) do
    changes = socket.assigns.filter |> quick(kind) |> Map.take(~w(state holder))
    {:noreply, push_patch(socket, to: filter_path(socket, changes))}
  end

  def handle_event("filters", params, socket) do
    Logger.warning("Alerts: a filter change without a field: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The time range's ‹ ›: the window before or after (`Periods`). A period
  # or rolling range keeps its range and moves its anchor; a custom one
  # moves its dates.
  def handle_event("step_range", %{"dir" => dir}, socket) do
    %{time_range: range, time_anchor: anchor, date_from: from, date_to: to, timezone: tz} =
      socket.assigns

    case Periods.step_target(range, anchor, from, to, tz, dir) do
      {:anchor, anchor} ->
        {:noreply, push_patch(socket, to: time_path(socket, %{anchor: anchor}))}

      {:dates, date_from, date_to} ->
        {:noreply, push_patch(socket, to: time_path(socket, %{from: date_from, to: date_to}))}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, push_patch(socket, to: page_path(socket.assigns, %{}, %{}))}

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  def handle_event("toggle_stats_panel", _params, socket),
    do: {:noreply, CollapsedParams.toggle(socket, :stats_collapsed, "alerts_stats_collapsed")}

  @impl true
  def handle_info({:alert, _id}, socket), do: {:noreply, load(socket)}

  # ── loading ─────────────────────────────────────────────────────────

  defp load(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    {from, to} = window = window(socket.assigns)

    case Book.list(tenant_id, user, from: from, to: to) do
      {:ok, alerts} ->
        assign(socket,
          alerts: alerts,
          window: window,
          list_error: nil,
          tab_counts: tab_counts(tenant_id, user)
        )
        |> assign_picked()

      {:error, error} ->
        Logger.error("Alerts: listing the alerts of #{tenant_id} failed: #{inspect(error)}")

        socket
        |> assign(alerts: [], window: window, list_error: "The alerts could not be read.")
        |> assign_picked()
    end
  end

  # What About and Who has it are set to when no alert in the window has it
  # (a link from a system's page, a shorter time range): an option of its
  # own, so the select names what the list is narrowed to.
  defp assign_picked(socket) do
    %{alerts: alerts, filter: filter, tenant_id: tenant_id, current_user: user} = socket.assigns

    assign(socket,
      picked_about: picked_about(alerts, filter["about"], tenant_id, user),
      picked_holder: picked_holder(alerts, filter["holder"], tenant_id, user)
    )
  end

  defp picked_about(_alerts, nil, _tenant_id, _user), do: nil

  defp picked_about(alerts, ref, tenant_id, user) do
    if Enum.any?(alerts, &(ref in &1.about_refs)),
      do: nil,
      else: {about_label(thing_of(ref, tenant_id, user)), ref}
  end

  # The thing a ref names: as an alert before the window calls it, else the
  # system, else the ref itself.
  defp thing_of(ref, tenant_id, user) do
    {kind, id} =
      case String.split(ref, ":", parts: 2) do
        [kind, id] -> {kind, id}
        [id] -> {"", id}
      end

    with nil <- named_by_alert(ref, tenant_id, user),
         nil <- if(kind == "system", do: named_system(id, tenant_id, user)) do
      %{"kind" => kind, "ref" => id, "name" => id}
    end
  end

  defp named_by_alert(ref, tenant_id, user) do
    case Book.list(tenant_id, user, about: ref) do
      {:ok, alerts} ->
        alerts |> Enum.flat_map(& &1.about) |> Enum.find(&(About.ref(&1) == ref))

      {:error, error} ->
        Logger.error("Alerts: reading the alerts about #{ref} failed: #{inspect(error)}")
        nil
    end
  end

  defp named_system(id, tenant_id, user) do
    case Systems.get(tenant_id, user, id) do
      {:ok, %{} = system} ->
        About.system(system)

      other ->
        Logger.warning("Alerts: no system #{inspect(id)} to narrow to: #{inspect(other)}")
        nil
    end
  end

  defp picked_holder(_alerts, holder, _tenant_id, _user) when holder in [nil, "me", "nobody"],
    do: nil

  defp picked_holder(alerts, id, tenant_id, user) do
    if id != user.id and Enum.any?(alerts, &(&1.holder_id == id)) do
      nil
    else
      member = Enum.find(Submissions.members(tenant_id, user), &(&1.id == id))
      {if(member, do: member.name, else: "Someone no longer here"), id}
    end
  end

  # The window the time range names, as Live and Tests work it out.
  defp window(assigns) do
    %{time_range: range, date_from: from, date_to: to, time_anchor: anchor, timezone: tz} =
      assigns

    DatetimeHelpers.window(range, from, to, tz, nil, @default_range, anchor)
  end

  @doc """
  The counts on the tabs Alerts, Rules and Solved before
  (`AlertsLive`, `AlertRulesLive`, `SolvedBeforeLive`): the open alerts,
  the rules Rules lists (Alternera's and the tenant's own) and the
  published entries. `known` holds the ones the page has read already; a
  count that cannot be read is `nil`, and its tab shows none.
  """
  def tab_counts(tenant_id, user, known \\ %{})
  def tab_counts(nil, _user, _known), do: %{alerts: nil, rules: nil, entries: nil}

  def tab_counts(tenant_id, user, known) do
    %{
      alerts: Map.get_lazy(known, :alerts, fn -> open_count(tenant_id, user) end),
      rules: Map.get_lazy(known, :rules, fn -> rules_count(tenant_id, user) end),
      entries: Map.get_lazy(known, :entries, fn -> entries_count(tenant_id, user) end)
    }
  end

  defp open_count(tenant_id, user) do
    case Book.open_count(tenant_id, user) do
      {:ok, count} -> count
      {:error, _error} -> nil
    end
  end

  defp rules_count(tenant_id, user) do
    with {:ok, rules} <- Settings.rules(tenant_id, user),
         {:ok, own} <- Settings.own_rules(tenant_id, user) do
      length(rules) + length(own)
    else
      {:error, error} ->
        Logger.error("Alerts: counting the alert rules of #{tenant_id} failed: #{inspect(error)}")
        nil
    end
  end

  defp entries_count(tenant_id, user) do
    case SolvedBefore.list(tenant_id, user) do
      {:ok, entries} ->
        Enum.count(entries, &(&1.state == :published))

      {:error, error} ->
        Logger.error("Alerts: counting the Solved before entries failed: #{inspect(error)}")
        nil
    end
  end

  # ── the list, narrowed ──────────────────────────────────────────────

  @doc false
  def narrowed(alerts, filter, opts \\ []) do
    skip = Keyword.get(opts, :skip, [])
    timezone = Keyword.get(opts, :timezone, "UTC")
    user_id = Keyword.get(opts, :user_id)

    alerts
    |> then(&if(:state in skip, do: &1, else: by_state(&1, filter["state"])))
    |> by_words(filter["q"])
    |> by_holder(filter["holder"], user_id)
    |> then(&if(:day in skip, do: &1, else: by_day(&1, filter["day"], timezone)))
    |> then(&if(:about in skip, do: &1, else: by_about(&1, filter["about"])))
    |> then(&if(:raiser in skip, do: &1, else: by_raiser(&1, filter["raiser"])))
  end

  @quick ~w(all open nobody mine)

  # The filter with a quick filter chosen: Open, or open and nobody has it,
  # or open and yours. A person picked under Who has it stays under All and
  # Open.
  defp quick(filter, kind) do
    person = if filter["holder"] in ~w(me nobody), do: nil, else: filter["holder"]

    {state, holder} =
      case kind do
        "open" -> {"open", person}
        "nobody" -> {"open", "nobody"}
        "mine" -> {"open", "me"}
        _all -> {"all", person}
      end

    Map.merge(filter, %{"state" => state, "holder" => holder})
  end

  # How many alerts each quick filter leaves, within the other filters; nil
  # when they could not be read.
  defp quick_counts(%{list_error: error}, _opts) when error != nil, do: %{}

  defp quick_counts(%{alerts: alerts, filter: filter}, opts),
    do: Map.new(@quick, &{&1, alerts |> narrowed(quick(filter, &1), opts) |> length()})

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
          alert.holder && MemberName.shown(alert.holder),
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

  defp by_holder(alerts, nil, _user_id), do: alerts
  defp by_holder(alerts, "nobody", _user_id), do: Enum.filter(alerts, &is_nil(&1.holder_id))
  defp by_holder(alerts, "me", user_id), do: Enum.filter(alerts, &(&1.holder_id == user_id))
  defp by_holder(alerts, id, _user_id), do: Enum.filter(alerts, &(&1.holder_id == id))

  defp by_day(alerts, nil, _timezone), do: alerts
  defp by_day(alerts, day, timezone), do: Enum.filter(alerts, &(day_of(&1, timezone) == day))

  defp by_about(alerts, nil), do: alerts
  defp by_about(alerts, ref), do: Enum.filter(alerts, &(ref in &1.about_refs))

  defp by_raiser(alerts, nil), do: alerts
  defp by_raiser(alerts, raiser), do: Enum.filter(alerts, &(raiser_key(&1) == raiser))

  # The viewer's day an alert was raised on.
  defp day_of(alert, timezone),
    do: alert.opened_at |> LocalTime.to_date(timezone) |> Date.to_iso8601()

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

  # ── the filter's options ────────────────────────────────────────────

  # Everything the alerts in the window are about, by name.
  defp about_options(alerts) do
    alerts
    |> Enum.flat_map(& &1.about)
    |> About.distinct()
    |> Enum.map(fn thing ->
      {about_label(thing), About.ref(thing)}
    end)
    |> Enum.sort_by(fn {label, _ref} -> String.downcase(label) end)
  end

  defp about_label(%{"kind" => kind, "name" => name}) do
    case About.kind_word(kind) do
      word when word in ["", "system"] -> name
      word -> "#{name} (#{word})"
    end
  end

  # Me, Nobody, then each other person who has one of the alerts.
  defp holder_options(alerts, user) do
    others =
      alerts
      |> Enum.filter(&(&1.holder && &1.holder_id != user.id))
      |> Enum.map(&{MemberName.shown(&1.holder), &1.holder_id})
      |> Enum.uniq()
      |> Enum.sort()

    [{"Me", "me"}, {"Nobody", "nobody"} | others]
  end

  defp active_filter_count(filter, time_range, anchor) do
    Enum.count(
      [
        filter["q"] not in [nil, ""],
        filter["state"] != "all",
        filter["about"] != nil,
        filter["holder"] != nil,
        filter["day"] != nil,
        filter["raiser"] != nil,
        time_range != @default_range or anchor != nil
      ],
      & &1
    )
  end

  # ── figures ─────────────────────────────────────────────────────────

  defp figures(alerts, window_words) do
    over = Enum.filter(alerts, &(&1.state == :over))
    by_themselves = Enum.count(over, &by_itself?/1)

    typical =
      case over |> Enum.map(&Book.lasted/1) |> Enum.sort() do
        [] -> nil
        list -> Enum.at(list, div(length(list), 2))
      end

    [
      {"open-now", "Open now", Enum.count(alerts, &(&1.state == :open)) |> to_string(),
       "raised #{window_words}"},
      {"nobody-has", "Nobody has",
       Enum.count(alerts, &(&1.state == :open and is_nil(&1.holder_id))) |> to_string(),
       "of the open ones"},
      {"raised", "Raised", length(alerts) |> to_string(), window_words},
      {"by-themselves", "Ended by themselves",
       if(over == [], do: "-", else: "#{by_themselves} of #{length(over)}"), "of those over"},
      {"typical", "Typical time until over",
       if(typical, do: Book.say_duration(typical), else: "-"), "of those over"}
    ]
  end

  defp by_itself?(%{ended_how: how}) when is_binary(how),
    do:
      String.starts_with?(how, "Closed by itself") or
        String.starts_with?(how, "Closed by its pipeline")

  defp by_itself?(_alert), do: false

  # The window in words, for the figures and the empty table: "in the
  # last 30 days", "today", "in Week 47 · 17–23 Nov", "from 1 Nov 10:00 to
  # 3 Nov 12:00".
  defp window_words(%{time_range: :custom, window: {from, to}, timezone: tz}),
    do: "from #{local_words(from, tz)} to #{local_words(to, tz)}"

  defp window_words(%{time_range: :custom}), do: "in the window"

  defp window_words(%{time_range: range, time_anchor: anchor, timezone: tz})
       when anchor != nil do
    case Periods.labels(range, anchor, tz) do
      [] -> "in the window"
      labels -> "in " <> List.last(labels)
    end
  end

  defp window_words(%{time_range: range}) do
    case List.keyfind(FilterHelpers.time_range_options(), to_string(range), 1) do
      {"Today", _} -> "today"
      {"This " <> _ = label, _} -> String.downcase(label)
      {label, _} -> "in the " <> String.downcase(label)
      nil -> "in the window"
    end
  end

  defp local_words(%DateTime{} = at, tz),
    do: at |> DateTime.shift_zone!(tz || "Etc/UTC") |> Calendar.strftime("%-d %b %H:%M")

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

  # One column per day of the window in the viewer's days, oldest first:
  # [{iso_date, [alert]}], at most `@max_day_columns`, the last ones.
  defp per_day(_alerts, nil, _timezone), do: []

  defp per_day(alerts, {from, to}, timezone) do
    first = LocalTime.to_date(from, timezone)
    # A window that ends at midnight (a past day, week or month) ends on
    # the day before.
    last = Enum.max([to |> DateTime.add(-1, :second) |> LocalTime.to_date(timezone), first], Date)
    first = Enum.max([first, Date.add(last, 1 - @max_day_columns)], Date)
    grouped = Enum.group_by(alerts, &day_of(&1, timezone))

    for date <- Date.range(first, last) do
      iso = Date.to_iso8601(date)
      {iso, Map.get(grouped, iso, [])}
    end
  end

  defp bars(alerts, key_fun, label_fun) do
    alerts
    |> Enum.group_by(key_fun)
    |> Enum.map(fn {key, list} -> {key, label_fun.(hd(list)), length(list)} end)
    |> Enum.sort_by(fn {_key, label, n} -> {-n, label} end)
  end

  defp say_when(%DateTime{} = at, timezone) do
    days = Date.diff(LocalTime.today(timezone), LocalTime.to_date(at, timezone))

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

  defp holder(%{holder: %{id: id, email: _} = holder}, user),
    do: if(id == user.id, do: "You", else: MemberName.shown(holder))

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

  # The page's URL with `changes` to the filter; the time range is kept.
  defp filter_path(socket, changes) do
    assigns = socket.assigns
    filter = Map.merge(assigns.filter, changes)

    time = %{
      range: assigns.time_range,
      anchor: assigns.time_anchor,
      from: assigns.date_from,
      to: assigns.date_to
    }

    page_path(assigns, filter, time)
  end

  # The page's URL with a change to the time range. A new window lets go
  # of the day picked in the last one.
  defp time_path(socket, changes) do
    assigns = socket.assigns

    time =
      Map.merge(
        %{
          range: assigns.time_range,
          anchor: assigns.time_anchor,
          from: assigns.date_from,
          to: assigns.date_to
        },
        changes
      )

    page_path(assigns, Map.put(assigns.filter, "day", nil), time)
  end

  # The collapsed panels stay as they are. An empty `time` is the default
  # range: Clear's address.
  defp page_path(assigns, filter, time) do
    time = Map.merge(%{range: @default_range, anchor: nil, from: nil, to: nil}, time)
    custom? = time.range == :custom

    params =
      filter
      |> Map.merge(%{
        "range" => if(time.range == @default_range, do: nil, else: to_string(time.range)),
        "at" => Periods.to_param(time.anchor),
        "from" => if(custom?, do: time.from),
        "to" => if(custom?, do: time.to)
      })
      |> Enum.reject(fn {k, v} -> v in [nil, ""] or (k in ["state", "kind"] and v == "all") end)
      |> Map.new(fn {k, v} -> {k, to_string(v)} end)

    params = Map.merge(params, CollapsedParams.query(assigns, @collapsed))
    SystemsComponents.href(assigns.tenant_query, "/alerts", params)
  end

  # A graph's filter: a second click on the same value lets go.
  defp toggle(socket, key, value),
    do:
      filter_path(socket, %{key => if(socket.assigns.filter[key] == value, do: nil, else: value)})

  defp href(tenant_query, path), do: SystemsComponents.href(tenant_query, path)

  defp present(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp present(_value), do: nil

  # ── rendering ───────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    opts = [timezone: assigns.timezone, user_id: assigns.current_user && assigns.current_user.id]
    narrow = fn skip -> narrowed(assigns.alerts, assigns.filter, [skip: skip] ++ opts) end
    shown = narrow.([])
    colours = colours(assigns.alerts)

    {about_bars, kinds} = about_bars(narrow.([:about]), assigns.filter["kind"])

    day_alerts = narrow.([:day])
    window_words = window_words(assigns)

    assigns =
      assign(assigns,
        shown: shown,
        quick: in_use(assigns.filter, @quick, &quick/2),
        quick_counts: quick_counts(assigns, opts),
        colours: colours,
        window_words: window_words,
        figures: figures(narrow.([:state]), window_words),
        days: per_day(day_alerts, assigns.window, assigns.timezone),
        legend: legend(colours, day_alerts),
        about_bars: about_bars,
        kinds: kinds,
        about_options: List.wrap(assigns.picked_about) ++ about_options(assigns.alerts),
        holder_options:
          if(assigns.current_user,
            do:
              holder_options(assigns.alerts, assigns.current_user) ++
                List.wrap(assigns.picked_holder),
            else: []
          ),
        by_raiser: bars(narrow.([:raiser]), &raiser_key/1, &raiser_label/1),
        active_filter_count:
          active_filter_count(assigns.filter, assigns.time_range, assigns.time_anchor)
      )

    ~H"""
    <Layouts.app
      page={:list}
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
      <:heading>
        <.page_heading title="Alerts"><.help_link topic={:alerts} /></.page_heading>
      </:heading>
      <:lede>
        <p>What has gone wrong or is about to, what it is about, who has it, and how it ended.</p>
      </:lede>
      <:sections title="Alerts" foldable>
        <.list_tabs id="alerts-tabs" active={href(@tenant_query, "/alerts")}>
          <:tab
            path={href(@tenant_query, "/alerts")}
            label="Alerts"
            icon="hero-bell"
            count={@tab_counts.alerts}
          />
          <:tab
            path={href(@tenant_query, "/alerts/rules")}
            label="Rules"
            icon="hero-adjustments-horizontal"
            count={@tab_counts.rules}
          />
          <:tab
            path={href(@tenant_query, "/alerts/kb")}
            label="Solved before"
            icon="hero-light-bulb"
            count={@tab_counts.entries}
          />
        </.list_tabs>
        <.quick_filters id="alerts-quick" label="Show alerts" active={@quick}>
          <:filter
            id="all"
            label="All alerts"
            icon="hero-list-bullet"
            about={"raised " <> @window_words}
            count={@quick_counts["all"]}
          />
          <:filter
            id="open"
            label="Open"
            icon="hero-exclamation-circle"
            tone={:failing}
            about="alerts that are not over"
            count={@quick_counts["open"]}
            disabled={@quick_counts["open"] == 0}
          />
          <:filter
            id="nobody"
            label="Nobody has it"
            icon="hero-user-minus"
            about="open alerts that nobody has taken"
            count={@quick_counts["nobody"]}
            disabled={@quick_counts["nobody"] == 0}
          />
          <:filter
            id="mine"
            label="Mine"
            icon="hero-user"
            about="open alerts that you have"
            count={@quick_counts["mine"]}
            disabled={@quick_counts["mine"] == 0}
          />
        </.quick_filters>
      </:sections>
      <div class="alternera-page" id="alerts-page">
        <.callout :if={@list_error} kind={:error} id="alerts-error" class="mb-4">
          {@list_error}
        </.callout>

        <div id="alerts-stats">
          <.statistics_panel
            id="alerts_stats"
            title="Alerts in the selected time range"
            subtitle="Alerts in the selected time range"
            collapsed={@stats_collapsed}
          >
            <:stat :for={{key, label, value, unit} <- @figures}>
              <.alternera_stat_card
                id={"alerts-figure-#{key}"}
                label={label}
                value={value}
                unit={unit}
              />
            </:stat>
            <:details>
              <div class="alternera-alert-graphs" style="margin-bottom:0">
                <div id="alerts-per-day">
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
                  <div :if={@days != []} class="alternera-chart-axis" aria-hidden="true">
                    <span>{@days |> List.first() |> elem(0)}</span>
                    <span>{@days |> List.last() |> elem(0)}</span>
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

                <div id="alerts-by">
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
                        {thing["name"]}<em :if={thing["kind"] != "system"}>{About.kind_word(
                          thing["kind"]
                        )}</em>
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
            </:details>
          </.statistics_panel>
        </div>

        <.alternera_filter_panel
          id="alerts-filters"
          active_filter_count={@active_filter_count}
          displayed_count={length(@shown)}
          total_count={length(@alerts)}
          item_type="alerts"
          filter_description="Filter alerts by word, state, time and who has them"
          clear_event="clear_filters"
          filter_event="filters"
          refresh_event="refresh"
          refresh_id="alerts-refresh"
        >
          <.alternera_filter_text_input
            label="Search"
            id="alerts-filter-q"
            name="filters[q]"
            value={@filter["q"]}
            placeholder="A word, a system, a pipeline, a host, a person"
            phx-debounce="250"
          />
          <.alternera_filter_select
            label="State"
            id="alerts-filter-state"
            name="filters[state]"
            value={@filter["state"]}
            default="all"
            options={[{"All", "all"}, {"Open", "open"}, {"Over", "over"}]}
          />
          <.alternera_filter_select
            label="About"
            id="alerts-filter-about"
            name="filters[about]"
            value={@filter["about"] || ""}
            prompt="All"
            options={@about_options}
          />
          <.alternera_filter_select
            label="Who has it"
            id="alerts-filter-holder"
            name="filters[holder]"
            value={@filter["holder"] || ""}
            prompt="Anyone"
            options={@holder_options}
          />
          <.range_select
            id="alerts-filter-range"
            name="time_range"
            range={@time_range}
            anchor={@time_anchor}
            date_from={@date_from}
            date_to={@date_to}
            timezone={@timezone}
            default="43200"
          />
          <.alternera_filter_text_input
            :if={@time_range == :custom}
            label="From"
            id="alerts-filter-from"
            type="datetime-local"
            name="date_from"
            value={@date_from}
            error={@filter_errors[:date_from]}
          />
          <.alternera_filter_text_input
            :if={@time_range == :custom}
            label="To"
            id="alerts-filter-to"
            type="datetime-local"
            name="date_to"
            value={@date_to}
            error={@filter_errors[:date_to]}
          />
          <:chips :if={@filter["day"] || @filter["raiser"]}>
            <.filter_chip
              :if={@filter["day"]}
              id="alerts-chip-day"
              label="Day"
              value={@filter["day"]}
              patch={filter_path(assigns_socket(assigns), %{"day" => nil})}
            />
            <.filter_chip
              :if={@filter["raiser"]}
              id="alerts-chip-raiser"
              label="Raised by"
              value={raiser_name(@filter["raiser"])}
              patch={filter_path(assigns_socket(assigns), %{"raiser" => nil})}
            />
          </:chips>
        </.alternera_filter_panel>

        <div class="alternera-card mb-6" style="overflow-x:auto">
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
                    do: "No alerts #{@window_words}.",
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
                    class="font-medium text-blue-600 dark:text-blue-400"
                  >
                    {alert.title}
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
                <td class="whitespace-nowrap">{say_when(alert.opened_at, @timezone)}</td>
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
    do: %{
      assigns:
        Map.take(assigns, [
          :filter,
          :tenant_query,
          :time_range,
          :time_anchor,
          :date_from,
          :date_to,
          :stats_collapsed
        ])
    }
end
