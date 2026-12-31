defmodule AlterneraWeb.WorkLive do
  @moduledoc """
  The Requests and Tasks tabs of the Specs section, `/work` (plan 072): the
  requests (`Alternera.Intakes.Intake`) of the tenant and the tasks of
  their work, on two tabs, **Requests** and **Tasks** (`?list=tasks`),
  beside **Specs** (`/specs`, `SpecsLive`) in one tab bar
  (`SpecsLive.Components.section_tabs/1`). Laid out as Pipelines and Tests
  are: a title with **Request types** (tenant admins and developers), the tab
  strip with
  counts, a filter panel, and the list.

  **Requests** groups the requests by who they wait for (you, someone
  else, being built, done) with the next step of each; **Tasks** is the
  one task list for people and the assistant (`Live.Components.TasksPanel`).

  The filter (`WorkLive.Filter`: search, whose, state, type, system and
  wanted by; the Tasks tab drops type) is kept in the address and narrows
  the requests in the database and the tasks in memory; the sidebar's quick
  filters (`Filter.quick/3`) set the same filters, each counted within the
  others; **New request** in its actions opens the start screen, and on Tasks **New task** opens the task form.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.QuickFilters, only: [in_use: 3, quick_filters: 1]
  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.GoingLive
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Work.Tasks
  alias AlterneraWeb.SpecsLive.Components, as: SpecsComponents
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.WorkLive.Filter

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Requests")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_build,
       SystemsComponents.can_build?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:list, "requests")
     |> assign(:filters, Filter.empty())
     |> assign(:loaded, false)
     |> assign(:requests, [])
     |> assign(:request_total, 0)
     |> assign(:request_open, 0)
     |> assign(:going_live, %{})
     |> assign(:request_quick_counts, %{})
     |> assign(:tasks, [])
     |> assign(:spec_count, nil)
     |> assign(:types, [])
     |> assign(:systems, [])
     |> assign(:tasks_by_request, %{})
     |> assign(:agent, %{})
     |> assign(:load_error, nil)
     |> assign(:list_error, nil)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    list = if params["list"] == "tasks", do: "tasks", else: "requests"

    filters = Filter.from_params(params, list)
    changed? = filters != socket.assigns.filters or not socket.assigns.loaded

    socket =
      socket
      |> assign(:page_title, list_title(list))
      |> assign(list: list, filters: filters, open_task: params["task"], page_uri: uri)
      |> then(&if(&1.assigns.loaded, do: &1, else: load(&1)))

    {:noreply, if(changed?, do: load_requests(socket), else: socket)}
  end

  @impl true
  def handle_event("list_tab", %{"tab" => "specs"}, socket) do
    to = SpecsComponents.tab_path(socket.assigns.tenant_query, "specs")
    {:noreply, push_navigate(socket, to: to)}
  end

  def handle_event("list_tab", %{"tab" => tab}, socket),
    do: {:noreply, patch(socket, socket.assigns.filters, tab)}

  def handle_event("filters", %{"filters" => filters}, socket),
    do: {:noreply, patch(socket, filters, socket.assigns.list)}

  def handle_event("show_only", %{"kind" => kind}, socket) do
    %{filters: filters, list: list} = socket.assigns
    {:noreply, patch(socket, Filter.quick(filters, kind, list), list)}
  end

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, patch(socket, Filter.empty(), socket.assigns.list)}

  def handle_event("refresh", _params, socket),
    do: {:noreply, socket |> load() |> load_requests()}

  @impl true
  def handle_info({:tasks_changed, _scope}, socket),
    do: {:noreply, socket |> load() |> load_requests()}

  defp patch(socket, filters, list) do
    list = if list == "tasks", do: "tasks", else: "requests"

    # Only what the tab offers: a State of the other tab, or a Type on Tasks,
    # would narrow the list with nothing in the panel to show it.
    query = filters |> Filter.from_params(list) |> Filter.to_query(list)

    push_patch(socket, to: SystemsComponents.href(socket.assigns.tenant_query, "/work", query))
  end

  # What the filter does not change: the tasks (not capped, narrowed in
  # memory) and the choices of the Type and System fields.
  defp load(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with {:ok, tasks} <- Tasks.list(tenant_id, user, %{}),
         {:ok, types} <- Types.list(tenant_id, user, include_archived: true),
         {:ok, systems} <- system_names(tenant_id, user) do
      open_tasks = Enum.reject(tasks, &(&1.state == :done))

      socket
      |> assign(tasks: tasks, types: types, systems: systems, loaded: true, load_error: nil)
      |> assign(:spec_count, SpecsComponents.spec_count(tenant_id, user))
      |> assign(:tasks_by_request, Enum.group_by(tasks, & &1.intake_id))
      |> assign(:agent, Tasks.agent_minutes(tenant_id, open_tasks))
    else
      {:error, error} ->
        Logger.error(
          "Work: failed to read the tasks, types or systems of #{tenant_id}: #{inspect(error)}"
        )

        assign(socket,
          tasks: [],
          tasks_by_request: %{},
          agent: %{},
          loaded: true,
          load_error:
            "The tasks, request types or systems could not be read, so the counts, next steps and choices here may be wrong."
        )
    end
  end

  # The requests the filter keeps, read with it (so the list's cap applies
  # after it), and the counts under the Whose choice alone.
  defp load_requests(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load_requests(socket) do
    %{tenant_id: tenant_id, current_user: user, filters: filters} = socket.assigns
    ctx = context(socket.assigns)
    whose = Filter.request_filters(filters, ctx, true)

    with {:ok, requests} <-
           Submissions.list(tenant_id, user, Filter.request_filters(filters, ctx)),
         {:ok, total} <- Submissions.count(tenant_id, user, whose),
         {:ok, open} <- Submissions.count(tenant_id, user, Map.put(whose, :status, "open")),
         {:ok, quick_counts} <- request_quick_counts(tenant_id, user, filters, ctx) do
      requests = Submissions.with_moves(requests, user, tenant_id)

      assign(socket,
        requests: requests,
        going_live: GoingLive.waiting(tenant_id, Enum.filter(requests, &Filter.settled?/1)),
        request_total: total,
        request_open: open,
        request_quick_counts: quick_counts,
        list_error: nil
      )
    else
      {:error, error} ->
        Logger.error("Work: failed to list the requests of #{tenant_id}: #{inspect(error)}")

        assign(socket,
          requests: [],
          going_live: %{},
          request_total: 0,
          request_open: 0,
          request_quick_counts: %{},
          list_error: "The work could not be read."
        )
    end
  end

  # How many requests each quick filter leaves, within the other filters.
  defp request_quick_counts(tenant_id, user, filters, ctx) do
    Enum.reduce_while(Filter.quick_kinds("requests"), {:ok, %{}}, fn kind, {:ok, counts} ->
      query = filters |> Filter.quick(kind, "requests") |> Filter.request_filters(ctx)

      case Submissions.count(tenant_id, user, query) do
        {:ok, count} -> {:cont, {:ok, Map.put(counts, kind, count)}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp quick_counts(%{list: "tasks", load_error: error}) when error != nil, do: %{}

  defp quick_counts(%{list: "tasks"} = assigns) do
    %{tasks: tasks, filters: filters, current_user: user} = assigns

    Map.new(Filter.quick_kinds("tasks"), fn kind ->
      {kind, tasks |> Filter.keep_tasks(Filter.quick(filters, kind, "tasks"), user) |> length()}
    end)
  end

  defp quick_counts(assigns), do: assigns.request_quick_counts

  # The whole list is only your own until Whose says Everyone's.
  defp all_label(%{"whose" => "everyone"}, list), do: "All #{list}"
  defp all_label(_filters, _list), do: "All of mine"

  # The tenant's systems, id and name, for the System filter.
  defp system_names(tenant_id, user) do
    ExternalSystem
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
  end

  defp context(assigns),
    do: %{
      user: assigns.current_user,
      can_build: assigns.can_build,
      today: Date.utc_today()
    }

  defp groups(requests, ctx) do
    grouped = Enum.group_by(requests, &Filter.waiting(&1, ctx))

    [
      {"Waiting for you", Map.get(grouped, :you, [])},
      {"Waiting for someone else", Map.get(grouped, :others, [])},
      {"Being built", Map.get(grouped, :building, [])},
      {"Built or declined", Map.get(grouped, :closed, [])}
    ]
    |> Enum.reject(fn {_label, list} -> list == [] end)
  end

  defp next_step(request, user, tasks, agent, going_live) do
    requester = person_name(request.requester, "the requester")

    case request.status do
      :draft ->
        if request.requester_id == user.id,
          do: "Finish it and submit",
          else: "#{requester} is writing it"

      :submitted ->
        "Check it · submitted #{ago(request.submitted_at)}"

      :approved ->
        "Start building"

      :in_progress ->
        in_progress(Submissions.sent_back(request), tasks, agent)

      :built ->
        built(request, user, requester, going_live[request.id])

      :declined ->
        "Declined"
    end
  end

  defp in_progress(nil, tasks, agent), do: building(tasks, agent)
  defp in_progress(event, [], _agent), do: not_working(event)

  defp in_progress(event, tasks, agent),
    do: not_working(event) <> " · " <> building(tasks, agent)

  defp not_working(event), do: "Version #{event.details["sent_back"]} doesn't work: fix it"

  # The request page's Next step in a few words: confirmed, then live.
  defp built(request, user, requester, going) do
    cond do
      Filter.not_built?(request) -> "Bring it up to date"
      Filter.settled?(request) and going == :waiting -> "Make it live with a release"
      Filter.settled?(request) and going == :unknown -> "What is live could not be read"
      Filter.settled?(request) -> "Nothing: it is up to date"
      request.requester_id == user.id -> "Try it and say whether it works"
      true -> "#{requester} says whether it works"
    end
  end

  defp building([], _agent), do: "Add the tasks"

  defp building(tasks, _agent) do
    done = Enum.count(tasks, &(&1.state == :done))
    working = Enum.count(tasks, &(&1.for_assistant and &1.state == :working))
    base = "#{done} of #{length(tasks)} tasks done"
    if working > 0, do: base <> " · the assistant is working on #{working}", else: base
  end

  defp ago(nil), do: "a while ago"

  defp ago(at) do
    minutes = div(DateTime.diff(DateTime.utc_now(), at, :second), 60)

    cond do
      minutes < 2 -> "just now"
      minutes < 60 -> "#{minutes} minutes ago"
      minutes < 120 -> "an hour ago"
      minutes < 24 * 60 -> "#{div(minutes, 60)} hours ago"
      minutes < 48 * 60 -> "yesterday"
      true -> "#{div(minutes, 24 * 60)} days ago"
    end
  end

  defp wanted_by(request) do
    case Map.get(request.answers || %{}, "desired_date") do
      text when is_binary(text) and text != "" -> day(text)
      _ -> "No date"
    end
  end

  defp list_title("tasks"), do: "Tasks"
  defp list_title(_requests), do: "Requests"

  # The open tasks the Tasks tab counts: those of whom the filter names.
  defp open_mine(tasks, filters, user),
    do: tasks |> Filter.whose_tasks(filters, user) |> Enum.count(&(&1.state != :done))

  @impl true
  def render(assigns) do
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
      current_uri={SystemsComponents.href(@tenant_query, "/work")}
      active_section={:specs}
    >
      <:heading>
        <.page_heading title={list_title(@list)}>
          <.help_link :if={@list != "tasks"} topic={:requests} />
          <.help_link :if={@list == "tasks"} topic={:tasks} />
        </.page_heading>
      </:heading>
      <:lede>
        <p :if={@list != "tasks"}>
          What people have asked for, and who each request is waiting for.
        </p>
        <p :if={@list == "tasks"}>What there is to do, who does it, and what each task is about.</p>
      </:lede>
      <:sections title="Specs" foldable>
        <SpecsComponents.section_tabs
          active={@list}
          specs={@spec_count}
          requests={@request_open}
          tasks={open_mine(@tasks, @filters, @current_user)}
        />
        <% counts = quick_counts(assigns) %>
        <.quick_filters
          id="work-quick"
          label={"Show " <> @list}
          active={in_use(@filters, Filter.quick_kinds(@list), &Filter.quick(&1, &2, @list))}
        >
          <:filter
            id="all"
            label={all_label(@filters, @list)}
            icon="hero-list-bullet"
            count={counts["all"]}
          />
          <:filter
            :if={@list != "tasks"}
            id="waiting"
            label="Waiting for me"
            icon="hero-hand-raised"
            about="requests whose next step is yours"
            count={counts["waiting"]}
            disabled={counts["waiting"] == 0}
          />
          <:filter
            id="open"
            label="Open"
            icon="hero-inbox"
            about={
              if @list == "tasks",
                do: "tasks that are not done",
                else: "requests that are not built or declined"
            }
            count={counts["open"]}
            disabled={counts["open"] == 0}
          />
          <:filter
            id="overdue"
            label="Overdue"
            icon="hero-clock"
            tone={:failing}
            about="open, with a date that has passed"
            count={counts["overdue"]}
            disabled={counts["overdue"] == 0}
          />
          <:filter
            :if={@list == "tasks"}
            id="waiting"
            label="Waiting"
            icon="hero-pause-circle"
            about="tasks that wait for something"
            count={counts["waiting"]}
            disabled={counts["waiting"] == 0}
          />
        </.quick_filters>
      </:sections>
      <:actions>
        <.link
          :if={@can_build}
          id="request-types"
          navigate={SystemsComponents.href(@tenant_query, "/requests/types")}
          title="Request types"
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          <.icon name="hero-document-text" class="w-3.5 h-3.5" />
          <span class="alternera-bar-label ml-1">Request types</span>
        </.link>
        <%!-- On Tasks, New task opens the panel's own form (its open_add, as
          Add a task under the list does). --%>
        <button
          :if={@list == "tasks"}
          type="button"
          id="new-task"
          phx-click={JS.push("open_add", target: "#work-tasks")}
          title="New task"
          data-palette-action
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-plus" class="w-3.5 h-3.5" />
          <span class="alternera-bar-label ml-1">New task</span>
        </button>
        <.link
          :if={@list != "tasks"}
          id="new-request"
          navigate={SystemsComponents.href(@tenant_query, "/requests/new")}
          title="New request"
          data-palette-action
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-plus" class="w-3.5 h-3.5" />
          <span class="alternera-bar-label ml-1">New request</span>
        </.link>
      </:actions>
      <div id="work-page">
        <% ctx = context(assigns) %>
        <% kept =
          if @list == "tasks",
            do: Filter.keep_tasks(@tasks, @filters, @current_user, ctx.today),
            else: @requests %>
        <% options =
          if @list == "tasks",
            do: Filter.task_options(@systems),
            else: Filter.request_options(@types, @systems) %>
        <.alternera_filter_panel
          id="work-filters"
          active_filter_count={Filter.count(@filters)}
          displayed_count={length(kept)}
          total_count={if @list == "tasks", do: length(@tasks), else: @request_total}
          item_type={@list}
          filter_description={
            if @list == "tasks",
              do: "Filter tasks by whose, state and system",
              else: "Filter requests by whose, state, type and system"
          }
          clear_event="clear_filters"
          filter_event="filters"
          refresh_event="refresh"
          refresh_id="work-refresh"
        >
          <.alternera_filter_text_input
            label="Search"
            name="filters[q]"
            value={@filters["q"]}
            placeholder={
              if @list == "tasks",
                do: "Search by task, request or system",
                else: "Search by title or what is asked"
            }
            phx-debounce="200"
          />
          <.alternera_filter_select
            label="Whose"
            name="filters[whose]"
            value={@filters["whose"]}
            default="mine"
            options={options.whose}
          />
          <.alternera_filter_select
            label="State"
            name="filters[state]"
            value={@filters["state"]}
            prompt="All"
            options={options.states}
          />
          <.alternera_filter_select
            :if={@list == "requests"}
            label="Type"
            name="filters[type]"
            value={@filters["type"]}
            prompt="All"
            options={options.types}
          />
          <.alternera_filter_select
            label="System"
            name="filters[system]"
            value={@filters["system"]}
            prompt="All"
            options={options.systems}
          />
          <.alternera_filter_select
            label={if @list == "tasks", do: "Due", else: "Wanted by"}
            name="filters[wanted]"
            value={@filters["wanted"]}
            prompt="Any time"
            options={options.wanted}
          />
        </.alternera_filter_panel>

        <.callout :if={@load_error} kind={:error} id="work-load-error" class="mb-4">
          {@load_error}
        </.callout>

        <.callout :if={@list_error} kind={:error} id="work-list-error" class="mb-4">
          {@list_error}
        </.callout>

        <div
          :if={is_nil(@list_error) and @list == "requests"}
          class="alternera-card overflow-x-auto mb-6"
        >
          <table class="alternera-table" id="work-requests">
            <thead>
              <tr>
                <th>Request</th>
                <th>Asked by</th>
                <th>Wanted by</th>
                <th>State</th>
                <th>Next step</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={kept == []}>
                <td colspan="5" class="alternera-page-note" id="work-empty">
                  <%= cond do %>
                    <% @request_total == 0 and @filters["whose"] == "everyone" -> %>
                      No requests yet. New request starts one from a paragraph or a pasted mail.
                    <% Filter.count(@filters) > 0 -> %>
                      No request matches the filter.
                    <% true -> %>
                      Nothing of yours. Whose: Everyone's shows the whole tenant; New request starts one from a paragraph or a pasted mail.
                  <% end %>
                </td>
              </tr>
              <%= for {label, requests} <- groups(kept, ctx) do %>
                <tr class="alternera-row-group">
                  <td colspan="5">{label} · {length(requests)}</td>
                </tr>
                <tr :for={request <- requests} id={"request-row-#{request.id}"}>
                  <td>
                    <.link
                      class="font-medium text-blue-600 dark:text-blue-400 hover:underline"
                      navigate={SystemsComponents.href(@tenant_query, "/requests/#{request.id}")}
                    >
                      {request.title}
                    </.link>
                    <small class="block alternera-page-note">{request.intake_type.name}</small>
                  </td>
                  <td>
                    <span class="inline-flex items-center">
                      <.alternera_avatar for={request.requester} shape={:round} />
                      {person_name(request.requester, "Unknown")}
                    </span>
                  </td>
                  <td>{wanted_by(request)}</td>
                  <td>
                    <% {colour, words} = status_pill(request.status, request.build_number) %>
                    <span class={"alternera-pill alternera-pill-#{colour}"}>{words}</span>
                  </td>
                  <td>
                    {next_step(
                      request,
                      @current_user,
                      Map.get(@tasks_by_request, request.id, []),
                      @agent,
                      @going_live
                    )}
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>

        <.live_component
          :if={@list == "tasks"}
          module={AlterneraWeb.Live.Components.TasksPanel}
          id="work-tasks"
          scope={:all}
          open_task={@open_task}
          uri={@page_uri}
          layout={:list}
          filters={@filters}
          tenant_id={@tenant_id}
          tenant_query={@tenant_query}
          current_user={@current_user}
          can_admin={@can_build}
        />
      </div>
    </Layouts.app>
    """
  end
end
