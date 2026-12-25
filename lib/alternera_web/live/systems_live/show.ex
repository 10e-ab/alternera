defmodule AlterneraWeb.SystemsLive.Show do
  @moduledoc """
  One system's page, `/systems/:id` (`:id` is the id or the key), drawn as
  the context module's record page (`system-page.html`): the name and one
  sentence edited in place, a property strip, tabs and a right rail.

    * **About**: three prose sections written in place ("What it is",
      "What we use it for through Alternera", "Good to know") and the
      generated picture of what reaches the system
      (`AlterneraWeb.Components.Picture.near/1`), from the recorded calls.
    * **Connections**: everything whose host matches the system's hosts
      (`Landscape.Links`), never linked by hand: the flows that call it,
      with their calls and failures over seven days, how Alternera signs in
      to it, and the other things on its hosts.
    * **Traffic**: calls per hour or day over 24 hours, 7 or 30 days, and
      the connections and bytes per host (`Landscape.Traffic`).
    * **Rail**: the last seven days (calls, failed, typical answer), the
      hosts it is reached at with the hosts that are probably its own
      (`Landscape.Guess`), the rule "Nothing is built without a yes", and
      the stage, importance, who runs it and who last checked it.

  A tenant admin or a developer edits in place (`can_build?/3`); everyone
  else reads. Each write checks that again. A new person is the tenant
  admin's to add (`can_admin?/3`): a developer gives a part to someone who
  is in People already. The figures are read once connected, off the process; a
  failed read says so and shows no figures.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.SystemsLive.Components
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

  alias Alternera.Alerts.Book
  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.Calls
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Guess
  alias Alternera.Landscape.KeyExchangeInventory
  alias Alternera.Landscape.Links
  alias Alternera.Landscape.Overview
  alias Alternera.Landscape.People
  alias Alternera.Landscape.SystemRole
  alias Alternera.Landscape.Systems
  alias Alternera.Landscape.Traffic
  alias Alternera.Plugins.RaiseAlert.NameUses
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Testing.Environment
  alias Alternera.Work.Tasks
  alias AlterneraWeb.AssistantPictureFill
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.Components.PictureSetting
  alias Phoenix.LiveView.JS

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(about connected people connections traffic requests tasks alerts conversation documents)
  # A sign-in certificate shows "Expires in N days" from this many days
  # before it expires (the mockup warns at 81 days).
  @expiry_warning_days 90
  @periods %{"24h" => {1, :hour}, "7d" => {7, :day}, "30d" => {30, :day}}
  @write_events ~w(inline_save pick toggle_yes add_host delete_system open_hosts add_endpoint
                   delete_endpoint open_people add_person open_callers add_caller remove_caller
                   open_rename rename)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "System")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:can_admin, can_admin?(user, tenant_id, socket.assigns[:mount_memberships]))
     |> assign(:can_build, can_build?(user, tenant_id, socket.assigns[:mount_memberships]))
     |> assign(:system, nil)
     |> assign(:system_alerts, [])
     |> assign(:systems, [])
     |> assign(:matcher, nil)
     |> assign(:links, nil)
     |> assign(:last_change, nil)
     |> assign(:environments, [])
     |> assign(:tab, "about")
     |> assign(open_task: nil, page_uri: nil)
     |> assign(:period, "7d")
     |> assign(:overview, :loading)
     |> assign(:key_exchange, :loading)
     |> assign(:period_calls, :loading)
     |> assign(:detailed, true)
     |> assign(:modal, nil)
     |> assign(:endpoint_form, endpoint_form())
     |> assign(:endpoint_error, nil)
     |> assign(:caller_options, [])
     |> assign(:caller_error, nil)
     |> assign(:people, [])
     |> assign(:people_access, %{})
     |> assign(:person_form, person_form())
     |> assign(:person_error, nil)
     |> assign(:rename_form, to_form(%{}, as: :rename))
     |> assign(:rename_error, nil)
     |> assign(:rename_uses, %{key: [], name: []})}
  end

  @impl true
  def handle_params(%{"id" => id} = params, uri, socket) do
    socket =
      if socket.assigns.system && id in [socket.assigns.system.id, socket.assigns.system.key],
        do: socket,
        else: socket |> load_system(id) |> read_overview() |> read_key_exchange()

    tab = asked_tab(params["tab"])
    period = if Map.has_key?(@periods, params["period"]), do: params["period"], else: "7d"

    socket =
      socket
      |> assign(tab: tab, open_task: params["task"], page_uri: uri)
      |> AssistantPictureFill.take(
        params["assistant_fill"],
        socket.assigns.system,
        [
          owner: :system,
          editable?: socket.assigns.can_build,
          component_id: "system-picture-setting"
        ],
        ~p"/systems/#{id}"
      )

    socket =
      if period != socket.assigns.period or socket.assigns.period_calls == :loading,
        do: socket |> assign(:period, period) |> read_period(),
        else: socket

    {:noreply, socket}
  end

  # ── reads ───────────────────────────────────────────────────────────

  defp read_overview(%{assigns: %{system: nil}} = socket), do: socket

  defp read_overview(socket) do
    if connected?(socket) and socket.assigns.matcher do
      %{tenant_id: tenant_id, matcher: matcher} = socket.assigns
      {from, to} = Overview.window(7)
      start_async(socket, :overview, fn -> Overview.read(tenant_id, matcher, from, to) end)
    else
      socket
    end
  end

  # The Traffic tab's calls, when its period is not the rail's seven days.
  defp read_period(%{assigns: %{system: nil}} = socket), do: socket

  defp read_period(socket) do
    {days, bucket} = @periods[socket.assigns.period]

    cond do
      not connected?(socket) or is_nil(socket.assigns.matcher) ->
        socket

      socket.assigns.period == "7d" ->
        assign(socket, :period_calls, :same)

      true ->
        %{tenant_id: tenant_id, matcher: matcher} = socket.assigns
        {from, to} = Overview.window(days)

        socket
        |> assign(:period_calls, :loading)
        |> start_async(:period_calls, fn -> Calls.read(tenant_id, matcher, from, to, bucket) end)
    end
  end

  @impl true
  def handle_async(:overview, {:ok, {:ok, overview}}, socket),
    do: {:noreply, assign(socket, :overview, {:ok, overview})}

  def handle_async(:overview, {:ok, {:error, error}}, socket) do
    Logger.error("Systems: failed to read the traffic of #{system_id(socket)}: #{inspect(error)}")
    {:noreply, assign(socket, :overview, :failed)}
  end

  def handle_async(:overview, {:exit, reason}, socket) do
    Logger.error("Systems: the traffic read of #{system_id(socket)} exited: #{inspect(reason)}")
    {:noreply, assign(socket, :overview, :failed)}
  end

  # The rows of every host: the system's own are picked when drawn, with the
  # matcher of the moment, so a host added on this page moves at once.
  def handle_async(:key_exchange, {:ok, {:ok, rows}}, socket),
    do: {:noreply, assign(socket, :key_exchange, {:ok, rows})}

  def handle_async(:key_exchange, {:ok, {:error, error}}, socket) do
    Logger.error(
      "System page: failed to read the key exchange of #{socket.assigns.tenant_id}: #{inspect(error)}"
    )

    {:noreply, assign(socket, :key_exchange, :failed)}
  end

  def handle_async(:key_exchange, {:exit, reason}, socket) do
    Logger.error(
      "System page: the key exchange read of #{socket.assigns.tenant_id} exited: #{inspect(reason)}"
    )

    {:noreply, assign(socket, :key_exchange, :failed)}
  end

  def handle_async(:period_calls, {:ok, {:ok, calls}}, socket),
    do: {:noreply, assign(socket, :period_calls, {:ok, calls})}

  def handle_async(:period_calls, {:ok, {:error, error}}, socket) do
    Logger.error("Systems: failed to read the calls of #{system_id(socket)}: #{inspect(error)}")
    {:noreply, assign(socket, :period_calls, :failed)}
  end

  def handle_async(:period_calls, {:exit, reason}, socket) do
    Logger.error("Systems: the calls read of #{system_id(socket)} exited: #{inspect(reason)}")
    {:noreply, assign(socket, :period_calls, :failed)}
  end

  defp system_id(socket), do: socket.assigns.system && socket.assigns.system.id

  # The alerts open about the system, for the Alerts tab's count; the tab
  # itself reads its own (`AlertsHere`).
  defp system_alerts(tenant_id, actor, system) do
    case Book.list(tenant_id, actor, system_id: system.id, state: :open) do
      {:ok, alerts} ->
        alerts

      {:error, error} ->
        Logger.error("System #{system.id}: reading its alerts failed: #{inspect(error)}")
        []
    end
  end

  # ── events ──────────────────────────────────────────────────────────

  # The Alerts tab changed a rule or an alert (`AlertsHere`): its count
  # read again.
  @impl true
  def handle_info(
        {:alerts_here_changed, :system, id},
        %{assigns: %{system: %{id: id} = system}} = socket
      ) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    {:noreply, assign(socket, :system_alerts, system_alerts(tenant_id, user, system))}
  end

  def handle_info({:alerts_here_changed, _kind, _id}, socket), do: {:noreply, socket}

  # The picture setting saved: the system as it is now, with its loads.
  def handle_info({:picture_saved, saved}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Systems.get(tenant_id, user, saved.id) do
      {:ok, %{} = system} ->
        {:noreply, assign(socket, :system, system)}

      other ->
        Logger.error(
          "System page: reading #{saved.id} after its picture changed failed: #{inspect(other)}"
        )

        {:noreply, socket}
    end
  end

  def handle_info({:tasks_changed, _scope}, socket) do
    %{tenant_id: tenant_id, current_user: actor, system: system} = socket.assigns

    {:noreply,
     assign(
       socket,
       :task_count,
       Tasks.open_count(tenant_id, actor, %{about_system: system.id})
     )}
  end

  def handle_info({:conversation_changed, _subject}, socket) do
    %{tenant_id: tenant_id, current_user: actor, system: system} = socket.assigns

    {:noreply,
     assign(
       socket,
       :counts,
       Threads.counts(tenant_id, actor, {:system, system.id})
     )}
  end

  # Anything else (the test mail adapter tells the sending process of each
  # mail, and a copy of what someone said is mailed from this page) is not
  # for this page.
  def handle_info(_message, socket), do: {:noreply, socket}

  # The tab an address asks for, else About. An address from before Files
  # was named Documents (`?tab=files`) opens Documents.
  defp asked_tab("files"), do: "documents"
  defp asked_tab(tab) when tab in @tabs, do: tab
  defp asked_tab(_tab), do: "about"

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, push_patch(socket, to: page_href(socket, tab: tab))}

  def handle_event("period", %{"period" => period}, socket),
    do: {:noreply, push_patch(socket, to: page_href(socket, tab: "traffic", period: period))}

  def handle_event("detail", %{"detail" => detail}, socket),
    do: {:noreply, assign(socket, :detailed, detail == "detailed")}

  def handle_event("close_modal", _params, socket),
    do: {:noreply, assign(socket, modal: nil, endpoint_error: nil)}

  def handle_event("change_person", %{"who" => params}, socket),
    do: {:noreply, assign(socket, :person_form, to_form(params, as: :who))}

  def handle_event("change_endpoint", %{"endpoint" => params}, socket),
    do: {:noreply, assign(socket, :endpoint_form, to_form(params, as: :endpoint))}

  def handle_event("change_rename", %{"rename" => params}, socket),
    do: {:noreply, assign(socket, :rename_form, to_form(params, as: :rename))}

  def handle_event(event, params, socket) when event in @write_events do
    if socket.assigns.can_build do
      write_event(event, params, socket)
    else
      Logger.error(
        "Systems: #{event} refused for user #{socket.assigns.current_user.id}: neither a tenant admin nor a developer"
      )

      {:noreply,
       put_flash(socket, :error, "Only a tenant admin or a developer can change systems.")}
    end
  end

  @text_fields %{
    "name" => :name,
    "description" => :description,
    "what_it_is" => :what_it_is,
    "used_for" => :used_for,
    "good_to_know" => :good_to_know,
    "run_by" => :run_by
  }

  defp write_event("inline_save", %{"field" => field, "value" => value}, socket) do
    case Map.fetch(@text_fields, field) do
      {:ok, key} ->
        value = if String.trim(value) == "" and key != :name, do: nil, else: value
        update_system(socket, %{key => value}, field)

      :error ->
        Logger.error("Systems: inline_save of an unknown field #{inspect(field)}")
        {:noreply, socket}
    end
  end

  defp write_event("pick", %{"field" => field, "value" => value}, socket) do
    allowed =
      case field do
        "kind" -> ExternalSystem.kinds()
        "lifecycle" -> ExternalSystem.lifecycles()
        "criticality" -> ExternalSystem.criticalities()
        _ -> []
      end

    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil ->
        Logger.error("Systems: pick of #{inspect(field)} = #{inspect(value)} refused")
        {:noreply, socket}

      atom ->
        update_system(socket, %{String.to_existing_atom(field) => atom}, field)
    end
  end

  defp write_event("toggle_yes", _params, socket),
    do:
      update_system(socket, %{requires_yes: !socket.assigns.system.requires_yes}, "requires_yes")

  defp write_event("add_host", %{"host" => host}, socket) do
    system = socket.assigns.system

    case Systems.add_hosts(system, socket.assigns.current_user, [host]) do
      {:ok, _system} ->
        {:noreply, socket |> saved() |> reload()}

      {:error, error} ->
        Logger.error("Systems: failed to add #{host} to #{system.id}: #{inspect(error)}")

        {:noreply,
         put_flash(socket, :error, "Could not add #{host}: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("open_people", _params, socket) do
    {:noreply, assign(socket, modal: :people, person_form: person_form(), person_error: nil)}
  end

  defp write_event("add_person", %{"who" => params}, socket) do
    %{system: system, tenant_id: tenant_id, current_user: actor} = socket.assigns
    part = Enum.find(SystemRole.parts(), &(Atom.to_string(&1) == params["part"]))
    new_name = String.trim(params["name"] || "")

    person =
      pick_person(
        params["person"],
        new_name,
        socket.assigns.people,
        tenant_id,
        actor,
        socket.assigns.can_admin
      )

    case add_part(person, part, system, actor) do
      {:ok, _role} ->
        {:noreply, socket |> assign(modal: nil, person_error: nil) |> saved() |> reload()}

      {:error, error} ->
        Logger.error("Systems: failed to add a person to #{system.id}: #{inspect(error)}")

        message = if is_binary(error), do: error, else: People.refusal(error)
        {:noreply, assign(socket, person_error: message, person_form: to_form(params, as: :who))}
    end
  end

  defp write_event("open_hosts", _params, socket) do
    {:noreply, assign(socket, modal: :hosts, endpoint_form: endpoint_form(), endpoint_error: nil)}
  end

  defp write_event("open_rename", _params, socket) do
    %{system: system, tenant_id: tenant_id, current_user: actor} = socket.assigns

    uses =
      case NameUses.pipelines(tenant_id, actor, system.key, system.name) do
        {:ok, uses} -> uses
        # Logged there; the dialog still renames, without the list.
        {:error, _error} -> %{key: [], name: []}
      end

    {:noreply,
     assign(socket,
       modal: :rename,
       rename_form: to_form(%{"name" => system.name, "key" => system.key}, as: :rename),
       rename_error: nil,
       rename_uses: uses
     )}
  end

  defp write_event("rename", %{"rename" => params}, socket) do
    system = socket.assigns.system
    attrs = %{name: String.trim(params["name"] || ""), key: String.trim(params["key"] || "")}

    case Systems.update(system, socket.assigns.current_user, attrs) do
      {:ok, updated} ->
        socket =
          socket
          |> assign(
            system: updated,
            page_title: updated.name,
            last_change: Systems.last_change(updated),
            modal: nil,
            rename_error: nil
          )
          |> put_text("name", updated.name)
          |> saved()

        # The page's address is the key: a new key moves it, keeping the tab.
        socket =
          if updated.key != system.key,
            do: push_patch(socket, to: page_href(socket, []), replace: true),
            else: socket

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Systems: failed to rename system #{system.id}: #{inspect(error)}")

        {:noreply,
         assign(socket,
           rename_error: ErrorMessage.human(error),
           rename_form: to_form(params, as: :rename)
         )}
    end
  end

  defp write_event("open_callers", _params, socket) do
    {:noreply,
     assign(socket, modal: :callers, caller_options: caller_options(socket), caller_error: nil)}
  end

  defp write_event("add_caller", %{"caller" => caller}, socket) when caller != "",
    do: put_callers(socket, Enum.uniq((socket.assigns.system.callers || []) ++ [caller]))

  defp write_event("add_caller", _params, socket),
    do: {:noreply, assign(socket, :caller_error, "Pick a client or a site.")}

  defp write_event("remove_caller", %{"caller" => caller}, socket),
    do: put_callers(socket, List.delete(socket.assigns.system.callers || [], caller))

  defp write_event("add_endpoint", %{"endpoint" => params}, socket) do
    system = socket.assigns.system

    attrs = %{
      host_pattern: String.trim(params["host_pattern"] || ""),
      environment_id: params["environment_id"] || ""
    }

    case Systems.add_endpoint(system, socket.assigns.current_user, attrs) do
      {:ok, _endpoint} ->
        {:noreply,
         socket
         |> assign(endpoint_form: endpoint_form(), endpoint_error: nil)
         |> saved()
         |> reload()}

      {:error, error} ->
        Logger.error(
          "Systems: failed to add endpoint #{inspect(attrs.host_pattern)} to #{system.id}: " <>
            inspect(error)
        )

        {:noreply,
         assign(socket,
           endpoint_error: ErrorMessage.human(error),
           endpoint_form: to_form(params, as: :endpoint)
         )}
    end
  end

  defp write_event("delete_endpoint", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.system.endpoints, &(&1.id == id)) do
      nil ->
        Logger.error("Systems: delete_endpoint named no endpoint of the system: #{inspect(id)}")
        {:noreply, put_flash(socket, :error, "That host is no longer there.")}

      endpoint ->
        case Systems.delete_endpoint(endpoint, socket.assigns.current_user) do
          :ok ->
            {:noreply, socket |> saved() |> reload()}

          {:error, error} ->
            Logger.error("Systems: failed to delete endpoint #{endpoint.id}: #{inspect(error)}")

            {:noreply,
             put_flash(socket, :error, "Could not remove the host: " <> ErrorMessage.human(error))}
        end
    end
  end

  defp write_event("delete_system", _params, socket) do
    system = socket.assigns.system

    case Systems.delete(system, socket.assigns.current_user) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "#{system.name} deleted.")
         |> push_navigate(to: href(socket.assigns.tenant_query, "/systems"))}

      {:error, error} ->
        Logger.error("Systems: failed to delete system #{system.id}: #{inspect(error)}")

        {:noreply,
         put_flash(socket, :error, "Could not delete the system: " <> ErrorMessage.human(error))}
    end
  end

  defp put_callers(socket, callers) do
    system = socket.assigns.system

    case Systems.set_callers(system, socket.assigns.current_user, callers) do
      {:ok, _system} ->
        {:noreply, socket |> assign(:caller_error, nil) |> saved() |> reload()}

      {:error, {:taken, caller, name}} ->
        Logger.warning("Systems: #{caller} is already #{name}'s, not added to #{system.id}")
        label = caller_choice(socket.assigns.caller_options, caller)
        {:noreply, assign(socket, :caller_error, "#{label} is already #{name}.")}

      {:error, error} ->
        Logger.error("Systems: failed to set the callers of #{system.id}: #{inspect(error)}")
        {:noreply, assign(socket, :caller_error, "Could not save: " <> ErrorMessage.human(error))}
    end
  end

  # The clients and sites a system can be, as `{group, [{label, caller}]}`.
  defp caller_options(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    sites =
      case Ash.read(ReverseSite, actor: user, tenant: tenant_id) do
        {:ok, sites} ->
          sites
          |> Enum.sort_by(&String.downcase(&1.name))
          |> Enum.map(&{&1.name, "site:#{&1.id}"})

        {:error, error} ->
          Logger.error(
            "Systems: failed to read the reverse sites of #{tenant_id}: #{inspect(error)}"
          )

          []
      end

    clients =
      for {label, id} <- ClientCondition.options(tenant_id, user), do: {label, "client:#{id}"}

    [{"Clients", clients}, {"Sites", sites}]
  end

  @doc false
  def caller_choice(options, caller) do
    Enum.find_value(options, "A client or site that is gone", fn {_group, list} ->
      Enum.find_value(list, fn {label, value} -> value == caller && label end)
    end)
  end

  # A new person is a write to People, which stays the tenant admin's: a
  # developer gives a part to someone who is there already.
  defp pick_person("new", _new_name, _people, _tenant_id, actor, false) do
    Logger.error("Systems: a new person refused for user #{actor.id}: not a tenant admin")
    {:error, "Only a tenant admin adds a new person. Pick someone who is in People."}
  end

  defp pick_person("new", new_name, _people, tenant_id, actor, true) when new_name != "",
    do: People.create(tenant_id, actor, %{name: new_name})

  defp pick_person("new", _new_name, _people, _tenant_id, _actor, true),
    do: {:error, "Write the new person's name."}

  defp pick_person(id, _new_name, people, _tenant_id, _actor, _can_admin),
    do: {:ok, Enum.find(people, &(&1.id == id))}

  defp add_part({:ok, %{} = person}, part, system, actor) when not is_nil(part),
    do: People.set_part(person, system, actor, part)

  defp add_part({:error, error}, _part, _system, _actor), do: {:error, error}
  defp add_part(_person, _part, _system, _actor), do: {:error, "Pick a person and a part."}

  defp update_system(socket, attrs, field) do
    system = socket.assigns.system

    case Systems.update(system, socket.assigns.current_user, attrs) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(:system, updated)
         |> assign(:page_title, updated.name)
         |> assign(:last_change, Systems.last_change(updated))
         |> saved()}

      {:error, error} ->
        Logger.error(
          "Systems: failed to update #{field} of system #{system.id}: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> refused(field, text_value(system, field))
         |> put_flash(:error, "Not saved: " <> ErrorMessage.human(error))}
    end
  end

  defp text_value(system, field) do
    case Map.fetch(@text_fields, field) do
      {:ok, key} -> Map.get(system, key)
      :error -> nil
    end
  end

  # ── data ────────────────────────────────────────────────────────────

  # Every TLS host row of the tenant, once per system shown: a write on the
  # page changes only the matcher, which `key_exchange/3` applies when drawn,
  # so `reload/1` does not read them again.
  defp read_key_exchange(%{assigns: %{system: nil}} = socket), do: socket

  defp read_key_exchange(socket) do
    if connected?(socket) do
      tenant_id = socket.assigns.tenant_id
      {from, to} = Overview.window(7)

      socket
      |> assign(:key_exchange, :loading)
      |> start_async(:key_exchange, fn -> KeyExchangeInventory.read(tenant_id, from, to) end)
    else
      socket
    end
  end

  defp reload(socket) do
    socket
    |> load_system(socket.assigns.system.id)
    |> read_overview()
  end

  defp load_system(%{assigns: %{tenant_id: nil}} = socket, _id) do
    socket
    |> put_flash(:error, "Choose a tenant to see its systems.")
    |> push_navigate(to: "/systems")
  end

  defp load_system(socket, id) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    with {:ok, %ExternalSystem{} = system} <- Systems.get(tenant_id, actor, id),
         {:ok, systems} <- Systems.list(tenant_id, actor) do
      matcher = Systems.matcher_of(systems)

      socket
      |> assign(:system, system)
      |> assign(:systems, systems)
      |> assign(:matcher, matcher)
      |> assign(:page_title, system.name)
      |> assign(:links, tenant_id |> Links.read_objects() |> Links.for_system(matcher, system.id))
      |> assign(:last_change, Systems.last_change(system))
      |> load_people()
      |> load_environments()
      |> load_work()
    else
      {:ok, nil} ->
        Logger.warning("Systems: no system #{inspect(id)} in tenant #{tenant_id}")
        not_found(socket, "No system #{id} in this tenant.")

      {:error, error} ->
        Logger.error(
          "Systems: failed to read system #{inspect(id)} in #{tenant_id}: #{inspect(error)}"
        )

        not_found(socket, "The system could not be read: " <> ErrorMessage.human(error))
    end
  end

  # The requests that name the system, and what its Conversation and
  # Documents tabs count (plan 072 phases 3 and 4).
  defp load_work(socket) do
    %{tenant_id: tenant_id, current_user: actor, system: system} = socket.assigns

    requests =
      with {:ok, requests} <- Submissions.for_system(tenant_id, actor, system.id),
           # What came of each (its links), for the Came of it column.
           {:ok, requests} <- Ash.load(requests, :links, actor: actor, tenant: tenant_id) do
        requests
      else
        {:error, error} ->
          Logger.error(
            "Systems: failed to list the requests naming #{system.id}: #{inspect(error)}"
          )

          []
      end

    socket
    |> assign(:requests, requests)
    |> assign(
      :task_count,
      Tasks.open_count(tenant_id, actor, %{about_system: system.id})
    )
    |> assign(:system_alerts, system_alerts(tenant_id, actor, system))
    |> assign(
      :counts,
      Threads.counts(tenant_id, actor, {:system, system.id})
    )
  end

  defp not_found(socket, message) do
    socket
    |> assign(:system, nil)
    |> put_flash(:error, message)
    |> push_navigate(to: href(socket.assigns.tenant_query, "/systems"))
  end

  defp load_environments(socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Environment.by_tenant(tenant_id, actor: actor, tenant: tenant_id) do
      {:ok, environments} ->
        assign(socket, :environments, Enum.sort_by(environments, &String.downcase(&1.name)))

      {:error, error} ->
        Logger.error(
          "Systems: failed to read the environments of #{tenant_id}: #{inspect(error)}"
        )

        assign(socket, :environments, [])
    end
  end

  defp load_people(socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case People.list(tenant_id, actor) do
      {:ok, people} ->
        assign(socket, people: people, people_access: People.access(tenant_id, people))

      {:error, error} ->
        Logger.error("Systems: failed to read the people of #{tenant_id}: #{inspect(error)}")
        assign(socket, people: [], people_access: %{})
    end
  end

  defp person_form, do: to_form(%{"person" => "", "part" => "is_told", "name" => ""}, as: :who)

  @doc """
  The Overview entry's dot in the side nav: `:missing` while one of the
  three texts (What it is, What we use it for, Good to know) is unwritten.
  """
  def prose_mark(system) do
    texts = [system.what_it_is, system.used_for, system.good_to_know]
    if Enum.any?(texts, &(is_nil(&1) or String.trim(&1) == "")), do: :missing, else: :done
  end

  @doc """
  The Who to talk to entry's dot: `:missing` while nobody has a part in the
  system. The tenant admins listed beside them do not count: they are there
  on every system.
  """
  def people_mark(%{roles: []}), do: :missing
  def people_mark(_system), do: :done

  @doc """
  Who to talk to about `system`: its parts, decides first, then the tenant
  admins among the people, who build the integrations.
  """
  def talk_to(system, people, access) do
    roles = Enum.map(system.roles, &{&1.person, People.part_label(&1.part)})
    with_part = MapSet.new(system.roles, & &1.person_id)

    builders =
      for person <- people,
          Map.get(access, person.id) == :admin,
          not MapSet.member?(with_part, person.id),
          do: {person, "Builds the integrations"}

    roles ++ builders
  end

  @doc "Who decides about the system, or nil."
  def owner(system), do: Enum.find_value(system.roles, &(&1.part == :decides && &1.person))

  defp endpoint_form,
    do: to_form(%{"host_pattern" => "", "environment_id" => ""}, as: :endpoint)

  defp page_href(socket, opts) do
    tab = Keyword.get(opts, :tab, socket.assigns.tab)
    period = Keyword.get(opts, :period, socket.assigns.period)

    query =
      %{}
      |> then(&if(tab == "about", do: &1, else: Map.put(&1, "tab", tab)))
      |> then(&if(period == "7d", do: &1, else: Map.put(&1, "period", period)))

    href(Map.merge(socket.assigns.tenant_query, query), "/systems/#{socket.assigns.system.key}")
  end

  # ── what the template shows ─────────────────────────────────────────

  @doc """
  The system's key exchange over the last seven days for its facts strip,
  as `{kind, detail}`: `{:loading, …}` while read, `{:failed, …}` when the
  read failed, `{nil, …}` when no TLS connection reached its hosts, else the
  kind (`KeyExchangeInventory.kind/1`, drawn as a pill) and the hosts
  behind it, "2 hosts not post-quantum, 1 on TLS 1.2".
  """
  def key_exchange(:loading, _matcher, _system), do: {:loading, "Reading…"}
  def key_exchange(:failed, _matcher, _system), do: {:failed, "Could not be read"}

  def key_exchange({:ok, rows}, matcher, system) do
    case KeyExchangeInventory.for_system(rows, matcher, system.id) do
      nil -> {nil, "No TLS in 7 days"}
      %{kind: :unrecorded} = summary -> {:unrecorded, hosts(summary.hosts)}
      %{kind: :post_quantum} = summary -> {:post_quantum, hosts(summary.known_hosts)}
      %{kind: :tls12} = summary -> {:tls12, hosts(summary.tls12_hosts)}
      summary -> {summary.kind, classical_detail(summary)}
    end
  end

  # Mixed or classical: the hosts not wholly post-quantum (a host counts when
  # either direction agreed a classical key exchange), and of those the ones
  # that still used TLS 1.2. Said as such, so "5 hosts" never reads as all
  # of them; "TLS 1.2" keeps a no-break space so a narrow card never splits
  # the version from its name.
  defp classical_detail(%{classical_hosts: hosts, tls12_hosts: 0}),
    do: "#{hosts(hosts)} not post-quantum"

  defp classical_detail(%{classical_hosts: hosts, tls12_hosts: tls12}),
    do: "#{hosts(hosts)} not post-quantum, #{tls12} on TLS\u00A01.2"

  defp hosts(1), do: "1 host"
  defp hosts(n), do: "#{n} hosts"

  @doc false
  def summary({:ok, overview}, system), do: Calls.for_system(overview.calls, system.id)
  def summary(_overview, _system), do: nil

  @doc false
  def period_summary(:same, overview, system), do: summary(overview, system)
  def period_summary({:ok, calls}, _overview, system), do: Calls.for_system(calls, system.id)
  def period_summary(_other, _overview, _system), do: nil

  @doc false
  def axis_labels(%{series: series}, "24h") do
    series
    |> Enum.take_every(4)
    |> Enum.map(fn {at, _, _} -> Calendar.strftime(at, "%H:%M") end)
  end

  def axis_labels(%{series: series}, "30d") do
    series |> Enum.take_every(5) |> Enum.map(fn {at, _, _} -> Calendar.strftime(at, "%-d %b") end)
  end

  def axis_labels(%{series: series}, _period),
    do: Enum.map(series, fn {at, _, _} -> Calendar.strftime(at, "%a") end)

  @doc false
  def periods, do: [{"24h", "24 hours"}, {"7d", "7 days"}, {"30d", "30 days"}]

  @doc false
  def host_rows(system, matcher, {:ok, overview}) when not is_nil(matcher),
    do: Traffic.for_system(overview.rows, matcher, system.id)

  def host_rows(_system, _matcher, _overview), do: []

  @doc "The hosts traffic reached that no system claims and that probably are this one's."
  def probably_ours(system, systems, {:ok, overview}) do
    matcher = Systems.matcher_of(systems)

    overview.rows
    |> Traffic.unassigned(matcher, MapSet.new())
    |> Enum.map(& &1.host)
    |> Enum.uniq()
    |> Enum.filter(fn host ->
      case Guess.system(Guess.for_host(host, systems)) do
        %{id: id} -> id == system.id
        nil -> false
      end
    end)
  end

  def probably_ours(_system, _systems, _overview), do: []

  @doc """
  The flows that call the system: the pipelines the recorded calls went
  through, and the pipelines whose host pattern is the system's even with
  no calls in the window.
  """
  def flows(system, links, overview) do
    names = pipeline_names(links, overview)

    called =
      case summary(overview, system) do
        nil -> []
        summary -> Enum.filter(summary.flows, & &1.pipeline_id)
      end

    called_ids = MapSet.new(called, & &1.pipeline_id)

    configured =
      case links && links[:pipelines] do
        {:ok, list} ->
          list
          |> Enum.filter(&(&1.match == :full and not MapSet.member?(called_ids, &1.id)))
          |> Enum.map(&%{pipeline_id: &1.id, calls: 0, failed: 0})

        _ ->
          []
      end

    descriptions = pipeline_descriptions(links, overview)

    Enum.map(called ++ configured, fn flow ->
      flow
      |> Map.put(:name, Map.get(names, flow.pipeline_id, "A pipeline"))
      |> Map.put(:description, Map.get(descriptions, flow.pipeline_id))
    end)
  end

  # What each pipeline does, in its own words (its description), from the
  # pipelines matched to the system and from every pipeline the overview read.
  defp pipeline_descriptions(links, overview) do
    from_overview =
      case overview do
        {:ok, %{objects: %{pipelines: {:ok, list}}}} -> descriptions(list)
        _ -> %{}
      end

    from_links =
      case links && links[:pipelines] do
        {:ok, list} -> descriptions(list)
        _ -> %{}
      end

    Map.merge(from_overview, from_links)
  end

  defp descriptions(pipelines) do
    for %{id: id, description: text} <- pipelines,
        is_binary(text) and String.trim(text) != "",
        into: %{},
        do: {id, String.trim(text)}
  end

  defp pipeline_names(links, overview) do
    from_overview =
      case overview do
        {:ok, %{pipeline_names: names}} -> names
        _ -> %{}
      end

    from_links =
      case links && links[:pipelines] do
        {:ok, list} -> Map.new(list, &{&1.id, &1.name})
        _ -> %{}
      end

    Map.merge(from_links, from_overview)
  end

  @doc "The near picture's rows: who calls which flow toward this system."
  def near_flows(system, overview) do
    case {summary(overview, system), overview} do
      {%{} = summary, {:ok, %{pipeline_names: names, site_names: sites}}} ->
        summary.clients
        |> Enum.group_by(& &1.pipeline_id)
        |> Enum.map(fn {pipeline_id, rows} ->
          top = Enum.max_by(rows, & &1.calls)
          calls = rows |> Enum.map(& &1.calls) |> Enum.sum()

          %{
            from: caller_label(top, sites),
            name:
              if(pipeline_id, do: Map.get(names, pipeline_id, "A pipeline"), else: "No pipeline"),
            sub: "#{compact(calls)} calls / 7 d",
            href: pipeline_id && "/pipelines/#{pipeline_id}/flow",
            calls: calls
          }
        end)
        |> Enum.sort_by(&(-&1.calls))
        |> Enum.take(6)

      _ ->
        []
    end
  end

  defp caller_label(%{reverse_site_id: site}, sites) when is_binary(site),
    do: Map.get(sites, site, "A site")

  defp caller_label(%{client_name: name}, _sites) when is_binary(name), do: name
  defp caller_label(_row, _sites), do: "Unknown client"

  @doc false
  def near_mermaid(system, flows) do
    nodes =
      Enum.uniq([{"self", system.name} | Enum.map(flows, &{"from:" <> &1.from, &1.from})])

    chips =
      Enum.map(flows, &%{id: &1.name, name: &1.name, from: ["from:" <> &1.from], to: ["self"]})

    Picture.mermaid(nodes, chips)
  end

  @doc false
  def sign_in_rows(links) do
    for {kind, label} <- [
          auth_profiles: "Auth profile",
          client_certificates: "Client certificate",
          ca_certificates: "Trusted certificate"
        ],
        {:ok, list} <- [links && Map.get(links, kind)],
        item <- list do
      Map.merge(item, %{kind: kind, kind_label: label})
    end
  end

  @doc """
  The State of a way Alternera signs in to the system, `{colour, words}`
  for a pill: switched off, expired, expiring within
  #{@expiry_warning_days} days, or in use.
  """
  def sign_in_state(row, now \\ DateTime.utc_now()) do
    valid_until = Map.get(row, :valid_until)

    cond do
      Map.get(row, :enabled) == false ->
        {"gray", if(row.kind == :auth_profiles, do: "Disabled", else: "Inactive")}

      valid_until && DateTime.compare(valid_until, now) == :lt ->
        {"orange", "Expired"}

      valid_until && DateTime.diff(valid_until, now, :day) < @expiry_warning_days ->
        {"amber", expires_in(DateTime.diff(valid_until, now, :day))}

      true ->
        {"gray", "In use"}
    end
  end

  defp expires_in(0), do: "Expires today"
  defp expires_in(1), do: "Expires in 1 day"
  defp expires_in(days), do: "Expires in #{days} days"

  @doc false
  def other_rows(links) do
    for {kind, label} <- [
          api_definitions: "API definition",
          reverse_sites: "Site that fronts it",
          pipelines: "Pipeline"
        ],
        {:ok, list} <- [links && Map.get(links, kind)],
        item <- list,
        kind != :pipelines or item.match == :partial do
      Map.merge(item, %{kind: kind, kind_label: label})
    end
  end

  @doc false
  def failed_kinds(nil), do: []
  def failed_kinds(links), do: for({kind, {:error, _}} <- links, do: kind)

  # Where an object of `kind` is configured.
  @doc false
  def object_href(:reverse_sites, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=reverse_sites"

  def object_href(:pipelines, id, _tenant_id), do: "/pipelines/#{id}/flow"

  def object_href(:api_definitions, id, _tenant_id),
    do: "/pipelines?" <> URI.encode_query(%{"pipelines_tab" => "apis", "api_definition" => id})

  def object_href(:auth_profiles, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=authorization"

  def object_href(:client_certificates, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=client_certificates"

  def object_href(:ca_certificates, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=ssl_verification"

  @doc false
  def environment_name(%{environment_id: nil}), do: "Every environment"
  def environment_name(%{environment: %{name: name}}), do: name
  def environment_name(_endpoint), do: "An environment"

  @doc false
  def environment_options(environments),
    do: [{"Every environment", ""} | Enum.map(environments, &{&1.name, &1.id})]

  @doc false
  def lifecycle_pill(:active), do: "green"
  def lifecycle_pill(:planned), do: "blue"
  def lifecycle_pill(:retiring), do: "amber"
  def lifecycle_pill(_), do: "gray"

  @doc false
  def yes_text(system) do
    if system.requires_yes,
      do: "A request that names #{system.name} cannot be approved until its owner has said yes.",
      else:
        "The owner is asked about every request that names #{system.name}. The builder can go " <>
          "ahead without the answer by giving a reason, and the owner is told."
  end

  @doc false
  def checked_text(nil), do: "Not yet"
  def checked_text({name, at}), do: "By #{name}, #{Calendar.strftime(at, "%-d %b")}"

  @doc false
  def options(:kind), do: Enum.map(ExternalSystem.kinds(), &{&1, kind_label(&1)})
  def options(:lifecycle), do: Enum.map(ExternalSystem.lifecycles(), &{&1, lifecycle_label(&1)})

  def options(:criticality),
    do: Enum.map(ExternalSystem.criticalities(), &{&1, criticality_label(&1)})
end
