defmodule AlterneraWeb.PeopleLive.Show do
  @moduledoc """
  One person's or team's page, `/people/:id` (`people-page.html`), drawn as
  the context module's record page: the name and one sentence edited in
  place, a property strip, tabs and a right rail.

    * **About**: three prose sections written in place ("What Sam decides",
      "How to work with Sam", "Good to know").
    * **Systems and roles**: the person's part in each system
      (`Landscape.SystemRole`), changed in place, and the four parts
      explained.
    * **What Sam sees and is sent**: what a login would show, computed from
      the parts (never set by hand), and what the person is sent by mail.
      The login: a person who already logs in as a member can be linked to
      that login, and anyone else is invited as a guest (gated:
      `Landscape.Guests`, `Accounts.GuestLogins`), with the invitation's
      text drafted from their parts. Afterwards the tab shows the
      invitation (See the mail, Send again, Withdraw) or the login (when
      last here, on how many devices, Sign out everywhere, Take the login
      away) and what happened with it.
    * **Rail**: how to reach them, what waits on them (open tasks, the
      yeses and answers requests wait for: `Work.Waiting`), and the
      details (where they work, who stands in, an absence, when they were
      added and last checked).

  The property strip says when they were last heard from, and **Write to
  <name>** opens the Conversation tab, where a message to them is written.

  Requests, tasks and the conversation join as their phases land. A tenant
  admin edits; everyone else reads, and each write checks that again.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.PeopleLive.Components

  alias Alternera.Accounts.{GuestLogins, UserTenantMembership}
  alias Alternera.Accounts.MemberName
  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Landscape.Guests
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Person
  alias Alternera.Landscape.SystemRole
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Tasks
  alias Alternera.Work.Waiting
  alias AlterneraWeb.AssistantPictureFill
  alias AlterneraWeb.Components.MailChoices
  alias AlterneraWeb.Components.PictureSetting
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  require Ash.Query

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(about roles requests tasks conversation documents access)
  @write_events ~w(inline_save pick pick_part add_role add_client_part remove_client_part set_mail toggle_mail_reminder save_away link_user unlink_user
                   delete_person open_invite close_invite invite invite_again take_login_away
                   sign_out_everywhere see_mail close_mail sign_in_link passed_on_done)

  @text_fields %{
    "name" => :name,
    "description" => :description,
    "title" => :title,
    "organisation" => :organisation,
    "email" => :email,
    "phone" => :phone,
    "hours" => :hours,
    "what_they_decide" => :what_they_decide,
    "how_to_work_with" => :how_to_work_with,
    "good_to_know" => :good_to_know
  }

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Person")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     # The person's tasks are work: a developer changes them too.
     |> assign(
       :can_build,
       SystemsComponents.can_build?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:person, nil)
     |> assign(:people, [])
     |> assign(:systems, [])
     |> assign(:clients, [])
     |> assign(:access, :none)
     |> assign(:login, nil)
     |> assign(:only_here, false)
     |> assign(:devices, 0)
     |> assign(:invite_form, nil)
     |> assign(:invite_error, nil)
     |> assign(:mail_preview, nil)
     |> assign(:mail_on, Alternera.SystemSettings.email_enabled?())
     |> assign(:passed_on, nil)
     |> assign(:members, [])
     |> assign(:last_change, nil)
     |> assign(tab: "about", open_task: nil, page_uri: nil)
     |> assign(:role_form, role_form())
     |> assign(:role_error, nil)}
  end

  @impl true
  def handle_params(%{"id" => id} = params, uri, socket) do
    socket =
      if socket.assigns.person && socket.assigns.person.id == id,
        do: socket,
        else: load_person(socket, id)

    tab = asked_tab(params["tab"])
    %{person: person, current_user: user, can_admin: can_admin} = socket.assigns

    {:noreply,
     socket
     |> assign(tab: tab, open_task: params["task"], page_uri: uri)
     |> AssistantPictureFill.take(
       params["assistant_fill"],
       person,
       [
         owner: :person,
         editable?: person && picture_editable?(person, user, can_admin),
         component_id: "person-picture-setting"
       ],
       ~p"/people/#{id}"
     )}
  end

  @impl true
  def handle_info({:tasks_changed, _scope}, socket) do
    %{tenant_id: tenant_id, current_user: actor, person: person} = socket.assigns

    {:noreply,
     socket
     |> assign(
       :task_count,
       Tasks.open_count(tenant_id, actor, %{person: {person.id, person.user_id}})
     )
     |> assign_waiting()}
  end

  def handle_info({:conversation_changed, _subject}, socket) do
    %{tenant_id: tenant_id, current_user: actor, person: person} = socket.assigns

    {:noreply,
     socket
     |> assign(:counts, Threads.counts(tenant_id, actor, {:person, person.id}))
     |> assign_waiting()}
  end

  # Anything else (the test mail adapter tells the sending process of each
  # mail, and an invitation is sent from this page) is not for this page.
  # The picture setting saved: the person as they are now.
  def handle_info({:picture_saved, saved}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case People.get(tenant_id, actor, saved.id) do
      {:ok, %Person{} = person} ->
        {:noreply, assign(socket, :person, person)}

      other ->
        Logger.error(
          "People: reading #{saved.id} after its picture changed failed: #{inspect(other)}"
        )

        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @doc "A tenant admin sets anyone's picture; a person with a login their own."
  def picture_editable?(person, user, can_admin),
    do: can_admin or (not is_nil(person.user_id) and person.user_id == user.id)

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, push_patch(socket, to: page_href(socket, tab))}

  def handle_event("change_role", %{"role" => params}, socket),
    do: {:noreply, assign(socket, :role_form, to_form(params, as: :role))}

  def handle_event(event, params, socket) when event in @write_events do
    if socket.assigns.can_admin do
      write_event(event, params, socket)
    else
      Logger.error(
        "People: #{event} refused for user #{socket.assigns.current_user.id}: not a tenant admin"
      )

      {:noreply, put_flash(socket, :error, "Only a tenant admin can change people.")}
    end
  end

  defp write_event("inline_save", %{"field" => field, "value" => value}, socket) do
    case Map.fetch(@text_fields, field) do
      {:ok, key} ->
        value = if String.trim(value) == "" and key != :name, do: nil, else: value
        update_person(socket, %{key => value}, field)

      :error ->
        Logger.error("People: inline_save of an unknown field #{inspect(field)}")
        {:noreply, socket}
    end
  end

  defp write_event("pick", %{"field" => "outside", "value" => value}, socket),
    do: update_person(socket, %{outside: value == "true"}, "outside")

  defp write_event("pick", %{"field" => "kind", "value" => value}, socket),
    do: update_person(socket, %{kind: if(value == "team", do: :team, else: :person)}, "kind")

  defp write_event("pick", %{"field" => "stands_in", "value" => value}, socket) do
    case value == "" or Enum.find(socket.assigns.people, &(&1.id == value)) do
      true -> update_person(socket, %{stands_in_id: nil}, "stands_in")
      nil -> refuse(socket, "stands_in", value)
      person -> update_person(socket, %{stands_in_id: person.id}, "stands_in")
    end
  end

  defp write_event("pick", %{"field" => field, "value" => value}, socket),
    do: refuse(socket, field, value)

  defp write_event("pick_part", %{"field" => system_id, "value" => value}, socket) do
    part =
      if value == "none",
        do: nil,
        else: Enum.find(SystemRole.parts(), &(Atom.to_string(&1) == value))

    case Enum.find(socket.assigns.systems, &(&1.id == system_id)) do
      nil ->
        refuse(socket, "part", system_id)

      _system when is_nil(part) and value != "none" ->
        refuse(socket, "part", value)

      system ->
        set_part(socket, system, part)
    end
  end

  defp write_event(
         "add_role",
         %{"role" => %{"system" => system_id, "part" => part}} = params,
         socket
       ) do
    part = Enum.find(SystemRole.parts(), &(Atom.to_string(&1) == part))

    case {Enum.find(socket.assigns.systems, &(&1.id == system_id)), part} do
      {%{} = system, part} when not is_nil(part) ->
        socket = set_part(socket, system, part)

        case socket do
          {:noreply, %{assigns: %{role_error: nil}} = s} ->
            {:noreply, assign(s, :role_form, role_form())}

          {:noreply, s} ->
            {:noreply, assign(s, :role_form, to_form(params["role"], as: :role))}
        end

      _ ->
        Logger.error(
          "People: add_role with system #{inspect(system_id)} and part #{inspect(part)}"
        )

        {:noreply, assign(socket, :role_error, "Pick a system and a part.")}
    end
  end

  defp write_event("add_client_part", %{"client_part" => %{"client" => client_id}}, socket),
    do: set_client_part(socket, client_id, true)

  defp write_event("remove_client_part", %{"client" => client_id}, socket),
    do: set_client_part(socket, client_id, false)

  defp write_event("set_mail", %{"mail" => params}, socket) do
    case MailChoices.parse(params) do
      attrs when attrs == %{} -> refuse(socket, "mail", params)
      attrs -> update_person(socket, attrs, "mail")
    end
  end

  defp write_event("toggle_mail_reminder", _params, socket),
    do: update_person(socket, %{mail_reminder: !socket.assigns.person.mail_reminder}, "mail")

  defp write_event("save_away", %{"away" => params}, socket) do
    with {:ok, from} <- date(params["from"]),
         {:ok, until} <- date(params["until"]) do
      update_person(socket, %{away_from: from, away_until: until}, "away")
    else
      :error ->
        Logger.error("People: save_away with dates #{inspect(params)} refused")
        {:noreply, put_flash(socket, :error, "Those are not dates.")}
    end
  end

  defp write_event("link_user", %{"user" => user_id}, socket) do
    case Enum.find(socket.assigns.members, &(&1.id == user_id)) do
      nil -> refuse(socket, "user", user_id)
      user -> update_person(socket, %{user_id: user.id}, "user")
    end
  end

  defp write_event("open_invite", _params, socket) do
    %{person: person, current_user: actor} = socket.assigns
    draft = Guests.draft(person, actor)

    # Without mail a link by mail could never arrive: a password is the way.
    way = if socket.assigns.mail_on, do: "link", else: "password"

    form =
      to_form(%{"email" => person.email || "", "sign_in_with" => way, "text" => draft.text},
        as: :invite
      )

    {:noreply, assign(socket, invite_form: form, invite_error: nil, passed_on: nil)}
  end

  defp write_event("see_mail", _params, socket) do
    %{person: person, login: login, current_user: actor} = socket.assigns
    {:noreply, assign(socket, :mail_preview, Guests.mail(person, login, actor))}
  end

  defp write_event("close_mail", _params, socket),
    do: {:noreply, assign(socket, :mail_preview, nil)}

  defp write_event("close_invite", _params, socket),
    do: {:noreply, assign(socket, invite_form: nil, invite_error: nil)}

  defp write_event("invite", %{"invite" => params}, socket) do
    %{person: person, current_user: actor} = socket.assigns

    case Guests.invite(person, actor, params) do
      {:ok, _login} ->
        {:noreply,
         socket
         |> assign(invite_form: nil, invite_error: nil)
         |> reload()
         |> put_flash(:info, "The invitation is on its way to #{params["email"]}.")}

      {:ok, login, url} ->
        {:noreply,
         socket
         |> assign(invite_form: nil, invite_error: nil)
         |> assign(:passed_on, invitation_passed_on(person, login, url))
         |> reload()}

      {:error, message} ->
        Logger.warning("People: inviting #{person.id} refused: #{message}")

        {:noreply,
         assign(socket, invite_form: to_form(params, as: :invite), invite_error: message)}
    end
  end

  defp write_event("invite_again", _params, %{assigns: %{login: %{} = login}} = socket) do
    %{person: person, current_user: actor} = socket.assigns

    case Guests.send_again(person, login, actor) do
      {:ok, _login} ->
        {:noreply, socket |> reload() |> put_flash(:info, "Sent again, with a new link.")}

      {:ok, login, url} ->
        {:noreply,
         socket |> assign(:passed_on, invitation_passed_on(person, login, url)) |> reload()}

      {:error, message} ->
        Logger.warning("People: sending #{person.id}'s invitation again refused: #{message}")
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp write_event("take_login_away", _params, %{assigns: %{login: %{} = login}} = socket) do
    %{person: person, current_user: actor} = socket.assigns
    opened? = login.opened_at != nil

    case Guests.take_away(person, login, actor) do
      :ok ->
        {:noreply,
         socket
         |> reload()
         |> put_flash(
           :info,
           if(opened?,
             do: "#{person.name} can no longer log in.",
             else: "The invitation is withdrawn."
           )
         )}

      {:error, message} ->
        Logger.warning("People: taking #{person.id}'s login away refused: #{message}")
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp write_event("sign_out_everywhere", _params, %{assigns: %{login: %{} = login}} = socket) do
    %{person: person, current_user: actor} = socket.assigns

    case GuestLogins.sign_out_everywhere(login, actor) do
      {:ok, _login} ->
        {:noreply,
         socket |> reload() |> put_flash(:info, "#{person.name} is signed out everywhere.")}

      {:error, message} ->
        Logger.warning("People: signing #{person.id} out everywhere refused: #{message}")
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp write_event("sign_in_link", _params, %{assigns: %{login: %{} = login}} = socket) do
    %{person: person, current_user: actor} = socket.assigns

    case GuestLogins.sign_in_link(login, actor) do
      {:ok, url} ->
        {:noreply,
         socket
         |> assign(:passed_on, %{
           title: "A sign-in link for #{person.name}",
           url: url,
           note:
             "Pass it on to #{person.name} yourself: it signs them in once, within 15 minutes. It is shown only now."
         })
         |> reload()}

      {:error, message} ->
        Logger.warning("People: a sign-in link for #{person.id} refused: #{message}")
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp write_event("passed_on_done", _params, socket),
    do: {:noreply, assign(socket, :passed_on, nil)}

  defp write_event(event, _params, socket)
       when event in ~w(invite_again take_login_away sign_out_everywhere sign_in_link),
       do: refuse(socket, "login", nil)

  defp write_event("unlink_user", _params, socket),
    do: update_person(socket, %{user_id: nil}, "user")

  defp write_event("delete_person", _params, socket) do
    person = socket.assigns.person

    case People.delete(person, socket.assigns.current_user) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "#{person.name} deleted.")
         |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/people"))}

      {:error, error} ->
        Logger.error("People: failed to delete #{person.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Could not delete: " <> ErrorMessage.human(error))}
    end
  end

  defp refuse(socket, field, value) do
    Logger.error("People: #{field} = #{inspect(value)} refused for #{socket.assigns.person.id}")
    {:noreply, put_flash(socket, :error, "That choice is not there any more.")}
  end

  defp date(nil), do: {:ok, nil}
  defp date(""), do: {:ok, nil}

  defp date(text) do
    case Date.from_iso8601(text) do
      {:ok, date} -> {:ok, date}
      {:error, _} -> :error
    end
  end

  defp set_part(socket, system, part) do
    %{person: person, current_user: actor} = socket.assigns

    case People.set_part(person, system, actor, part) do
      {:ok, _role} ->
        {:noreply, socket |> assign(:role_error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error(
          "People: failed to set #{person.id}'s part in #{system.id} to #{inspect(part)}: " <>
            inspect(error)
        )

        {:noreply, assign(socket, :role_error, People.refusal(error))}
    end
  end

  # "Handles its keys" in a client: given here alone, never by another part.
  defp set_client_part(socket, client_id, handles?) do
    %{person: person, current_user: actor} = socket.assigns

    case Enum.find(socket.assigns.clients, &(&1.id == client_id)) do
      nil ->
        refuse(socket, "client", client_id)

      client ->
        case People.set_client_part(person, client, actor, handles?) do
          {:ok, _part} ->
            {:noreply, socket |> assign(:role_error, nil) |> reload() |> saved()}

          {:error, error} ->
            Logger.error(
              "People: failed to set #{person.id}'s keys part in client #{client.id}: #{inspect(error)}"
            )

            {:noreply, assign(socket, :role_error, People.refusal(error))}
        end
    end
  end

  defp clients(tenant_id, actor) do
    Alternera.Accounts.Client
    |> Ash.Query.sort(display_name: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, clients} ->
        clients

      {:error, error} ->
        Logger.error("People: failed to read the clients of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  @doc false
  def free_clients(clients, person) do
    taken = MapSet.new(person.client_parts, & &1.client_id)
    Enum.reject(clients, &MapSet.member?(taken, &1.id))
  end

  defp update_person(socket, attrs, field) do
    person = socket.assigns.person

    case People.update(person, socket.assigns.current_user, attrs) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(:person, updated)
         |> assign(:page_title, updated.name)
         |> assign(:access, access_of(socket.assigns.tenant_id, updated))
         |> assign(:last_change, People.last_change(updated))
         |> saved()}

      {:error, error} ->
        Logger.error("People: failed to update #{field} of #{person.id}: #{inspect(error)}")

        value =
          case Map.fetch(@text_fields, field) do
            {:ok, key} -> Map.get(person, key)
            :error -> nil
          end

        {:noreply,
         socket
         |> refused(field, value)
         |> put_flash(:error, "Not saved: " <> People.refusal(error))}
    end
  end

  # ── data ────────────────────────────────────────────────────────────

  # The tab an address asks for, else About. An address from before Files
  # was named Documents (`?tab=files`) opens Documents.
  defp asked_tab("files"), do: "documents"
  defp asked_tab(tab) when tab in @tabs, do: tab
  defp asked_tab(_tab), do: "about"

  defp reload(socket), do: load_person(socket, socket.assigns.person.id)

  # The requests the person asked for or is building, and those on a
  # system they have a part in; and what the Conversation and Documents tabs
  # count (plan 072 phases 3 and 4).
  defp load_work(socket) do
    %{tenant_id: tenant_id, current_user: actor, person: person} = socket.assigns
    alias Alternera.Intakes.Submissions

    own =
      if person.user_id,
        do: [%{requester_id: person.user_id}, %{assignee_id: person.user_id}],
        else: []

    on_systems = Enum.map(person.roles, &%{system_id: &1.external_system_id})

    requests =
      (own ++ on_systems)
      |> Enum.flat_map(fn filter ->
        case Submissions.list(tenant_id, actor, filter) do
          {:ok, requests} ->
            requests

          {:error, error} ->
            Logger.error(
              "People: failed to list requests #{inspect(filter)} for #{person.id}: #{inspect(error)}"
            )

            []
        end
      end)
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})

    socket
    |> assign(:requests, requests)
    |> assign(
      :task_count,
      Tasks.open_count(tenant_id, actor, %{person: {person.id, person.user_id}})
    )
    |> assign(
      :counts,
      Threads.counts(tenant_id, actor, {:person, person.id})
    )
    |> assign_waiting()
  end

  # What waits on the person and when they were last heard from.
  defp assign_waiting(socket) do
    %{tenant_id: tenant_id, current_user: actor, person: person} = socket.assigns

    socket
    |> assign(:waiting, Map.get(Waiting.on(tenant_id, actor, [person]), person.id, []))
    |> assign(:heard, Map.get(Waiting.last_heard(tenant_id, actor, [person]), person.id))
  end

  defp load_person(%{assigns: %{tenant_id: nil}} = socket, _id) do
    socket
    |> put_flash(:error, "Choose a tenant to see its people.")
    |> push_navigate(to: "/people")
  end

  defp load_person(socket, id) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    with {:ok, %Person{} = person} <- People.get(tenant_id, actor, id),
         {:ok, people} <- People.list(tenant_id, actor),
         {:ok, systems} <- Systems.list(tenant_id, actor) do
      socket
      |> assign(:person, person)
      |> assign(:people, Enum.reject(people, &(&1.id == person.id)))
      |> assign(:systems, systems)
      |> assign(:clients, clients(tenant_id, actor))
      |> assign(:page_title, person.name)
      |> assign(:access, access_of(tenant_id, person))
      |> assign_login(tenant_id, person)
      |> assign(:members, members(tenant_id))
      |> assign(:last_change, People.last_change(person))
      |> load_work()
    else
      {:ok, nil} ->
        Logger.warning("People: no person #{inspect(id)} in tenant #{tenant_id}")
        not_found(socket, "Nobody with that id in this tenant.")

      {:error, error} ->
        Logger.error(
          "People: failed to read person #{inspect(id)} in #{tenant_id}: #{inspect(error)}"
        )

        not_found(socket, "The person could not be read: " <> ErrorMessage.human(error))
    end
  end

  defp assign_login(socket, tenant_id, person) do
    case GuestLogins.of_person(tenant_id, person.id) do
      nil ->
        assign(socket, login: nil, devices: 0, only_here: false)

      login ->
        assign(socket,
          login: login,
          devices: GuestLogins.devices(login.user_id),
          only_here: GuestLogins.only_here?(login)
        )
    end
  end

  defp access_of(tenant_id, person),
    do: Map.get(People.access(tenant_id, [person]), person.id, :none)

  # The tenant's members, for linking a person to a login they already
  # have. Read as the system: a list of who can be picked, nothing more.
  defp members(tenant_id) do
    UserTenantMembership
    |> Ash.Query.filter(tenant_id == ^tenant_id and disabled == false)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        memberships
        |> Enum.map(& &1.user)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&to_string(&1.email))

      {:error, error} ->
        Logger.error("People: failed to read the members of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp not_found(socket, message) do
    socket
    |> assign(:person, nil)
    |> put_flash(:error, message)
    |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/people"))
  end

  defp page_href(socket, tab) do
    params = if tab == "about", do: %{}, else: %{"tab" => tab}

    SystemsComponents.href(
      socket.assigns.tenant_query,
      "/people/#{socket.assigns.person.id}",
      params
    )
  end

  defp role_form, do: to_form(%{"system" => "", "part" => "is_told"}, as: :role)

  # ── view helpers ────────────────────────────────────────────────────

  @doc "How a guest signs in, in words."
  def sign_in_words(:password), do: "Signs in with a password"
  def sign_in_words(:own), do: "Signs in with the login they already had"
  def sign_in_words(_link), do: "Signs in with a link by mail"

  @doc ~s("today at 08:02", "yesterday at 08:02" or "on 8 Dec".)
  def login_when(nil), do: "never"

  def login_when(%DateTime{} = at) do
    case Date.diff(Date.utc_today(), DateTime.to_date(at)) do
      0 -> "today at " <> Calendar.strftime(at, "%H:%M")
      1 -> "yesterday at " <> Calendar.strftime(at, "%H:%M")
      _ -> "on " <> Calendar.strftime(at, "%-d %b")
    end
  end

  @doc false
  def login_day(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b")
  def login_day(_), do: "-"

  @doc ~s(An event's time as the log shows it: "Today 08:12" or "8 Dec".)
  def event_when(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} ->
        if DateTime.to_date(at) == Date.utc_today(),
          do: "Today " <> Calendar.strftime(at, "%H:%M"),
          else: Calendar.strftime(at, "%-d %b")

      _ ->
        iso
    end
  end

  def event_when(_), do: ""

  @doc ~s(The "will not see" list as one sentence: "Other systems, pipelines ... and Admin.")
  def hidden_line([]), do: "Settings and Admin."

  def hidden_line([first | rest]) do
    lowered =
      Enum.map(rest, fn line ->
        String.downcase(String.first(line)) <> String.slice(line, 1..-1//1)
      end)

    Enum.join([first | lowered], ", ") <> ", Settings and Admin."
  end

  @doc "How many devices a guest is signed in on, in words."
  def devices_words(0), do: "not signed in now"
  def devices_words(1), do: "signed in on 1 device"
  def devices_words(count), do: "signed in on #{count} devices"

  @doc false
  def systems_count(person) do
    n = person.roles |> Enum.reject(&(&1.part == :outside_contact)) |> length()
    "#{n} #{if n == 1, do: "system", else: "systems"}"
  end

  @doc false
  def mail_to(%Swoosh.Email{to: [{_name, address} | _]}), do: address
  def mail_to(_mail), do: ""

  @doc "Why an invitation cannot be sent now, or nil."
  def invite_blocked do
    if not Alternera.Licensing.feature_enabled?(:multi_user),
      do: "A login for someone other than the admin needs the licence."
  end

  @doc false
  def invite_possible?, do: invite_blocked() == nil

  @doc false
  def free_systems(systems, person) do
    taken = MapSet.new(person.roles, & &1.external_system_id)
    Enum.reject(systems, &MapSet.member?(taken, &1.id))
  end

  @doc false
  def decides_about(person) do
    person.roles |> Enum.filter(&(&1.part == :decides)) |> Enum.map(& &1.external_system.name)
  end

  @doc """
  What a login would show the person, from their parts: `{sees, does_not_see}`.
  Deciding about or looking after a system shows all of it; being told shows
  its page and open alerts; an outside contact is reached by mail only.
  """
  def sees(person, access) do
    if access == :admin do
      {["Every system, its traffic, requests and alerts", "Pipelines, their steps and settings"],
       []}
    else
      seen =
        Enum.flat_map(person.roles, fn role ->
          name = role.external_system.name

          case role.part do
            part when part in [:decides, :looks_after] ->
              [
                "#{name}: its page, traffic, alerts and history",
                "Requests that name #{name}, with their files",
                "Tasks and questions about #{name}"
              ]

            :is_told ->
              ["#{name}: its page and its open alerts"]

            :outside_contact ->
              []
          end
        end) ++
          Enum.map(
            person.client_parts,
            &"The client #{&1.client.display_name}: its keys, what it has used of its plan and the APIs it may call"
          )

      {seen,
       [
         "Other systems and their traffic",
         "Pipelines, their steps and their settings",
         "Recorded requests and responses",
         "Secrets, certificates and sign-in profiles",
         "Other people's requests"
       ]}
    end
  end

  @doc false
  def stands_in_options(people), do: [{"", "Nobody"} | Enum.map(people, &{&1.id, &1.name})]

  # Someone who can already sign in opens the invitation signed in as
  # themselves; only a new account chooses a password through it.
  defp invitation_passed_on(person, login, url) do
    how =
      if GuestLogins.first_way_in?(login),
        do: "#{person.name} chooses a password when opening it",
        else: "#{person.name} signs in as they already do, then opens it"

    %{
      title: "The invitation for #{person.name}",
      url: url,
      note:
        "Mail is not set up, so nothing was sent. Pass the address on to #{person.name} yourself: it works for 7 days, and #{how}. It is shown only now."
    }
  end
end
