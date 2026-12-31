defmodule AlterneraWeb.SpecsLive.Show do
  @moduledoc """
  One spec, `/specs/:id` (`Alternera.Specs`), laid out as a document in a
  centred container: the name and the summary, then a card with the counts
  and the features as features with their scenarios as lines. From the `xl`
  breakpoint up a side column that stays while the scenarios scroll has
  the systems that take part and what the spec is built with; below it
  those are a quiet line at the top of the card. Both are in the page
  (`takes_part/1` and `built_with/1` are drawn twice, under two id
  prefixes) and the breakpoint shows one.

  **Reading** is the default, for everyone. A scenario is its sentence
  after a mark: a quiet check when proven, else an icon of its own and the
  state in words. It opens in place to how it is understood (Given, When,
  Then), its open question and the pipeline tests that prove it. "Show
  only those" leaves the scenarios that are not proven. **History** shows
  the spec's history under the card, read when asked for.

  **Open requests** lists the requests that change this spec and are not
  built yet (`Alternera.Intakes.SpecChange.open_requests/3`, read as the
  user), each with its status, its first long answers and what it would
  change in the Landscape (`SpecChange.landscape_changes/1`, read only on
  that section). While there is one, the rail says so in every section
  ("Changes on the way"). They are read when the page is opened, on every
  change of its address and after each edit of the spec; nothing is
  subscribed to.

  **Edit** (for who may edit) is a mode held in the address, `?edit=1`, so
  a reload keeps it: only then are the name and summary edited in place
  and do the controls show (a feature's buttons, a scenario's edit, move
  and remove, the lists of links with their Link buttons, Add a feature,
  Delete). The address gets nobody into it who may not edit.

  Every member reads. A tenant admin or a developer
  (`SpecsLive.Components.can_edit?/3`) also edits, each edit through
  `Specs.Library`, which logs a refusal or a failure before it gives it
  back; the page shows it in the open dialog, or as a flash when none is
  open. Every unlink and every removal asks first in one confirmation
  dialog; unlinking a pipeline also lists the scenarios its tests come off
  (`Library.unlink_effect/5`). What a link dialog links (a pipeline, an
  API definition, a test) is picked by typing its name
  (`Alternera.Plugin.Editor.SuggestInput`), not from a select.

  **Landscape** is a request's Landscape, drawn with its components
  (`RequestLive.Components`): the picture, where a click selects a box or
  a chip and the rail shows it first (`picture_selection/1`); the systems
  as cards (`system_cards/1`), added and edited in a request's dialog
  (`add_system_modal/1`); the flows and the data in its tables and
  dialogs. What a spec has of its own comes last: Built with. A change
  to the request's Landscape belongs in those components, so that both
  pages get it.

  **Migrations** (`MigrationsLive.Section`) is there only for a tenant that
  has the feature: the integrations moved here from another platform for this
  spec.

  A refusal from the Library is shown as its own sentence
  (`SpecsLive.Components.page_message/1`). A feature's actions are buttons
  from the `md` breakpoint up and an Actions menu below it.

  Nothing is broadcast when a spec changes, so another session's edit
  shows on the next load.
  """

  use AlterneraWeb, :live_view

  require Logger

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]
  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.SpecsLive.Components

  alias Alternera.Intakes.FlowStates
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.SpecChange
  alias Alternera.Landscape.Avatar
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Specs.Library
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.LandscapeRows
  alias AlterneraWeb.MigrationsLive.Components, as: MigrationsComponents
  alias AlterneraWeb.RequestLive.Components, as: RequestComponents
  alias AlterneraWeb.SpecsLive.Choices
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @write_events ~w(inline_save open_delete delete_spec open_feature save_feature move_feature
    remove_feature open_scenario save_scenario move_scenario remove_scenario open_question
    save_question clear_question open_link save_link unlink confirm open_test save_test
    unlink_test add_line remove_line open_undo open_add open_edit add_flow add_data
    remove_flow remove_data add_system remove_system)

  # The page opens on the landscape, as a request does on its systems.
  @sections ~w(landscape features requests migrations history)
  @landing "landscape"

  @kinds %{"system" => :system, "pipeline" => :pipeline, "api_definition" => :api_definition}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Spec")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:can_edit, can_edit?(user, tenant_id, socket.assigns[:mount_memberships]))
     |> assign(:view, nil)
     |> assign(:flow_states, %{})
     |> assign(:open, MapSet.new())
     |> assign(:history, nil)
     |> assign(:migrations, MigrationsComponents.available?(tenant_id))
     |> assign(:open_requests, [])
     |> assign(:open_requests_error, false)
     |> assign(:request_changes, %{})
     |> assign(:pipelines, [])
     |> assign(:registry, nil)
     |> assign(:deciders, %{})
     |> assign(:picture_selected, nil)
     |> assign(:edit, false)
     |> assign(:only_unproven, false)
     |> assign(:section, @landing)
     |> close_modal()}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    wanted? = params["edit"] == "1"

    # The mode and the section are the address's, so a reload keeps them;
    # for someone who may not edit, the address changes nothing.
    if wanted? and not socket.assigns.can_edit do
      Logger.warning(
        "Specs: edit mode of #{id} refused for user #{socket.assigns.current_user.id}: neither a tenant admin nor a developer"
      )
    end

    section = if params["section"] in @sections, do: params["section"], else: @landing

    section =
      if section == "migrations" and not socket.assigns.migrations, do: @landing, else: section

    socket =
      socket
      |> assign(edit: wanted? and socket.assigns.can_edit, section: section, history: nil)
      |> load(id)

    {:noreply,
     socket
     |> with_history()
     |> with_open_requests()
     |> with_pipelines()
     |> with_flow_states()
     |> with_registry()
     |> with_scenario(params["scenario"])}
  end

  # `scenario` names one to open and bring into view (a test's link to what
  # it proves), once this render has drawn it.
  defp with_scenario(%{assigns: %{view: %{}, section: "features"}} = socket, id)
       when is_binary(id) do
    if find_scenario(socket.assigns.view, id),
      do:
        socket
        |> update(:open, &MapSet.put(&1, id))
        |> push_event("request:scroll_to", %{id: "scenario-#{id}"}),
      else: socket
  end

  defp with_scenario(socket, _none), do: socket

  # The requests on their way to this spec, read as the user: the menu's
  # count and the rail's card in every section. What each would change in
  # the Landscape is read only on their own section.
  defp with_open_requests(%{assigns: %{view: %{}}} = socket) do
    %{tenant_id: tenant_id, current_user: user, view: view, section: section} = socket.assigns

    case SpecChange.open_requests(tenant_id, user, view.spec.id) do
      {:ok, requests} ->
        changes =
          if section == "requests",
            do: Map.new(requests, &{&1.id, landscape_changes(&1)}),
            else: %{}

        assign(socket,
          open_requests: requests,
          open_requests_error: false,
          request_changes: changes
        )

      {:error, error} ->
        Logger.error(
          "Specs: failed to read the open requests of the spec #{view.spec.id}: #{inspect(error)}"
        )

        assign(socket, open_requests: [], open_requests_error: true, request_changes: %{})
    end
  end

  defp with_open_requests(socket), do: socket

  # What a request would change in the spec's Landscape, as the lines of
  # its card: `{:ok, [{word, kind, name}]}` (none when it changes
  # nothing), or `:error` when it could not be read.
  defp landscape_changes(request) do
    case SpecChange.landscape_changes(request) do
      {:ok, %{} = changes} ->
        {:ok,
         for {change, word} <- [added: "Added", changed: "Changed", removed: "Removed"],
             {part, kind} <- [systems: "System", flows: "Flow", data_rows: "Data row"],
             %{change: ^change, name: name} <- Map.fetch!(changes, part) do
           {word, kind, name}
         end}

      # The spec went between the two reads: nothing to change there.
      {:ok, nil} ->
        {:ok, []}

      {:error, error} ->
        Logger.error(
          "Specs: failed to read what the request #{request.id} changes in its spec: #{inspect(error)}"
        )

        :error
    end
  end

  # The tenant's systems and who decides about each, as a request's page
  # reads them: what a system's card says and what Add a system offers.
  # Read once, on the landscape.
  defp with_registry(%{assigns: %{view: %{}, section: "landscape", registry: nil}} = socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    registry =
      case Systems.list(tenant_id, user) do
        {:ok, systems} ->
          systems

        {:error, error} ->
          Logger.error("Specs: failed to list the systems of #{tenant_id}: #{inspect(error)}")
          []
      end

    deciders =
      case People.deciders(tenant_id, user) do
        {:ok, deciders} ->
          deciders

        {:error, error} ->
          Logger.error("Specs: failed to read the deciders of #{tenant_id}: #{inspect(error)}")
          %{}
      end

    assign(socket, registry: registry, deciders: deciders)
  end

  defp with_registry(socket), do: socket

  # The tenant's pipelines, `{id, name}`: what a flow's pipeline is named
  # by and picked from. Read once, on the landscape.
  defp with_pipelines(%{assigns: %{view: %{}, section: "landscape", pipelines: []}} = socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Choices.targets(tenant_id, user, :pipeline) do
      {:ok, choices} ->
        assign(socket, :pipelines, for({name, id} <- choices, do: {to_string(id), name}))

      {:error, message} ->
        # `Choices` logs the failed read.
        put_flash(socket, :error, message)
    end
  end

  defp with_pipelines(socket), do: socket

  # How far each flow has come, for the flow table and the picture's card.
  defp with_flow_states(%{assigns: %{view: %{flows: flows}, section: "landscape"}} = socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    assign(socket, :flow_states, FlowStates.read(tenant_id, user, flows))
  end

  defp with_flow_states(socket), do: socket

  # The history is read only on its section.
  defp with_history(%{assigns: %{view: %{}, section: "history"}} = socket),
    do: load_history(socket)

  defp with_history(socket), do: socket

  defp close_modal(socket) do
    assign(socket,
      modal: nil,
      form: to_form(%{}, as: :f),
      form_error: nil,
      choices: [],
      editing: nil,
      confirm: nil
    )
  end

  defp load(%{assigns: %{tenant_id: nil}} = socket, _id),
    do: not_found(socket, "There is no such spec.")

  defp load(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    # The Library logs a failed read.
    case Library.get(tenant_id, user, id) do
      {:ok, nil} ->
        Logger.warning("Specs: no spec #{inspect(id)} in tenant #{tenant_id}")
        not_found(socket, "There is no such spec in this tenant.")

      {:ok, view} ->
        socket |> assign(:view, view) |> assign(:page_title, view.spec.name)

      {:error, error} ->
        not_found(socket, "The spec could not be read: " <> page_message(error))
    end
  end

  defp reload(socket),
    do:
      socket
      |> load(socket.assigns.view.spec.id)
      |> with_history()
      |> with_open_requests()
      |> with_flow_states()

  defp load_history(socket) do
    %{tenant_id: tenant_id, current_user: user, view: view} = socket.assigns

    # The Library logs a failed read.
    case Library.history(tenant_id, user, view.spec.id) do
      {:ok, entries} ->
        assign(socket, :history, entries)

      {:error, error} ->
        put_flash(socket, :error, "The history could not be read: " <> page_message(error))
    end
  end

  defp not_found(socket, message) do
    socket
    |> assign(:view, nil)
    |> put_flash(:error, message)
    |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/specs"))
  end

  @impl true
  def handle_event("toggle_scenario", %{"id" => id}, socket) do
    open = socket.assigns.open

    {:noreply,
     assign(
       socket,
       :open,
       if(MapSet.member?(open, id), do: MapSet.delete(open, id), else: MapSet.put(open, id))
     )}
  end

  def handle_event("close_modal", _params, socket), do: {:noreply, close_modal(socket)}

  # Turned on in another section, it opens Features, where the scenarios are.
  def handle_event("toggle_filter", _params, socket) do
    socket = update(socket, :only_unproven, &(not &1))
    %{only_unproven: only?, section: section, edit: edit} = socket.assigns

    if only? and section != "features",
      do: {:noreply, push_patch(socket, to: page_path(socket.assigns, "features", edit))},
      else: {:noreply, socket}
  end

  # A section of the side menu: it goes into the address (`?section=`).
  def handle_event("section", %{"tab" => section}, %{assigns: %{view: %{}}} = socket)
      when section in @sections,
      do:
        {:noreply,
         push_patch(socket, to: page_path(socket.assigns, section, socket.assigns.edit))}

  # Edit and Done: the mode goes into the address (`?edit=1`).
  def handle_event("toggle_edit", _params, %{assigns: %{can_edit: true, view: %{}}} = socket) do
    %{section: section, edit: edit} = socket.assigns
    {:noreply, push_patch(socket, to: page_path(socket.assigns, section, not edit))}
  end

  def handle_event("toggle_edit", _params, socket) do
    Logger.warning(
      "Specs: edit mode refused for user #{socket.assigns.current_user.id}: neither a tenant admin nor a developer"
    )

    {:noreply, put_flash(socket, :error, "Only a tenant admin or a developer can change specs.")}
  end

  # A click on a box or chip of the picture selects it, as on a request's
  # picture; a second click on it, its close button or Escape lets go.
  def handle_event("select_on_picture", %{"id" => id} = params, socket) do
    case Picture.select_intent(params) do
      :toggle ->
        {:noreply,
         update(socket, :picture_selected, fn selected -> if selected == id, do: nil, else: id end)}

      :clear ->
        {:noreply, assign(socket, :picture_selected, nil)}

      :ignore ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_picture_selection", _params, socket),
    do: {:noreply, assign(socket, :picture_selected, nil)}

  def handle_event("change_form", %{"f" => params}, %{assigns: %{modal: :scenario}} = socket),
    do: {:noreply, assign(socket, :form, scenario_form(Map.put(params, "_checked", "true")))}

  def handle_event("change_form", %{"f" => params}, socket),
    do: {:noreply, assign(socket, :form, to_form(params, as: :f))}

  def handle_event(event, params, socket) when event in @write_events do
    cond do
      is_nil(socket.assigns.view) ->
        {:noreply, socket}

      socket.assigns.can_edit ->
        write_event(event, params, socket)

      true ->
        Logger.warning(
          "Specs: #{event} refused for user #{socket.assigns.current_user.id}: neither a tenant admin nor a developer"
        )

        {:noreply,
         put_flash(socket, :error, "Only a tenant admin or a developer can change specs.")}
    end
  end

  # ── the spec ───────────────────────────────────────────────────────

  defp write_event("inline_save", %{"field" => field, "value" => value}, socket)
       when field in ["name", "summary"] do
    spec = socket.assigns.view.spec
    key = String.to_existing_atom(field)
    value = if String.trim(value) == "" and key == :summary, do: nil, else: value

    case call(socket, :update, [spec.id, %{key => value}]) do
      {:ok, _spec} ->
        {:noreply, socket |> saved() |> reload()}

      {:error, error} ->
        {:noreply,
         socket
         |> refused(field, Map.get(spec, key))
         |> put_flash(:error, page_message(error))}
    end
  end

  defp write_event("inline_save", params, socket) do
    Logger.error("Specs: inline_save of an unknown field: #{inspect(params)}")
    {:noreply, socket}
  end

  defp write_event("open_delete", _params, socket),
    do: {:noreply, socket |> close_modal() |> assign(:modal, :delete)}

  defp write_event("delete_spec", _params, socket) do
    spec = socket.assigns.view.spec

    case call(socket, :delete, [spec.id]) do
      :ok ->
        {:noreply,
         socket
         |> assign(:view, nil)
         |> put_flash(:info, "#{spec.name} is deleted.")
         |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/specs"))}

      {:error, error} ->
        {:noreply, assign(socket, :form_error, page_message(error))}
    end
  end

  # ── features ───────────────────────────────────────────────────────

  defp write_event("open_feature", params, socket) do
    feature = params["feature"]

    {:noreply,
     socket
     |> close_modal()
     |> assign(
       modal: :feature,
       editing: feature,
       form: to_form(%{"name" => feature || ""}, as: :f)
     )}
  end

  defp write_event("save_feature", %{"f" => %{"name" => name}}, socket) do
    spec_id = socket.assigns.view.spec.id

    result =
      case socket.assigns.editing do
        nil -> call(socket, :add_feature, [spec_id, name])
        ^name -> {:ok, :unchanged}
        from -> call(socket, :rename_feature, [spec_id, from, name])
      end

    finish(result, socket)
  end

  defp write_event("move_feature", %{"feature" => feature, "dir" => dir}, socket) do
    spec = socket.assigns.view.spec

    case shifted(spec.features, feature, dir) do
      nil -> {:noreply, socket}
      names -> finish(call(socket, :reorder_features, [spec.id, names]), socket)
    end
  end

  # A feature with scenarios is not removed (the Library refuses it): the
  # dialog says so and offers only Cancel.
  defp write_event("remove_feature", %{"feature" => feature}, socket) do
    count = length(sibling_ids(socket.assigns.view, feature))

    confirm =
      if count == 0 do
        %{
          title: "Remove the feature #{feature}?",
          lead: "It has no scenarios, so nothing else goes with it.",
          action: "Remove"
        }
      else
        %{
          title: "The feature #{feature} cannot be removed yet",
          lead:
            "It has #{plural(count, "scenario")}. Move them to another feature or remove them first: a feature is removed only when it is empty.",
          action: nil
        }
      end

    {:noreply, ask(socket, {:remove_feature, feature}, confirm)}
  end

  # ── scenarios ──────────────────────────────────────────────────────

  defp write_event("open_scenario", %{"id" => id}, socket) do
    case find_scenario(socket.assigns.view, id) do
      nil ->
        {:noreply, gone(socket)}

      %{scenario: scenario} ->
        form = %{
          "feature" => scenario.feature,
          "text" => scenario.text,
          "given" => at_least_one(scenario.given),
          "when" => scenario.when || "",
          "then" => at_least_one(scenario.then),
          "question" => scenario.question || ""
        }

        {:noreply,
         socket
         |> close_modal()
         |> assign(modal: :scenario, editing: scenario.id, form: to_form(form, as: :f))}
    end
  end

  defp write_event("open_scenario", params, socket) do
    form = %{
      "feature" => params["feature"] || "",
      "text" => "",
      "given" => [""],
      "when" => "",
      "then" => [""],
      "question" => ""
    }

    {:noreply, socket |> close_modal() |> assign(modal: :scenario, form: to_form(form, as: :f))}
  end

  # A line more, or one less, in Given or Then: the form's own lines, not
  # saved until the form is.
  defp write_event("add_line", %{"field" => field}, socket) when field in ["given", "then"],
    do: {:noreply, update_lines(socket, field, &(&1 ++ [""]))}

  defp write_event("remove_line", %{"field" => field, "index" => index}, socket)
       when field in ["given", "then"] do
    index = String.to_integer(index)
    {:noreply, update_lines(socket, field, &at_least_one(List.delete_at(&1, index)))}
  end

  defp write_event("save_scenario", %{"f" => params}, socket) do
    attrs = %{
      text: params["text"],
      given: lines(params["given"]),
      when: blank_to_nil(params["when"]),
      then: lines(params["then"]),
      question: blank_to_nil(params["question"]),
      feature: params["feature"]
    }

    spec_id = socket.assigns.view.spec.id

    # One call each way, so nothing is half saved: the content, the
    # question and the feature go in together or not at all.
    result =
      cond do
        String.trim(params["text"] || "") == "" -> {:error, :no_sentence}
        socket.assigns.editing -> call(socket, :revise_scenario, [socket.assigns.editing, attrs])
        true -> call(socket, :add_scenario, [spec_id, attrs])
      end

    case result do
      {:error, error} -> {:noreply, scenario_refused(socket, params, error)}
      _saved -> finish(result, socket)
    end
  end

  defp write_event("move_scenario", %{"id" => id, "dir" => dir}, socket) do
    with %{scenario: scenario} <- find_scenario(socket.assigns.view, id),
         ids = sibling_ids(socket.assigns.view, scenario.feature),
         index when is_integer(index) <- moved_index(ids, id, dir) do
      finish(call(socket, :move_scenario, [id, nil, index]), socket)
    else
      _nowhere -> {:noreply, socket}
    end
  end

  defp write_event("remove_scenario", %{"id" => id}, socket) do
    case find_scenario(socket.assigns.view, id) do
      nil ->
        {:noreply, gone(socket)}

      %{scenario: scenario, tests: tests} ->
        links =
          case length(tests) do
            0 -> "No test is linked to it."
            count -> "Its #{plural(count, "test link")} go with it; the tests themselves stay."
          end

        confirm = %{
          title: "Remove this scenario?",
          quote: scenario.text,
          lead: "The sentence and what is written behind it are removed. " <> links,
          action: "Remove"
        }

        {:noreply, ask(socket, {:remove_scenario, id}, confirm)}
    end
  end

  defp write_event("open_question", %{"id" => id}, socket) do
    case find_scenario(socket.assigns.view, id) do
      nil ->
        {:noreply, gone(socket)}

      %{scenario: scenario} ->
        form = to_form(%{"question" => scenario.question || ""}, as: :f)

        {:noreply,
         socket |> close_modal() |> assign(modal: :question, editing: scenario.id, form: form)}
    end
  end

  defp write_event("save_question", %{"f" => %{"question" => question}}, socket) do
    id = socket.assigns.editing

    result =
      case blank_to_nil(question) do
        nil -> call(socket, :clear_question, [id])
        text -> call(socket, :set_question, [id, text])
      end

    finish(result, socket)
  end

  defp write_event("clear_question", %{"id" => id}, socket),
    do: finish(call(socket, :clear_question, [id]), socket)

  # ── links ──────────────────────────────────────────────────────────

  # A pipeline or an API definition is picked by its name. A system is
  # added in a request's own dialog (`add_system` below).
  defp write_event("open_link", %{"kind" => kind}, socket)
       when kind in ~w(pipeline api_definition) do
    kind = Map.fetch!(@kinds, kind)
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    {choices, error} =
      case Choices.targets(tenant_id, user, kind) do
        {:ok, choices} -> {offered(choices, linked(socket.assigns.view, kind)), nil}
        {:error, message} -> {[], message}
      end

    {:noreply,
     socket
     |> close_modal()
     |> assign(
       modal: {:link, kind},
       choices: choices,
       form: to_form(%{"target" => ""}, as: :f),
       form_error: error
     )}
  end

  defp write_event("save_link", %{"f" => params}, %{assigns: %{modal: {:link, kind}}} = socket) do
    case pick(socket.assigns.choices, params["target"], kind_words(kind)) do
      {:ok, target} ->
        finish(call(socket, :link, [socket.assigns.view.spec.id, kind, target, []]), socket)

      {:error, message} ->
        {:noreply, assign(socket, form_error: message, form: to_form(params, as: :f))}
    end
  end

  # The request's dialog for a system (`RequestComponents.add_system_modal/1`):
  # with `index` the part of a system already there is changed, else the
  # system named (`RequestComponents.picked_system/2`) is added with its
  # part. `Library.link/6` does both.
  defp write_event("add_system", %{"index" => id, "system" => %{"role" => role}}, socket),
    do: link_system(socket, id, role)

  defp write_event("add_system", %{"system" => %{"role" => role} = system}, socket) do
    %{view: view, registry: registry} = socket.assigns

    case RequestComponents.picked_system(free_systems(view, registry), system["name"]) do
      {:ok, id} -> link_system(socket, id, role)
      {:error, message} -> {:noreply, assign(socket, :form_error, message)}
    end
  end

  # No part came with it (the dialog always sends one; a hand-made event
  # may not): the dialog stays open and says so.
  defp write_event("add_system", _params, socket),
    do: {:noreply, assign(socket, :form_error, "Pick the part it plays.")}

  # A card's bin: the unlink, which asks first.
  defp write_event("remove_system", %{"id" => id}, socket),
    do: write_event("unlink", %{"kind" => "system", "id" => id}, socket)

  # Every unlink asks first; a pipeline's also says which scenarios lose
  # tests (`Library.unlink_effect/5`).
  defp write_event("unlink", %{"kind" => kind, "id" => id}, socket)
       when is_map_key(@kinds, kind) do
    kind = Map.fetch!(@kinds, kind)
    view = socket.assigns.view
    name = link_name(view, kind, id)

    case call(socket, :unlink_effect, [view.spec.id, kind, id]) do
      {:ok, effect} ->
        confirm = %{
          title: "Unlink #{name} from this spec?",
          lead: unlink_lead(kind),
          warning: unlink_warning(name, effect),
          note: unlink_note(effect),
          effect: effect.scenarios,
          items: taken_rows(effect),
          action: "Unlink"
        }

        {:noreply, ask(socket, {:unlink, kind, id}, confirm)}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, page_message(error))}
    end
  end

  defp write_event("unlink_test", %{"scenario" => scenario_id, "test" => test_id}, socket) do
    with %{scenario: scenario, tests: tests} <- find_scenario(socket.assigns.view, scenario_id),
         %{} = test <- Enum.find(tests, &(&1.id == test_id)) do
      confirm = %{
        title: "Take #{test.name} off this scenario?",
        quote: scenario.text,
        lead:
          "The test no longer counts as proof of the scenario. The test itself is not changed and stays with its pipeline.",
        action: "Unlink"
      }

      {:noreply, ask(socket, {:unlink_test, scenario_id, test_id}, confirm)}
    else
      _gone -> {:noreply, gone(socket)}
    end
  end

  defp write_event("open_undo", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.history || [], &(&1.id == id)) do
      nil ->
        {:noreply, gone(socket)}

      entry ->
        confirm = %{
          title: "Undo this change?",
          lead:
            "What #{entry.who} changed is put back as it was before, as a new change by you. The changes after it stay. It is refused if what it changed was changed again since.",
          items: Enum.map(entry.changes, &put_back_words/1),
          action: "Undo"
        }

        {:noreply, ask(socket, {:undo, id}, confirm)}
    end
  end

  defp write_event(
         "confirm",
         _params,
         %{assigns: %{modal: :confirm, editing: {:undo, id}}} = socket
       ) do
    case call(socket, :undo, [socket.assigns.view.spec.id, id]) do
      {:ok, []} ->
        finish(:ok, socket)

      {:ok, notes} ->
        {:noreply, socket |> close_modal() |> put_flash(:info, Enum.join(notes, " ")) |> reload()}

      {:error, error} ->
        {:noreply, assign(socket, :form_error, "Not undone: " <> page_message(error))}
    end
  end

  defp write_event("confirm", _params, socket) do
    spec_id = socket.assigns.view.spec.id

    case socket.assigns.modal == :confirm && socket.assigns.editing do
      {:unlink, kind, id} ->
        finish(call(socket, :unlink, [spec_id, kind, id]), socket)

      {:unlink_test, scenario, test} ->
        finish(call(socket, :unlink_test, [scenario, test]), socket)

      {:remove_feature, feature} ->
        finish(call(socket, :remove_feature, [spec_id, feature]), socket)

      {:remove_scenario, id} ->
        finish(call(socket, :remove_scenario, [id]), socket)

      {:remove_row, function, id} ->
        finish(call(socket, function, [spec_id, id]), socket)

      _none ->
        {:noreply, close_modal(socket)}
    end
  end

  # ── flows and data rows ────────────────────────────────────────────

  # The request's dialogs: `editing` is the index of the row edited, as
  # the form sends it back, or nil for a new row.
  # A system's dialog opens the same way, `editing` then its id.
  defp write_event("open_add", %{"kind" => kind}, socket) when kind in ~w(system flow data),
    do: {:noreply, socket |> close_modal() |> assign(modal: {:row, kind})}

  defp write_event("open_edit", %{"kind" => kind, "at" => at}, socket)
       when kind in ~w(system flow data),
       do: {:noreply, socket |> close_modal() |> assign(modal: {:row, kind}, editing: at)}

  defp write_event("add_flow", %{"flow" => flow} = params, socket) do
    case LandscapeRows.added_flow(flow, socket.assigns.pipelines) do
      {:ok, %{"name" => _} = flow} ->
        save_row(socket, :put_flow, socket.assigns.view.flows, flow, params)

      {:ok, _nameless} ->
        {:noreply, assign(socket, :form_error, "Give the flow a name.")}

      {:error, message} ->
        {:noreply, assign(socket, :form_error, message)}
    end
  end

  defp write_event("add_data", %{"data" => row} = params, socket) do
    if String.trim(row["what"] || "") == "",
      do: {:noreply, assign(socket, :form_error, "Say what the data is.")},
      else: save_row(socket, :put_data_row, socket.assigns.view.data_rows, row, params)
  end

  defp write_event("remove_flow", %{"index" => index}, socket),
    do: ask_row(socket, :remove_flow, socket.assigns.view.flows, index, "flow", "name")

  defp write_event("remove_data", %{"index" => index}, socket),
    do:
      ask_row(socket, :remove_data_row, socket.assigns.view.data_rows, index, "data row", "what")

  defp write_event("open_test", %{"id" => id}, socket) do
    view = socket.assigns.view
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case find_scenario(view, id) do
      nil ->
        {:noreply, gone(socket)}

      %{scenario: scenario, tests: tests} ->
        pipelines =
          for %{exists?: true} = link <- view.pipelines, into: %{}, do: {link.id, link.name}

        taken = MapSet.new(tests, & &1.id)

        {choices, error} =
          case Choices.tests(tenant_id, user, pipelines) do
            {:ok, choices} ->
              {Enum.reject(choices, fn {_name, test_id} -> test_id in taken end), nil}

            {:error, message} ->
              {[], message}
          end

        {:noreply,
         socket
         |> close_modal()
         |> assign(
           modal: :test,
           editing: scenario.id,
           choices: choices,
           form: to_form(%{"test" => ""}, as: :f),
           form_error: error
         )}
    end
  end

  defp write_event("save_test", %{"f" => params}, socket) do
    case pick(socket.assigns.choices, params["test"], "test") do
      {:ok, test} ->
        finish(call(socket, :link_test, [socket.assigns.editing, test]), socket)

      {:error, message} ->
        {:noreply, assign(socket, form_error: message, form: to_form(params, as: :f))}
    end
  end

  defp write_event(event, params, socket) do
    Logger.error("Specs: #{event} with parameters it cannot use: #{inspect(params)}")
    {:noreply, socket}
  end

  # ── helpers ────────────────────────────────────────────────────────

  defp link_system(socket, id, role),
    do:
      finish(
        call(socket, :link, [socket.assigns.view.spec.id, :system, id, [role: role]]),
        socket
      )

  # A Library function as the acting user in the tenant.
  defp call(socket, function, args) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    apply(Library, function, [tenant_id, user | args])
  end

  # The end of an edit: the page read again and the dialog closed, or the
  # refusal in the open dialog (a flash when there is none).
  defp finish({:error, error}, socket) do
    message = page_message(error)

    if socket.assigns.modal,
      do: {:noreply, assign(socket, :form_error, message)},
      else: {:noreply, socket |> put_flash(:error, message) |> reload()}
  end

  defp finish(_done, socket), do: {:noreply, socket |> close_modal() |> saved() |> reload()}

  # A row from a dialog: a new one, or the one the form's index names,
  # replaced whole under its id.
  defp save_row(socket, function, rows, row, params) do
    row =
      case LandscapeRows.row_at(rows, params["index"]) do
        {_at, old} -> LandscapeRows.merge_row(old, row)
        nil -> row
      end

    finish(call(socket, function, [socket.assigns.view.spec.id, row]), socket)
  end

  defp ask_row(socket, function, rows, index, word, name_key) do
    case LandscapeRows.row_at(rows, index) do
      {_at, %{"id" => id} = row} ->
        confirm = %{
          title: "Remove the #{word} #{row[name_key]}?",
          lead: "It is removed from this spec. Nothing else is changed.",
          action: "Remove"
        }

        {:noreply, ask(socket, {:remove_row, function, id}, confirm)}

      _none ->
        Logger.warning("Specs: a removal named no #{word}: #{inspect(index)}")
        {:noreply, put_flash(socket, :error, "That #{word} is no longer there.")}
    end
  end

  # What an unlink takes along (`Specs.UnlinkEffect`): a pipeline its tests
  # on scenarios, a system the flows that name it and its data rows.
  defp unlink_warning(name, %{scenarios: [_ | _] = scenarios}),
    do: "Unlinking #{name} takes its tests off #{plural(length(scenarios), "scenario")}"

  defp unlink_warning(_name, %{flows: [], data: []}), do: nil

  defp unlink_warning(name, %{flows: flows, data: data}) do
    parts =
      [{flows, "flow"}, {data, "data row"}]
      |> Enum.reject(fn {rows, _word} -> rows == [] end)
      |> Enum.map_join(" and ", fn {rows, word} -> plural(length(rows), word) end)

    "Unlinking #{name} also removes #{parts}"
  end

  defp unlink_note(%{scenarios: [_ | _]}), do: "The tests themselves stay with the pipeline."
  defp unlink_note(_effect), do: "They name the system, so they go with its link."

  defp taken_rows(%{flows: flows, data: data}),
    do:
      Enum.map(flows, &"The flow #{&1.name} is removed.") ++
        Enum.map(data, &"The data row #{&1.what} is removed.")

  # Opens the one confirmation dialog: `pending` is what Confirm then does.
  defp ask(socket, pending, confirm) do
    confirm = Map.merge(%{quote: nil, warning: nil, note: nil, effect: [], items: []}, confirm)
    socket |> close_modal() |> assign(modal: :confirm, editing: pending, confirm: confirm)
  end

  # What was typed in a picker, as the id of the choice with that name (or
  # that id). The name is matched whole, in any case.
  defp pick(choices, typed, noun) do
    typed = String.trim(typed || "")
    folded = String.downcase(typed)

    exact = for {name, id} <- choices, name == typed or id == typed, do: id
    loose = for {name, id} <- choices, String.downcase(name) == folded, do: id

    case {typed, exact, loose} do
      {"", _exact, _loose} -> {:error, "Pick a #{noun}: type part of its name and choose it."}
      {_typed, [id | _], _loose} -> {:ok, id}
      {_typed, [], [id]} -> {:ok, id}
      {_typed, [], []} -> {:error, "No #{noun} that can be linked is named #{typed}."}
      {_typed, [], _several} -> {:error, "More than one #{noun} is named #{typed}."}
    end
  end

  defp unlink_lead(:system),
    do: "The system no longer takes part in this spec. The system itself is not changed."

  defp unlink_lead(:pipeline),
    do:
      "The spec no longer counts the pipeline as built for it. The pipeline itself is not changed."

  defp unlink_lead(:api_definition),
    do: "The spec no longer names the API definition. The API definition itself is not changed."

  defp link_name(view, kind, id) do
    case Enum.find(linked(view, kind), &(&1.id == id)) do
      nil -> "it"
      link -> link.name
    end
  end

  defp gone(socket),
    do: socket |> put_flash(:error, "That scenario is not there any more.") |> reload()

  # An edit of a scenario's words, then its move when the feature changed.
  defp find_scenario(view, id) do
    view.features
    |> Enum.flat_map(& &1.scenarios)
    |> Enum.find(&(&1.scenario.id == id))
  end

  defp sibling_ids(view, feature) do
    case Enum.find(view.features, &(&1.name == feature)) do
      nil -> []
      %{scenarios: scenarios} -> Enum.map(scenarios, & &1.scenario.id)
    end
  end

  defp moved_index(ids, id, dir) do
    index = Enum.find_index(ids, &(&1 == id))
    target = index && index + step(dir)
    if (target && target >= 0) and target < length(ids), do: target
  end

  # `names` with `name` one place up or down, or nil when it cannot move.
  defp shifted(names, name, dir) do
    case moved_index(names, name, dir) do
      nil -> nil
      target -> names |> List.delete(name) |> List.insert_at(target, name)
    end
  end

  defp step("up"), do: -1
  defp step(_down), do: 1

  defp linked(view, :system), do: view.participants
  defp linked(view, :pipeline), do: view.pipelines
  defp linked(view, :api_definition), do: view.api_definitions

  # What the link dialog offers: what is not linked yet.
  defp offered(choices, linked) do
    taken = MapSet.new(linked, & &1.id)
    Enum.reject(choices, fn {_name, id} -> id in taken end)
  end

  defp blank_to_nil(text) do
    case String.trim(text || "") do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp lines(lines) when is_list(lines),
    do: lines |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp lines(_none), do: []

  # Given and Then always show a line to write in.
  defp at_least_one([]), do: [""]
  defp at_least_one(lines), do: lines

  defp form_lines(form, field) do
    case form.params[field] do
      [_ | _] = lines -> lines
      _none -> [""]
    end
  end

  defp update_lines(socket, field, fun) do
    params = socket.assigns.form.params

    assign(
      socket,
      :form,
      scenario_form(Map.put(params, field, fun.(form_lines(socket.assigns.form, field))))
    )
  end

  # The scenario form with what is wrong under its fields: the sentence is
  # the only thing a scenario must have.
  defp scenario_form(params, errors \\ nil) do
    errors =
      errors ||
        if(String.trim(params["text"] || "") == "" and is_map_key(params, "_checked"),
          do: [text: {"Say what happens, in a sentence.", []}],
          else: []
        )

    to_form(params, as: :f, errors: errors, action: :validate)
  end

  # A refused save: under its field when the refusal names one of the
  # form's, else above the form.
  defp scenario_refused(socket, params, :no_sentence),
    do: assign(socket, form: scenario_form(Map.put(params, "_checked", "true")), form_error: nil)

  defp scenario_refused(socket, params, error) do
    case field_errors(error) do
      [] -> assign(socket, form: scenario_form(params, []), form_error: page_message(error))
      errors -> assign(socket, form: scenario_form(params, errors), form_error: nil)
    end
  end

  @scenario_fields ~w(text given when then question feature)a

  defp field_errors(%{errors: errors}) when is_list(errors) do
    named = for %{field: field} = error <- errors, field in @scenario_fields, do: error

    if length(named) == length(errors),
      do: Enum.map(named, &{&1.field, {page_message(&1), []}}),
      else: []
  end

  defp field_errors(_error), do: []

  # ── what the template asks ─────────────────────────────────────────

  defp href(tenant_query, base, params \\ %{}),
    do: SystemsComponents.href(tenant_query, base, params)

  defp kind_words(:system), do: "system"
  defp kind_words(:pipeline), do: "pipeline"
  defp kind_words(:api_definition), do: "API definition"

  defp link_title({:link, kind}), do: "Link #{article(kind)} #{kind_words(kind)}"
  defp link_title(_modal), do: "Link"

  defp article(:api_definition), do: "an"
  defp article(_kind), do: "a"

  defp link_kind({:link, kind}), do: kind
  defp link_kind(_modal), do: nil

  defp target_href(tenant_query, %{kind: :system, id: id}),
    do: href(tenant_query, "/systems/#{id}")

  defp target_href(tenant_query, %{kind: :pipeline, id: id}),
    do: href(tenant_query, "/pipelines/#{id}/flow")

  defp target_href(tenant_query, %{kind: :api_definition, id: id}),
    do: href(tenant_query, "/pipelines", %{"pipelines_tab" => "apis", "api_definition" => id})

  defp test_href(tenant_query, test),
    do: href(tenant_query, "/pipelines/#{test.pipeline_id}/flow", %{"pipeline_test" => test.id})

  # The rows of "How it is understood": Given, When, Then, a second and
  # later line of Given or Then labelled And.
  defp understood(scenario) do
    labelled("Given", scenario.given) ++
      labelled("When", List.wrap(scenario.when)) ++ labelled("Then", scenario.then)
  end

  defp labelled(_label, []), do: []
  defp labelled(label, [first | rest]), do: [{label, first} | Enum.map(rest, &{"And", &1})]

  attr :link, :map, required: true
  attr :tenant_query, :map, required: true

  defp linked_name(assigns) do
    ~H"""
    <.link
      :if={@link.exists?}
      class="alternera-row-link"
      navigate={target_href(@tenant_query, @link)}
    >
      {@link.name}
    </.link>
    <span :if={!@link.exists?}>{@link.name} <span class="alternera-page-note">(removed)</span></span>
    """
  end

  attr :kind, :atom, required: true
  attr :link, :map, required: true

  defp unlink_button(assigns) do
    ~H"""
    <button
      type="button"
      class="alternera-icon-btn"
      aria-label={"Unlink #{@link.name}"}
      title="Unlink"
      phx-click="unlink"
      phx-value-kind={@kind}
      phx-value-id={@link.id}
      data-action="unlink"
    >
      <.icon name="hero-x-mark" class="w-4 h-4" />
    </button>
    """
  end

  attr :index, :integer, required: true
  attr :feature, :map, required: true
  attr :count, :integer, required: true, doc: "how many features the spec has"

  # A feature's actions: buttons in its header row from `md` up, the same
  # actions in a menu below it, where the row has no room.
  defp feature_actions(assigns) do
    ~H"""
    <div class="hidden md:flex items-center gap-1.5" id={"spec-feature-#{@index}-buttons"}>
      <button
        type="button"
        id={"spec-feature-#{@index}-add-scenario"}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        phx-click="open_scenario"
        phx-value-feature={@feature.name}
      >
        <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> Add a scenario
      </button>
      <button
        :for={
          {action, event, dir, icon, label, disabled} <- [
            {"rename", "open_feature", nil, "hero-pencil", "Rename the feature", false},
            {"up", "move_feature", "up", "hero-arrow-up", "Move the feature up", @index == 0},
            {"down", "move_feature", "down", "hero-arrow-down", "Move the feature down",
             @index == @count - 1}
          ]
        }
        type="button"
        id={"spec-feature-#{@index}-#{action}"}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        phx-click={event}
        phx-value-feature={@feature.name}
        phx-value-dir={dir}
        disabled={disabled}
        aria-label={"#{label}: #{@feature.name}"}
        title={label}
      >
        <.icon name={icon} class="w-3.5 h-3.5" />
      </button>
      <button
        type="button"
        id={"spec-feature-#{@index}-remove"}
        class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
        phx-click="remove_feature"
        phx-value-feature={@feature.name}
        aria-label={"Remove the feature: #{@feature.name}"}
        title="Remove the feature"
      >
        <.icon name="hero-trash" class="w-3.5 h-3.5" />
      </button>
    </div>
    <.actions_menu
      id={"spec-feature-actions-#{@index}"}
      palette_scope={@feature.name}
      class="relative md:hidden"
    >
      <:group>
        <button
          type="button"
          class="alternera-menu-item"
          phx-click="open_scenario"
          phx-value-feature={@feature.name}
        >
          Add a scenario
        </button>
        <button
          type="button"
          class="alternera-menu-item"
          phx-click="open_feature"
          phx-value-feature={@feature.name}
        >
          Rename the feature
        </button>
        <button
          :if={@index > 0}
          type="button"
          class="alternera-menu-item"
          phx-click="move_feature"
          phx-value-feature={@feature.name}
          phx-value-dir="up"
        >
          Move the feature up
        </button>
        <button
          :if={@index < @count - 1}
          type="button"
          class="alternera-menu-item"
          phx-click="move_feature"
          phx-value-feature={@feature.name}
          phx-value-dir="down"
        >
          Move the feature down
        </button>
      </:group>
      <:group>
        <button
          type="button"
          class="alternera-menu-item alternera-menu-item-danger"
          phx-click="remove_feature"
          phx-value-feature={@feature.name}
        >
          Remove the feature
        </button>
      </:group>
    </.actions_menu>
    """
  end

  # What an undo does with one change of an entry.
  defp put_back_words(%{kind: kind} = change) do
    case kind do
      :scenario_added ->
        "The scenario \"#{change.after}\" is removed."

      :scenario_removed ->
        "The scenario \"#{change.before}\" comes back, without its links to tests."

      :scenario_reworded ->
        "The scenario reads \"#{change.before}\" again."

      :feature_added ->
        "The feature #{change.after} is removed."

      :feature_removed ->
        "The feature #{change.before} comes back."

      :feature_renamed ->
        "The feature #{change.after} is called #{change.before} again."

      :linked ->
        "#{change.data.name} is unlinked."

      :unlinked ->
        "#{change.data.name} is linked again."

      _other ->
        row_back_words(change)
    end
  end

  # A flow or a data row, by its name: an added one goes, a removed one
  # comes back, a changed one is as it was (its `what` names it already).
  defp row_back_words(%{kind: :role_changed} = change),
    do: "#{change.data.name} is #{change.before} again."

  defp row_back_words(%{kind: kind, what: what} = change) do
    cond do
      kind in [:flow_added, :data_row_added] -> "#{what} #{change.after}: it is removed again."
      kind in [:flow_removed, :data_row_removed] -> "#{what} #{change.before}: it is put back."
      true -> "#{what}: as it was before."
    end
  end

  defp history_day(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %Y, %H:%M")

  defp shown(scenarios, false), do: scenarios
  defp shown(scenarios, true), do: Enum.reject(scenarios, &(&1.proof == :proven))

  defp built_count(view), do: length(view.pipelines) + length(view.api_definitions)

  defp proven_of(%{scenarios: scenarios}),
    do: "#{Enum.count(scenarios, &(&1.proof == :proven))} of #{length(scenarios)}"

  defp changed_day(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %Y")
  defp changed_day(_none), do: "Not known"

  # A request's status pill, as the request pages draw it.
  attr :request, :map, required: true
  attr :id, :string, default: nil

  defp request_status(assigns) do
    {colour, words} = RequestComponents.status_pill(assigns.request.status)
    assigns = assign(assigns, colour: colour, words: words)

    ~H"""
    <span id={@id} class={"alternera-pill alternera-pill-#{@colour}"}>{@words}</span>
    """
  end

  # When a request began: a draft was started, anything later was
  # submitted.
  defp request_day(%{status: :draft, inserted_at: at}), do: "started #{changed_day(at)}"
  defp request_day(%{submitted_at: %DateTime{} = at}), do: "submitted #{changed_day(at)}"
  defp request_day(%{inserted_at: at}), do: "started #{changed_day(at)}"

  # What a request would still change in the spec's scenarios
  # (`ScenarioChanges.summary/1`, which reads nothing), as the lines of
  # its card: `words` ("Adds 4 scenarios, rewords 1", nil when it changes
  # none), the first five sentences as `{word, text}` and how many more
  # there are.
  @listed_scenarios 5

  defp feature_changes(request) do
    summary = ScenarioChanges.summary(request)

    parts =
      for {rows, verb} <- [
            {summary.added, "adds"},
            {summary.reworded, "rewords"},
            {summary.removed, "removes"}
          ],
          rows != [],
          do: {verb, length(rows)}

    lines =
      for {rows, word} <- [
            {summary.added, "Added"},
            {summary.reworded, "Reworded"},
            {summary.removed, "Removed"}
          ],
          text <- rows,
          do: {word, text}

    %{
      words: feature_words(parts),
      lines: Enum.take(lines, @listed_scenarios),
      more: max(length(lines) - @listed_scenarios, 0)
    }
  end

  # The first part names what is counted, the others only count.
  defp feature_words([]), do: nil

  defp feature_words([{verb, count} | rest]) do
    first = "#{String.capitalize(verb)} #{plural(count, "scenario")}"
    Enum.join([first | Enum.map(rest, fn {verb, count} -> "#{verb} #{count}" end)], ", ")
  end

  # The first two long answers that are filled in, in the order of the
  # request's form: `{key, label, text}`.
  defp long_answers(request) do
    for field <- RequestComponents.prose_fields(request),
        text = Map.get(request.answers, field["key"]),
        is_binary(text) and String.trim(text) != "" do
      {field["key"], field["label"], text}
    end
    |> Enum.take(2)
  end

  # The page's own address, with its section and mode.
  defp page_path(assigns, section, edit) do
    params = if section == @landing, do: %{}, else: %{"section" => section}
    params = if edit, do: Map.put(params, "edit", "1"), else: params
    href(assigns.tenant_query, "/specs/#{assigns.view.spec.id}", params)
  end

  # The spec's systems as a request's page has its own
  # (`RequestLive.Show.request_systems/3`): each with the registry's
  # record (nil for a system since deleted, or while the registry is not
  # read) and who decides about it. A system without a role is `other`.
  defp systems(view, registry, deciders) do
    by_id = Map.new(registry || [], &{to_string(&1.id), &1})

    for system <- view.systems do
      Map.merge(system, %{
        system: Map.get(by_id, system.id),
        owner: Map.get(deciders, system.id)
      })
    end
  end

  # The tenant's systems the spec does not have yet: what Add a system
  # offers.
  defp free_systems(view, registry) do
    taken = MapSet.new(view.systems, & &1.id)
    Enum.reject(registry || [], &(to_string(&1.id) in taken))
  end

  # What a click on the picture selected, for the rail's card
  # (`RequestComponents.picture_selection/1`): a system or a flow as on a
  # request, or, on the picture of a spec without flows, one of its
  # linked pipelines.
  defp selection(nil, _view, _systems, _tenant_query), do: nil

  defp selection("pipeline-" <> id, %{flows: []} = view, _systems, tenant_query) do
    case Enum.find(view.pipelines, &(to_string(&1.id) == id)) do
      nil ->
        nil

      pipeline ->
        %{
          kind: :pipeline,
          pipeline: pipeline,
          href: if(pipeline.exists?, do: target_href(tenant_query, pipeline))
        }
    end
  end

  defp selection(id, view, systems, _tenant_query),
    do: RequestComponents.picture_selected(id, systems, view.flows)

  # What `Picture.landscape/1` draws. With flows, the picture a request
  # draws from the same rows (`RequestComponents.picture/4`), its systems
  # as they are today rather than planned. Without flows nothing says which
  # system a pipeline reaches: the systems as boxes (the ones that send on
  # the left), the linked pipelines as chips in Alternera, and no lines.
  # A box or a chip is selected by a click, so none carries a link.
  defp picture(%{flows: []} = view, systems, _tenant_query) do
    node = fn system ->
      %{
        id: system.id,
        name: system.name,
        badge: initials(system.name),
        picture: system.system && Avatar.of(system.system),
        owners: Picture.owners_of(system.system),
        sub: RequestComponents.role_label(system.role),
        planned: false
      }
    end

    {left, right} = Enum.split_with(systems, &(&1.role in ~w(sends sends_receives)))

    chips =
      for pipeline <- view.pipelines do
        %{id: "pipeline-#{pipeline.id}", name: pipeline.name, planned: false, from: [], to: []}
      end

    %{
      left: Enum.map(left, node),
      middle_in: [],
      middle_out: [],
      right: Enum.map(right, node),
      flows: chips,
      label: "The systems and pipelines of #{view.spec.name}",
      lines?: false
    }
  end

  defp picture(view, systems, tenant_query) do
    label = "The systems of #{view.spec.name} and how data moves between them"

    picture =
      RequestComponents.picture(
        systems,
        view.flows,
        &href(tenant_query, "/systems/#{&1}"),
        label
      )

    # A spec says what happens today: its systems are not planned, and a
    # flow without a pipeline is not built rather than planned.
    today = fn nodes -> Enum.map(nodes, &Map.put(&1, :planned, false)) end
    chips = Enum.map(picture.flows, &Map.put(&1, :planned_word, "not built"))

    picture
    |> Map.merge(Map.new([:left, :middle_in, :middle_out, :right], &{&1, today.(picture[&1])}))
    |> Map.merge(%{
      flows: chips,
      lines?: true,
      label: "#{label}: #{picture.named} with a pipeline, #{picture.planned} not built"
    })
  end

  # The row a dialog edits: the one at the index it was opened with.
  defp row_edited(rows, index) do
    case LandscapeRows.row_at(rows, index) do
      {_at, row} -> row
      nil -> nil
    end
  end

  # A system's role in words, as a request says it.
  defp role_words(role), do: RequestComponents.role_label(role)
end
