defmodule AlterneraWeb.GuestLive.Home do
  @moduledoc """
  A guest's Home (plan 072 phase 9, `stakeholder-login-page.html` screen
  4 and `stakeholder-page.html` screen 1), at `/guest`: the greeting, a
  "This is your view" card until the guest closes it, what waits for their
  yes, their systems with the last seven days and open alerts, and what was
  said lately on what they see. It copies the member Home (`HomeLive`).

  Everything is read through `GuestLive.Scope`: a guest has no membership
  to read with (`AlterneraWeb.GuestAuth`).
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.{ClientApiKey, ClientKeys, GuestLogins}
  alias Alternera.Landscape.{Calls, Overview, Systems}
  alias Alternera.TenantFeatures
  alias AlterneraWeb.GuestLive.Scope
  alias AlterneraWeb.HomeLive
  alias AlterneraWeb.TenantShow.ClientUsage

  on_mount {AlterneraWeb.GuestAuth, :guest_required}

  @impl true
  def mount(_params, _session, socket) do
    %{person: person, tenant_id: tenant_id, current_user: user} = socket.assigns
    systems = Scope.systems(person)
    requests = Scope.requests(tenant_id, person, user.id)

    {:ok,
     socket
     |> assign(:page_title, "Home")
     |> assign(:systems, systems)
     |> assign(:waiting, Scope.waiting(requests, person))
     # nil while the tenant does not use Alerts (`Alternera.TenantFeatures`).
     |> assign(
       :alerts,
       if(not TenantFeatures.off?(tenant_id, :alerts), do: Scope.open_alerts(tenant_id, person))
     )
     |> assign(:lately, Scope.lately(tenant_id, person, requests))
     |> assign(:clients, client_cards(tenant_id, socket.assigns.guest_clients, user))
     |> assign(:overview, :loading)
     |> read_overview()}
  end

  defp read_overview(socket) do
    systems = Enum.map(socket.assigns.systems, &elem(&1, 0))

    if connected?(socket) and systems != [] do
      tenant_id = socket.assigns.tenant_id
      matcher = Systems.matcher_of(systems)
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
    Logger.error("Guest home: reading the last seven days failed: #{inspect(result)}")
    {:noreply, assign(socket, :overview, :failed)}
  end

  @impl true
  def handle_event("tour_done", _params, socket) do
    case GuestLogins.tour_done(socket.assigns.guest_login) do
      {:ok, login} ->
        {:noreply, assign(socket, :guest_login, login)}

      {:error, message} ->
        Logger.error("Guest home: closing the card failed: #{message}")
        {:noreply, socket}
    end
  end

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
      <div class="alternera-page" id="guest-home">
        <div class="alternera-page-titlebar">
          <div>
            <h1 class="alternera-page-title" id="guest-home-title">
              {HomeLive.greeting()}, {HomeLive.first_name(@person)}
            </h1>
            <p class="alternera-page-lede" id="guest-home-lede">
              {lede(@waiting, @alerts, @systems, @person, @clients)}
            </p>
          </div>
          <div class="alternera-page-actions">
            <.link
              navigate="/guest/requests/new"
              class="alternera-btn alternera-btn-primary"
              id="guest-ask"
            >
              Ask for something
            </.link>
          </div>
        </div>

        <div
          :if={is_nil(@guest_login.tour_done_at)}
          class="alternera-card alternera-tour"
          id="guest-tour"
        >
          <h3>This is your view</h3>
          <div class="alternera-tour-three">
            <div>
              <b>Waiting for you</b><span>What needs your yes or your answer comes first. Most things take one click.</span>
            </div>
            <div :if={@systems != [] or @clients == []}>
              <b>Your systems</b><span>{systems_line(@systems)} You see these because of your part in them.</span>
            </div>
            <div :if={@systems == [] and @clients != []}>
              <b>Your clients</b><span>You handle the keys of {and_list(
                Enum.map(@clients, & &1.client.display_name)
              )}: make, replace and remove them yourself.</span>
            </div>
            <div>
              <b>Ask for something</b><span>Need an integration or a change? Write it in your own words and it reaches the team.</span>
            </div>
          </div>
          <div class="flex items-center gap-3">
            <span class="alternera-page-note grow">You only see what concerns you. If something is missing, ask whoever invited you.</span>
            <button
              type="button"
              id="guest-tour-done"
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
              phx-click="tour_done"
            >
              Got it
            </button>
          </div>
        </div>

        <h2 class="alternera-page-h2" style="margin-top:22px">Waiting for you</h2>
        <p :if={@waiting == []} class="alternera-page-note mb-2" id="guest-waiting-none">
          Nothing is waiting. A request that names a system you decide about shows here until it has your yes.
        </p>
        <div
          :for={%{request: request, systems: names} <- @waiting}
          class="alternera-card alternera-home-need"
          id={"guest-need-#{request.id}"}
        >
          <div>
            <div class="alternera-home-kind">A request needs your yes</div>
            <h3>{request.title}</h3>
            <div class="alternera-home-who">
              About {Enum.join(names, " and ")} · waiting since {HomeLive.since(request.submitted_at)}
            </div>
          </div>
          <div class="alternera-home-act">
            <.link
              navigate={"/guest/requests/#{request.id}"}
              class="alternera-btn alternera-btn-primary alternera-btn-sm"
            >
              Read and answer
            </.link>
          </div>
        </div>

        <h2 :if={@systems != [] or @clients == []} class="alternera-page-h2">Your systems</h2>
        <p :if={@systems == [] and @clients == []} class="alternera-page-note" id="guest-systems-none">
          You have no part in any system yet.
        </p>
        <div :if={@systems != []} class="alternera-home-two" id="guest-systems">
          <.link
            :for={{system, part} <- @systems}
            navigate={"/guest/systems/#{system.key}"}
            class="alternera-card alternera-home-sys"
            id={"guest-system-#{system.id}"}
          >
            <div class="flex items-center gap-3">
              <.alternera_avatar for={system} size="sm" />
              <div>
                <b>{system.name}</b>
                <div class="alternera-home-who">{part_words(part)}</div>
              </div>
            </div>
            <% s = summary(@overview, system) %>
            <div class="alternera-home-nums">
              <div>
                <b>{if s, do: HomeLive.count(s.calls), else: "-"}</b><span>calls in 7 days</span>
              </div>
              <div>
                <b>{if s, do: HomeLive.percent(Calls.failure_rate(s)), else: "-"}</b><span>failed</span>
              </div>
              <div>
                <b>{if s, do: HomeLive.duration_ms(s.typical_ms), else: "-"}</b><span>typical answer</span>
              </div>
            </div>
            <% open = Map.get(@alerts || %{}, system.id, []) %>
            <div class="alternera-home-who">
              <%= case open do %>
                <% [] -> %>
                  {HomeLive.without_alerts(s, @alerts != nil)}
                <% [alert | _] -> %>
                  {length(open)} open {if length(open) == 1, do: "alert", else: "alerts"}: {alert.title}
              <% end %>
            </div>
          </.link>
        </div>

        <h2 :if={@clients != []} class="alternera-page-h2">Your clients</h2>
        <div :if={@clients != []} class="alternera-home-two" id="guest-clients">
          <.link
            :for={card <- @clients}
            navigate={"/guest/clients/#{card.client.id}"}
            class="alternera-card alternera-home-sys"
            id={"guest-client-#{card.client.id}"}
          >
            <div class="flex items-center gap-3">
              <.alternera_avatar
                text={HomeLive.initials(card.client.display_name)}
                shape={:square}
                size="sm"
              />
              <div>
                <b>{card.client.display_name}</b>
                <div class="alternera-home-who">You handle its keys</div>
              </div>
            </div>
            <div class="alternera-home-nums">
              <div>
                <b>{card.keys}</b><span>{if card.keys == 1, do: "key", else: "keys"} working</span>
              </div>
              <div :if={card.client.usage_plan}>
                <b>{card.used || "-"}</b><span>of its plan used {card.period}</span>
              </div>
              <div :if={is_nil(card.client.usage_plan)}><b>-</b><span>no plan</span></div>
            </div>
            <div :for={key <- card.ending} class="alternera-home-who">
              The key "{key.name}" stops working on {HomeLive.day(key.expires_at)}
            </div>
          </.link>
        </div>

        <h2 class="alternera-page-h2">Lately</h2>
        <p :if={@lately == []} class="alternera-page-note" id="guest-lately-none">
          Nothing was said in the last two weeks about what you see.
        </p>
        <div :if={@lately != []} class="alternera-card" id="guest-lately">
          <ul class="alternera-home-log">
            <li :for={{where, message} <- @lately} id={"guest-said-#{message.id}"}>
              <time>{HomeLive.day(message.said_at)}</time>
              <div>
                {message.author_name || "Someone"}{if message.subject,
                  do: ": #{message.subject}",
                  else: ""}
                <small>{HomeLive.excerpt(message.body)}</small>
                <small>{where}</small>
              </div>
            </li>
          </ul>
        </div>

        <p class="alternera-page-note mt-8" id="guest-scope">{scope_line(@systems)}</p>
      </div>
    </Layouts.guest>
    """
  end

  # A card per client: its working keys, the share of its plan used, and
  # the keys that stop soon. The keys are read with the guest as the actor.
  defp client_cards(tenant_id, clients, user) do
    for client <- clients do
      keys =
        case ClientKeys.list(tenant_id, client.id, user) do
          {:ok, keys} -> Enum.filter(keys, &ClientKeys.works?/1)
          {:error, _error} -> []
        end

      %{
        client: client,
        keys: length(keys),
        ending: Enum.filter(keys, & &1.expires_at),
        used: used_share(tenant_id, client),
        period:
          if(client.usage_plan && client.usage_plan.quota_period == :month,
            do: "this month",
            else: "today"
          )
      }
    end
  end

  defp used_share(tenant_id, %{usage_plan: %{} = plan} = client) do
    case ClientUsage.load(tenant_id, ClientUsage.user_key(client.id), plan) do
      {:ok, %{buckets: [_ | _] = buckets}} ->
        used = Enum.sum_by(buckets, & &1.used)
        total = Enum.sum_by(buckets, &(&1.used + &1.left))
        if total > 0, do: "#{round(used * 100 / total)}%"

      _none ->
        nil
    end
  end

  defp used_share(_tenant_id, _client), do: nil

  # The member Home's lede, with a line about keys that stop soon, and
  # none about systems for a guest who only handles keys.
  defp lede(waiting, alerts, systems, person, clients) do
    base =
      if systems == [] and clients != [],
        do: HomeLive.lede(waiting, nil, false, person),
        else: HomeLive.lede(waiting, alerts, false, person)

    case Enum.flat_map(clients, & &1.ending) do
      [] ->
        base

      [key] ->
        base <> ~s( The key "#{key.name}" stops working on #{HomeLive.day(key.expires_at)}.)

      keys ->
        base <> " #{length(keys)} keys stop working within #{ClientApiKey.phase_out_days()} days."
    end
  end

  defp summary({:ok, overview}, system), do: Calls.for_system(overview.calls, system.id)
  defp summary(_overview, _system), do: nil

  @doc false
  def part_words(:decides), do: "You decide about it"
  def part_words(:looks_after), do: "You look after it"
  def part_words(:is_told), do: "You are told about it"

  @order [:decides, :looks_after, :is_told]

  @doc false
  def systems_line([]), do: "None yet."

  def systems_line(systems) do
    systems
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0).name)
    |> Enum.sort_by(fn {part, _} -> Enum.find_index(@order, &(&1 == part)) end)
    |> Enum.map_join(", and ", fn {part, names} ->
      "#{and_list(names)}, which you #{part |> part_words() |> String.replace_prefix("You ", "") |> String.replace_suffix(" it", "")}"
    end)
    |> then(&(String.capitalize(String.first(&1)) <> String.slice(&1, 1..-1//1) <> "."))
  end

  @doc false
  def scope_line([]),
    do: "You see the requests you asked for. For anything else, ask whoever invited you."

  def scope_line(systems) do
    names = and_list(Enum.map(systems, &elem(&1, 0).name))

    "You see #{names}, the requests that name the systems you decide about or look after, and what you asked for yourself. For anything else, ask whoever invited you."
  end

  defp and_list([one]), do: one
  defp and_list(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)
end
