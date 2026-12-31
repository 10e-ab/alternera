defmodule AlterneraWeb.WorkLive.Filter do
  @moduledoc """
  What the Work page's filter keeps, on its Requests and its Tasks tab.

  The filters live in the address (`q`, `whose`, `state`, `type`,
  `system`, `wanted`; `list=tasks` picks the tab). On the Requests tab they
  become the database filters of `Intakes.Submissions.list/3`
  (`request_filters/2`), so its cap of 500 applies after them and an old
  request is still found; the tasks list is not capped, so the Tasks tab
  narrows the tasks read in memory (`keep_tasks/4`):

    * `q`, words in a request's title or answers (its `search_text`), or in a task's title, its
      request's title or its system's name;
    * `whose`, `"mine"` (the default: what you asked for or build, and the
      submitted requests nobody builds yet when you are a tenant admin or a
      developer; the
      tasks given to you and the assistant's tasks you added),
      `"everyone"`, or `"waiting"` (requests waiting for you, as
      `waiting/2` groups them; on the Tasks tab it is `"mine"`);
    * `state`, a request status or `"open"` (not yet built or declined, or
      built and changed since), or a task state, or `"open"` for the tasks
      not done;
    * `type`, a request type's id (requests only);
    * `system`, a system's id: one the request names, or the task's;
    * `wanted`, the request's desired date or the task's due date:
      `"overdue"` (before today, and the request still open or the task
      not done), `"week"` (today and the 6 days after), `"month"` (today
      and the 29 days after) or `"none"` (no date).
  """

  alias Alternera.Intakes.Checks
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Submissions

  @open ~w(draft submitted approved in_progress)a

  @empty %{
    "q" => "",
    "whose" => "mine",
    "state" => "",
    "type" => "",
    "system" => "",
    "wanted" => ""
  }

  @task_states [
    {"Open", "open"},
    {"Not started", "not_started"},
    {"Working", "working"},
    {"Waiting", "waiting"},
    {"Done", "done"}
  ]

  @doc "The filters with nothing set: your own work."
  def empty, do: @empty

  @doc """
  The filters of the address or of a change event's `filters`, for the tab
  `list` (`"requests"` or `"tasks"`). Unknown keys and values are dropped,
  and so is what the tab does not offer: a state of the other tab, and on
  Tasks a type and `"waiting"` (which is `"mine"` there).
  """
  def from_params(params, list \\ "requests") when is_map(params) do
    given = Map.new(Map.take(params, Map.keys(@empty)), fn {key, value} -> {key, text(value)} end)
    filters = Map.merge(@empty, given)

    whose = if filters["whose"] in ~w(everyone waiting), do: filters["whose"], else: "mine"
    wanted = if filters["wanted"] in ~w(overdue week month none), do: filters["wanted"], else: ""

    for_list(%{filters | "whose" => whose, "wanted" => wanted}, list)
  end

  defp for_list(filters, "tasks") do
    whose = if filters["whose"] == "waiting", do: "mine", else: filters["whose"]
    states = Enum.map(@task_states, &elem(&1, 1))
    %{filters | "whose" => whose, "type" => "", "state" => one_of(filters["state"], states)}
  end

  defp for_list(filters, _requests) do
    states = ["open" | Enum.map(Flow.statuses(), &Atom.to_string/1)]
    %{filters | "state" => one_of(filters["state"], states)}
  end

  defp one_of(value, allowed), do: if(value in allowed, do: value, else: "")

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""

  @doc "The address's query for the filters and the tab: only what differs from the default."
  def to_query(filters, list) do
    filters
    |> Enum.reject(fn {key, value} -> value == "" or {key, value} == {"whose", "mine"} end)
    |> Map.new()
    |> then(&if(list == "tasks", do: Map.put(&1, "list", "tasks"), else: &1))
  end

  @doc "How many filters hold something other than their default."
  def count(filters),
    do: Enum.count(filters, fn {key, value} -> value != Map.fetch!(@empty, key) end)

  # ── the quick filters ───────────────────────────────────────────────

  @doc "The sidebar's quick filters of a tab, the whole list first."
  def quick_kinds("tasks"), do: ~w(all open overdue waiting)
  def quick_kinds(_requests), do: ~w(all waiting open overdue)

  @doc """
  The filters of the tab `list` with a quick filter chosen, which sets State
  and Wanted by (Due), and on Requests **Waiting for me** also Whose. Whose
  otherwise stays, Waiting for me falling back to Mine.
  """
  def quick(filters, kind, list) do
    mine_or_all = if filters["whose"] == "waiting", do: "mine", else: filters["whose"]
    base = Map.merge(filters, %{"whose" => mine_or_all, "state" => "", "wanted" => ""})

    case {kind, list} do
      {"open", _list} -> %{base | "state" => "open"}
      {"overdue", _list} -> %{base | "wanted" => "overdue"}
      {"waiting", "tasks"} -> %{base | "state" => "waiting"}
      {"waiting", _requests} -> %{base | "whose" => "waiting"}
      _all -> base
    end
  end

  # ── requests ────────────────────────────────────────────────────────

  @doc """
  Who a request waits for, for the user looking: `:you`, `:others`,
  `:building` or `:closed`. `ctx` carries `user` and `can_build`
  (a tenant admin or a developer, who may take a request nobody builds).
  """
  def waiting(request, %{user: user, can_build: can_build}) do
    builder? = request.assignee_id == user.id or (can_build and is_nil(request.assignee_id))
    requester? = request.requester_id == user.id

    if request.status == :built and not_built?(request),
      do: if(builder?, do: :you, else: :building),
      else: waiting_for(request.status, builder?, requester?)
  end

  defp waiting_for(:draft, _builder?, requester?), do: if(requester?, do: :you, else: :others)
  defp waiting_for(:submitted, builder?, _requester?), do: if(builder?, do: :you, else: :others)
  defp waiting_for(:approved, builder?, _requester?), do: if(builder?, do: :you, else: :building)
  defp waiting_for(:in_progress, _builder?, _requester?), do: :building
  defp waiting_for(_status, _builder?, _requester?), do: :closed

  @doc "Built, and changed since, so the change is not built yet."
  def not_built?(request),
    do: request.status == :built and request.version > (request.built_version || 0)

  @doc """
  Built as it is asked now, and nobody is left to say whether it works: it is
  confirmed, or who asked for it built it (read with its history,
  `Submissions.with_moves/3`).
  """
  def settled?(request) do
    request.status == :built and not not_built?(request) and
      (Submissions.confirmed(request) != nil or
         Checks.same_person?(request, %{requester_builds: true}))
  end

  @doc "Not yet built or declined, or built and changed since."
  def open?(request), do: request.status in @open or not_built?(request)

  @doc """
  The `Submissions.list/3` filters of the page's filters. `ctx` carries
  `user`, `can_build` and `today`; with `whose_only`, only the
  Whose choice (the tab's count and the "of M").
  """
  def request_filters(filters, ctx, whose_only \\ false) do
    whose =
      case filters["whose"] do
        "everyone" -> nil
        "waiting" -> {:waiting, ctx.user.id, ctx.can_build}
        _mine -> {:mine, ctx.user.id, ctx.can_build}
      end

    if whose_only do
      %{whose: whose}
    else
      %{
        whose: whose,
        search: filters["q"],
        status: filters["state"],
        intake_type_id: filters["type"],
        system_id: filters["system"],
        wanted: if(filters["wanted"] != "", do: {filters["wanted"], ctx.today})
      }
    end
  end

  @doc "The choices of the request filters: every status, the tenant's types and systems."
  def request_options(types, systems) do
    %{
      whose: [{"Mine", "mine"}, {"Everyone's", "everyone"}, {"Waiting for me", "waiting"}],
      states:
        [{"Open", "open"}] ++
          Enum.map(Flow.statuses(), &{Flow.label(&1), Atom.to_string(&1)}),
      types: named(types),
      systems: named(systems),
      wanted: wanted_options()
    }
  end

  defp named(records),
    do:
      records
      |> Enum.map(&{&1.name, to_string(&1.id)})
      |> Enum.sort_by(&String.downcase(elem(&1, 0)))

  # ── tasks ───────────────────────────────────────────────────────────

  @doc "The tasks whose filter alone keeps (the tab's count)."
  def whose_tasks(tasks, filters, user),
    do: Enum.filter(tasks, &whose_task?(&1, filters["whose"], user))

  @doc "The tasks the filters keep, in the order given (`type` does not apply)."
  def keep_tasks(tasks, filters, user, today \\ Date.utc_today()) do
    needle = needle(filters["q"])

    Enum.filter(tasks, fn task ->
      whose_task?(task, filters["whose"], user) and task_found?(task, needle) and
        task_state?(task.state, filters["state"]) and
        (filters["system"] == "" or to_string(task.system_id) == filters["system"]) and
        wanted?(task.due_on, task.state != :done, filters["wanted"], today)
    end)
  end

  defp task_state?(_state, ""), do: true
  defp task_state?(state, "open"), do: state != :done
  defp task_state?(state, wanted), do: Atom.to_string(state) == wanted

  defp whose_task?(_task, "everyone", _user), do: true

  defp whose_task?(task, _mine, user),
    do:
      task.assignee_user_id == user.id or
        (task.for_assistant and task.created_by_id == user.id)

  defp task_found?(_task, ""), do: true

  defp task_found?(task, needle) do
    [task.title, related(task, :intake, :title), related(task, :system, :name)]
    |> Enum.any?(&(is_binary(&1) and String.contains?(String.downcase(&1), needle)))
  end

  defp related(task, key, field) do
    case Map.get(task, key) do
      %{} = record -> Map.get(record, field)
      _not_loaded -> nil
    end
  end

  @doc "The choices of the task filters: every state and the tenant's systems."
  def task_options(systems) do
    %{
      whose: [{"Mine", "mine"}, {"Everyone's", "everyone"}],
      states: @task_states,
      systems: named(systems),
      wanted: wanted_options()
    }
  end

  # ── shared ──────────────────────────────────────────────────────────

  defp wanted_options,
    do: [
      {"Overdue", "overdue"},
      {"In the next 7 days", "week"},
      {"In the next 30 days", "month"},
      {"No date", "none"}
    ]

  defp needle(text), do: String.downcase(String.trim(text || ""))

  defp wanted?(_date, _open?, "", _today), do: true
  defp wanted?(date, _open?, "none", _today), do: is_nil(date)
  defp wanted?(nil, _open?, _wanted, _today), do: false
  defp wanted?(date, open?, "overdue", today), do: open? and Date.compare(date, today) == :lt
  defp wanted?(date, _open?, "week", today), do: within?(date, today, 6)
  defp wanted?(date, _open?, "month", today), do: within?(date, today, 29)

  defp within?(date, today, days),
    do: Date.compare(date, today) != :lt and Date.compare(date, Date.add(today, days)) != :gt
end
