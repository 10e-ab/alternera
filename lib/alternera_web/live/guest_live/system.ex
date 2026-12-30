defmodule AlterneraWeb.GuestLive.System do
  @moduledoc """
  One of a guest's systems (plan 072 phase 9, `stakeholder-page.html`
  screens 3 and 4), at `/guest/systems/:key`: what it is, the requests that
  name it, its alerts, the last seven days and who has a part in it.

  A system the guest decides about or looks after shows all of that; one
  they are told about shows its page and its open alerts, and says whose
  the rest is. Everything is read through `GuestLive.Scope`; a system the
  guest has no part in is not found.
  """

  use AlterneraWeb, :live_view

  import AlterneraWeb.Components.RecordPage, only: [prose_section: 1]

  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Intakes.Flow
  alias Alternera.Landscape.{Calls, Overview, Systems}
  alias AlterneraWeb.GuestLive.{Home, Scope}
  alias AlterneraWeb.HomeLive

  on_mount {AlterneraWeb.GuestAuth, :guest_required}

  @impl true
  def mount(%{"key" => key}, _session, socket) do
    %{person: person, tenant_id: tenant_id, current_user: user} = socket.assigns

    case Scope.system(person, key) do
      {:ok, system, part} ->
        full? = Scope.full?(person, system.id)

        requests =
          if full?,
            do:
              Enum.filter(
                Scope.requests(tenant_id, person, user.id),
                &(system.id in &1.system_ids)
              ),
            else: []

        {:ok,
         socket
         |> assign(:page_title, system.name)
         |> assign(system: system, part: part, full?: full?, tab: "about")
         |> assign(:requests, requests)
         |> assign(:alerts, Scope.system_alerts(tenant_id, person, system.id))
         |> assign(:people, Scope.people_of(tenant_id, system.id))
         |> assign(:overview, :loading)
         |> read_overview()}

      :not_found ->
        {:ok,
         socket
         |> put_flash(:error, "That system is not in your view.")
         |> push_navigate(to: "/guest")}
    end
  end

  defp read_overview(socket) do
    if connected?(socket) and socket.assigns.full? do
      %{tenant_id: tenant_id, system: system} = socket.assigns
      matcher = Systems.matcher_of([system])
      {from, to} = Overview.window(7)
      start_async(socket, :overview, fn -> Overview.read(tenant_id, matcher, from, to) end)
    else
      socket
    end
  end

  @impl true
  def handle_async(:overview, {:ok, {:ok, overview}}, socket),
    do: {:noreply, assign(socket, :overview, {:ok, overview})}

  def handle_async(:overview, result, socket) do
    Logger.error("Guest system: reading the last seven days failed: #{inspect(result)}")
    {:noreply, assign(socket, :overview, :failed)}
  end

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in ["about", "requests", "alerts"],
    do: {:noreply, assign(socket, :tab, tab)}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.guest
      flash={@flash}
      current_user={@current_user}
      person={@person}
      tenants={@guest_tenants}
      tenant_id={@tenant_id}
      clients={@guest_clients}
      active={:home}
    >
      <div class="alternera-page" id="guest-system">
        <div class="alternera-page-crumbs">
          <.link navigate="/guest">Home</.link> / Systems / <b>{@system.name}</b>
        </div>
        <div class="alternera-page-titlebar">
          <div class="alternera-person-head">
            <.alternera_avatar for={@system} size="lg" />
            <div>
              <h1 class="alternera-page-title" id="guest-system-title">{@system.name}</h1>
              <p :if={@system.description} class="alternera-page-lede">{@system.description}</p>
            </div>
          </div>
          <div class="alternera-page-actions">
            <.link
              navigate={"/guest/requests/new?system=#{@system.id}"}
              class="alternera-btn alternera-btn-primary"
              id="guest-system-ask"
            >
              Ask for something about {@system.name}
            </.link>
          </div>
        </div>
        <div class="alternera-page-meta">
          <.alternera_badge color="blue" id="guest-system-part">
            {Home.part_words(@part)}
          </.alternera_badge>
        </div>

        <.alternera_tabs
          id="guest-system-tabs"
          active={@tab}
          on_change="tab"
          size="page"
          nav_label="Sections of this system"
        >
          <:tab id="about" label="About" />
          <:tab :if={@full?} id="requests" label="Requests" count={length(@requests)} />
          <:tab id="alerts" label="Alerts" count={Enum.count(@alerts, &(&1.state == :open))} />
        </.alternera_tabs>

        <div class="alternera-page-grid mt-6">
          <div>
            <section :if={@tab == "about"} id="guest-system-about">
              <.callout :if={not @full?} kind={:info} id="guest-system-told" class="mb-4">
                You are told about {@system.name}.{decider_line(@people)} You see what it is and its open alerts; its traffic and requests are for those who decide about it or look after it.
              </.callout>
              <div class="alternera-prose">
                <.prose_section
                  id="guest-what-it-is"
                  heading="What it is"
                  field="what_it_is"
                  value={@system.what_it_is}
                  empty="Nothing written yet."
                />
                <.prose_section
                  id="guest-used-for"
                  heading="What it is used for through Alternera"
                  field="used_for"
                  value={@system.used_for}
                  empty="Nothing written yet."
                />
                <.prose_section
                  id="guest-good-to-know"
                  heading="Good to know"
                  field="good_to_know"
                  value={@system.good_to_know}
                  empty="Nothing written yet."
                />
              </div>
            </section>

            <section :if={@tab == "requests"} id="guest-system-requests">
              <p :if={@requests == []} class="alternera-page-note">
                No request names {@system.name} yet.
              </p>
              <div :if={@requests != []} class="alternera-card overflow-hidden">
                <table class="alternera-table">
                  <thead>
                    <tr>
                      <th>Request</th><th>Asked by</th><th>When</th><th>State</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={request <- @requests} id={"guest-system-request-#{request.id}"}>
                      <td>
                        <.link navigate={"/guest/requests/#{request.id}"} class="alternera-row-link">{request.title}</.link>
                      </td>
                      <td>{asked_by(request, @current_user)}</td>
                      <td>{HomeLive.day(request.submitted_at || request.inserted_at)}</td>
                      <td>
                        <.alternera_badge color={Flow.color(request.status)}>
                          {Flow.label(request.status)}
                        </.alternera_badge>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </section>

            <section :if={@tab == "alerts"} id="guest-system-alerts">
              <p class="alternera-page-sub mb-3">
                {if @full?, do: "Open ones first, then the last 30 days.", else: "The open ones."}
              </p>
              <p :if={@alerts == []} class="alternera-page-note">No alerts on {@system.name}.</p>
              <div :if={@alerts != []} class="alternera-card">
                <div
                  :for={alert <- @alerts}
                  class="alternera-alert-row"
                  id={"guest-alert-#{alert.id}"}
                >
                  <div>
                    <b>{alert.title}</b>
                    <span class="sub">
                      Since {HomeLive.day(alert.opened_at)}{if alert.summary,
                        do: " · #{alert.summary}"}
                    </span>
                  </div>
                  <.alternera_badge color={if alert.state == :open, do: "amber", else: "gray"}>
                    {if alert.state == :open, do: "Open", else: "Over"}
                  </.alternera_badge>
                </div>
              </div>
            </section>
          </div>

          <aside class="space-y-4" aria-label={"About #{@system.name}"}>
            <div :if={@full?} class="alternera-card p-4" id="guest-system-numbers">
              <h4 class="text-sm font-semibold mb-3">Last 7 days</h4>
              <% s = summary(@overview, @system) %>
              <div class="alternera-home-nums">
                <div><b>{if s, do: HomeLive.count(s.calls), else: "-"}</b><span>calls</span></div>
                <div>
                  <b>{if s, do: HomeLive.percent(Calls.failure_rate(s)), else: "-"}</b><span>failed</span>
                </div>
                <div>
                  <b>{if s, do: HomeLive.duration_ms(s.typical_ms), else: "-"}</b><span>typical answer</span>
                </div>
              </div>
            </div>
            <div class="alternera-card p-4" id="guest-system-people">
              <h4 class="text-sm font-semibold mb-3">People</h4>
              <p :if={@people == []} class="alternera-page-note">Nobody has a part in it yet.</p>
              <.alternera_detail_list :if={@people != []} layout="rows" size="xs">
                <:item :for={{part, who} <- @people} label={part_label(part)}>
                  {if who.id == @person.id, do: "You", else: who.name}
                </:item>
              </.alternera_detail_list>
            </div>
          </aside>
        </div>
      </div>
    </Layouts.guest>
    """
  end

  defp summary({:ok, overview}, system), do: Calls.for_system(overview.calls, system.id)
  defp summary(_overview, _system), do: nil

  defp part_label(:decides), do: "Decides"
  defp part_label(:looks_after), do: "Looks after it"
  defp part_label(:is_told), do: "Is told"

  defp decider_line(people) do
    case for {:decides, who} <- people, do: who.name do
      [] -> ""
      [name | _] -> " #{name} decides about it."
    end
  end

  @doc false
  def asked_by(%{requester_id: id}, %{id: id}), do: "You"
  def asked_by(%{requester: %{name: name}}, _user) when is_binary(name) and name != "", do: name
  def asked_by(%{requester: %{email: _} = user}, _user), do: MemberName.shown(user)
  def asked_by(_request, _user), do: "-"
end
