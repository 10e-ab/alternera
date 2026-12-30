defmodule AlterneraWeb.AlertsHere do
  @moduledoc """
  The alerts of one thing, on the thing's own page: a pipeline's flow
  (`PipelinesLive.FlowAlerts`, the panel left of the diagram) and a
  system's page (its Alerts tab, with the calls made to it in place of the
  diagram). Everything shown is about the thing:

    * **Open now**: its open alerts, with "I have it" and a link to each;
    * **What raises alerts here**: the own rules about it (`Alerts.OwnRule`,
      the same records Rules lists, not copies), each "Raise an
      alert" step that raises alerts about it, and, on a system, the
      watched rules (`Alerts.Rules`) with the numbers that apply to it;
    * **Before**: its alerts of the last 30 days that are over.

  A rule made here is made with the thing given: on a pipeline the calls
  it makes (scope `pipeline`, or a system it calls with `made_by`), on a
  system the calls to it (scope `system`, `made_by` a pipeline or none).
  Picking a call fills in its path and method as conditions: a step of the
  flow (the host passes `pick`) or a row of the system's most-called list.

  In a request's draft of the pipeline (`request_draft`, the draft row) the
  same panel shows the rules as the draft will make them
  (`Alerts.DraftRules`), each marked with what the draft does with it, and
  writes there: the live rules stay as they are until the draft goes live, and
  who may save the draft may change them (`can_write`). What is open and what
  is over is the live pipeline's, so it is left out. On the pipeline itself,
  changes that wait for a release are listed under **Waits to go live**.

  Rules are not part of a pipeline's revision: outside a draft they take
  effect when saved.
  A change is told to the host (`{:alerts_here_changed, kind, id}` to the
  LiveView), which reads its marks again (`flow_summary/3`).
  """
  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{About, Book, DraftRules, Preview, Rules, Settings, SolvedBefore}
  alias Alternera.CallCounts
  alias Alternera.Landscape.{Matcher, Systems}
  alias Alternera.Matching
  alias Alternera.Pipelines.{Pipeline, Step}
  alias Alternera.Plugins.RaiseAlert
  alias AlterneraWeb.AlertRuleChanges
  alias AlterneraWeb.AlertRuleDraft, as: Draft
  alias AlterneraWeb.AlertRulesLive
  alias AlterneraWeb.Components.{AskAssistant, ConditionEditor, EnabledSwitch}
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @days 30

  # ── for the flow ────────────────────────────────────────────────────

  @doc """
  What the flow draws of a pipeline's alerts, with the rules as
  `request_draft` will make them when it is a draft of the pipeline (nothing
  is open about a draft): `open`, how many are open about it; `marks`, the mark of each step id that something watches
  ("Open", "1 rule"); `watching`, the step ids each rule key watches
  (`"own:<id>"`, `"step:<id>"`, `"fixed"`).
  """
  def flow_summary(tenant_id, user, pipeline, request_draft \\ nil) do
    ref = "pipeline:" <> to_string(pipeline.id)

    with {:ok, open} <- open_about(request_draft, tenant_id, user, ref),
         {:ok, own} <- own_of(request_draft, tenant_id, user),
         {:ok, systems} <- Systems.list(tenant_id, user) do
      calls = call_steps(pipeline, Systems.matcher_of(systems))
      raisers = raise_steps(pipeline)
      own = Enum.filter(own, &DraftRules.about?(&1, pipeline.id))

      watching =
        Map.new(
          own,
          &{"own:" <> &1.id, for(call <- calls, watches?(&1, call, :pipeline), do: call.id)}
        )
        |> Map.merge(Map.new(raisers, &{"step:" <> &1.id, [&1.id]}))
        |> Map.put("fixed", Enum.map(calls, & &1.id))

      opened =
        for step <- raisers, Enum.any?(open, &raised_by?(&1, pipeline.name, step)), do: step.id

      counts =
        own
        |> Enum.flat_map(&Map.get(watching, "own:" <> &1.id, []))
        |> Enum.frequencies()

      marks =
        counts
        |> Map.new(fn {id, n} -> {id, if(n == 1, do: "1 rule", else: "#{n} rules")} end)
        |> Map.merge(Map.new(opened, &{&1, "Open"}))

      %{open: length(open), marks: marks, watching: watching}
    else
      {:error, error} ->
        Logger.error(
          "Alerts here: reading the alerts of pipeline #{pipeline.id} failed: #{inspect(error)}"
        )

        %{open: 0, marks: %{}, watching: %{}}
    end
  end

  defp open_about(nil, tenant_id, user, ref),
    do: Book.list(tenant_id, user, about: ref, state: :open)

  defp open_about(_request_draft, _tenant_id, _user, _ref), do: {:ok, []}

  defp own_of(nil, tenant_id, user), do: Settings.own_rules(tenant_id, user)

  defp own_of(request_draft, _tenant_id, user) do
    with {:ok, entries} <- DraftRules.of_draft(request_draft, user),
         do: {:ok, for(entry <- entries, not removed?(entry), do: entry.rule)}
  end

  @doc "How many alerts are open about the pipeline, for the flow's tab."
  def open_count(tenant_id, user, pipeline_id) do
    case Book.list(tenant_id, user, about: "pipeline:" <> to_string(pipeline_id), state: :open) do
      {:ok, open} ->
        length(open)

      {:error, error} ->
        Logger.error(
          "Alerts here: counting the open alerts of pipeline #{pipeline_id} failed: #{inspect(error)}"
        )

        0
    end
  end

  @doc """
  The steps of a pipeline that make a call (a Request step): each
  `%{id, name, method, path, host, system_id, url}`, the system the one
  `matcher` gives its host.
  """
  def call_steps(pipeline, matcher) do
    for %{"plugin" => "request"} = step <- steps_of(pipeline), is_binary(step["id"]) do
      settings = step["settings"] || %{}
      method = String.upcase(settings["method"] || "GET")
      url = settings["url"] || ""
      uri = URI.parse(url)
      host = literal_host(uri.host)

      %{
        id: step["id"],
        name: Step.description(step) || "#{method} #{url}",
        method: method,
        path: uri.path || "/",
        host: host,
        system_id: host && Matcher.system_for(matcher, host, uri.port),
        url: url
      }
    end
  end

  # A host written out, not one a template fills in at run time.
  defp literal_host(host) when is_binary(host) do
    if String.contains?(host, "${"), do: nil, else: String.downcase(host)
  end

  defp literal_host(_host), do: nil

  @doc "Each \"Raise an alert\" step of a pipeline that raises one: `%{id, title, summary, closes_when, key, also_about}`."
  def raise_steps(pipeline) do
    for %{"plugin" => "raise_alert"} = step <- steps_of(pipeline),
        settings = step["settings"] || %{},
        settings["action"] != "end",
        is_binary(step["id"]) do
      %{
        id: step["id"],
        title: settings["title"] || "",
        summary: settings["summary"],
        closes_when: settings["closes_when"],
        key: settings["key"],
        # Stored as the step's comma-separated text; read as the step reads it.
        also_about: Enum.flat_map(RaiseAlert.named_systems([step]), & &1.also_about)
      }
    end
  end

  @doc "Every step of a pipeline, at any depth, On error last."
  def steps_of(pipeline) do
    [:before, :implementation, :after, :on_error]
    |> Enum.flat_map(&(Map.get(pipeline, &1) || []))
    |> Enum.flat_map(&flatten/1)
  end

  defp flatten(%{} = step) do
    nested =
      step
      |> Map.values()
      |> Enum.flat_map(fn
        list when is_list(list) -> Enum.flat_map(list, &flatten/1)
        %{} = map -> flatten(map)
        _ -> []
      end)

    if Map.has_key?(step, "plugin"), do: [step | nested], else: nested
  end

  defp flatten(_other), do: []

  # ── the component ───────────────────────────────────────────────────

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       loaded?: false,
       draft: nil,
       editing: nil,
       draft_error: nil,
       preview: nil,
       picked: nil,
       told: nil,
       sub: "open",
       pick_seen: nil,
       error: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:host, fn -> nil end)
      |> assign_new(:pick, fn -> nil end)
      |> assign_new(:host_lit, fn -> nil end)
      |> assign_new(:request_draft, fn -> nil end)
      |> assign_new(:can_write, fn -> false end)
      |> assign_new(:gen, fn -> 0 end)

    read = {socket.assigns.gen, socket.assigns.can_write}

    socket =
      if socket.assigns.loaded? and socket.assigns[:read] == read,
        do: socket,
        else: socket |> assign(:read, read) |> load()

    {:ok, follow_pick(socket)}
  end

  # A step the flow had picked (`pick`, `{gen, step_id}`): with the form
  # open it fills in that call.
  defp follow_pick(%{assigns: %{pick: {gen, id}, pick_seen: seen}} = socket) when gen != seen do
    socket = assign(socket, :pick_seen, gen)

    case {socket.assigns.draft, Enum.find(socket.assigns.calls, &(&1.id == id))} do
      {%{}, %{} = call} -> fill_from(socket, call)
      _other -> socket
    end
  end

  defp follow_pick(socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user, thing: thing} = socket.assigns
    ref = ref(thing)

    request_draft = socket.assigns.request_draft

    with {:ok, open} <- open_about(request_draft, tenant_id, user, ref),
         {:ok, recent} <- Book.list(tenant_id, user, about: ref, days: @days),
         {:ok, entries} <- entries(request_draft, thing, tenant_id, user),
         {:ok, waiting} <- waiting(request_draft, thing, tenant_id, user),
         {:ok, systems} <- Systems.list(tenant_id, user),
         {:ok, more} <- load_kind(thing, tenant_id, user, systems, recent, socket.assigns) do
      matcher = Systems.matcher_of(systems)
      now = DateTime.utc_now()
      calls = more.calls

      own = Enum.map(entries, &own_view(&1, thing, recent, calls, now, more))

      assign(socket,
        loaded?: true,
        can_change: more.can_change,
        open: open,
        recent: length(recent),
        before: Enum.filter(recent, &(&1.state == :over)),
        own: own,
        waiting: waiting,
        raisers: Enum.map(more.raisers, &raiser_view(&1, recent, now)),
        fixed: more.fixed,
        calls: calls,
        systems: systems,
        matcher: matcher,
        pipelines: more.pipelines,
        solved: more.solved,
        error: nil
      )
    else
      {:error, error} ->
        Logger.error("Alerts here: reading the alerts of #{ref} failed: #{inspect(error)}")

        assign(socket,
          loaded?: true,
          can_change: false,
          error: "The alerts could not be read.",
          open: [],
          recent: 0,
          before: [],
          own: [],
          waiting: nil,
          raisers: [],
          fixed: nil,
          calls: [],
          systems: [],
          matcher: nil,
          pipelines: [],
          solved: nil
        )
    end
  end

  # The own rules about the thing, as `DraftRules` has them: a draft's with
  # what it changes.
  defp entries(nil, thing, tenant_id, user) do
    with {:ok, own} <- Settings.own_rules(tenant_id, user),
         do:
           {:ok,
            for(
              rule <- own,
              about?(rule, thing),
              do: %{rule: rule, was: rule, row: nil, conflicts: []}
            )}
  end

  defp entries(request_draft, _thing, _tenant_id, user),
    do: DraftRules.of_draft(request_draft, user)

  # What was put into the pipeline and is not live yet: the changes, those
  # nothing holds back any more, and whether `user` could make them live.
  defp waiting(nil, %{kind: :pipeline, id: id}, tenant_id, user) do
    with {:ok, [_ | _] = entries} <- DraftRules.waiting(tenant_id, [id], user),
         {:ok, overdue} <- DraftRules.overdue(Enum.map(entries, & &1.row), tenant_id) do
      {:ok,
       %{
         entries: entries,
         overdue?: overdue != [],
         may_make_live?: DraftRules.may_make_live?(user, tenant_id)
       }}
    else
      {:ok, []} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp waiting(_request_draft, _thing, _tenant_id, _user), do: {:ok, nil}

  defp removed?(%{row: %{kind: :remove}}), do: true
  defp removed?(_entry), do: false

  # In a draft who may save it, else a tenant admin.
  defp can_change?(%{request_draft: nil} = assigns),
    do: SystemsComponents.can_admin?(assigns.current_user, assigns.tenant_id, nil)

  defp can_change?(assigns), do: assigns.can_write

  defp load_kind(%{kind: :pipeline}, _tenant_id, _user, systems, _recent, assigns) do
    pipeline = assigns.pipeline
    calls = call_steps(pipeline, Systems.matcher_of(systems))

    raisers =
      Enum.map(
        raise_steps(pipeline),
        &Map.merge(&1, %{pipeline_id: to_string(pipeline.id), pipeline_name: pipeline.name})
      )

    {:ok,
     %{
       can_change: can_change?(assigns),
       calls: calls,
       raisers: raisers,
       fixed: nil,
       solved: nil,
       pipelines: [{pipeline.name, to_string(pipeline.id)}]
     }}
  end

  defp load_kind(%{kind: :system} = thing, tenant_id, user, systems, recent, assigns) do
    now = DateTime.utc_now()
    matcher = Systems.matcher_of(systems)

    with {:ok, pipelines} <- Ash.read(Pipeline, actor: user, tenant: tenant_id),
         {:ok, rules} <- Settings.rules(tenant_id, user),
         {:ok, solved} <- SolvedBefore.list(tenant_id, user, system_id: thing.id) do
      # The pipelines a Request step of which calls the system, for "made by".
      callers =
        for pipeline <- pipelines,
            Enum.any?(call_steps(pipeline, matcher), &(&1.system_id == thing.id)),
            do: {pipeline.name, to_string(pipeline.id)}

      raisers =
        for pipeline <- pipelines,
            step <- raise_steps(pipeline),
            thing.key in step.also_about or
              Enum.any?(recent, &raised_by?(&1, pipeline.name, step)) do
          Map.merge(step, %{pipeline_id: to_string(pipeline.id), pipeline_name: pipeline.name})
        end

      {:ok,
       %{
         can_change: can_change?(assigns),
         calls: [],
         raisers: raisers,
         fixed: fixed_view(rules, thing, recent, now),
         solved: length(solved),
         pipelines: Enum.sort(callers)
       }}
    end
  end

  defp ref(%{kind: kind, id: id}), do: "#{kind}:#{id}"

  defp about?(rule, %{kind: :pipeline, id: id}), do: DraftRules.about?(rule, id)
  defp about?(rule, %{kind: :system, id: id}), do: rule.scope == :system and rule.system_id == id

  # Whether a raised alert is the step's: the pipeline raised it with the
  # step's title or key.
  defp raised_by?(alert, pipeline_name, step) do
    alert.raised_by_kind == :pipeline and alert.raised_by == pipeline_name and
      (alert.title == step.title or (is_binary(step.key) and alert.key == step.key))
  end

  # ── views of the rules ──────────────────────────────────────────────

  defp own_view(%{rule: rule} = entry, thing, recent, calls, now, more) do
    alerts = Enum.filter(recent, &(&1.rule == "own:" <> rule.id))

    %{
      rule: rule,
      entry: entry,
      was: was_words(entry),
      key: "own:" <> rule.id,
      chips: chips(rule, thing, more),
      sentence: own_sentence(rule),
      days: days(alerts, now),
      total: length(alerts),
      watches: for(call <- calls, watches?(rule, call, thing.kind), do: call.id)
    }
  end

  # What a changed rule says live, when that reads differently.
  defp was_words(%{row: %{kind: :change}, was: %{} = was, rule: rule}) do
    if own_sentence(was) != own_sentence(rule), do: "Live: " <> own_sentence(was)
  end

  defp was_words(_entry), do: nil

  defp raiser_view(step, recent, now) do
    alerts = Enum.filter(recent, &raised_by?(&1, step.pipeline_name, step))
    Map.merge(step, %{key: "step:" <> step.id, days: days(alerts, now), total: length(alerts)})
  end

  # The rules Alternera watches on every system (not those about a
  # pipeline, an API or a client, nor those not checked yet), each with
  # the limits that apply to this one: its own, or the usual ones.
  defp fixed_view(rules, thing, recent, now) do
    for rule <- rules,
        Rules.watched?(rule.id),
        is_nil(Map.get(Rules.get(rule.id) || %{}, :about)) do
      differ = Enum.find(rule.systems, &(&1.system_id == thing.id))
      alerts = Enum.filter(recent, &(&1.rule == rule.id))

      %{
        rule: rule,
        differ: differ,
        key: "rule:" <> rule.id,
        here: Rules.sentence(rule, (differ && differ.numbers) || rule.numbers),
        usual: Rules.sentence(rule, rule.numbers),
        days: days(alerts, now),
        total: length(alerts)
      }
    end
  end

  defp chips(rule, thing, more) do
    to =
      case {thing.kind, rule.scope} do
        {:pipeline, :system} -> [{"to", (rule.system && rule.system.name) || "a system"}]
        {:pipeline, :host} -> [{"to", rule.ref}]
        _other -> []
      end

    by =
      if thing.kind == :system and is_binary(rule.made_by),
        do: [
          {"by",
           Enum.find_value(more.pipelines, "a pipeline", fn {name, id} ->
             id == rule.made_by && name
           end)}
        ],
        else: []

    to ++ by ++ Enum.map(rule.conditions, &condition_chip/1)
  end

  defp condition_chip(condition) do
    type = condition["type"] || "?"
    value = condition["pattern"] || condition["value"] || ""
    value = if is_list(value), do: Enum.join(value, ", "), else: to_string(value)

    negated =
      if condition["operator"] in ["not_equals", "not_contains", "not_matches", "not_starts_with"],
        do: "not ",
        else: ""

    {type, negated <> value}
  end

  defp own_sentence(rule) do
    compare = if rule.compare == :fewer, do: "Fewer than", else: "More than"
    unit = if rule.unit == :percent, do: "% of calls", else: ""

    answer =
      case rule do
        %{answer: :status, status: status} -> "are answered #{status}"
        %{answer: :slower, slower_ms: ms} -> "take longer than #{ms} ms"
        %{answer: :refused} -> "are refused"
        %{answer: :any} -> "are made"
        %{answer: answer} -> "are answered #{answer}"
      end

    "#{compare} #{rule.amount}#{unit} #{answer} in #{rule.window} minutes"
  end

  # How many alerts each of the last 30 days had, oldest first.
  defp days(alerts, now) do
    today = DateTime.to_date(now)
    by_day = Enum.frequencies_by(alerts, &DateTime.to_date(&1.opened_at))
    for back <- (@days - 1)..0//-1, do: Map.get(by_day, Date.add(today, -back), 0)
  end

  # Whether a rule watches a call: its system or host, the pipeline that
  # made it, and its path and method conditions (others cannot be told
  # from a step or a listed call, so they do not count against it).
  defp watches?(rule, call, kind) do
    place? =
      case {kind, rule.scope} do
        {:system, _scope} -> true
        {:pipeline, :pipeline} -> true
        {:pipeline, :system} -> call.system_id == rule.system_id
        {:pipeline, :host} -> call.host == rule.ref
        _other -> false
      end

    by? = kind == :pipeline or is_nil(rule.made_by) or rule.made_by == call.pipeline_id

    conditions = Enum.filter(rule.conditions, &(&1["type"] in ["path", "method"]))

    request = %{
      method: call.method,
      path: call.path,
      url: call.path,
      query_string: "",
      headers: %{}
    }

    place? and by? and
      CallCounts.matches_call?(%{conditions: Matching.conditions(conditions)}, request)
  rescue
    error ->
      Logger.error(
        "Alerts here: checking rule #{rule.id} against a call failed: #{inspect(error)}"
      )

      false
  end

  # ── events ──────────────────────────────────────────────────────────

  @impl true
  def handle_event("sub", %{"tab" => tab}, socket) when tab in ~w(open before rules),
    do: {:noreply, assign(socket, :sub, tab)}

  def handle_event("take", %{"id" => id}, socket) do
    user = socket.assigns.current_user

    with %{} = alert <- Enum.find(socket.assigns.open, &(&1.id == id)),
         {:ok, _alert} <- Book.take(alert, user, user) do
      {:noreply, changed(socket)}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Alerts here: taking alert #{id} failed: #{inspect(error)}")
        {:noreply, assign(socket, :error, "The alert could not be taken.")}
    end
  end

  # A change of a draft's, or one that waits to go live: whoever may save
  # drafts (`DraftRule`'s policy).
  def handle_event(event, %{"change" => id} = params, %{assigns: %{can_write: true}} = socket)
      when event in ["undo_rule", "resolve_rule"] do
    user = socket.assigns.current_user

    case {change_of(socket, id), event, params["pick"]} do
      {nil, _event, _pick} ->
        {:noreply, changed(socket)}

      {row, "undo_rule", _pick} ->
        saved(socket, DraftRules.undo(row, user), "Taking the change back failed")

      {row, _resolve, "mine"} ->
        saved(socket, DraftRules.resolve(row, :mine, user), "Settling the rule failed")

      {row, _resolve, _theirs} ->
        saved(socket, DraftRules.resolve(row, :theirs, user), "Settling the rule failed")
    end
  end

  def handle_event("make_rules_live", _params, socket) do
    %{tenant_id: tenant_id, current_user: user, thing: thing} = socket.assigns

    saved(
      socket,
      DraftRules.settle_now(tenant_id, thing.id, user),
      "Making the changed rules live failed"
    )
  end

  def handle_event(_event, _params, %{assigns: %{can_change: false}} = socket) do
    message =
      if socket.assigns.request_draft,
        do: "Only who may change the draft changes its alert rules.",
        else: "Only a tenant admin changes alert rules."

    {:noreply, assign(socket, :error, message)}
  end

  def handle_event("toggle_own", %{"id" => id}, %{assigns: %{request_draft: %{}}} = socket) do
    %{request_draft: request_draft, current_user: user} = socket.assigns

    case Enum.find(socket.assigns.own, &(&1.rule.id == id)) do
      nil ->
        {:noreply, changed(socket)}

      %{rule: rule} ->
        saved(
          socket,
          DraftRules.save(request_draft, id, %{enabled: not rule.enabled}, user),
          "Turning the rule on or off failed"
        )
    end
  end

  def handle_event("remove_rule", %{"id" => id}, %{assigns: %{request_draft: %{}}} = socket) do
    %{request_draft: request_draft, current_user: user} = socket.assigns
    saved(socket, DraftRules.remove(request_draft, id, user), "Removing the rule failed")
  end

  def handle_event("edit_rule", %{"id" => id}, %{assigns: %{request_draft: %{}}} = socket) do
    case Enum.find(socket.assigns.own, &(&1.rule.id == id)) do
      nil ->
        {:noreply, changed(socket)}

      %{rule: rule} ->
        {:noreply,
         socket
         |> assign(draft: Draft.of(rule), editing: rule, draft_error: nil, picked: nil)
         |> told()
         |> preview()}
    end
  end

  def handle_event("toggle_own", %{"id" => id}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    result =
      with {:ok, rule} <- Settings.own_rule(tenant_id, user, id),
           do: Settings.update_own_rule(rule, user, %{enabled: not rule.enabled})

    saved(socket, result, "Turning the rule on or off failed")
  end

  def handle_event(
        "toggle_differ",
        %{"rule" => rule_id, "place" => place, "watched" => watched},
        socket
      ) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    result =
      Settings.set_rule_system(tenant_id, user, rule_id, place, %{watched: watched != "true"})

    saved(socket, result, "Turning the rule on or off here failed")
  end

  def handle_event("same_as_rest", %{"rule" => rule_id, "place" => place}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    saved(
      socket,
      Settings.drop_rule_system(tenant_id, user, rule_id, place),
      "Making the rule the same as the rest failed"
    )
  end

  def handle_event("new_rule", _params, socket) do
    draft = Draft.new(given(socket.assigns.thing))

    {:noreply,
     socket
     |> assign(draft: draft, editing: nil, draft_error: nil, picked: nil)
     |> told()
     |> preview()}
  end

  def handle_event("discard", _params, socket) do
    {:noreply, assign(socket, form_closed())}
  end

  def handle_event("draft", params, %{assigns: %{draft: %{} = draft}} = socket) do
    changed = Draft.from_params(draft, params)
    socket = assign(socket, :draft, changed)

    socket =
      if changed["to"] != draft["to"] or changed["made_by"] != draft["made_by"],
        do: told(socket),
        else: socket

    {:noreply, preview(socket)}
  end

  def handle_event(
        "add_condition",
        %{"condition_type" => type},
        %{assigns: %{draft: %{}}} = socket
      )
      when type != "",
      do: {:noreply, change_draft(socket, &Draft.add_condition(&1, type))}

  def handle_event("remove_condition", %{"key" => key}, socket),
    do:
      {:noreply,
       change_draft(socket, &Draft.update_conditions(&1, fn c -> Map.delete(c, key) end))}

  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ),
      do: {:noreply, change_draft(socket, &Draft.put_condition(&1, key, field, value))}

  def handle_event("update_condition_operator", params, socket) do
    case Enum.find(params, fn {name, _value} -> String.starts_with?(name, "operator_") end) do
      {"operator_" <> key, value} when is_binary(value) ->
        {:noreply, change_draft(socket, &Draft.put_condition(&1, key, "operator", value))}

      _none ->
        {:noreply, socket}
    end
  end

  def handle_event("save_rule", params, %{assigns: %{draft: %{} = draft}} = socket) do
    draft = Draft.from_params(draft, params)
    attrs = Draft.attrs(draft, names(socket.assigns))

    case save_rule(socket.assigns, attrs) do
      {:ok, _rule} ->
        {:noreply, socket |> assign(form_closed()) |> changed()}

      {:error, error} ->
        Logger.error(
          "Alerts here: saving a rule on #{ref(socket.assigns.thing)} failed: #{inspect(error)}"
        )

        {:noreply, assign(socket, draft: draft, draft_error: error_words(error))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp save_rule(%{request_draft: nil} = assigns, attrs),
    do: Settings.create_own_rule(assigns.tenant_id, assigns.current_user, attrs)

  defp save_rule(%{request_draft: request_draft, editing: nil} = assigns, attrs),
    do: DraftRules.save(request_draft, nil, attrs, assigns.current_user)

  defp save_rule(%{request_draft: request_draft, editing: rule} = assigns, attrs) do
    changed = AlertRuleChanges.changed_attrs(rule, attrs, names(assigns))
    DraftRules.save(request_draft, rule.id, changed, assigns.current_user)
  end

  defp form_closed, do: [draft: nil, editing: nil, preview: nil, picked: nil, draft_error: nil]

  # The change `id` as the panel shows it: the draft's, or one that waits.
  defp change_of(%{assigns: assigns}, id) do
    entries = Enum.map(assigns.own, & &1.entry) ++ ((assigns.waiting || %{})[:entries] || [])
    Enum.find_value(entries, &(&1.row && &1.row.id == id && &1.row))
  end

  defp error_words({:goes_live, text}), do: AlertRuleChanges.sentence(text)
  defp error_words(text) when is_binary(text), do: text
  defp error_words(error), do: Alternera.ErrorMessage.human(error)

  defp change_draft(%{assigns: %{draft: %{} = draft}} = socket, fun),
    do: socket |> assign(:draft, fun.(draft)) |> preview()

  defp change_draft(socket, _fun), do: socket

  defp saved(socket, ok, _what) when ok == :ok or elem(ok, 0) == :ok,
    do: {:noreply, changed(socket)}

  defp saved(socket, {:error, error}, what) do
    Logger.error("Alerts here: #{what} on #{ref(socket.assigns.thing)}: #{inspect(error)}")

    message =
      case error do
        {:goes_live, _text} -> what <> ": " <> error_words(error)
        text when is_binary(text) -> what <> ": " <> text
        _other -> what <> "."
      end

    {:noreply, assign(socket, :error, message)}
  end

  # Read again, and the host told (its marks and count follow).
  defp changed(socket) do
    %{kind: kind, id: id} = socket.assigns.thing
    send(self(), {:alerts_here_changed, kind, to_string(id)})
    socket |> assign(:error, nil) |> load()
  end

  # What a new rule starts with: the thing given.
  defp given(%{kind: :pipeline, id: id}),
    do: %{"to" => "pipeline:#{id}", "made_by" => to_string(id)}

  defp given(%{kind: :system, id: id}), do: %{"to" => "system:#{id}", "made_by" => ""}

  # A picked call as the rule's conditions: its system (on a pipeline) or
  # pipeline (on a system), its path and its method.
  defp fill_from(socket, call) do
    draft = socket.assigns.draft
    thing = socket.assigns.thing

    draft =
      case thing.kind do
        :pipeline ->
          Map.put(
            draft,
            "to",
            if(call.system_id, do: "system:" <> call.system_id, else: draft["to"])
          )

        :system ->
          Map.put(draft, "made_by", call[:pipeline_id] || "")
      end

    path =
      if String.contains?(call.path, "{"),
        do: %{"type" => "path", "operator" => "template", "pattern" => call.path},
        else: %{"type" => "path", "operator" => "equals", "pattern" => call.path}

    draft =
      Map.merge(draft, %{
        "conditions" => %{"0" => path, "1" => %{"type" => "method", "value" => call.method}},
        "name" =>
          if(draft["name"] in [nil, ""], do: "Calls to #{call.path} fail", else: draft["name"])
      })

    picked =
      case thing.kind do
        :pipeline -> "Filled in from the step \"#{call.name}\"."
        :system -> "Filled in from the call #{call.method} #{call.path}."
      end

    socket |> assign(draft: draft, picked: picked) |> told() |> preview()
  end

  # Who would be told, in words, for the line under the form.
  defp told(%{assigns: %{draft: %{} = draft}} = socket) do
    about = draft_about(draft, socket.assigns)
    told = Book.told_for(socket.assigns.tenant_id, about, Draft.tell_of(draft))
    assign(socket, :told, {about, Enum.reject(told, &(&1["how"] == "Not told"))})
  end

  defp told(socket), do: socket

  # What the alert will be about: the thing, and a system the calls go to.
  defp draft_about(draft, assigns) do
    thing = assigns.thing

    first =
      case thing.kind do
        :pipeline -> About.pipeline(to_string(thing.id), thing.name)
        :system -> About.thing("system", thing.id, thing.name)
      end

    also =
      case {thing.kind, draft["to"], draft["made_by"]} do
        {:pipeline, "system:" <> id, _by} ->
          Enum.find_value(assigns.systems, [], &(&1.id == id && [About.system(&1)]))

        {:system, _to, by} when by not in [nil, ""] ->
          Enum.find_value(assigns.pipelines, [], fn {name, pid} ->
            pid == by && [About.pipeline(pid, name)]
          end)

        _other ->
          []
      end

    [first | also]
  end

  defp names(assigns) do
    thing = assigns.thing

    Map.new(
      [{"#{thing.kind}:#{thing.id}", thing.name}] ++
        Enum.map(assigns.systems, &{"system:" <> &1.id, &1.name}) ++ name_of(assigns.editing)
    )
  end

  # A rule edited may be on calls the form does not offer, a host's or a
  # client's: they keep the name they have.
  defp name_of(%{ref: ref, ref_name: name} = rule) when is_binary(ref) and is_binary(name),
    do: [{Draft.to_value(rule), name}]

  defp name_of(_rule), do: []

  defp preview(%{assigns: %{draft: %{} = draft}} = socket) do
    case Draft.preview_rule(draft, names(socket.assigns)) do
      {:ok, rule} ->
        %{tenant_id: tenant_id, systems: systems} = socket.assigns

        # An overtaken preview finishes and is dropped, not killed
        # (`AlertRulesLive.preview_result/1`).
        gen = (socket.assigns[:preview_gen] || 0) + 1

        socket
        |> assign(preview: :loading, preview_gen: gen)
        |> start_async({:preview, gen}, fn -> Preview.own(tenant_id, rule, systems) end)

      {:error, message} ->
        assign(socket, :preview, {:error, message})
    end
  end

  defp preview(socket), do: socket

  @impl true
  def handle_async(
        {:preview, gen},
        result,
        %{assigns: %{preview_gen: gen, preview: :loading}} = socket
      ),
      do: {:noreply, assign(socket, :preview, AlertRulesLive.preview_result(result))}

  def handle_async({:preview, _stale}, _result, socket), do: {:noreply, socket}

  # ── render ──────────────────────────────────────────────────────────

  @impl true
  def render(%{thing: %{kind: :pipeline}} = assigns) do
    ~H"""
    <aside
      id={@id}
      class="alternera-flow-tests-list alternera-flow-alerts-list"
      aria-label="Alerts"
      data-palette-section="Alerts"
    >
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Alerts</h2>
          <p id={"#{@id}-summary"} class="text-xs text-gray-500 dark:text-gray-400">
            {summary(assigns)}
          </p>
        </div>
        <.help_link topic={:pipeline_alerts} />
      </div>
      <div class="alternera-here min-h-0 flex-1 overflow-y-auto px-4 py-3">
        <p :if={@request_draft} id={"#{@id}-draft-note"} class="alternera-page-note mb-2">
          What you change here goes live with the draft, which only a tenant admin can do once it changes a rule. A draft sends no alerts itself.
        </p>
        <.actions
          id={@id}
          myself={@myself}
          can_change={@can_change}
          thing={@thing}
          draft={@draft}
          request_draft={@request_draft}
        />
        <p
          :if={@error}
          id={"#{@id}-error"}
          class="alternera-page-note"
          style="color:var(--alternera-page-needed)"
        >
          {@error}
        </p>
        <.rule_form :if={@draft} {assigns} />
        <.waiting_rules
          :if={@waiting}
          id={@id}
          waiting={@waiting}
          can_write={@can_write}
          myself={@myself}
        />
        <.open_now id={@id} open={@open} myself={@myself} thing={@thing} current_user={@current_user} />
        <h3 class="alternera-here-h">What raises alerts here</h3>
        <.rules {assigns} lit={@host_lit} light={{"flow_alerts_light", @host}} />
        <.fixed_note id={@id} host={@host} lit={@host_lit} />
        <.before :if={is_nil(@request_draft)} id={@id} before={@before} thing={@thing} />
      </div>
    </aside>
    """
  end

  def render(%{thing: %{kind: :system}} = assigns) do
    ~H"""
    <section id={@id} class="alternera-card alternera-here-card" data-palette-section="Alerts">
      <%!-- Sub-tabs in the card's top, as "Search | Advanced Search". --%>
      <div
        class="flex items-center border-b border-gray-200 dark:border-gray-700 px-3"
        role="tablist"
        aria-label={"Alerts about #{@thing.name}"}
      >
        <button
          :for={
            {tab, label, count} <- [
              {"open", "Open", length(@open)},
              {"before", "Before", length(@before)},
              {"rules", "What raises them", length(@own) + length(@raisers) + length(@fixed || [])}
            ]
          }
          type="button"
          role="tab"
          id={"#{@id}-sub-#{tab}"}
          aria-selected={to_string(@sub == tab)}
          class={["alternera-tab px-4 py-3 -mb-px", @sub == tab && "alternera-tab-active"]}
          phx-click="sub"
          phx-value-tab={tab}
          phx-target={@myself}
        >
          {label} <span class="alternera-here-count">{count}</span>
        </button>
        <span class="grow"></span>
        <.help_link topic={:system_alerts} />
      </div>
      <p
        :if={@error}
        id={"#{@id}-error"}
        class="alternera-page-note px-4 pt-3"
        style="color:var(--alternera-page-needed)"
      >
        {@error}
      </p>
      <.sys_open
        :if={@sub == "open"}
        id={@id}
        open={@open}
        thing={@thing}
        myself={@myself}
        current_user={@current_user}
      />
      <.sys_before
        :if={@sub == "before"}
        id={@id}
        before={@before}
        thing={@thing}
        own={@own}
        solved={@solved}
      />
      <.sys_rules :if={@sub == "rules"} {assigns} />
    </section>
    """
  end

  attr :title, :string, required: true
  attr :line, :string, required: true
  slot :inner_block

  # A sub-tab's header: its title, one sentence, buttons on the right.
  defp sub_head(assigns) do
    ~H"""
    <div class="alternera-here-head">
      <div>
        <b>{@title}</b>
        <span>{@line}</span>
      </div>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :open, :list, required: true
  attr :thing, :map, required: true
  attr :myself, :any, required: true
  attr :current_user, :any, required: true

  defp sys_open(assigns) do
    ~H"""
    <div id={"#{@id}-open"}>
      <.sub_head
        title="Open alerts"
        line={"Alerts that are open now and are about #{@thing.name}. One alert can be about several things."}
      />
      <table class="alternera-table">
        <thead>
          <tr>
            <th>Alert</th><th>Also about</th><th>Since</th><th>Who has it</th><th></th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@open == []}>
            <td colspan="5" class="alternera-page-note">Nothing is open.</td>
          </tr>
          <tr :for={alert <- @open} id={"#{@id}-open-#{alert.id}"}>
            <td>
              <.link navigate={~p"/alerts/#{"ALR-#{alert.number}"}"} class="alternera-row-link"><b>{alert.title}</b></.link>
              <div :if={alert.summary not in [nil, ""]} class="alternera-here-under">
                {alert.summary}
              </div>
            </td>
            <td>{also_about(alert, @thing)}</td>
            <td class="whitespace-nowrap">{when_words(alert.opened_at)}</td>
            <td id={"#{@id}-holder-#{alert.id}"}>{holder_name(alert, @current_user)}</td>
            <td class="text-right">
              <.alternera_button
                :if={is_nil(alert.holder_id)}
                id={"#{@id}-take-#{alert.id}"}
                variant="secondary"
                size="xs"
                phx-click="take"
                phx-value-id={alert.id}
                phx-target={@myself}
              >
                I have it
              </.alternera_button>
            </td>
          </tr>
        </tbody>
      </table>
      <p class="alternera-here-foot-line">
        <.link navigate={~p"/alerts"} id={"#{@id}-all-open"} class="alternera-here-link">See all alerts under Alerts</.link>
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :before, :list, required: true
  attr :thing, :map, required: true
  attr :own, :list, required: true
  attr :solved, :any, required: true

  defp sys_before(assigns) do
    assigns = assign(assigns, shown: Enum.take(assigns.before, 10))

    ~H"""
    <div id={"#{@id}-before"}>
      <.sub_head
        title="Earlier alerts"
        line={"Alerts about #{@thing.name} that are over, newest first."}
      />
      <table class="alternera-table">
        <thead>
          <tr>
            <th>Alert</th><th>Raised by</th><th>When</th><th>Lasted</th><th>How it ended</th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@before == []}>
            <td colspan="5" class="alternera-page-note">No alerts ended in the last 30 days.</td>
          </tr>
          <tr :for={alert <- @shown} id={"#{@id}-before-#{alert.id}"}>
            <td>
              <.link navigate={~p"/alerts/#{"ALR-#{alert.number}"}"} class="alternera-row-link"><b>{alert.title}</b></.link>
            </td>
            <td>{raised_by_words(alert, @own)}</td>
            <td class="whitespace-nowrap">{when_words(alert.opened_at)}</td>
            <td class="whitespace-nowrap">{Book.say_duration(Book.lasted(alert))}</td>
            <td>{alert.ended_how || "-"}</td>
          </tr>
        </tbody>
      </table>
      <p class="alternera-here-foot-line">
        <span :if={length(@before) > length(@shown)}>Showing {length(@shown)} of {length(@before)} · </span>
        <.link
          navigate={"/alerts?about=system:#{@thing.id}"}
          id={"#{@id}-all"}
          class="alternera-here-link"
        >
          All alerts about {@thing.name}
        </.link>
        <span :if={@solved && @solved > 0}>
          ·
          <.link
            navigate={"/alerts/kb?" <> URI.encode_query(q: @thing.name)}
            id={"#{@id}-solved"}
            class="alternera-here-link"
          >
            {@solved} solved before
          </.link>
        </span>
      </p>
    </div>
    """
  end

  defp sys_rules(assigns) do
    ~H"""
    <div id={"#{@id}-rules"}>
      <.sub_head
        title="Rules"
        line={"Everything that can raise an alert about #{@thing.name}: your rules, steps in pipelines, and what Alternera watches by itself."}
      >
        <.actions
          id={@id}
          myself={@myself}
          can_change={@can_change}
          thing={@thing}
          draft={@draft}
          request_draft={@request_draft}
        />
      </.sub_head>
      <table class="alternera-table">
        <thead>
          <tr>
            <th>Rule</th><th>Raises when</th><th>Last 30 days</th><th>On</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={view <- @own} id={"#{@id}-rule-#{view.rule.id}"}>
            <td>
              <b>{view.rule.name}</b>
              <div :if={view.chips != []} class="alternera-about-things mt-1">
                <span :for={{kind, value} <- view.chips} class="alternera-about-thing"><em style="margin:0 5px 0 0">{kind}</em><code>{value}</code></span>
              </div>
              <div class="alternera-here-under">Your rule</div>
            </td>
            <td>{view.sentence}</td>
            <td><.mini_strip days={view.days} total={view.total} /></td>
            <td>
              <EnabledSwitch.switch_button
                id={"#{@id}-rule-switch-#{view.rule.id}"}
                checked={view.rule.enabled}
                phx-click="toggle_own"
                phx-value-id={view.rule.id}
                phx-target={@myself}
                disabled={!@can_change}
                aria-label={"Watch: #{view.rule.name}"}
              />
            </td>
          </tr>
          <tr :for={step <- @raisers} id={"#{@id}-step-#{step.pipeline_id}-#{step.id}"}>
            <td>
              <b>{step.title}</b>
              <div class="alternera-here-under">
                A step in
                <.link
                  navigate={~p"/pipelines/#{step.pipeline_id}/flow?pipeline_tab=alerts"}
                  id={"#{@id}-step-link-#{step.pipeline_id}-#{step.id}"}
                  class="alternera-here-link"
                >{step.pipeline_name}</.link>
              </div>
            </td>
            <td>{step_line(step) |> blank_dash()}</td>
            <td><.mini_strip days={step.days} total={step.total} /></td>
            <td></td>
          </tr>
          <tr :for={view <- @fixed || []} id={"#{@id}-fixed-#{view.rule.id}"}>
            <td>
              <b>{view.rule.what}</b>
              <span :if={view.differ} class="alternera-here-diff">Own limits here</span>
              <div class="alternera-here-under">Watched by Alternera</div>
            </td>
            <td>
              <%= cond do %>
                <% view.differ && not view.differ.watched -> %>
                  Not watched for {@thing.name}
                  <div class="alternera-here-under">
                    The usual: {first_lower(view.usual)}.<span :if={view.differ.note not in [nil, ""]}> Why: {view.differ.note}</span>
                  </div>
                <% view.differ -> %>
                  {view.here}
                  <div class="alternera-here-under">
                    The usual: {first_lower(view.usual)}.<span :if={view.differ.note not in [nil, ""]}> Why: {view.differ.note}</span>
                  </div>
                <% true -> %>
                  {view.here}
                  <div class="alternera-here-under">The usual limits</div>
              <% end %>
              <div :if={@can_change} class="alternera-here-under">
                <button
                  :if={view.differ}
                  type="button"
                  id={"#{@id}-same-#{view.rule.id}"}
                  class="alternera-here-link"
                  phx-click="same_as_rest"
                  phx-value-rule={view.rule.id}
                  phx-value-place={view.differ.place}
                  phx-target={@myself}
                >
                  Use the usual limits
                </button>
                <.link
                  :if={is_nil(view.differ)}
                  navigate={~p"/alerts/rules"}
                  id={"#{@id}-differ-#{view.rule.id}"}
                  class="alternera-here-link"
                >
                  Set different limits for {@thing.name}
                </.link>
              </div>
            </td>
            <td><.mini_strip days={view.days} total={view.total} /></td>
            <td>
              <EnabledSwitch.switch_button
                id={"#{@id}-fixed-switch-#{view.rule.id}"}
                checked={view.rule.enabled and (is_nil(view.differ) or view.differ.watched)}
                phx-click="toggle_differ"
                phx-value-rule={view.rule.id}
                phx-value-place={@thing.id}
                phx-value-watched={to_string(is_nil(view.differ) or view.differ.watched)}
                phx-target={@myself}
                disabled={!@can_change or not view.rule.enabled}
                aria-label={"Watch #{@thing.name}: #{view.rule.what}"}
              />
            </td>
          </tr>
        </tbody>
      </table>
      <div :if={@draft} class="p-4 border-t border-gray-200 dark:border-gray-700">
        <.rule_form {assigns} />
      </div>
      <p class="alternera-here-foot-line">
        <.link navigate={~p"/alerts/rules"} id={"#{@id}-configure"} class="alternera-here-link">See all rules under Rules</.link>
      </p>
    </div>
    """
  end

  attr :days, :list, required: true
  attr :total, :integer, required: true

  defp mini_strip(assigns) do
    ~H"""
    <div
      class="alternera-would alternera-here-mini"
      role="img"
      aria-label={"#{alerts_count(@total)} in the last 30 days"}
    >
      <i
        :for={n <- @days}
        data-hit={to_string(n > 0)}
        style={"height:#{if n > 0, do: min(6 + n * 6, 16), else: 2}px"}
      ></i>
    </div>
    """
  end

  defp blank_dash(""), do: "-"
  defp blank_dash(text), do: text

  # The other things an alert is about, beside this one.
  defp also_about(alert, thing) do
    case Enum.reject(alert.about || [], &(&1["ref"] == to_string(thing.id))) do
      [] -> "-"
      others -> About.words(others)
    end
  end

  # What raised an alert, in words: a rule's name, or the pipeline or
  # person.
  defp raised_by_words(alert, own) do
    case {alert.raised_by_kind, alert.rule} do
      {:watch, "own:" <> id} ->
        Enum.find_value(own, "Your rule", &(&1.rule.id == id && &1.rule.name))

      {:watch, id} when is_binary(id) ->
        (Rules.get(id) || %{what: "Alternera"}).what

      {:pipeline, _rule} ->
        "the pipeline #{alert.raised_by}"

      {_kind, _rule} ->
        alert.raised_by || "-"
    end
  end

  defp when_words(at) do
    seconds = DateTime.diff(DateTime.utc_now(), at)

    cond do
      seconds < 3_600 -> "#{max(div(seconds, 60), 1)} min ago"
      seconds < 86_400 -> "#{div(seconds, 3_600)} hours ago"
      true -> ago_days(Date.diff(Date.utc_today(), DateTime.to_date(at)))
    end
  end

  defp ago_days(1), do: "yesterday"
  defp ago_days(n), do: "#{n} days ago"

  defp summary(%{request_draft: %{}} = assigns) do
    case Enum.count(assigns.own, & &1.entry.row) do
      0 -> "The draft changes no alert rule yet"
      n -> "The draft changes #{AlertRuleChanges.count(n)}"
    end
  end

  defp summary(assigns) do
    open = if assigns.open == [], do: "Nothing open", else: "#{length(assigns.open)} open"
    name = if assigns.thing.kind == :system, do: assigns.thing.name, else: "this pipeline"

    "#{open} · #{alerts_count(assigns.recent)} in #{@days} days · everything here is about #{name}"
  end

  attr :id, :string, required: true
  attr :myself, :any, required: true
  attr :can_change, :boolean, required: true
  attr :thing, :map, required: true
  attr :draft, :any, required: true
  attr :request_draft, :any, required: true

  defp actions(assigns) do
    ~H"""
    <div :if={@can_change and is_nil(@draft)} class="alternera-here-line">
      <.alternera_button
        id={"#{@id}-new"}
        variant="secondary"
        size="sm"
        phx-click="new_rule"
        phx-target={@myself}
      >
        + New rule
      </.alternera_button>
      <AskAssistant.button
        id={"#{@id}-ask"}
        text={ask_text(@thing, @request_draft)}
        label="Ask the assistant for a rule"
        variant="secondary"
        size="small"
      />
    </div>
    """
  end

  defp ask_text(%{kind: :pipeline, name: name, id: id}, %{intake_id: request}),
    do:
      "In the draft of the pipeline #{name} (#{id}) for request #{request}, write an alert rule " <>
        "for me on the calls it makes: "

  defp ask_text(%{kind: :pipeline, name: name, id: id}, _request_draft),
    do: "Write an alert rule for me on the calls the pipeline #{name} (#{id}) makes: "

  defp ask_text(%{kind: :system, name: name, key: key}, _request_draft),
    do: "Write an alert rule for me on the calls to the system #{name} (#{key}): "

  attr :id, :string, required: true
  attr :open, :list, required: true
  attr :myself, :any, required: true
  attr :thing, :map, required: true
  attr :current_user, :any, required: true

  defp open_now(assigns) do
    ~H"""
    <div :if={@open != []} id={"#{@id}-open"}>
      <h3 class="alternera-here-h">Open now</h3>
      <div class="alternera-here-list">
        <div
          :for={alert <- @open}
          id={"#{@id}-open-#{alert.id}"}
          class="alternera-here-item"
          data-open="true"
        >
          <div class="alternera-here-top">
            <div>
              <b>{alert.title}</b>
              <p>{open_line(alert, @thing)}</p>
            </div>
            <span class="alternera-pill alternera-pill-orange">Open</span>
          </div>
          <div class="alternera-here-foot">
            <span>{holder_words(alert, @current_user)}</span>
            <span class="grow"></span>
            <.alternera_button
              :if={is_nil(alert.holder_id)}
              id={"#{@id}-take-#{alert.id}"}
              variant="secondary"
              size="xs"
              phx-click="take"
              phx-value-id={alert.id}
              phx-target={@myself}
            >
              I have it
            </.alternera_button>
            <.link
              navigate={~p"/alerts/#{"ALR-#{alert.number}"}"}
              id={"#{@id}-open-link-#{alert.id}"}
              class="alternera-here-link"
            >
              Open the alert
            </.link>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp open_line(alert, thing) do
    others = Enum.reject(alert.about || [], &(&1["ref"] == to_string(thing.id)))
    so_far = Book.say_duration(Book.lasted(alert)) <> " so far"
    parts = [alert.summary, so_far, if(others != [], do: "also about " <> About.words(others))]
    parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
  end

  defp holder_words(%{holder: %{id: id} = holder}, user) do
    if user && user.id == id,
      do: "You have it",
      else: "#{MemberName.shown(holder)} has it"
  end

  defp holder_words(_alert, _user), do: "Nobody has it"

  # Who has an alert, for a table's column.
  defp holder_name(%{holder: %{id: id} = holder}, user) do
    if user && user.id == id, do: "You", else: MemberName.shown(holder)
  end

  defp holder_name(_alert, _user), do: "Nobody"

  # What raises alerts here: the own rules, then the steps.
  defp rules(assigns) do
    {event, target} = assigns.light
    assigns = assign(assigns, event: event, target: target)

    ~H"""
    <div id={"#{@id}-rules"} class="alternera-here-list">
      <p :if={@own == [] and @raisers == []} id={"#{@id}-rules-empty"} class="alternera-page-note">
        No rules of your own, and no step raises alerts about {if @thing.kind == :system,
          do: @thing.name,
          else: "this pipeline"}.
      </p>
      <div
        :for={view <- @own}
        id={"#{@id}-rule-#{view.rule.id}"}
        class="alternera-here-item alternera-here-pick"
        data-on={to_string(@lit == view.key)}
        phx-click={@event}
        phx-value-key={view.key}
        phx-target={@target}
      >
        <div class="alternera-here-top">
          <div>
            <span class="alternera-here-kind">
              Your rule
              <AlertRuleChanges.badge
                :if={view.entry.row}
                kind={view.entry.row.kind}
                id={"#{@id}-rule-#{view.rule.id}-mark"}
              />
            </span>
            <button
              type="button"
              class="alternera-here-title"
              phx-click={@event}
              phx-value-key={view.key}
              phx-target={@target}
              aria-pressed={to_string(@lit == view.key)}
            >
              {view.rule.name}
            </button>
            <div :if={view.chips != []} class="alternera-about-things mt-1">
              <span :for={{kind, value} <- view.chips} class="alternera-about-thing"><em style="margin:0 5px 0 0">{kind}</em><code>{value}</code></span>
            </div>
            <p>{view.sentence}</p>
            <p :if={view.was} id={"#{@id}-rule-#{view.rule.id}-was"}>{view.was}</p>
            <p
              :if={@lit == view.key}
              id={"#{@id}-rule-watches-#{view.rule.id}"}
              class="alternera-here-watches"
            >
              {watches_words(view, @calls, @thing)}
            </p>
          </div>
          <EnabledSwitch.switch_button
            id={"#{@id}-rule-switch-#{view.rule.id}"}
            checked={view.rule.enabled}
            phx-click="toggle_own"
            phx-value-id={view.rule.id}
            phx-target={@myself}
            disabled={!@can_change or removed?(view.entry)}
            aria-label={"Watch: #{view.rule.name}"}
          />
        </div>
        <AlertRuleChanges.change
          :if={view.entry.row}
          id={"#{@id}-rule-#{view.rule.id}"}
          entry={view.entry}
          can_change={@can_change}
          target={@myself}
        >
          <.edit_remove :if={not removed?(view.entry)} id={@id} rule={view.rule} myself={@myself} />
        </AlertRuleChanges.change>
        <div :if={@request_draft && is_nil(view.entry.row) && @can_change} class="alternera-here-foot">
          <.edit_remove id={@id} rule={view.rule} myself={@myself} />
        </div>
        <.strip :if={is_nil(@request_draft)} days={view.days} total={view.total} />
      </div>
      <div
        :for={step <- @raisers}
        id={"#{@id}-step-#{step.pipeline_id}-#{step.id}"}
        class="alternera-here-item alternera-here-pick"
        data-on={to_string(@lit == step.key)}
        phx-click={@thing.kind == :pipeline && @event}
        phx-value-key={step.key}
        phx-target={@target}
      >
        <div class="alternera-here-top">
          <div>
            <span class="alternera-here-kind">{if @thing.kind == :pipeline,
              do: "A step in the flow",
              else: "A step in a pipeline"}</span>
            <%= if @thing.kind == :pipeline do %>
              <button
                type="button"
                class="alternera-here-title"
                phx-click={@event}
                phx-value-key={step.key}
                phx-target={@target}
                aria-pressed={to_string(@lit == step.key)}
              >
                Raise an alert: "{step.title}"
              </button>
            <% else %>
              <b class="block">{step.pipeline_name} raises "{step.title}"</b>
            <% end %>
            <p :if={step_line(step) != ""}>{step_line(step)}</p>
          </div>
        </div>
        <.strip :if={is_nil(@request_draft)} days={step.days} total={step.total}>
          <.link
            :if={@thing.kind == :system}
            navigate={~p"/pipelines/#{step.pipeline_id}/flow?pipeline_tab=alerts"}
            id={"#{@id}-step-link-#{step.pipeline_id}-#{step.id}"}
            class="alternera-here-link"
          >
            Open the pipeline
          </.link>
        </.strip>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :rule, :map, required: true
  attr :myself, :any, required: true

  defp edit_remove(assigns) do
    ~H"""
    <.alternera_button
      id={"#{@id}-rule-#{@rule.id}-edit"}
      variant="secondary"
      size="xs"
      phx-click="edit_rule"
      phx-value-id={@rule.id}
      phx-target={@myself}
    >
      Edit
    </.alternera_button>
    <.alternera_button
      id={"#{@id}-rule-#{@rule.id}-remove"}
      variant="danger-outline"
      size="xs"
      phx-click="remove_rule"
      phx-value-id={@rule.id}
      phx-target={@myself}
    >
      Remove
    </.alternera_button>
    """
  end

  attr :id, :string, required: true
  attr :waiting, :map, required: true
  attr :can_write, :boolean, required: true
  attr :myself, :any, required: true

  # What requests' drafts changed, put into the pipeline and not live yet.
  defp waiting_rules(assigns) do
    ~H"""
    <div id={"#{@id}-waiting"}>
      <h3 class="alternera-here-h">Waits to go live</h3>
      <p class="alternera-page-note mt-1">
        <%= cond do %>
          <% not @waiting.overdue? -> %>
            Changed in a request's draft. A tenant admin makes these live with the release of the pipeline.
          <% @waiting.may_make_live? -> %>
            Changed in a request's draft, and the pipeline is live already.
          <% true -> %>
            Changed in a request's draft, and the pipeline is live already. A tenant admin makes these live here.
        <% end %>
      </p>
      <div class="alternera-here-list">
        <div
          :for={entry <- @waiting.entries}
          id={"#{@id}-waiting-#{entry.row.id}"}
          class="alternera-here-item"
        >
          <span class="alternera-here-kind">
            Revision {entry.row.revision} <AlertRuleChanges.badge kind={entry.row.kind} />
          </span>
          <b class="block">{entry.rule.name}</b>
          <p>{own_sentence(entry.rule)}</p>
          <p :if={entry.row.request_title}>For {entry.row.request_title}</p>
          <AlertRuleChanges.change
            id={"#{@id}-waiting-#{entry.row.id}"}
            entry={entry}
            can_change={@can_write}
            target={@myself}
            undo="Drop the change"
          />
        </div>
      </div>
      <.alternera_button
        :if={@waiting.overdue? and @waiting.may_make_live?}
        id={"#{@id}-waiting-make-live"}
        size="sm"
        class="mt-2"
        phx-click="make_rules_live"
        phx-target={@myself}
      >
        Make them live
      </.alternera_button>
    </div>
    """
  end

  # What a lit rule watches, in words: the calls lit beside it.
  defp watches_words(view, calls, thing) do
    names =
      for call <- calls,
          call.id in view.watches,
          do:
            if(thing.kind == :pipeline,
              do: "\"#{call.name}\"",
              else: "#{call.method} #{call.path}"
            )

    case {names, thing.kind} do
      {[], :pipeline} -> "It watches no Request step of this flow."
      {[], :system} -> "It watches none of the calls listed on the right."
      {[one], :pipeline} -> "It watches the step #{one}, lit in the flow."
      {many, :pipeline} -> "It watches the steps #{and_list(many)}, lit in the flow."
      {[one], :system} -> "It watches #{one}, lit on the right."
      {many, :system} -> "It watches #{and_list(many)}, lit on the right."
    end
  end

  defp step_line(step) do
    [step.summary, step.closes_when && "ends when #{step.closes_when}"]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  attr :days, :list, required: true
  attr :total, :integer, required: true
  slot :inner_block

  defp strip(assigns) do
    ~H"""
    <div class="alternera-here-foot">
      <div
        class="alternera-would alternera-here-would"
        role="img"
        aria-label={"Raised per day in the last 30 days: #{@total} in all"}
      >
        <i
          :for={n <- @days}
          data-hit={to_string(n > 0)}
          style={"height:#{if n > 0, do: min(6 + n * 6, 18), else: 2}px"}
        ></i>
      </div>
      <span>{alerts_count(@total)} in 30 days</span>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :host, :any, required: true
  attr :lit, :any, required: true

  # On a pipeline: the watched rules apply as everywhere; a click lights
  # every call the flow makes.
  defp fixed_note(assigns) do
    ~H"""
    <div
      id={"#{@id}-fixed"}
      class="alternera-here-item alternera-here-pick"
      data-on={to_string(@lit == "fixed")}
      phx-click="flow_alerts_light"
      phx-value-key="fixed"
      phx-target={@host}
    >
      <span class="alternera-here-kind">Watched by Alternera</span>
      <b class="block">The usual limits apply here, as everywhere else</b>
      <p>
        Alternera tells you when calls are refused or fail, answers are slow, a host cannot be reached or a schedule did not run. Nothing to set up.
      </p>
      <div class="alternera-here-foot">
        <span class="grow"></span>
        <.link navigate={~p"/alerts/rules"} id={"#{@id}-fixed-configure"} class="alternera-here-link">Rules</.link>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :before, :list, required: true
  attr :thing, :map, required: true
  attr :solved, :any, default: nil

  defp before(assigns) do
    ~H"""
    <div id={"#{@id}-before"}>
      <h3 :if={@thing.kind == :pipeline} class="alternera-here-h">Before</h3>
      <div class="alternera-here-list" style="gap:6px">
        <p :if={@before == []} class="alternera-page-note">No alerts ended in the last 30 days.</p>
        <div
          :for={alert <- Enum.take(@before, 3)}
          id={"#{@id}-before-#{alert.id}"}
          class="alternera-here-before"
        >
          <span class="alternera-pill alternera-pill-gray">Over</span>
          <.link navigate={~p"/alerts/#{"ALR-#{alert.number}"}"} class="grow">{alert.title}</.link>
          <span class="alternera-page-note">{ago(alert)} · {Book.say_duration(Book.lasted(alert))}</span>
        </div>
        <p class="alternera-here-line" style="margin:0">
          <.link
            navigate={"/alerts?about=#{@thing.kind}:#{@thing.id}"}
            id={"#{@id}-all"}
            class="alternera-here-link"
          >
            All alerts about {@thing.name}
          </.link>
          <span :if={@solved && @solved > 0} class="alternera-page-note">·</span>
          <.link
            :if={@solved && @solved > 0}
            navigate={"/alerts/kb?" <> URI.encode_query(q: @thing.name)}
            id={"#{@id}-solved"}
            class="alternera-here-link"
          >
            {@solved} solved before
          </.link>
        </p>
      </div>
    </div>
    """
  end

  defp ago(alert) do
    days = Date.diff(Date.utc_today(), DateTime.to_date(alert.opened_at))

    case days do
      0 -> "today"
      1 -> "yesterday"
      n -> "#{n} days ago"
    end
  end

  # The form: the thing given, the calls picked by a click or conditions.
  defp rule_form(assigns) do
    assigns =
      assign(assigns,
        answers: Draft.answers(),
        condition_types: Draft.condition_types(),
        to_options: to_options(assigns)
      )

    ~H"""
    <form
      id={"#{@id}-form"}
      class="alternera-here-form"
      phx-change="draft"
      phx-submit="save_rule"
      phx-target={@myself}
    >
      <div>
        <label for={"#{@id}-form-name"}>Name of the rule</label>
        <input
          id={"#{@id}-form-name"}
          name="rule[name]"
          value={@draft["name"]}
          placeholder="e.g. Forecasts fail"
          class="alternera-input-sm w-full"
          phx-debounce="400"
        />
      </div>
      <div>
        <%= if @thing.kind == :pipeline do %>
          <label for={"#{@id}-form-to"}>Calls made by this pipeline, to</label>
          <select id={"#{@id}-form-to"} name="rule[to]" class="alternera-input-sm">
            <option
              :for={{label, value} <- @to_options}
              value={value}
              selected={@draft["to"] == value}
            >
              {label}
            </option>
          </select>
        <% else %>
          <label for={"#{@id}-form-by"}>Calls to {@thing.name}, made by</label>
          <select id={"#{@id}-form-by"} name="rule[made_by]" class="alternera-input-sm">
            <option value="" selected={@draft["made_by"] == ""}>any pipeline</option>
            <option :for={{name, id} <- @pipelines} value={id} selected={@draft["made_by"] == id}>
              {name}
            </option>
          </select>
        <% end %>
        <p
          :if={@picked || @thing.kind == :pipeline}
          id={"#{@id}-form-picked"}
          class="alternera-page-note mt-1"
          style="font-size:12.5px"
        >
          {@picked || "Or click a Request step in the flow to watch its call."}
        </p>
      </div>
      <div>
        <label>Calls where</label>
        <div id={"#{@id}-form-conditions"} class="space-y-2">
          <ConditionEditor.picker
            id={"#{@id}-form-add-condition"}
            types={@condition_types}
            target={@myself}
            hook="ResetPicker"
            aria_label="Add a condition on the calls"
          />
          <p :if={@draft["conditions"] == %{}} class="alternera-page-note" style="font-size:12.5px">
            No conditions: every one of these calls counts.
          </p>
          <ConditionEditor.rows
            id_prefix={"#{@id}-form-condition-"}
            conditions={@draft["conditions"]}
            target={@myself}
            numbered_labels
          />
        </div>
      </div>
      <div>
        <label>Raise it when</label>
        <div class="alternera-rule-inline">
          <select name="rule[compare]" class="alternera-input-sm" aria-label="More or fewer">
            <option value="more" selected={@draft["compare"] == "more"}>more than</option>
            <option value="fewer" selected={@draft["compare"] == "fewer"}>fewer than</option>
          </select>
          <input
            type="number"
            min="0"
            name="rule[amount]"
            value={@draft["amount"]}
            class="alternera-input-sm alternera-rule-num"
            phx-debounce="400"
            aria-label="How many"
          />
          <select name="rule[answer]" class="alternera-input-sm" aria-label="Which answers">
            <option :for={{v, l} <- @answers} value={v} selected={@draft["answer"] == v}>{l}</option>
          </select>
          <input
            :if={@draft["answer"] == "status"}
            type="number"
            min="100"
            max="599"
            name="rule[status]"
            value={@draft["status"]}
            class="alternera-input-sm alternera-rule-num"
            placeholder="404"
            phx-debounce="400"
            aria-label="Status"
          />
          <span :if={@draft["answer"] == "slower"} class="alternera-rule-inline">
            <input
              type="number"
              min="1"
              name="rule[slower_ms]"
              value={@draft["slower_ms"]}
              class="alternera-input-sm alternera-rule-num"
              placeholder="2000"
              phx-debounce="400"
              aria-label="Milliseconds"
            /> ms
          </span>
        </div>
        <div class="alternera-rule-inline mt-1">
          over
          <input
            type="number"
            min="1"
            max="60"
            name="rule[window]"
            value={@draft["window"]}
            class="alternera-input-sm alternera-rule-num"
            phx-debounce="400"
            aria-label="Minutes counted"
          /> minutes
        </div>
      </div>
      <.form_preview id={"#{@id}-form-preview"} preview={@preview} />
      <p id={"#{@id}-form-about"} class="alternera-page-note" style="font-size:12.5px;margin:0">
        {told_line(@told)}
      </p>
      <p :if={@draft_error} class="alternera-page-note" style="color:var(--alternera-page-needed)">
        {@draft_error}
      </p>
      <div class="alternera-here-line" style="justify-content:flex-end">
        <.alternera_button
          id={"#{@id}-form-discard"}
          variant="secondary"
          size="sm"
          phx-click="discard"
          phx-target={@myself}
        >{if @editing, do: "Cancel", else: "Discard"}</.alternera_button>
        <.alternera_button id={"#{@id}-form-save"} type="submit" size="sm">
          {save_words(@request_draft, @editing)}
        </.alternera_button>
      </div>
    </form>
    """
  end

  # On a pipeline: anything it calls, or a system one of its steps calls.
  defp to_options(%{thing: %{kind: :pipeline} = thing} = assigns) do
    called =
      assigns.calls
      |> Enum.map(& &1.system_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.flat_map(fn id ->
        Enum.find_value(assigns.systems, [], &(&1.id == id && [{&1.name, "system:" <> id}]))
      end)

    options = [{"anything it calls", "pipeline:#{thing.id}"} | called]
    value = assigns.draft["to"]

    if List.keymember?(options, value, 1),
      do: options,
      else: options ++ [{other_place(value, names(assigns)), value}]
  end

  defp to_options(_assigns), do: []

  # A rule edited that is on calls the list above does not have.
  defp other_place("all", _names), do: "anywhere"
  defp other_place(value, names), do: Map.get(names, value, value)

  defp save_words(nil, _editing), do: "Add the rule"
  defp save_words(_request_draft, nil), do: "Add to the draft"
  defp save_words(_request_draft, _rule), do: "Save in the draft"

  defp told_line(nil), do: ""

  defp told_line({about, told}) do
    about_words = "The alert will be about #{About.words(about)}."

    told_words =
      case told do
        [] ->
          "Nobody would be told: nobody looks after it or decides about it yet."

        people ->
          and_list(Enum.map(people, &"#{&1["name"]} #{first_lower(&1["why"])}")) <>
            ", so they would be told."
      end

    about_words <> " " <> told_words
  end

  # "Decides about the ERP" as part of a sentence.
  defp first_lower(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest
  defp first_lower(other), do: to_string(other)

  defp alerts_count(0), do: "No alerts"
  defp alerts_count(1), do: "1 alert"
  defp alerts_count(n), do: "#{n} alerts"

  defp and_list([one]), do: one
  defp and_list(items), do: Enum.join(Enum.drop(items, -1), ", ") <> " and " <> List.last(items)

  attr :id, :string, required: true
  attr :preview, :any, required: true

  defp form_preview(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <%= case @preview do %>
        <% :loading -> %>
          <label>Would have raised in the last 30 days: counting…</label>
          <div class="alternera-would" aria-hidden="true" style="height:22px">
            <i :for={_ <- 1..30}></i>
          </div>
        <% {:error, message} -> %>
          <label>Would have raised in the last 30 days</label>
          <p class="alternera-page-note">{message}</p>
        <% %{days: days, total: total} -> %>
          <label>
            Would have raised in the last 30 days:
            <b id={"#{@id}-total"}>{total} {if total == 1, do: "time", else: "times"}</b>
          </label>
          <div
            class="alternera-would"
            role="img"
            aria-label={"Raised per day in the last 30 days: #{total} in all"}
            style="height:22px"
          >
            <i
              :for={n <- days}
              data-hit={to_string(n > 0)}
              style={"height:#{if n > 0, do: min(6 + n * 6, 20), else: 2}px"}
            ></i>
          </div>
        <% _ -> %>
      <% end %>
    </div>
    """
  end
end
