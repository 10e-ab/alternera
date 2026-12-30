defmodule AlterneraWeb.SolvedBeforeLive.Entry do
  @moduledoc """
  One entry of Solved before (plan 072 phase 7, mockup `kb-page.html`
  screens 2, 3 and 5) at `/alerts/kb/:id` (`KB-<n>` or an id), and a new
  one at `/alerts/kb/new`.

  The entry is the page kit's record: its title, its sentence and its five
  sections edited in place. A draft the assistant wrote says so above it
  and waits for Publish or Discard; an addition the assistant proposed
  shows under its section with Take it and Leave it out. The tabs are the
  entry, the alerts it was used on and how it changed; the rail says where
  it shows, how it has done and who decides about its system.

  A new entry is created by the first thing written into it, so leaving
  the page without writing leaves nothing behind.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{Book, Entry, SolvedBefore}
  alias Alternera.Landscape.{People, Systems}
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(entry used changed)
  @text_fields %{"title" => :title, "summary" => :summary}
               |> Map.merge(Map.new(Entry.sections(), &{to_string(&1), &1}))

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:entry, nil)
     |> assign(:systems, [])
     |> assign(:alerts, [])
     |> assign(:roles, [])
     |> assign(:tab, "entry")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "entry"
    socket = socket |> assign(:tab, tab) |> load_systems()

    socket =
      case {socket.assigns.live_action, params["id"]} do
        {:new, _} ->
          socket |> assign(:entry, nil) |> assign(:page_title, "New entry") |> load_over_alerts()

        {:show, id} ->
          load(socket, id)
      end

    {:noreply, socket}
  end

  defp load_systems(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load_systems(socket) do
    case Systems.list(socket.assigns.tenant_id, socket.assigns.current_user) do
      {:ok, systems} ->
        assign(socket, :systems, systems)

      {:error, error} ->
        Logger.error("Solved before: reading the systems failed: #{inspect(error)}")
        assign(socket, :systems, [])
    end
  end

  defp load_over_alerts(socket) do
    case Book.list(socket.assigns.tenant_id, socket.assigns.current_user, state: :over, days: 90) do
      {:ok, alerts} ->
        assign(socket, :alerts, Enum.take(alerts, 5))

      {:error, error} ->
        Logger.error("Solved before: reading the alerts that are over failed: #{inspect(error)}")
        assign(socket, :alerts, [])
    end
  end

  defp load(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case SolvedBefore.get(tenant_id, user, id) do
      {:ok, entry} ->
        socket
        |> assign(:entry, entry)
        |> assign(:page_title, "#{SolvedBefore.label(entry)} · #{entry.title}")
        |> assign(:alerts, used_alerts(tenant_id, user, entry))
        |> assign(:roles, roles(entry, user))

      {:error, :not_found} ->
        socket
        |> put_flash(:error, "No such entry.")
        |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/alerts/kb"))

      {:error, error} ->
        Logger.error("Solved before: entry #{id} could not be read: #{inspect(error)}")

        socket
        |> put_flash(:error, "The entry could not be read.")
        |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/alerts/kb"))
    end
  end

  defp used_alerts(_tenant_id, _user, %{uses: []}), do: []

  defp used_alerts(tenant_id, user, entry) do
    ids = Enum.map(entry.uses, & &1["alert_id"])

    case Book.list(tenant_id, user) do
      {:ok, alerts} ->
        Enum.filter(alerts, &(&1.id in ids))

      {:error, error} ->
        Logger.error(
          "Solved before: reading the alerts #{SolvedBefore.label(entry)} was used on failed: #{inspect(error)}"
        )

        []
    end
  end

  defp roles(%{system: %{} = system}, user) do
    case People.roles_of(system, user) do
      {:ok, roles} ->
        roles

      {:error, error} ->
        Logger.error(
          "Solved before: reading the people of #{system.key} failed: #{inspect(error)}"
        )

        []
    end
  end

  defp roles(_entry, _user), do: []

  # --- Events ---------------------------------------------------------

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply,
     push_patch(socket,
       to: entry_path(socket, if(tab == "entry", do: %{}, else: %{"tab" => tab}))
     )}
  end

  def handle_event("inline_save", %{"field" => field, "value" => value}, socket) do
    case Map.fetch(@text_fields, field) do
      {:ok, :title} when value == "" ->
        {:noreply,
         socket
         |> refused("title", socket.assigns.entry && socket.assigns.entry.title)
         |> put_flash(:error, "An entry needs a title.")}

      {:ok, key} ->
        save(socket, %{key => if(String.trim(value) == "", do: nil, else: value)})

      :error ->
        Logger.error("Solved before: inline_save of an unknown field #{inspect(field)}")
        {:noreply, socket}
    end
  end

  def handle_event("pick", %{"field" => "system", "value" => value}, socket),
    do: save(socket, %{system_id: if(value == "", do: nil, else: value)})

  def handle_event("publish", _params, %{assigns: %{entry: %Entry{} = entry}} = socket) do
    taken = length(entry.additions)

    note =
      if entry.state == :published and entry.history != [],
        do: "#{who(socket)} checked the assistant's additions and published.",
        else: nil

    case SolvedBefore.publish(entry, socket.assigns.current_user, note) do
      {:ok, _entry} ->
        message =
          if taken > 0,
            do: "Published. The additions you did not take were left out.",
            else: "Published."

        {:noreply, socket |> load(entry.id) |> put_flash(:info, message)}

      {:error, error} ->
        Logger.error("Solved before: publish of entry #{entry.id} failed: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "The entry could not be published.")}
    end
  end

  def handle_event("discard", _params, %{assigns: %{entry: %Entry{} = entry}} = socket) do
    case SolvedBefore.discard(entry, socket.assigns.current_user) do
      {:ok, :deleted} ->
        {:noreply,
         socket
         |> put_flash(:info, "The draft was discarded.")
         |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/alerts/kb"))}

      {:ok, _entry} ->
        {:noreply,
         socket
         |> load(entry.id)
         |> put_flash(:info, "The additions were discarded; the entry is as it was.")}

      {:error, error} ->
        Logger.error("Solved before: discard of entry #{entry.id} failed: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "The draft could not be discarded.")}
    end
  end

  def handle_event("take", %{"id" => id}, %{assigns: %{entry: %Entry{} = entry}} = socket) do
    case SolvedBefore.take_addition(entry, socket.assigns.current_user, id) do
      {:ok, _entry} ->
        {:noreply, socket |> load(entry.id) |> saved()}

      {:error, error} ->
        Logger.error("Solved before: take of entry #{entry.id} failed: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "The addition could not be taken.")}
    end
  end

  def handle_event("leave", %{"id" => id}, %{assigns: %{entry: %Entry{} = entry}} = socket) do
    case SolvedBefore.leave_addition(entry, socket.assigns.current_user, id) do
      {:ok, _entry} ->
        {:noreply, load(socket, entry.id)}

      {:error, error} ->
        Logger.error("Solved before: leave of entry #{entry.id} failed: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "The addition could not be left out.")}
    end
  end

  def handle_event("unshow", %{"key" => key}, %{assigns: %{entry: %Entry{} = entry}} = socket),
    do: save(socket, %{shows_on: List.delete(entry.shows_on, key)})

  def handle_event("show_on", %{"key" => key}, %{assigns: %{entry: %Entry{} = entry}} = socket) do
    key = String.trim(key)

    if key == "" or key in entry.shows_on,
      do: {:noreply, socket},
      else: save(socket, %{shows_on: entry.shows_on ++ [key]})
  end

  defp save(%{assigns: %{entry: nil}} = socket, attrs) do
    attrs = Map.put_new(attrs, :title, "Untitled entry")

    case SolvedBefore.write(socket.assigns.tenant_id, socket.assigns.current_user, attrs) do
      {:ok, entry} ->
        {:noreply,
         socket
         |> put_flash(:info, "Saved as a draft. Publish it when it is ready.")
         |> push_navigate(
           to:
             SystemsComponents.href(
               socket.assigns.tenant_query,
               "/alerts/kb/#{SolvedBefore.label(entry)}"
             )
         )}

      {:error, error} ->
        Logger.error("Solved before: failed to create an entry: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "The entry could not be saved.")}
    end
  end

  defp save(%{assigns: %{entry: entry}} = socket, attrs) do
    case SolvedBefore.edit(entry, socket.assigns.current_user, attrs) do
      {:ok, _entry} ->
        {:noreply, socket |> load(entry.id) |> saved()}

      {:error, error} ->
        Logger.error("Solved before: failed to save entry #{entry.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "The entry could not be saved.")}
    end
  end

  defp who(socket), do: MemberName.shown(socket.assigns.current_user)

  defp entry_path(socket, query) do
    SystemsComponents.href(
      Map.merge(socket.assigns.tenant_query, query),
      "/alerts/kb/#{SolvedBefore.label(socket.assigns.entry)}"
    )
  end

  # --- Template helpers ----------------------------------------------

  defp href(tenant_query, path), do: SystemsComponents.href(tenant_query, path)

  defp additions_for(entry, section),
    do: Enum.filter(entry.additions, &(&1["section"] == to_string(section)))

  defp system_options(systems), do: [{"", "No system"} | Enum.map(systems, &{&1.id, &1.name})]

  defp parts(roles, part), do: roles |> Enum.filter(&(&1.part == part)) |> Enum.map(& &1.person)

  defp use_alert(alerts, use), do: Enum.find(alerts, &(&1.id == use["alert_id"]))

  defp say_day(nil), do: "-"

  defp say_day(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> Calendar.strftime(at, "%a %-d %b")
      _ -> iso
    end
  end

  defp helped_words(true), do: "Helped"
  defp helped_words(false), do: "Not this"
  defp helped_words(_), do: "Not said"

  defp until_over(entry, alerts) do
    lasted =
      for use <- entry.uses,
          use["helped"] == true,
          alert = use_alert(alerts, use),
          alert && alert.ended_at,
          do: Book.lasted(alert)

    case Enum.sort(lasted) do
      [] -> nil
      sorted -> Book.say_duration(Enum.at(sorted, div(length(sorted), 2)))
    end
  end

  defp drafted_note(%{from_alert: %{} = alert} = entry) do
    from = "from the alert \"#{alert.title}\""

    if entry.state == :draft,
      do: "The assistant drafted this entry #{from}.",
      else: "The assistant drafted #{additions(entry)} #{from}."
  end

  defp drafted_note(entry) do
    if entry.state == :draft,
      do: "This entry is a draft.",
      else: "The assistant drafted #{additions(entry)}."
  end

  defp additions(entry) do
    case length(entry.additions) do
      1 -> "one addition"
      2 -> "two additions"
      n -> "#{n} additions"
    end
  end

  defp new_prompt(:alert, alert),
    do:
      "Draft a Solved before entry from the alert #{Book.label(alert)} (\"#{alert.title}\"), which is over: read it with get_alert, then write the entry with draft_solved_before. Say what it would add if an entry for it exists."

  defp new_prompt(:paste),
    do:
      "I will paste a mail, a chat or notes from a call about something that went wrong. Sort it into a Solved before entry (how to recognise it, why it happens, what to do, what not to do, how you know it is over) and write it with draft_solved_before. Ask me which system it is about if the text does not say."

  defp new_prompt(:page),
    do:
      "Turn a runbook in a system's documents into a Solved before entry: ask me which system and document, read it with read_document, then write the entry with draft_solved_before, saying in its history which document it came from."
end
