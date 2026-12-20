defmodule AlterneraWeb.WorkLive do
  @moduledoc """
  Work, `/work` (plan 072): the requests (`Alternera.Intakes.Intake`) of
  the tenant, newest first, filtered by Open, Mine and Everything and found
  by their words. Each row says its status, who asked, who builds it and
  what is still missing. New request opens the start screen; a tenant
  admin also reaches the request types.

  Requests and Tasks (phase 5, `builder-page.html`): **Requests** groups
  the requests by who they wait for (you, someone else, being built, done;
  a draft change you started and left untouched for two weeks waits for
  you) with the next step of each; **Tasks** is the one task list for people
  and the assistant (`Live.Components.TasksPanel`). **Mine** keeps what you
  asked for, build or were given; **Everyone's** shows the whole tenant.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions
  alias Alternera.Work.Tasks
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @open ~w(draft submitted approved in_progress)a

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Work")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:list, "requests")
     |> assign(:mine, true)
     |> assign(:find, "")
     |> assign(:requests, [])
     |> assign(:stale_drafts, MapSet.new())
     |> assign(:tasks_by_request, %{})
     |> assign(:task_count, 0)
     |> assign(:agent, %{})
     |> assign(:open_statuses, @open)
     |> assign(:list_error, nil)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    list = if params["list"] == "tasks", do: "tasks", else: "requests"
    mine = params["whose"] != "everyone"
    {:noreply, socket |> assign(list: list, mine: mine, open_task: params["task"]) |> load()}
  end

  @impl true
  def handle_event("find", %{"find" => text}, socket),
    do: {:noreply, socket |> assign(:find, text) |> load()}

  @impl true
  def handle_info({:tasks_changed, _scope}, socket), do: {:noreply, load(socket)}

  defp load(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user, find: find} = socket.assigns

    with {:ok, requests} <- Submissions.list(tenant_id, user, %{search: find}),
         {:ok, tasks} <- Tasks.list(tenant_id, user, %{}) do
      requests =
        if socket.assigns.mine,
          do:
            Enum.filter(
              requests,
              &(&1.requester_id == user.id or &1.assignee_id == user.id or
                  (socket.assigns.can_admin and is_nil(&1.assignee_id) and &1.status == :submitted))
            ),
          else: requests

      open_tasks = Enum.reject(tasks, &(&1.state == :done))

      socket
      |> assign(requests: requests, list_error: nil)
      |> assign(:stale_drafts, Versions.stale_drafts(tenant_id, user, user.id))
      |> assign(:tasks_by_request, Enum.group_by(tasks, & &1.intake_id))
      |> assign(:agent, Tasks.agent_minutes(tenant_id, open_tasks))
      |> assign(:task_count, count_tasks(open_tasks, socket.assigns.mine, user))
    else
      {:error, error} ->
        Logger.error("Work: failed to list the work of #{tenant_id}: #{inspect(error)}")
        assign(socket, requests: [], list_error: "The work could not be read.")
    end
  end

  defp count_tasks(tasks, false, _user), do: length(tasks)

  defp count_tasks(tasks, true, user),
    do:
      Enum.count(
        tasks,
        &(&1.assignee_user_id == user.id or (&1.for_assistant and &1.created_by_id == user.id))
      )

  # ---- Who a request waits for -------------------------------------------------

  # :you, :others, :building or :closed, for the user looking. A draft
  # change of theirs left untouched for two weeks waits for them.
  defp waiting(request, user, can_admin, stale) do
    builder? = request.assignee_id == user.id or (can_admin and is_nil(request.assignee_id))
    requester? = request.requester_id == user.id

    cond do
      MapSet.member?(stale, request.id) -> :you
      request.status == :built and not_built?(request) -> if(builder?, do: :you, else: :building)
      true -> waiting_for(request.status, builder?, requester?)
    end
  end

  # Built, and a version saved since that is not built yet.
  defp not_built?(request),
    do: request.status == :built and request.version > (request.built_version || 0)

  defp waiting_for(:draft, _builder?, requester?),
    do: if(requester?, do: :you, else: :others)

  defp waiting_for(:submitted, builder?, _requester?), do: if(builder?, do: :you, else: :others)
  defp waiting_for(:approved, builder?, _requester?), do: if(builder?, do: :you, else: :building)
  defp waiting_for(:in_progress, _builder?, _requester?), do: :building
  defp waiting_for(_status, _builder?, _requester?), do: :closed

  defp groups(requests, user, can_admin, stale) do
    grouped = Enum.group_by(requests, &waiting(&1, user, can_admin, stale))

    [
      {"Waiting for you", Map.get(grouped, :you, [])},
      {"Waiting for someone else", Map.get(grouped, :others, [])},
      {"Being built", Map.get(grouped, :building, [])},
      {"Built or declined", Map.get(grouped, :closed, [])}
    ]
    |> Enum.reject(fn {_label, list} -> list == [] end)
  end

  defp next_step(request, user, tasks, agent, stale) do
    if MapSet.member?(stale, request.id),
      do:
        "Your draft change waited #{Versions.stale_draft_days()} days: save it or throw it away",
      else: next_step(request, user, tasks, agent)
  end

  defp next_step(request, user, tasks, agent) do
    requester = person_name(request.requester, "the requester")

    case request.status do
      :draft ->
        if request.requester_id == user.id,
          do: "Finish it and submit",
          else: "#{requester} is writing it"

      :submitted ->
        "Review it · submitted #{ago(request.submitted_at)}"

      :approved ->
        "Start building"

      :in_progress ->
        building(tasks, agent)

      :built ->
        if not_built?(request),
          do: "Bring it up to version #{request.version}",
          else: "Built as of version #{request.built_version || request.version}"

      :declined ->
        "Declined"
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

  defp params(list, mine) do
    %{}
    |> then(fn p -> if list == "tasks", do: Map.put(p, "list", "tasks"), else: p end)
    |> then(fn p -> if mine, do: p, else: Map.put(p, "whose", "everyone") end)
  end

  defp summary(requests, user, can_admin, stale) do
    open = Enum.count(requests, &(&1.status in @open or not_built?(&1)))
    yours = Enum.count(requests, &(waiting(&1, user, can_admin, stale) == :you))
    "#{open} open · #{yours} waiting for you"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={SystemsComponents.href(@tenant_query, "/work")}
      active_section={:work}
    >
      <div class="alternera-page" id="work-page">
        <div class="alternera-page-titlebar">
          <div>
            <div class="flex items-center gap-2">
              <h1 class="alternera-page-title">Work</h1>
              <.help_link topic={:requests} />
            </div>
            <p class="alternera-page-lede">
              What people have asked for, and who each request is waiting for.
            </p>
          </div>
          <div class="alternera-page-actions">
            <.link
              :if={@can_admin}
              id="request-types"
              class="alternera-btn alternera-btn-secondary"
              navigate={SystemsComponents.href(@tenant_query, "/requests/types")}
            >
              Request types
            </.link>
            <.link
              id="new-request"
              class="alternera-btn alternera-btn-primary"
              navigate={SystemsComponents.href(@tenant_query, "/requests/new")}
            >
              New request
            </.link>
          </div>
        </div>

        <div class="alternera-page-toolbar">
          <div class="alternera-segmented" role="group" aria-label="Show">
            <.link
              :for={{value, label} <- [{"requests", "Requests"}, {"tasks", "Tasks"}]}
              id={"work-list-#{value}"}
              class="alternera-segment px-3"
              style="text-decoration:none"
              patch={SystemsComponents.href(@tenant_query, "/work", params(value, @mine))}
              aria-pressed={to_string(@list == value)}
            >
              {label}
              <span class="alternera-count">
                {if value == "requests",
                  do:
                    Enum.count(
                      @requests,
                      &(&1.status in @open_statuses or
                          (&1.status == :built and &1.version > (&1.built_version || 0)))
                    ),
                  else: @task_count}
              </span>
            </.link>
          </div>
          <div class="alternera-segmented" role="group" aria-label="Whose">
            <.link
              :for={{mine, label} <- [{true, "Mine"}, {false, "Everyone's"}]}
              id={"work-whose-#{if mine, do: "mine", else: "everyone"}"}
              class="alternera-segment px-3"
              style="text-decoration:none"
              patch={SystemsComponents.href(@tenant_query, "/work", params(@list, mine))}
              aria-pressed={to_string(@mine == mine)}
            >
              {label}
            </.link>
          </div>
          <form id="work-find" phx-change="find" phx-submit="find">
            <input
              class="alternera-input-sm"
              style="width:260px;max-width:100%"
              type="search"
              name="find"
              value={@find}
              placeholder={
                if @list == "tasks", do: "Find a task, request or system", else: "Find a request"
              }
              aria-label="Find"
              phx-debounce="200"
            />
          </form>
          <span class="grow"></span>
          <span :if={@list == "requests"} class="alternera-page-note" id="work-summary">
            {summary(@requests, @current_user, @can_admin, @stale_drafts)}
          </span>
        </div>

        <.callout :if={@list_error} kind={:error} id="work-list-error">{@list_error}</.callout>

        <div
          :if={is_nil(@list_error) and @list == "requests"}
          class="alternera-card"
          style="overflow-x:auto"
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
              <tr :if={@requests == []}>
                <td colspan="5" class="alternera-page-note" id="work-empty">
                  <%= cond do %>
                    <% @find != "" -> %>
                      No request matches.
                    <% @mine -> %>
                      Nothing of yours. Everyone's shows the whole tenant; New request starts one from a paragraph or a pasted mail.
                    <% true -> %>
                      No requests yet. New request starts one from a paragraph or a pasted mail.
                  <% end %>
                </td>
              </tr>
              <%= for {label, requests} <- groups(@requests, @current_user, @can_admin, @stale_drafts) do %>
                <tr class="alternera-row-group">
                  <td colspan="5">{label}</td>
                </tr>
                <tr :for={request <- requests} id={"request-row-#{request.id}"}>
                  <td>
                    <.link
                      class="alternera-row-link"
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
                    <% {colour, words} = status_pill(request.status, request.built_version) %>
                    <span class={"alternera-pill alternera-pill-#{colour}"}>{words}</span>
                  </td>
                  <td>
                    {next_step(
                      request,
                      @current_user,
                      Map.get(@tasks_by_request, request.id, []),
                      @agent,
                      @stale_drafts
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
          layout={:list}
          mine={@mine}
          find={@find}
          tenant_id={@tenant_id}
          tenant_query={@tenant_query}
          current_user={@current_user}
          can_admin={@can_admin}
        />
      </div>
    </Layouts.app>
    """
  end
end
