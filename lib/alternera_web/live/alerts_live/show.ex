defmodule AlterneraWeb.AlertsLive.Show do
  @moduledoc """
  One alert, `/alerts/:id` (plan 072 phase 6, `alerts-page.html`, screens 2
  and 3): `:id` is its id or `ALR-<n>`.

  The title is what is happening and the line under it the detail; the
  meta line says its state, the system, what raised it, who has it and
  when it closes. Four tabs: **What is happening** (the system's calls per
  minute over the last hour, or the hour before it ended, refused ones
  apart; the flows it touches in that hour; the alert's timeline; and the
  last refused call, all from `Alerts.RecentCalls`), **What to do** (what the system's page says is good
  to know, and the assistant to ask), **Who was told** (from people's
  parts in the system) and **Before** (the same alert on the same system,
  earlier, with how it ended). The rail holds what to do with it: take it,
  make it a task, ask the assistant, keep it quiet for an hour, close it.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{About, Book, RecentCalls, SolvedBefore}
  alias Alternera.Landscape.{Links, People, Systems}
  alias Alternera.MaskingAccess
  alias Alternera.Work.Tasks
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias Plug.Conn.Status

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(happening todo told before)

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
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:alert, nil)
     |> assign(:before, [])
     |> assign(:roles, [])
     |> assign(:systems, [])
     |> assign(:calls, nil)
     |> assign(:closing, false)
     |> assign(:tab, "happening")}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "happening"
    {:noreply, socket |> assign(:tab, tab) |> load(id)}
  end

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, push_patch(socket, to: self_path(socket, tab))}

  def handle_event("take", _params, socket),
    do:
      act(
        socket,
        &Book.take(&1, socket.assigns.current_user, socket.assigns.current_user),
        "It is yours."
      )

  def handle_event("give_back", _params, socket),
    do: act(socket, &Book.take(&1, socket.assigns.current_user, nil), "Nobody has it now.")

  def handle_event("quiet", _params, socket),
    do: act(socket, &Book.quiet(&1, socket.assigns.current_user, 60), "Quiet for an hour.")

  def handle_event("open_close", _params, socket), do: {:noreply, assign(socket, :closing, true)}

  def handle_event("cancel_close", _params, socket),
    do: {:noreply, assign(socket, :closing, false)}

  def handle_event("close", %{"how" => how}, socket) do
    how =
      if String.trim(how) == "",
        do: "Closed by hand",
        else: "Closed by hand: " <> String.trim(how)

    socket
    |> assign(:closing, false)
    |> act(&Book.end_alert(&1, socket.assigns.current_user, how), "Closed.")
  end

  def handle_event("reopen", _params, socket),
    do: act(socket, &Book.reopen(&1, socket.assigns.current_user), "Open again.")

  def handle_event("entry_helped", %{"entry" => id, "helped" => helped}, socket) do
    alert = socket.assigns.alert
    user = socket.assigns.current_user

    with %{} = entry <-
           Enum.find(socket.assigns.entries ++ socket.assigns.close_entries, &(&1.id == id)),
         {:ok, _entry} <- SolvedBefore.record_use(entry, user, alert, helped == "true") do
      {:noreply,
       socket
       |> load(alert.id)
       |> put_flash(
         :info,
         if(helped == "true",
           do: "Thanks. The entry counts this as a help.",
           else: "Noted: not this entry."
         )
       )}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Alert #{alert.id}: recording the entry #{id} failed: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "That could not be recorded.")}
    end
  end

  def handle_event("make_task", _params, socket) do
    %{alert: alert, current_user: user, tenant_id: tenant_id} = socket.assigns
    title = "Look into: " <> alert.title

    with {:ok, task} <-
           Tasks.add(tenant_id, user, %{
             title: String.slice(title, 0, 200),
             notes: alert.summary,
             system_id: About.first_system_id(alert.about),
             alert_id: alert.id,
             assignee_user_id: user.id
           }),
         {:ok, _} <- Book.tasked(alert, user, task.title) do
      {:noreply,
       socket
       |> load(alert.id)
       |> put_flash(:info, "Made a task, given to you. It is on Tasks, under Specs.")}
    else
      {:error, error} ->
        Logger.error("Alert #{alert.id}: making a task failed: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "The task could not be made.")}
    end
  end

  @impl true
  def handle_info({:alert, id}, %{assigns: %{alert: %{id: id}}} = socket),
    do: {:noreply, load(socket, id)}

  def handle_info({:alert, _id}, socket), do: {:noreply, socket}

  defp act(socket, fun, done) do
    case fun.(socket.assigns.alert) do
      {:ok, _alert} ->
        socket |> load(socket.assigns.alert.id) |> put_flash(:info, done) |> then(&{:noreply, &1})

      {:error, error} ->
        Logger.error("Alert #{socket.assigns.alert.id}: action failed: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "That could not be done.")}
    end
  end

  defp self_path(socket, tab) do
    params = if tab == "happening", do: %{}, else: %{"tab" => tab}

    SystemsComponents.href(
      socket.assigns.tenant_query,
      "/alerts/#{Book.label(socket.assigns.alert)}",
      params
    )
  end

  # ── loading ─────────────────────────────────────────────────────────

  defp load(%{assigns: %{tenant_id: nil}} = socket, _id), do: socket

  defp load(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Book.get(tenant_id, user, id) do
      {:ok, alert} ->
        before =
          case Book.before(alert, user) do
            {:ok, list} ->
              list

            {:error, error} ->
              Logger.error("Alert #{alert.id}: reading Before failed: #{inspect(error)}")
              []
          end

        systems = systems_of(tenant_id, user, alert)

        roles =
          Enum.flat_map(systems, fn system ->
            case People.roles_of(system, user) do
              {:ok, roles} ->
                roles

              {:error, error} ->
                Logger.error(
                  "Alert #{alert.id}: reading the people of #{system.name} failed: #{inspect(error)}"
                )

                []
            end
          end)
          |> Enum.uniq_by(&{&1.part, &1.person.id})

        socket
        |> assign(:alert, alert)
        |> assign(:page_title, "#{Book.label(alert)} · #{alert.title}")
        |> assign(:before, before)
        |> assign(:roles, roles)
        |> assign(:systems, systems)
        |> assign_entries(alert)
        |> read_calls()

      {:error, :not_found} ->
        socket
        |> put_flash(:error, "No such alert.")
        |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/alerts"))

      {:error, error} ->
        Logger.error("Alert #{id} could not be read: #{inspect(error)}")

        socket
        |> put_flash(:error, "The alert could not be read.")
        |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/alerts"))
    end
  end

  # The systems the alert is about, in its order; one that is gone is left out.
  defp systems_of(tenant_id, user, alert) do
    alert.about
    |> About.system_ids()
    |> Enum.flat_map(fn id ->
      case Systems.get(tenant_id, user, id) do
        {:ok, %{} = system} ->
          [system]

        other ->
          Logger.warning(
            "Alert #{alert.id}: its system #{id} could not be read: #{inspect(other)}"
          )

          []
      end
    end)
  end

  # The calls of the first system the alert is about, over the last hour
  # (or the hour before it ended), per minute (`Alerts.RecentCalls`).
  defp read_calls(%{assigns: %{systems: []}} = socket), do: assign(socket, :calls, :none)

  defp read_calls(socket) do
    if connected?(socket) do
      %{alert: alert, tenant_id: tenant_id, systems: [system | _]} = socket.assigns
      matcher = Systems.matcher_of([system])
      scope = MaskingAccess.scope(socket.assigns.current_user, tenant_id)
      {from, to} = {alert.opened_at, alert.ended_at}

      start_async(socket, :calls, fn ->
        case RecentCalls.read(tenant_id, matcher, system.id, from, to, scope) do
          {:ok, recent} -> {recent, pipeline_names(tenant_id)}
          {:error, error} -> {:error, error}
        end
      end)
    else
      socket
    end
  end

  defp pipeline_names(tenant_id) do
    case Map.get(Links.read_objects(tenant_id), :pipelines) do
      {:ok, list} ->
        Map.new(list, &{&1.id, &1.name})

      other ->
        Logger.warning("Alert: the names of the pipelines could not be read: #{inspect(other)}")
        %{}
    end
  end

  @impl true
  def handle_async(:calls, {:ok, {:error, error}}, socket) do
    Logger.error("Alert: reading the system's calls failed: #{inspect(error)}")
    {:noreply, assign(socket, :calls, :error)}
  end

  def handle_async(:calls, {:ok, {recent, names}}, socket),
    do: {:noreply, assign(socket, :calls, %{recent: recent, names: names})}

  def handle_async(:calls, {:exit, reason}, socket) do
    Logger.error("Alert: reading the system's calls stopped: #{inspect(reason)}")
    {:noreply, assign(socket, :calls, :error)}
  end

  # ── helpers for the template ────────────────────────────────────────

  defp href(tenant_query, path, params \\ %{}),
    do: SystemsComponents.href(tenant_query, path, params)

  defp mine?(%{holder_id: id}, user), do: id == user.id

  defp quiet?(%{quiet_until: %DateTime{} = until, state: :open}),
    do: DateTime.compare(until, DateTime.utc_now()) == :gt

  defp quiet?(_alert), do: false

  defp state_pill(%{state: :over} = alert),
    do: {"gray", "Over · lasted #{Book.say_duration(Book.lasted(alert))}"}

  defp state_pill(alert) do
    if quiet?(alert),
      do: {"amber", "Quiet until #{Calendar.strftime(alert.quiet_until, "%H:%M")}"},
      else: {"orange", "Open · #{Book.say_duration(Book.lasted(alert))}"}
  end

  defp raised_by(%{raised_by_kind: :pipeline, raised_by: name}), do: {"the pipeline", name}
  defp raised_by(%{raised_by_kind: :watch}), do: {"", "Alternera's watching"}
  defp raised_by(%{raised_by_kind: :assistant}), do: {"", "the assistant"}
  defp raised_by(%{raised_by: by}) when is_binary(by), do: {"", by}
  defp raised_by(_alert), do: {"", "hand"}

  defp holder_name(%{holder: %{id: id, email: _} = holder}, user),
    do: if(id == user.id, do: "You", else: MemberName.shown(holder))

  defp holder_name(_alert, _user), do: nil

  defp clock(%DateTime{} = at) do
    if DateTime.to_date(at) == Date.utc_today(),
      do: Calendar.strftime(at, "%H:%M"),
      else: Calendar.strftime(at, "%-d %b %H:%M")
  end

  defp clock(_other), do: ""

  defp parse_at(nil), do: nil

  defp parse_at(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp day(%DateTime{} = at), do: Calendar.strftime(at, "%a %-d %b, %H:%M")

  # When the first refused minute of the hour starts, and how far along the
  # hour it is in percent, for the mark under the bars; nil when none was
  # refused or the first minute was (the axis says its time already).
  defp first_refused(%{minutes: minutes}) do
    case Enum.find_index(minutes, fn {_at, _calls, refused} -> refused > 0 end) do
      nil ->
        nil

      0 ->
        nil

      index ->
        {at, _, _} = Enum.at(minutes, index)
        {Calendar.strftime(at, "%H:%M"), Float.round(index * 100 / length(minutes), 1)}
    end
  end

  # The hour the chart and What it touches cover.
  defp hour_words(alert, form \\ :long)
  defp hour_words(%{state: :over}, :long), do: "in the hour before it ended"
  defp hour_words(%{state: :over}, :short), do: "the hour before it ended"
  defp hour_words(_alert, :long), do: "in the last hour"
  defp hour_words(_alert, :short), do: "last hour"

  defp since_words(%{whole_alert?: true}), do: "since the alert opened"
  defp since_words(_recent), do: "in the last 24 hours"

  # A figure a "Raise an alert" step set on the alert (`kept`, `lost`).
  defp figure(%{data: %{} = data}, key) do
    case Map.get(data, key) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp figure(_alert, _key), do: nil

  # "Twice since September", as the mockup says it.
  defp before_words([]), do: "Never"

  defp before_words(before) do
    first = before |> Enum.map(& &1.opened_at) |> Enum.min(DateTime)

    month =
      if first.year == Date.utc_today().year,
        do: Calendar.strftime(first, "%B"),
        else: Calendar.strftime(first, "%B %Y")

    case length(before) do
      1 -> "Once, in #{month}"
      2 -> "Twice since #{month}"
      n -> "#{n} times since #{month}"
    end
  end

  defp minute_clock(%NaiveDateTime{} = at), do: Calendar.strftime(at, "%H:%M")

  defp calls_word(1), do: "1 call"
  defp calls_word(n), do: "#{n} calls"

  # What a flow's calls in the hour came to, in the mockup's words.
  defp flow_line(%{calls: calls, refused: 0}), do: "#{calls_word(calls)}, all answered"
  defp flow_line(%{calls: calls, refused: calls}), do: "every call refused (#{calls})"
  defp flow_line(%{calls: calls, refused: refused}), do: "#{refused} of #{calls} calls refused"

  defp status_line(%{status: nil} = call), do: "No answer" <> took(call)
  defp status_line(%{status: status} = call), do: "#{status} #{reason(status)}" <> took(call)

  defp reason(status) do
    Status.reason_phrase(status)
  rescue
    ArgumentError -> ""
  end

  defp took(%{time_ms: nil}), do: ""
  defp took(%{time_ms: ms}), do: " · after #{ms} ms"

  # The monitor's HTTP tab on the refused calls to the system's hosts since
  # the alert opened, or on one call by its id, in the viewer's timezone as
  # the monitor reads a custom range back (`exchange_calls_path/3`).
  defp monitor_path(recent, tenant_id, user, filters) do
    zone = TimezoneHelpers.user_timezone(user)

    [
      {"monitor_tab", "http"},
      {"tenant_id", tenant_id},
      {"time_range", "custom"},
      {"date_from", local_minute(recent.since, zone, 0)},
      {"date_to", local_minute(recent.to, zone, 60)}
    ]
    |> Kernel.++(filters)
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
    |> then(&("/monitor?" <> URI.encode_query(&1)))
  end

  defp refused_path(recent, tenant_id, user),
    do:
      monitor_path(recent, tenant_id, user, [
        {"url", Enum.join(recent.hosts, "|")},
        {"status", "5xx"}
      ])

  defp call_path(recent, tenant_id, user),
    do: monitor_path(recent, tenant_id, user, [{"id", recent.last_refused.id}])

  defp local_minute(at, zone, seconds) do
    case DateTime.shift_zone(at, zone) do
      {:ok, local} ->
        local
        |> DateTime.to_naive()
        |> NaiveDateTime.add(seconds, :second)
        |> Calendar.strftime("%Y-%m-%dT%H:%M")

      {:error, reason} ->
        Logger.warning("Alert: no monitor range in #{zone}: #{inspect(reason)}")
        nil
    end
  end

  defp bar_height(_n, 0), do: 0
  defp bar_height(n, max), do: Float.round(n * 88 / max, 1)

  defp assign_entries(socket, alert) do
    {linked, close} = SolvedBefore.for_alert(alert, socket.assigns.current_user)
    assign(socket, entries: linked, close_entries: close)
  end

  defp steps(nil), do: []

  defp steps(text),
    do: text |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp entry_line(entry, alerts_before) do
    {used, helped} = SolvedBefore.worked(entry)
    last = entry.uses |> Enum.filter(&(&1["helped"] == true)) |> List.last()

    [
      if(used > 0, do: "Helped #{helped} of #{used} times"),
      last && "last on #{last["opened_at"] |> parse_at() |> day()}",
      last && over_in(alerts_before, last["alert_id"]),
      entry.checked_by && "checked by #{MemberName.shown(entry.checked_by)}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(" · ")
  end

  defp over_in(alerts, id) do
    case Enum.find(alerts, &(&1.id == id)) do
      %{ended_at: %DateTime{}} = alert -> "over in #{Book.say_duration(Book.lasted(alert))}"
      _ -> nil
    end
  end

  defp learned_prompt(alert, entries) do
    base = "The alert #{Book.label(alert)} (\"#{alert.title}\") is over. Read it with get_alert"

    case entries do
      [entry | _] ->
        base <>
          ", then read the Solved before entry #{SolvedBefore.label(entry)} with get_solved_before and propose, with draft_solved_before, additions for what was new this time. Leave out what the entry already says."

      [] ->
        base <>
          ", search Solved before with search_solved_before for an entry about the same problem, and either propose additions to it or draft a new entry with draft_solved_before."
    end
  end

  # A thing's page: a system's, a pipeline's flow, an API's docs, the
  # tenant's clients; nil for a host nobody has named.
  defp thing_path(%{"kind" => "system", "ref" => id}, ctx) do
    case Enum.find(ctx.systems, &(&1.id == id)) do
      nil -> nil
      system -> href(ctx.tenant_query, "/systems/#{system.key}")
    end
  end

  defp thing_path(%{"kind" => "pipeline", "ref" => id}, ctx),
    do: href(ctx.tenant_query, "/pipelines/#{id}/flow")

  defp thing_path(%{"kind" => "api", "ref" => id}, ctx),
    do: href(ctx.tenant_query, "/pipelines/apis/#{id}/docs")

  defp thing_path(%{"kind" => "client"}, ctx),
    do: href(ctx.tenant_query, "/tenants/#{ctx.tenant_id}", %{"tenants_tab" => "clients"})

  defp thing_path(_thing, _ctx), do: nil

  defp parts(roles, part), do: roles |> Enum.filter(&(&1.part == part)) |> Enum.map(& &1.person)

  defp brief(alert) do
    """
    Look into alert #{Book.label(alert)} about #{About.words(alert.about)}: "#{alert.title}".
    #{alert.summary || ""}
    Read it first with get_alert, then each system it is about with get_system and its recent calls. Say what you make of it, what to try first and who to tell; do not close it.
    """
    |> String.trim()
  end

  defp draft_prompt(alert) do
    """
    Draft a short message to the people outside who run #{About.words(Enum.filter(alert.about, &(&1["kind"] in ["system", "host"])))} about alert #{Book.label(alert)}: "#{alert.title}".
    #{alert.summary || ""}
    Say since when, what fails and what we need from them. Read the alert with get_alert first.
    """
    |> String.trim()
  end
end
