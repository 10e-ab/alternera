defmodule AlterneraWeb.PeopleLive do
  @moduledoc """
  The People page, `/people` (the context module, `people-page.html`), the
  second view under Systems: who asks for integrations, who decides about
  and looks after the systems, and who has to be told. Most of them never
  log in.

  The list says, for each person or team, what they have a say about (their
  parts in systems, `Landscape.SystemRole`) and which login they have
  (`People.access/2`). "Waiting on them" and "Last heard from" fill once
  tasks and conversations exist (later phases of plan 072). A tenant admin
  adds people; everyone else reads.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.PeopleLive.Components

  alias Alternera.Conversations.Inbound
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Person
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Waiting
  alias AlterneraWeb.CollapsedParams
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
  on_mount AlterneraWeb.Components.ListTabs

  import AlterneraWeb.Components.ListTabs, only: [list_tabs: 1]

  @write_events ~w(new_person save_person add_seen ignore_seen)
  # The filter panel, collapsed, is in the address.
  @collapsed [filters_collapsed: "people_filters_collapsed"]

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "People")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:people, [])
     |> assign(:seen, [])
     |> assign(:access, %{})
     |> assign(:waiting, %{})
     |> assign(:heard, %{})
     |> assign(:system_count, 0)
     |> assign(:list_error, nil)
     |> assign(:who, "all")
     |> assign(:find, "")
     |> assign(:filters_collapsed, false)
     |> assign(:modal, nil)
     |> assign(:person_form, person_form())
     |> assign(:form_error, nil)
     |> load_people()}
  end

  @impl true
  def handle_params(params, uri, socket) do
    who = if params["who"] in ~w(in out login), do: params["who"], else: "all"
    find = if is_binary(params["find"]), do: params["find"], else: ""

    {:noreply,
     socket
     |> assign(who: who, find: find)
     |> CollapsedParams.assign_from(params, uri, @collapsed)}
  end

  @impl true
  # The search and Who are in the address.
  def handle_event("filters", %{"filters" => filters}, socket),
    do: {:noreply, patch(socket, filters["find"] || "", filters["who"] || "all")}

  def handle_event("clear_filters", _params, socket), do: {:noreply, patch(socket, "", "all")}

  def handle_event("toggle_filters", _params, socket),
    do: {:noreply, CollapsedParams.toggle(socket, :filters_collapsed, "people_filters_collapsed")}

  def handle_event("close_modal", _params, socket),
    do: {:noreply, assign(socket, modal: nil, form_error: nil)}

  def handle_event("change_person", %{"person" => params}, socket),
    do: {:noreply, assign(socket, :person_form, to_form(params, as: :person))}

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

  defp write_event("new_person", _params, socket),
    do:
      {:noreply, assign(socket, modal: :new_person, person_form: person_form(), form_error: nil)}

  defp write_event("save_person", %{"person" => params}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    attrs = %{
      name: String.trim(params["name"] || ""),
      kind: if(params["kind"] == "team", do: :team, else: :person),
      title: blank_nil(params["title"]),
      outside: params["outside"] == "true",
      organisation: blank_nil(params["organisation"]),
      email: blank_nil(params["email"])
    }

    case People.create(tenant_id, actor, attrs) do
      {:ok, person} ->
        {:noreply,
         socket
         |> assign(modal: nil, form_error: nil)
         |> push_navigate(
           to: SystemsComponents.href(socket.assigns.tenant_query, "/people/#{person.id}")
         )}

      {:error, error} ->
        Logger.error("People: failed to add a person in #{tenant_id}: #{inspect(error)}")

        {:noreply,
         assign(socket,
           form_error: People.refusal(error),
           person_form: to_form(params, as: :person)
         )}
    end
  end

  defp write_event(event, %{"id" => id}, socket) when event in ["add_seen", "ignore_seen"] do
    case Enum.find(socket.assigns.seen, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      seen ->
        result =
          if event == "add_seen",
            do: Inbound.add_person(seen, socket.assigns.current_user),
            else: Inbound.ignore(seen, socket.assigns.current_user)

        case {event, result} do
          {"add_seen", {:ok, person}} ->
            {:noreply,
             push_navigate(socket,
               to: SystemsComponents.href(socket.assigns.tenant_query, "/people/#{person.id}")
             )}

          {"ignore_seen", {:ok, _}} ->
            {:noreply,
             socket
             |> load_people()
             |> put_flash(:info, "#{seen.address} will not be listed again.")}

          {_, {:error, _error}} ->
            {:noreply, put_flash(socket, :error, "That could not be done.")}
        end
    end
  end

  defp blank_nil(nil), do: nil

  defp blank_nil(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp person_form,
    do:
      to_form(
        %{
          "name" => "",
          "kind" => "person",
          "title" => "",
          "outside" => "false",
          "organisation" => "",
          "email" => ""
        },
        as: :person
      )

  defp load_people(%{assigns: %{tenant_id: nil}} = socket),
    do: assign(socket, list_error: "Pick a tenant to see its people.")

  defp load_people(socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    with {:ok, people} <- People.list(tenant_id, actor),
         {:ok, systems} <- Systems.list(tenant_id, actor) do
      assign(socket,
        people: people,
        seen: seen_in_mail(tenant_id, actor),
        access: People.access(tenant_id, people),
        waiting: Waiting.on(tenant_id, actor, people),
        heard: Waiting.last_heard(tenant_id, actor, people),
        system_count: length(systems),
        list_error: nil
      )
    else
      {:error, error} ->
        Logger.error("People: failed to read the people of #{tenant_id}: #{inspect(error)}")
        assign(socket, people: [], list_error: "The people could not be read.")
    end
  end

  defp seen_in_mail(tenant_id, actor) do
    case Inbound.seen(tenant_id, actor) do
      {:ok, seen} ->
        seen

      {:error, error} ->
        Logger.error(
          "People: failed to read who was seen in mail in #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp patch(socket, find, who) do
    params =
      for {key, value} <- [{"find", find}, {"who", who}],
          value not in ["", "all"],
          do: {key, value}

    query = Map.merge(Map.new(params), CollapsedParams.query(socket.assigns, @collapsed))
    push_patch(socket, to: SystemsComponents.href(socket.assigns.tenant_query, "/people", query))
  end

  @doc false
  def rows(people, access, who, find) do
    needle = find |> String.trim() |> String.downcase()

    Enum.filter(people, &(who?(&1, who, access) && found?(&1, needle)))
  end

  defp who?(person, who, access) do
    case who do
      "in" -> not person.outside
      "out" -> person.outside
      "login" -> Map.get(access, person.id, :none) not in [:none, :invited]
      _ -> true
    end
  end

  defp found?(person, needle) do
    needle == "" or
      Enum.any?(
        [person.name, person.title, person.organisation, person.email],
        &(is_binary(&1) and String.contains?(String.downcase(&1), needle))
      )
  end

  @doc false
  def can_log_in(people, access),
    do: Enum.count(people, &(Map.get(access, &1.id, :none) not in [:none, :invited]))

  @doc false
  def kinds, do: Enum.map(Person.kinds(), &{if(&1 == :team, do: "A team", else: "A person"), &1})
end
