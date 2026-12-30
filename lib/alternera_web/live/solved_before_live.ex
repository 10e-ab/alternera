defmodule AlterneraWeb.SolvedBeforeLive do
  @moduledoc """
  "Solved before" (plan 072 phase 7, mockup `kb-page.html` screen 1):
  the knowledge base for alerts at `/alerts/kb`, the third tab beside
  Alerts and Rules (`AlterneraWeb.AlertsLive`). A filter panel with a
  search over the entries' words, four figures, the drafts the assistant
  wrote waiting for a check, and the entries with where they show, how
  often they were used and how often they helped.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.ListTabs, only: [list_tabs: 1]

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{Book, SolvedBefore}
  alias AlterneraWeb.AlertsLive

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
  on_mount AlterneraWeb.Components.ListTabs

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Solved before")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:entries, [])
     |> assign(:alerts, [])
     |> assign(:list_error, nil)
     |> assign(:tab_counts, %{alerts: nil, rules: nil, entries: nil})
     |> assign(:query, "")}
  end

  @impl true
  # The entries are read again only when the search changed.
  def handle_params(params, _uri, socket) do
    query = params["q"] || ""
    reload? = socket.assigns[:loaded_for] != {query}

    socket = assign(socket, :query, query)

    {:noreply, if(reload?, do: socket |> assign(:loaded_for, {query}) |> load(), else: socket)}
  end

  defp load(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with {:ok, entries} <- SolvedBefore.list(tenant_id, user),
         {:ok, alerts} <- Book.list(tenant_id, user, days: 90) do
      assign(socket,
        entries: entries,
        alerts: alerts,
        list_error: nil,
        tab_counts:
          AlertsLive.tab_counts(tenant_id, user, %{
            entries: Enum.count(entries, &(&1.state == :published))
          })
      )
    else
      {:error, error} ->
        Logger.error(
          "Solved before: reading the entries of #{tenant_id} failed: #{inspect(error)}"
        )

        assign(socket, entries: [], alerts: [], list_error: "The entries could not be read.")
    end
  end

  @impl true
  def handle_event("find", %{"q" => text}, socket) do
    query = if String.trim(text) == "", do: %{}, else: %{"q" => text}
    {:noreply, push_patch(socket, to: page_path(socket, query))}
  end

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, push_patch(socket, to: page_path(socket, %{}))}

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  defp page_path(socket, query), do: href(socket.assigns.tenant_query, "/alerts/kb", query)

  defp href(tenant_query, path, extra \\ %{}) do
    case Map.merge(tenant_query, extra) do
      empty when empty == %{} -> path
      query -> path <> "?" <> URI.encode_query(query)
    end
  end

  @impl true
  def render(assigns) do
    shown = Enum.filter(assigns.entries, &SolvedBefore.matches?(&1, assigns.query))
    drafts = Enum.filter(shown, &waiting?/1)
    published = Enum.filter(shown, &(&1.state == :published))
    {with, without} = SolvedBefore.typical_until_over(assigns.alerts, assigns.entries)

    assigns =
      assign(assigns,
        drafts: drafts,
        published: published,
        figures: [
          {"entries", Enum.count(assigns.entries, &(&1.state == :published))},
          {"drafted, waiting for a check", Enum.count(assigns.entries, &waiting?/1)},
          {"typical time until over, with an entry", say(with)},
          {"typical time until over, without one", say(without)}
        ]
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
      current_uri={href(@tenant_query, "/alerts/kb")}
      active_section={:alerts}
    >
      <:heading>
        <.page_heading title="Solved before"><.help_link topic={:solved_before} /></.page_heading>
      </:heading>
      <:lede>
        <p>
          What went wrong, why, and what ended it. Written by the assistant when an alert is over, checked by a person, and shown first the next time.
        </p>
      </:lede>
      <:sections title="Alerts">
        <.list_tabs id="alerts-tabs" active={href(@tenant_query, "/alerts/kb")}>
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
      </:sections>
      <:actions>
        <.link
          id="kb-write"
          navigate={href(@tenant_query, "/alerts/kb/new")}
          title="Write an entry"
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
          <span class="alternera-bar-label ml-1">Write an entry</span>
        </.link>
      </:actions>
      <div class="alternera-page" id="kb-page">
        <.callout :if={@list_error} kind={:error} id="kb-error" class="mb-4">{@list_error}</.callout>

        <div class="alternera-alert-figures alternera-kb-figures" id="kb-figures">
          <div :for={{label, value} <- @figures} class="alternera-card">
            <b>{value}</b><span>{label}</span>
          </div>
        </div>

        <.alternera_filter_panel
          id="kb-filters"
          active_filter_count={if @query == "", do: 0, else: 1}
          item_type="entries"
          filter_description="Find an entry by the problem it describes"
          clear_event="clear_filters"
          filter_event="find"
          refresh_event="refresh"
          refresh_id="kb-refresh"
        >
          <.alternera_filter_text_input
            label="Search"
            id="kb-filter-q"
            name="q"
            value={@query}
            placeholder={"Describe the problem: \"the ERP refuses calls\", \"price list missing\", an error text …"}
            phx-debounce="250"
          />
        </.alternera_filter_panel>

        <section :if={@drafts != []} id="kb-drafts" class="mb-6">
          <h2 class="alternera-section-title">Drafted by the assistant, waiting for a check</h2>
          <div class="alternera-card" style="overflow-x:auto">
            <table class="alternera-table">
              <thead>
                <tr>
                  <th>Entry</th><th>System</th><th>Drafted from</th><th>What it proposes</th><th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={{entry, index} <- Enum.with_index(@drafts)} id={"kb-draft-#{entry.id}"}>
                  <td style="min-width:14rem">
                    <b>{entry.title}</b>
                    <div class="alternera-page-note">
                      {if entry.state == :draft,
                        do: "A new entry",
                        else: "An existing entry, with #{additions(entry)}"}
                    </div>
                  </td>
                  <td>{entry.system && entry.system.name}</td>
                  <td>{drafted_from(entry)}</td>
                  <td>{proposes(entry)}</td>
                  <td class="text-right">
                    <.link
                      id={"kb-check-#{entry.id}"}
                      navigate={href(@tenant_query, "/alerts/kb/#{SolvedBefore.label(entry)}")}
                      class={[
                        "alternera-btn alternera-btn-sm",
                        if(index == 0, do: "alternera-btn-primary", else: "alternera-btn-secondary")
                      ]}
                    >
                      Check it
                    </.link>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section id="kb-entries">
          <h2 class="alternera-section-title">Entries</h2>
          <%!-- Here, not under the filters: the drafts stand between. --%>
          <.list_line
            id="kb-line"
            displayed_count={length(@published)}
            total_count={Enum.count(@entries, &(&1.state == :published))}
            item_type="entries"
          />
          <div class="alternera-card" style="overflow-x:auto">
            <table class="alternera-table" id="kb-table">
              <thead>
                <tr>
                  <th>Problem</th><th>System</th><th>Shows on</th><th>Used</th><th>Worked</th><th>
                    Checked
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr :if={@published == []}>
                  <td colspan="6" class="alternera-page-note">
                    <%= if @query != "" do %>
                      Nothing solved before matches.
                      <.link navigate={href(@tenant_query, "/alerts/kb/new")} class="alternera-link">Write an entry</.link>
                    <% else %>
                      No entries yet. When an alert is over, ask the assistant to draft what ended it, or write one yourself.
                    <% end %>
                  </td>
                </tr>
                <tr :for={entry <- @published} id={"kb-entry-#{entry.id}"}>
                  <td style="min-width:14rem">
                    <.link
                      navigate={href(@tenant_query, "/alerts/kb/#{SolvedBefore.label(entry)}")}
                      class="alternera-row-link"
                    >
                      <b>{entry.title}</b>
                    </.link>
                    <div :if={entry.summary} class="alternera-page-note">{entry.summary}</div>
                  </td>
                  <td>{entry.system && entry.system.name}</td>
                  <td>{entry.shows_on |> Enum.map(&SolvedBefore.key_words/1) |> Enum.join(" · ")}</td>
                  <% {used, helped} = SolvedBefore.worked(entry) %>
                  <td class="whitespace-nowrap">{used} {if used == 1, do: "time", else: "times"}</td>
                  <td class="whitespace-nowrap">
                    <span
                      :if={used > 0}
                      class="alternera-worked"
                      role="img"
                      aria-label={"Helped #{helped} of #{used} times"}
                    >
                      <i style={"width:#{round(helped * 100 / used)}%"}></i>
                    </span>
                    {if used > 0, do: "#{helped} of #{used}", else: "-"}
                  </td>
                  <td>{checked(entry)}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp waiting?(entry), do: entry.state == :draft or entry.additions != []

  defp additions(entry) do
    case length(entry.additions) do
      1 -> "one addition"
      n -> "#{n} additions"
    end
  end

  defp drafted_from(%{from_alert: %{title: title} = alert}),
    do: "The alert \"#{title}\", over #{when_over(alert)}"

  defp drafted_from(_entry), do: "-"

  defp when_over(%{ended_at: nil}), do: "not yet"

  defp when_over(%{ended_at: ended}) do
    case Date.diff(Date.utc_today(), DateTime.to_date(ended)) do
      0 -> "today #{Calendar.strftime(ended, "%H:%M")}"
      1 -> "yesterday"
      days -> "#{days} days ago"
    end
  end

  defp proposes(%{state: :draft}), do: "A whole entry: its five sections"

  defp proposes(entry) do
    entry.additions
    |> Enum.map(&SolvedBefore.section_name(&1["section"]))
    |> Enum.frequencies()
    |> Enum.map_join(", ", fn {section, n} ->
      if n == 1, do: section, else: "#{section} (#{n})"
    end)
    |> then(&"Additions to #{&1}")
  end

  defp checked(%{checked_at: nil}), do: "-"

  defp checked(entry) do
    who = if entry.checked_by, do: MemberName.shown(entry.checked_by), else: "Someone"
    "#{who}, #{Calendar.strftime(entry.checked_at, "%-d %b")}"
  end

  defp say(nil), do: "-"
  defp say(seconds), do: Book.say_duration(seconds)
end
