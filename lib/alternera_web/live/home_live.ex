defmodule AlterneraWeb.HomeLive do
  @moduledoc """
  Home for one person (plan 072 phase 9, `stakeholder-page.html` screen
  1), at `/home`: what waits for them, their systems, and what happened on
  those systems lately. It is built from the person in People whose login
  is the signed-in user, or, for a tenant admin, from `?person=<id>`, to
  see what a person would see.

  - **Waiting for you**: requests that name a system they decide about and
    have no yes from them yet, while submitted or in review.
  - **Your systems**: every system they have a part in, with the part, the
    last seven days' calls, failed share and typical answer, and its open
    alerts.
  - **Lately**: the newest messages on those systems and the requests
    that name them, over the last 14 days.

  Reading needs a membership in the tenant like every other page; a login
  that sees only its own systems is not built (the report says why).
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{About, Book}
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.{Owners, Submissions}
  alias Alternera.Landscape.{Calls, Overview, People, Systems}
  alias Alternera.TenantFeatures
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @waiting_statuses [:submitted, :approved, :in_progress, :built]
  @lately_days 14
  @lately_max 8

  @parts %{
    decides: "You decide about it",
    looks_after: "You look after it",
    is_told: "You are told about it",
    outside: "You are its outside contact"
  }

  @their_parts %{
    decides: "decides about it",
    looks_after: "looks after it",
    is_told: "is told about it",
    outside: "is its outside contact"
  }

  @impl true
  def mount(params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = socket.assigns[:current_tenant_id] || user.current_tenant_id

    can_admin = SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])

    socket =
      socket
      |> assign(:page_title, "Home")
      |> assign(:current_scope, user)
      |> assign(:tenant_id, tenant_id)
      |> assign(
        :tenant_query,
        if(socket.assigns[:tenant_from_url] && tenant_id,
          do: %{"tenant_id" => tenant_id},
          else: %{}
        )
      )
      |> assign(:can_admin, can_admin)
      |> assign(:overview, :loading)
      # A section of a feature the tenant turned off is left out.
      |> assign(
        :uses,
        Map.new([:requests, :systems, :alerts], &{&1, not TenantFeatures.off?(tenant_id, &1)})
      )
      |> load(params["person"])

    {:ok, socket}
  end

  defp load(%{assigns: %{tenant_id: nil}} = socket, _person_id),
    do:
      assign(socket,
        person: nil,
        preview: false,
        waiting: [],
        systems: [],
        lately: [],
        error: "Pick a tenant first."
      )

  defp load(socket, person_id) do
    %{tenant_id: tenant_id, current_user: user, can_admin: can_admin} = socket.assigns

    with {:ok, people} <- People.list(tenant_id, user),
         {:ok, systems} <- Systems.list(tenant_id, user) do
      {person, preview} =
        case person_id && can_admin && Enum.find(people, &(&1.id == person_id)) do
          %{} = person -> {person, person.user_id != user.id}
          _ -> {Enum.find(people, &(&1.user_id == user.id)), false}
        end

      mine = if socket.assigns.uses.systems, do: mine(person, systems), else: []

      socket
      |> assign(person: person, preview: preview, error: nil, systems: mine)
      |> assign(:waiting, waiting(tenant_id, user, person))
      |> assign(
        :lately,
        lately(tenant_id, user, mine, &(socket.assigns.uses.requests or is_nil(&1.intake_id)))
      )
      |> assign(:alerts, open_alerts(tenant_id, user, mine))
      |> read_overview(systems)
    else
      {:error, error} ->
        Logger.error(
          "Home: reading the people and systems of #{tenant_id} failed: #{inspect(error)}"
        )

        assign(socket,
          person: nil,
          preview: false,
          waiting: [],
          systems: [],
          lately: [],
          alerts: %{},
          error: "Home could not be read."
        )
    end
  end

  # [{system, part}] for each system the person has a part in, decides first.
  defp mine(nil, _systems), do: []

  defp mine(person, systems) do
    by_id = Map.new(systems, &{&1.id, &1})
    order = [:decides, :looks_after, :is_told, :outside]

    person.roles
    |> Enum.flat_map(fn role ->
      case Map.get(by_id, role.external_system_id) do
        nil -> []
        system -> [{system, role.part}]
      end
    end)
    |> Enum.sort_by(fn {system, part} ->
      {Enum.find_index(order, &(&1 == part)) || 9, system.name}
    end)
  end

  defp waiting(_tenant_id, _user, nil), do: []

  defp waiting(tenant_id, user, person) do
    if TenantFeatures.off?(tenant_id, :requests),
      do: [],
      else: waiting_requests(tenant_id, user, person)
  end

  defp waiting_requests(tenant_id, user, person) do
    case Submissions.list(tenant_id, user, %{}) do
      {:ok, requests} ->
        requests
        |> Enum.filter(&(&1.status in @waiting_statuses))
        |> Enum.flat_map(fn request ->
          case Owners.asks(request) do
            {:ok, asks} ->
              case Enum.filter(asks, &(&1.decider_id == person.id and is_nil(&1.yes))) do
                [] -> []
                mine -> [%{request: request, systems: Enum.map(mine, & &1.system)}]
              end

            {:error, error} ->
              Logger.error(
                "Home: reading who is asked on #{request.id} failed: #{inspect(error)}"
              )

              []
          end
        end)

      {:error, error} ->
        Logger.error("Home: listing the requests of #{tenant_id} failed: #{inspect(error)}")
        []
    end
  end

  # `show?` leaves out what was said on requests while Requests is off.
  defp lately(tenant_id, user, mine, show?) do
    since = DateTime.add(DateTime.utc_now(), -@lately_days * 86_400, :second)

    mine
    |> Enum.flat_map(fn {system, _part} ->
      case Threads.messages(tenant_id, user, {:system, system.id}) do
        {:ok, messages} ->
          for message <- messages,
              DateTime.compare(message.said_at, since) == :gt,
              show?.(message),
              do: {system, message}

        {:error, error} ->
          Logger.error("Home: reading the conversation of #{system.id} failed: #{inspect(error)}")
          []
      end
    end)
    |> Enum.uniq_by(fn {_system, message} -> message.id end)
    |> Enum.sort_by(fn {_system, message} -> message.said_at end, {:desc, DateTime})
    |> Enum.take(@lately_max)
  end

  # nil while the tenant does not use Alerts: nobody watches the systems, so
  # nothing is said of how they are.
  defp open_alerts(tenant_id, user, mine) do
    if TenantFeatures.off?(tenant_id, :alerts), do: nil, else: alerts_on(tenant_id, user, mine)
  end

  defp alerts_on(tenant_id, user, mine) do
    ids = MapSet.new(mine, fn {system, _} -> system.id end)

    case Book.list(tenant_id, user, state: :open) do
      {:ok, alerts} ->
        # An alert about several of the person's systems shows under each.
        for(
          alert <- alerts,
          id <- About.system_ids(alert.about),
          MapSet.member?(ids, id),
          do: {id, alert}
        )
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      {:error, _error} ->
        %{}
    end
  end

  defp read_overview(socket, systems) do
    if connected?(socket) and socket.assigns.systems != [] do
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

  def handle_async(:overview, {:ok, {:error, error}}, socket) do
    Logger.error("Home: reading the last seven days failed: #{inspect(error)}")
    {:noreply, assign(socket, :overview, {:error, error})}
  end

  def handle_async(:overview, {:exit, reason}, socket) do
    Logger.error("Home: reading the last seven days exited: #{inspect(reason)}")
    {:noreply, assign(socket, :overview, {:error, reason})}
  end

  # ── helpers for the template ─────────────────────────────────────────

  @doc false
  def greeting(now \\ DateTime.utc_now()) do
    cond do
      now.hour < 12 -> "Good morning"
      now.hour < 18 -> "Good afternoon"
      true -> "Good evening"
    end
  end

  @doc false
  # `waiting` or `alerts` nil: not used by the tenant, and not mentioned.
  def lede(waiting, alerts, preview, person) do
    who = if preview, do: "#{person.name}", else: "you"

    [
      waiting && waiting_sentence(length(waiting), who),
      alerts && alerts |> Map.values() |> List.flatten() |> length() |> alerts_sentence(preview)
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp waiting_sentence(0, who), do: "Nothing is waiting for #{who}."
  defp waiting_sentence(1, who), do: "One thing is waiting for #{who}."
  defp waiting_sentence(n, who), do: "#{n} things are waiting for #{who}."

  defp alerts_sentence(0, preview),
    do: "#{if preview, do: "Their", else: "Your"} systems are working normally."

  defp alerts_sentence(1, preview),
    do: "One alert is open on #{if preview, do: "their", else: "your"} systems."

  defp alerts_sentence(n, preview),
    do: "#{n} alerts are open on #{if preview, do: "their", else: "your"} systems."

  @doc false
  def part_label(part, false, _person), do: Map.fetch!(@parts, part)

  def part_label(part, true, person),
    do: first_name(person) <> " " <> Map.fetch!(@their_parts, part)

  @doc false
  def first_name(%{name: name}), do: name |> String.split() |> hd()

  @doc false
  def summary({:ok, overview}, system), do: Calls.for_system(overview.calls, system.id)
  def summary(_overview, _system), do: nil

  @doc false
  def initials(name) do
    case String.split(name) do
      [one] -> one |> String.slice(0, 2) |> String.upcase()
      words -> words |> Enum.take(2) |> Enum.map_join(&String.first/1) |> String.upcase()
    end
  end

  @doc false
  def day(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b")

  @doc false
  def since(%DateTime{} = at) do
    days = Date.diff(Date.utc_today(), DateTime.to_date(at))

    cond do
      days <= 0 -> "today"
      days == 1 -> "yesterday"
      true -> "#{days} days ago"
    end
  end

  def since(_), do: "a while"

  @doc false
  def excerpt(nil), do: ""
  def excerpt(text), do: text |> String.replace(~r/\s+/, " ") |> String.slice(0, 220)

  defdelegate count(n), to: AlterneraWeb.SystemsLive.Components
  defdelegate percent(n), to: AlterneraWeb.SystemsLive.Components
  defdelegate duration_ms(n), to: AlterneraWeb.SystemsLive.Components

  @doc """
  How a system with no open alert is doing, as its card on Home says it:
  never "working normally" when at least 5% of at least 20 calls failed
  (the rule of the Systems page, `AlterneraWeb.SystemsLive.health/2`).
  """
  def without_alerts(summary, watched? \\ true) do
    words =
      case AlterneraWeb.SystemsLive.health(summary) do
        {"warn", _words} -> "Many calls fail"
        {_state, words} -> words
      end

    if watched?, do: words <> " · no open alerts", else: words
  end
end
