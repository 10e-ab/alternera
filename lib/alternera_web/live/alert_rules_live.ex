defmodule AlterneraWeb.AlertRulesLive do
  @moduledoc """
  Rules, `/alerts/rules` (`alert-rules-page.html`): the Rules
  tab beside Alerts and Solved before (`AlterneraWeb.AlertsLive`).

    * Watched by Alternera: the fixed rules, on from the start, the same
      for all traffic unless a system or a host nobody has named differs.
      A row opens to change every number in the rule's sentence, with how
      often it would have raised in the last 30 days (`Alerts.Preview`,
      asked in a task while the numbers change), where it differs, who is
      told, how urgent and the quiet hours.
    * The tenant's own rules on calls to or from a system, an unnamed
      host, an API it publishes, a client, a pipeline or all traffic,
      written in the same form as "New rule", with the same preview. Each
      watches the traffic of one environment (Live, the requests in none,
      unless it names one), at once, with no release; Copy to… makes a
      rule of its own in another environment, watching or turned off.
      A rule about a pipeline's calls that no step of the pipeline makes
      any more says so (`Alerts.ReleaseCheck.matching_nothing/3`).
    * The pipelines with a step "Raise an alert", with what their alerts
      are about.

  Every member reads; a tenant admin changes (`Alerts.Settings`). The
  calls are counted live by the proxy (`Alternera.CallCounts`); a change
  reaches the counting on every node at once.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.ListTabs, only: [list_tabs: 1]
  import AlterneraWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]

  alias Alternera.Alerts.{About, Book, Preview, ReleaseCheck, Rules, Settings}
  alias Alternera.Landscape.{People, Systems}
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.AlertRuleDraft, as: Draft
  alias AlterneraWeb.Components.AskAssistant
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.Components.EnabledSwitch
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
  on_mount AlterneraWeb.Components.ListTabs

  @parts [
    {"decides", "Who decides about what it is about"},
    {"looks_after", "Who looks after it"},
    {"is_told", "Who is told about it"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Rules")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(rules: [], own: [], systems: [], people: [], clients: [], alerts: [], raisers: [])
     |> assign(hosts: [], apis: [], pipelines: [], environments: [], matching_nothing: %{})
     |> assign(list_error: nil, open: nil, draft: nil, draft_error: nil, preview: nil)
     |> assign(:tab_counts, %{alerts: nil, rules: nil, entries: nil})
     |> load()}
  end

  @impl true
  # `?rule=<id>` opens one of the tenant's own rules (the Releases tab's
  # "Open the rule").
  def handle_params(%{"rule" => id}, _uri, socket) do
    if Enum.any?(socket.assigns.own, &(&1.id == id)),
      do: {:noreply, socket |> open({:own, id}) |> preview()},
      else: {:noreply, socket}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # ── loading ─────────────────────────────────────────────────────────

  defp load(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with {:ok, rules} <- Settings.rules(tenant_id, user),
         {:ok, own} <- Settings.own_rules(tenant_id, user),
         {:ok, systems} <- Systems.list(tenant_id, user),
         {:ok, people} <- People.list(tenant_id, user),
         {:ok, alerts} <- Book.list(tenant_id, user, days: 30),
         {:ok, pipelines} <- Ash.read(Pipeline, actor: user, tenant: tenant_id) do
      assign(socket,
        rules: rules,
        own: own,
        systems: systems,
        people: people,
        clients: ClientCondition.options(tenant_id, user),
        alerts: alerts,
        raisers: raising_pipelines(pipelines, alerts),
        pipelines: pipelines |> Enum.map(&{&1.name, &1.id}) |> Enum.sort(),
        hosts: unnamed_hosts(tenant_id, rules, own, alerts),
        apis: published_apis(tenant_id, user),
        environments: EnvironmentTag.stages(tenant_id, user),
        matching_nothing: ReleaseCheck.matching_nothing(tenant_id, own),
        list_error: nil,
        tab_counts:
          AlterneraWeb.AlertsLive.tab_counts(tenant_id, user, %{
            rules: length(rules) + length(own)
          })
      )
    else
      {:error, error} ->
        Logger.error(
          "Alert rules: reading the alert configuration of #{tenant_id} failed: #{inspect(error)}"
        )

        assign(socket, list_error: "The alert configuration could not be read.")
    end
  end

  # The hosts nobody has named that had calls in the last 7 days or an
  # alert in the last 30, and the ones the rules already name, for "Where
  # it differs" and "Calls to or from".
  defp unnamed_hosts(tenant_id, rules, own, alerts) do
    sql = """
    SELECT DISTINCT host FROM alert_call_minutes
    WHERE tenant_id = $1 AND host IS NOT NULL AND minute >= $2
    ORDER BY host LIMIT 200
    """

    from = NaiveDateTime.add(NaiveDateTime.utc_now(), -7 * 86_400, :second)

    seen =
      case Alternera.Repo.query(sql, [Ecto.UUID.dump!(tenant_id), from]) do
        {:ok, %{rows: rows}} ->
          List.flatten(rows)

        {:error, error} ->
          Logger.error(
            "Alert rules: reading the unnamed hosts of #{tenant_id} failed: #{inspect(error)}"
          )

          []
      end

    named =
      Enum.flat_map(rules, fn rule -> for s <- rule.systems, s.host, do: s.host end) ++
        for(rule <- own, rule.scope == :host, do: rule.ref) ++
        for(alert <- alerts, %{"kind" => "host", "ref" => host} <- alert.about, do: host)

    (seen ++ named) |> Enum.uniq() |> Enum.sort()
  end

  defp published_apis(tenant_id, user) do
    case Ash.read(Alternera.Pipelines.ApiDefinition, actor: user, tenant: tenant_id) do
      {:ok, apis} ->
        apis |> Enum.filter(& &1.reverse_site_id) |> Enum.map(&{&1.name, &1.id}) |> Enum.sort()

      {:error, error} ->
        Logger.error("Alert rules: reading the APIs of #{tenant_id} failed: #{inspect(error)}")
        []
    end
  end

  # ── events: opening and drafting ────────────────────────────────────

  @impl true
  def handle_event("open", %{"kind" => kind, "id" => id}, socket) do
    target = {String.to_existing_atom(kind), id}

    if socket.assigns.open == target,
      do: {:noreply, assign(socket, open: nil, draft: nil, preview: nil, draft_error: nil)},
      else: {:noreply, socket |> open(target) |> preview()}
  end

  def handle_event("new_rule", _params, socket),
    do: {:noreply, socket |> open({:own, "new"}) |> preview()}

  def handle_event("draft", params, socket) do
    draft = draft_from(socket.assigns.open, params, socket.assigns.draft)
    {:noreply, socket |> assign(draft: draft) |> preview()}
  end

  def handle_event("urgency", %{"urgency" => urgency}, socket)
      when urgency in ~w(low normal high),
      do: {:noreply, assign(socket, draft: Map.put(socket.assigns.draft, "urgency", urgency))}

  def handle_event("also_remove", %{"person" => id}, socket) do
    draft = Map.update(socket.assigns.draft, "also", [], &List.delete(&1, id))
    {:noreply, assign(socket, draft: draft)}
  end

  def handle_event("discard", _params, socket) do
    case socket.assigns.open do
      {:own, "new"} ->
        {:noreply, assign(socket, open: nil, draft: nil, preview: nil, draft_error: nil)}

      target ->
        {:noreply, socket |> open(target) |> preview()}
    end
  end

  # ── events: saving ──────────────────────────────────────────────────

  # The own rule's conditions (`ConditionEditor`): drafted like its other
  # fields, a key per condition.
  def handle_event("add_condition", %{"condition_type" => type}, socket)
      when type != "" and socket.assigns.draft != nil,
      do: {:noreply, change_draft(socket, &Draft.add_condition(&1, type))}

  def handle_event("add_condition", _no_pick, socket), do: {:noreply, socket}

  def handle_event("remove_condition", %{"key" => key}, socket),
    do:
      {:noreply,
       change_draft(socket, &Draft.update_conditions(&1, fn c -> Map.delete(c, key) end))}

  def handle_event("update_condition", %{"client_condition" => _} = params, socket) do
    {key, value} = ClientCondition.changed(params)
    {:noreply, change_condition(socket, key, "value", value)}
  end

  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ),
      do: {:noreply, change_condition(socket, key, field, value)}

  def handle_event("update_condition_operator", params, socket) do
    case Enum.find(params, fn {name, _value} -> String.starts_with?(name, "operator_") end) do
      {"operator_" <> key, value} when is_binary(value) ->
        {:noreply, change_condition(socket, key, "operator", value)}

      _none ->
        {:noreply, socket}
    end
  end

  def handle_event(_event, _params, %{assigns: %{can_admin: false}} = socket),
    do: {:noreply, put_flash(socket, :error, "Only a tenant admin configures alerts.")}

  def handle_event("save_rule", params, socket) do
    {:watched, id} = socket.assigns.open
    draft = draft_from(socket.assigns.open, params, socket.assigns.draft)

    attrs = %{
      settings: draft["settings"],
      tell: Draft.tell_of(draft),
      urgency: String.to_existing_atom(draft["urgency"]),
      quiet_from: if(draft["quiet_on"], do: draft["quiet_from"], else: nil),
      quiet_to: if(draft["quiet_on"], do: draft["quiet_to"], else: nil)
    }

    saved(
      socket,
      Settings.set_rule(socket.assigns.tenant_id, socket.assigns.current_user, id, attrs),
      "Saved."
    )
  end

  def handle_event("reset_rule", _params, socket) do
    {:watched, id} = socket.assigns.open

    saved(
      socket,
      Settings.set_rule(socket.assigns.tenant_id, socket.assigns.current_user, id, %{reset: true}),
      "Back to Alternera's numbers."
    )
  end

  def handle_event("toggle_rule", %{"rule" => id}, socket) do
    rule = Enum.find(socket.assigns.rules, &(&1.id == id))
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    saved(socket, Settings.set_rule(tenant_id, user, id, %{enabled: not rule.enabled}), nil)
  end

  def handle_event("add_differ", %{"place" => ""}, socket), do: {:noreply, socket}

  def handle_event("add_differ", %{"place" => place}, socket) do
    {:watched, id} = socket.assigns.open

    saved(
      socket,
      Settings.set_rule_system(
        socket.assigns.tenant_id,
        socket.assigns.current_user,
        id,
        place,
        %{watched: true}
      ),
      nil
    )
  end

  def handle_event("save_differ", %{"place" => place} = params, socket) do
    {:watched, id} = socket.assigns.open

    attrs = %{
      watched: params["watched"] == "true",
      settings: params["settings"] || %{},
      note: params["note"]
    }

    saved(
      socket,
      Settings.set_rule_system(
        socket.assigns.tenant_id,
        socket.assigns.current_user,
        id,
        place,
        attrs
      ),
      "Saved."
    )
  end

  def handle_event("same_as_rest", %{"place" => place}, socket) do
    {:watched, id} = socket.assigns.open

    saved(
      socket,
      Settings.drop_rule_system(socket.assigns.tenant_id, socket.assigns.current_user, id, place),
      nil
    )
  end

  def handle_event("save_own", params, socket) do
    draft = draft_from(socket.assigns.open, params, socket.assigns.draft)
    attrs = Draft.attrs(draft, scope_names(socket.assigns))
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    result =
      case socket.assigns.open do
        {:own, "new"} ->
          Settings.create_own_rule(tenant_id, user, attrs)

        {:own, id} ->
          with {:ok, rule} <- Settings.own_rule(tenant_id, user, id),
               do: Settings.update_own_rule(rule, user, attrs)
      end

    case result do
      {:ok, rule} ->
        {:noreply,
         socket
         |> load()
         |> assign(open: nil, draft: nil, preview: nil, draft_error: nil)
         |> put_flash(:info, "Saved \"#{rule.name}\". It counts from the next call on.")}

      {:error, error} ->
        {:noreply, assign(socket, draft: draft, draft_error: Alternera.ErrorMessage.human(error))}
    end
  end

  def handle_event("toggle_own", %{"id" => id}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    result =
      with {:ok, rule} <- Settings.own_rule(tenant_id, user, id),
           do: Settings.update_own_rule(rule, user, %{enabled: not rule.enabled})

    saved(socket, result, nil)
  end

  # A copy is a rule of its own: its own limits, its own switch.
  def handle_event("copy_own", %{"id" => id, "environment" => environment, "on" => on}, socket) do
    %{tenant_id: tenant_id, current_user: user, environments: environments} = socket.assigns
    environment_id = if environment == "live", do: nil, else: environment

    result =
      with {:ok, %{} = rule} <- Settings.own_rule(tenant_id, user, id) do
        attrs =
          rule
          |> Map.take(Settings.own_fields())
          |> Map.merge(%{environment_id: environment_id, enabled: on == "true"})

        Settings.create_own_rule(tenant_id, user, attrs)
      end

    case result do
      {:ok, nil} ->
        saved(socket, {:error, "The rule is gone."}, nil)

      {:ok, copy} ->
        where = watches(environments, copy.environment_id).name

        state =
          if copy.enabled, do: "It watches from the next call on.", else: "It is turned off."

        {:noreply,
         socket |> load() |> put_flash(:info, "Copied \"#{copy.name}\" to #{where}. #{state}")}

      other ->
        saved(socket, other, nil)
    end
  end

  def handle_event("delete_own", %{"id" => id}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    result =
      with {:ok, rule} <- Settings.own_rule(tenant_id, user, id),
           do: Settings.delete_own_rule(rule, user)

    case result do
      :ok ->
        {:noreply,
         socket
         |> load()
         |> assign(open: nil, draft: nil, preview: nil)
         |> put_flash(:info, "Deleted.")}

      other ->
        saved(socket, other, nil)
    end
  end

  defp saved(socket, {:error, error}, _message) do
    message = if is_binary(error), do: error, else: Alternera.ErrorMessage.human(error)

    {:noreply,
     socket |> assign(:draft_error, message) |> put_flash(:error, "Not saved: #{message}")}
  end

  defp saved(socket, _ok, message) do
    socket = load(socket)

    socket =
      if socket.assigns.open, do: socket |> open(socket.assigns.open) |> preview(), else: socket

    {:noreply, if(message, do: put_flash(socket, :info, message), else: socket)}
  end

  # ── the draft ───────────────────────────────────────────────────────

  defp open(socket, {:watched, id} = target) do
    rule = Enum.find(socket.assigns.rules, &(&1.id == id))
    assign(socket, open: target, draft: watched_draft(rule), draft_error: nil)
  end

  defp open(socket, {:own, "new"} = target),
    do: assign(socket, open: target, draft: Draft.new(), draft_error: nil)

  defp open(socket, {:own, id} = target) do
    rule = Enum.find(socket.assigns.own, &(&1.id == id))
    assign(socket, open: target, draft: Draft.of(rule), draft_error: nil)
  end

  defp watched_draft(rule) do
    %{
      "settings" => Map.new(rule.numbers, fn {k, v} -> {k, to_string(v)} end),
      "urgency" => to_string(rule.urgency),
      "quiet_on" => not is_nil(rule.quiet_from),
      "quiet_from" => rule.quiet_from || "22:00",
      "quiet_to" => rule.quiet_to || "07:00"
    }
    |> Map.merge(Draft.tell(rule.tell))
  end

  # The form's params over the draft (`AlertRuleDraft.from_params/2`).
  defp draft_from(_open, params, draft), do: Draft.from_params(draft, params)

  defp change_condition(socket, key, field, value),
    do: change_draft(socket, &Draft.put_condition(&1, key, field, value))

  defp change_draft(%{assigns: %{draft: %{"conditions" => _} = draft}} = socket, fun),
    do: socket |> assign(draft: fun.(draft)) |> preview()

  defp change_draft(socket, _fun), do: socket

  # "Calls to or from": its choices by group, each `{label, value}`.
  defp scope_options(assigns) do
    [
      {"Systems", Enum.map(assigns.systems, &{&1.name, "system:" <> &1.id})},
      {"Hosts, not named", Enum.map(assigns.hosts, &{&1, "host:" <> &1})},
      {"APIs you publish", Enum.map(assigns.apis, fn {name, id} -> {name, "api:" <> id} end)},
      {"Clients", Enum.map(assigns.clients, fn {label, id} -> {label, "client:" <> id} end)},
      {"Pipelines", Enum.map(assigns.pipelines, fn {name, id} -> {name, "pipeline:" <> id} end)}
    ]
    |> Enum.reject(fn {_group, options} -> options == [] end)
  end

  defp scope_names(assigns),
    do:
      for(
        {_group, options} <- scope_options(assigns),
        {label, value} <- options,
        into: %{},
        do: {value, label}
      )

  # The line under "Calls to or from": what the alert is about.
  defp about_line("all", _names),
    do:
      "The alert is about each system or host the calls go to, and each pipeline that made them."

  defp about_line("host:" <> host, _names),
    do:
      "The alert is about the host #{host}, which nobody has named, and about each pipeline that made the calls. Nobody has a part in a host, so the admins are told."

  defp about_line("pipeline:" <> _ = value, names),
    do:
      "The alert is about the pipeline #{Map.get(names, value, "picked")}, whichever system its calls go to."

  defp about_line("api:" <> _ = value, names),
    do:
      "The alert is about the API #{Map.get(names, value, "picked")}, and about each pipeline that made the calls."

  defp about_line("client:" <> _ = value, names),
    do:
      "The alert is about the client #{Map.get(names, value, "picked")}, and about each pipeline that made the calls."

  defp about_line(value, names),
    do:
      "The alert is about #{Map.get(names, value, "the system")}, and about each pipeline that made the calls."

  # What an own rule's calls go to or come from, in words.
  # The environment a rule watches, as the tag shows it: Live for none.
  defp watches(_environments, nil), do: %{name: "Live", color: nil}

  defp watches(environments, id) do
    case EnvironmentTag.find(environments, id) do
      nil -> %{name: "(environment not offered)", color: nil}
      environment -> %{name: environment.name, color: environment.color}
    end
  end

  # Where Copy to… may copy a rule: Live and the environments offered,
  # but the one it watches.
  defp copy_targets(environments, rule) do
    [{"live", "Live"} | Enum.map(environments, &{&1.id, &1.name})]
    |> Enum.reject(fn {key, _name} -> key == (rule.environment_id || "live") end)
  end

  defp scope_words(%{scope: :system} = rule), do: (rule.system && rule.system.name) || "A system"
  defp scope_words(%{scope: :host, ref: host}), do: "#{host} (host, not named)"
  defp scope_words(%{scope: :api} = rule), do: "The API #{rule.ref_name || rule.ref}"
  defp scope_words(%{scope: :client} = rule), do: "The client #{rule.ref_name || rule.ref}"
  defp scope_words(%{scope: :pipeline} = rule), do: "The pipeline #{rule.ref_name || rule.ref}"
  defp scope_words(_rule), do: "All traffic"

  # ── the preview, in a task ──────────────────────────────────────────

  defp preview(%{assigns: %{open: nil}} = socket), do: socket

  defp preview(socket) do
    %{tenant_id: tenant_id, systems: systems, open: open, draft: draft, rules: rules} =
      socket.assigns

    work =
      case open do
        {:watched, id} ->
          rule = Enum.find(rules, &(&1.id == id))

          with true <- Preview.previewable?(id) || :none,
               {:ok, numbers} <- Rules.cast(rule, draft["settings"]) do
            numbers = Map.merge(rule.numbers, numbers)
            fn -> Preview.watched(tenant_id, rule, numbers, rule.systems, systems) end
          else
            :none -> nil
            {:error, message} -> {:error, message}
          end

        {:own, _} ->
          case Draft.preview_rule(draft, scope_names(socket.assigns)) do
            {:ok, rule} -> fn -> Preview.own(tenant_id, rule, systems) end
            {:error, message} -> {:error, message}
          end
      end

    case work do
      nil ->
        assign(socket, :preview, nil)

      {:error, message} ->
        assign(socket, :preview, {:error, message})

      fun ->
        # A preview overtaken by the next change is left to finish and its
        # answer dropped (`handle_async/3`), not killed: a task killed in
        # the middle of a query takes its connection with it.
        gen = (socket.assigns[:preview_gen] || 0) + 1

        socket
        |> assign(preview: :loading, preview_gen: gen)
        |> start_async({:preview, gen}, fun)
    end
  end

  @impl true
  def handle_async(
        {:preview, gen},
        result,
        %{assigns: %{preview_gen: gen, preview: :loading}} = socket
      ),
      do: {:noreply, assign(socket, :preview, preview_result(result))}

  def handle_async({:preview, _stale}, _result, socket), do: {:noreply, socket}

  # What a preview's task gave, for the form.
  @doc false
  def preview_result({:ok, {:error, _error}}), do: {:error, "The history could not be read."}
  def preview_result({:ok, result}), do: result

  def preview_result({:exit, reason}) do
    Logger.error("Alerts: a rule's preview failed: #{inspect(reason)}")
    {:error, "The preview failed."}
  end

  # ── pipelines that raise ────────────────────────────────────────────

  # Each "Raise an alert" step, with what its last alert was about, or,
  # before it raised one, the pipeline and the systems it names.
  defp raising_pipelines(pipelines, alerts) do
    Enum.flat_map(pipelines, fn pipeline ->
      pipeline
      |> steps_of()
      |> Enum.filter(
        &(&1["plugin"] == "raise_alert" and (&1["settings"] || %{})["action"] != "end")
      )
      |> Enum.map(fn step ->
        config = step["settings"] || %{}

        raised =
          Enum.filter(alerts, &(&1.raised_by_kind == :pipeline and &1.raised_by == pipeline.name))

        last = Enum.find(raised, &(&1.title == config["title"] or &1.key == config["key"]))

        %{
          pipeline: pipeline.name,
          pipeline_id: pipeline.id,
          title: config["title"] || "",
          about: if(last, do: last.about, else: [About.pipeline(pipeline.id, pipeline.name)]),
          also: config["also_about"],
          when: config["closes_when"],
          raised: length(raised)
        }
      end)
    end)
  end

  defp steps_of(pipeline) do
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

    [step | nested]
  end

  defp flatten(_other), do: []

  # ── words ───────────────────────────────────────────────────────────

  defp href(tenant_query, path), do: SystemsComponents.href(tenant_query, path)

  defp raised(alerts, rule_key),
    do: Enum.count(alerts, &(&1.raised_by_kind == :watch and &1.rule == rule_key))

  @doc false
  def told_words(tell) do
    tell = Map.merge(Rules.default_tell(), tell || %{})

    parts =
      [{"decides", "Decides"}, {"looks_after", "Looks after"}, {"is_told", "Told"}]
      |> Enum.filter(fn {key, _} -> tell[key] != false end)
      |> Enum.map(&elem(&1, 1))

    parts =
      if (tell["also"] || []) != [], do: parts ++ ["#{length(tell["also"])} more"], else: parts

    case parts do
      [] -> "Nobody"
      [first | rest] -> Enum.join([first | Enum.map(rest, &String.downcase/1)], ", ")
    end
  end

  defp urgency_colour(:high), do: "orange"
  defp urgency_colour("high"), do: "orange"
  defp urgency_colour(_other), do: "gray"

  defp urgency_word(urgency), do: urgency |> to_string() |> String.capitalize()

  defp place_id("host:" <> host), do: "host-" <> String.replace(host, ~r/[^a-zA-Z0-9-]/, "-")
  defp place_id(id), do: id

  defp differ_words(%{systems: []}), do: "-"

  defp differ_words(%{systems: systems}),
    do:
      Enum.map_join(systems, ", ", fn s ->
        if s.watched, do: s.system_name, else: "#{s.system_name} (not watched)"
      end)

  defp own_sentence(rule) do
    compare = if rule.compare == :fewer, do: "Fewer than", else: "More than"
    unit = if rule.unit == :percent, do: "% of calls", else: " calls"
    "#{compare} #{rule.amount}#{unit} #{own_answer(rule)} in #{rule.window} minutes"
  end

  # The calls a rule counts, in the words of the rule form: the condition
  # editor's type and operator labels ("Path starts with"), not the stored
  # names ("path starts_with").
  defp own_calls([]), do: "Every call"

  defp own_calls(conditions) do
    conditions
    |> Enum.map(fn condition ->
      condition = Map.new(condition, fn {key, value} -> {to_string(key), value} end)
      type = condition["type"] && to_string(condition["type"])

      condition =
        case Map.get(condition, "operator") do
          nil -> condition
          operator -> Map.put(condition, "operator", operator_words(type, operator))
        end

      if type, do: Map.put(condition, "type", ConditionEditor.type_label(type)), else: condition
    end)
    |> FlowGraph.conditions_text(60)
  end

  defp operator_words(type, operator) do
    case List.keyfind(ConditionEditor.operators(to_string(type)), to_string(operator), 1) do
      {label, _operator} -> label |> String.replace(~r/ \(.*\)$/, "") |> String.downcase()
      nil -> String.replace(to_string(operator), "_", " ")
    end
  end

  defp own_answer(%{answer: :status, status: status}), do: "answered #{status}"
  defp own_answer(%{answer: :slower, slower_ms: ms}), do: "slower than #{ms} ms"
  defp own_answer(%{answer: :refused}), do: "refused"
  defp own_answer(%{answer: :any}), do: "made"
  defp own_answer(%{answer: answer}), do: "answered #{answer}"

  defp changed_note(rule, draft) do
    case Rules.cast(rule, draft["settings"]) do
      {:ok, given} ->
        rule.fields
        |> Enum.filter(fn {key, _, _, _} ->
          Map.has_key?(given, key) and given[key] != rule.numbers[key]
        end)
        |> Enum.map(fn {key, _, _, _} ->
          "#{key |> String.replace("_", " ")}, from #{rule.numbers[key]} to #{given[key]}"
        end)
        |> case do
          [] -> nil
          changes -> "Changed: " <> Enum.join(changes, "; ")
        end

      {:error, _message} ->
        nil
    end
  end

  defp person_name(people, id), do: Enum.find_value(people, "?", &(&1.id == id && &1.name))

  defp field(rule, key), do: Enum.find(rule.fields, &(elem(&1, 0) == key))

  # ── render ──────────────────────────────────────────────────────────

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
      current_uri={href(@tenant_query, "/alerts/rules")}
      active_section={:alerts}
    >
      <:heading>
        <.page_heading title="Rules"><.help_link topic={:alert_rules} /></.page_heading>
      </:heading>
      <:lede>
        <p>
          Alternera watches all traffic the same way, whether or not a host has been named as a system, and a system can differ. Add rules of your own with the conditions pipelines use. A pipeline raises its own alerts where it knows something Alternera cannot.
        </p>
      </:lede>
      <:sections title="Alerts">
        <.list_tabs id="alerts-tabs" active={href(@tenant_query, "/alerts/rules")}>
          <:tab
            path={href(@tenant_query, "/alerts")}
            label="Alerts"
            icon="hero-bell"
            count={@tab_counts.alerts}
          />
          <:tab
            path={href(@tenant_query, "/alerts/rules")}
            label="Rules"
            icon="hero-adjustments-horizontal"
            count={@tab_counts.rules}
          />
          <:tab
            path={href(@tenant_query, "/alerts/kb")}
            label="Solved before"
            icon="hero-light-bulb"
            count={@tab_counts.entries}
          />
        </.list_tabs>
      </:sections>
      <:actions :if={@can_admin}>
        <AskAssistant.button
          id="alert-rules-ask"
          text="Write an alert rule for me: "
          label="Ask the assistant for a rule"
          variant="secondary"
          size="sm"
        />
      </:actions>
      <div class="alternera-page" id="alert-rules-page">
        <.callout :if={@list_error} kind={:error} id="alert-rules-error" class="mb-4">
          {@list_error}
        </.callout>

        <h3 class="alternera-section-title">Watched by Alternera</h3>
        <p class="alternera-page-note mb-3">
          The fixed rules, on from the start with nothing to set up. The same for all traffic unless a system differs. A host nobody has named is watched too, and its alert offers to name it. Open a rule to change its numbers, who is told and how urgent it is.
        </p>
        <div class="alternera-card mb-6" style="overflow-x:auto">
          <table class="alternera-table" id="alert-rules-watched">
            <thead>
              <tr>
                <th style="width:28px"><span class="sr-only">Open</span></th>
                <th>What</th>
                <th style="min-width:16rem">When it is raised</th>
                <th>Told</th>
                <th>Own limits</th>
                <th>Raised in 30 days</th>
                <th style="width:60px">On</th>
              </tr>
            </thead>
            <tbody>
              <%= for rule <- @rules do %>
                <% open? = @open == {:watched, rule.id} %>
                <tr
                  id={"rule-#{rule.id}"}
                  class="alternera-rule-row"
                  data-watched={to_string(rule.watched)}
                  phx-click="open"
                  phx-value-kind="watched"
                  phx-value-id={rule.id}
                >
                  <td>
                    <button
                      type="button"
                      id={"rule-open-#{rule.id}"}
                      class="alternera-icon-btn"
                      aria-expanded={to_string(open?)}
                      aria-label={"Open #{rule.what}"}
                    >
                      <.disclosure_chevron open={open?} size={:sm} />
                    </button>
                  </td>
                  <td>
                    <b>{rule.what}</b>
                    <.alternera_badge :if={rule.about} color="gray">{rule.about}</.alternera_badge>
                    <small :if={not rule.watched} class="block alternera-page-note">Not watched yet</small>
                  </td>
                  <td>{Rules.sentence(rule, rule.numbers)}</td>
                  <td style="min-width:9rem">
                    {told_words(rule.tell)} ·
                    <.alternera_badge color={urgency_colour(rule.urgency)}>
                      {urgency_word(rule.urgency)}
                    </.alternera_badge>
                  </td>
                  <td>{differ_words(rule)}</td>
                  <td>{raised(@alerts, rule.id)}</td>
                  <td>
                    <EnabledSwitch.switch_button
                      :if={rule.watched}
                      id={"rule-switch-#{rule.id}"}
                      checked={rule.enabled}
                      phx-click="toggle_rule"
                      phx-value-rule={rule.id}
                      disabled={!@can_admin}
                      aria-label={"Watch: #{rule.what}"}
                    />
                  </td>
                </tr>
                <tr :if={open?} id={"rule-detail-#{rule.id}"} class="alternera-rule-detail">
                  <td colspan="7">
                    <.watched_detail
                      rule={rule}
                      draft={@draft}
                      preview={@preview}
                      can_admin={@can_admin}
                      systems={@systems}
                      hosts={@hosts}
                      people={@people}
                      draft_error={@draft_error}
                    />
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>

        <div class="flex flex-wrap items-center justify-between gap-2">
          <h3 class="alternera-section-title">Your own rules</h3>
          <.alternera_button :if={@can_admin} id="alert-rules-new" size="sm" phx-click="new_rule">
            New rule
          </.alternera_button>
        </div>
        <p class="alternera-page-note mb-3">
          Pick calls with the same conditions pipelines, mocks and spies use, and say when they should raise an alert. A rule works at once in the environment it watches; it needs no release. Each rule is counted against the recorded calls of the last 30 days as you write it.
        </p>
        <div class="alternera-card mb-6" style="overflow-x:auto">
          <table class="alternera-table" id="alert-rules-own">
            <thead>
              <tr>
                <th style="width:28px"><span class="sr-only">Open</span></th>
                <th>What</th>
                <th>Watches</th>
                <th style="min-width:16rem">When it is raised</th>
                <th>Told</th>
                <th>Raised in 30 days</th>
                <th style="width:60px">On</th>
                <th><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@own == [] and @open != {:own, "new"}} id="alert-rules-own-empty">
                <td colspan="8">
                  <.alternera_empty_state
                    message="No rules of your own yet."
                    description="A rule of your own watches calls to or from a system, a host, an API, a client, a pipeline or all traffic: a path, a method, an answer."
                  >
                    <:action :if={@can_admin}>
                      <.alternera_button id="alert-rules-new-empty" size="sm" phx-click="new_rule">New rule</.alternera_button>
                    </:action>
                  </.alternera_empty_state>
                </td>
              </tr>
              <%= for rule <- @own do %>
                <% open? = @open == {:own, rule.id} %>
                <tr
                  id={"own-#{rule.id}"}
                  class="alternera-rule-row"
                  phx-click="open"
                  phx-value-kind="own"
                  phx-value-id={rule.id}
                >
                  <td>
                    <button
                      type="button"
                      id={"own-open-#{rule.id}"}
                      class="alternera-icon-btn"
                      aria-expanded={to_string(open?)}
                      aria-label={"Open #{rule.name}"}
                    >
                      <.disclosure_chevron open={open?} size={:sm} />
                    </button>
                  </td>
                  <td>
                    <b>{rule.name}</b>
                    <small class="block alternera-page-note">
                      {scope_words(rule)}{if rule.created_by, do: " · by #{rule.created_by}"}
                    </small>
                    <small
                      :if={@matching_nothing[rule.id]}
                      id={"own-matches-nothing-#{rule.id}"}
                      class="block alternera-page-note"
                    >
                      <.alternera_badge color="orange">Matches no call</.alternera_badge>
                      {@matching_nothing[rule.id]}
                    </small>
                  </td>
                  <td class="whitespace-nowrap">
                    <EnvironmentTag.environment_tag
                      id={"own-watches-#{rule.id}"}
                      environment={watches(@environments, rule.environment_id)}
                    />
                  </td>
                  <td>
                    {own_sentence(rule)}
                    <small id={"own-calls-#{rule.id}"} class="block alternera-page-note font-mono">
                      {own_calls(rule.conditions)}
                    </small>
                  </td>
                  <td style="min-width:9rem">
                    {told_words(rule.tell)} ·
                    <.alternera_badge color={urgency_colour(rule.urgency)}>
                      {urgency_word(rule.urgency)}
                    </.alternera_badge>
                  </td>
                  <td>{raised(@alerts, "own:" <> rule.id)}</td>
                  <td>
                    <EnabledSwitch.switch_button
                      id={"own-switch-#{rule.id}"}
                      checked={rule.enabled}
                      phx-click="toggle_own"
                      phx-value-id={rule.id}
                      disabled={!@can_admin}
                      aria-label={"Watch: #{rule.name}"}
                    />
                  </td>
                  <%!-- An empty command keeps a click in the menu from opening the row. --%>
                  <td phx-click={%JS{}}>
                    <.actions_menu
                      :if={@can_admin}
                      id={"own-copy-#{rule.id}"}
                      palette_scope={rule.name}
                      class="relative inline-block"
                      trigger_class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                      fixed
                    >
                      <:trigger>Copy to…</:trigger>
                      <:group>
                        <button
                          :for={{key, name} <- copy_targets(@environments, rule)}
                          type="button"
                          id={"own-copy-#{rule.id}-#{key}"}
                          phx-click="copy_own"
                          phx-value-id={rule.id}
                          phx-value-environment={key}
                          phx-value-on="true"
                          class="alternera-menu-item"
                        >
                          {name}, watching at once
                        </button>
                      </:group>
                      <:group>
                        <button
                          :for={{key, name} <- copy_targets(@environments, rule)}
                          type="button"
                          id={"own-copy-off-#{rule.id}-#{key}"}
                          phx-click="copy_own"
                          phx-value-id={rule.id}
                          phx-value-environment={key}
                          phx-value-on="false"
                          class="alternera-menu-item"
                        >
                          {name}, turned off
                        </button>
                      </:group>
                    </.actions_menu>
                  </td>
                </tr>
                <tr :if={open?} id={"own-detail-#{rule.id}"} class="alternera-rule-detail">
                  <td colspan="8">
                    <.own_form
                      id={rule.id}
                      draft={@draft}
                      preview={@preview}
                      can_admin={@can_admin}
                      systems={@systems}
                      people={@people}
                      clients={@clients}
                      environments={@environments}
                      scope_options={scope_options(assigns)}
                      draft_error={@draft_error}
                    />
                  </td>
                </tr>
              <% end %>
              <tr :if={@open == {:own, "new"}} id="own-new" class="alternera-rule-detail">
                <td colspan="8">
                  <p class="alternera-rule-h">
                    New rule <span class="normal-case font-normal">a draft, not saved</span>
                  </p>
                  <.own_form
                    id="new"
                    draft={@draft}
                    preview={@preview}
                    can_admin={@can_admin}
                    systems={@systems}
                    people={@people}
                    clients={@clients}
                    environments={@environments}
                    scope_options={scope_options(assigns)}
                    draft_error={@draft_error}
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <h3 class="alternera-section-title">Raised by pipelines</h3>
        <p class="alternera-page-note mb-3">
          A pipeline raises an alert with its step "Raise an alert". The alert is about the pipeline and the systems it calls, with nothing to fill in; the step can add or leave out things. Who is told follows from that, as for the rules above.
        </p>
        <div class="alternera-card" style="overflow-x:auto">
          <table class="alternera-table" id="alert-rules-pipelines">
            <thead>
              <tr>
                <th>Pipeline</th><th>Raises</th><th>About</th><th>When</th><th>Raised in 30 days</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@raisers == []}>
                <td colspan="5" class="alternera-page-note">
                  No pipeline raises its own alerts yet. Add a "Raise an alert" step to one in Pipelines.
                </td>
              </tr>
              <tr :for={raiser <- @raisers}>
                <td>
                  <.link
                    navigate={href(@tenant_query, "/pipelines/#{raiser.pipeline_id}/flow")}
                    class="alternera-row-link"
                  >
                    {raiser.pipeline}
                  </.link>
                </td>
                <td>"{raiser.title}"</td>
                <td>
                  <AlterneraWeb.AlertsLive.about_things things={raiser.about} />
                  <small :if={raiser.also} class="block alternera-page-note">Also about {raiser.also}</small>
                </td>
                <td>{raiser.when || "-"}</td>
                <td>{raiser.raised}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr :rule, :map, required: true
  attr :draft, :map, required: true
  attr :preview, :any, required: true
  attr :can_admin, :boolean, required: true
  attr :systems, :list, required: true
  attr :hosts, :list, required: true
  attr :people, :list, required: true
  attr :draft_error, :string, default: nil

  defp watched_detail(assigns) do
    ~H"""
    <form id={"rule-form-#{@rule.id}"} phx-change="draft" phx-submit="save_rule">
      <div class="alternera-rule-grid">
        <div>
          <p class="alternera-rule-h">When it is raised</p>
          <div class="alternera-rule-sentence" id={"rule-sentence-#{@rule.id}"}>
            <.sentence rule={@rule} values={@draft["settings"]} can_admin={@can_admin} name="rule" />
          </div>
          <small :if={not @rule.watched} class="block alternera-page-note mt-1">
            Alternera does not record what this needs yet; the numbers are kept for when it does.
          </small>
          <.preview_box
            :if={Preview.previewable?(@rule.id)}
            id={"rule-preview-#{@rule.id}"}
            preview={@preview}
          />
        </div>
        <div>
          <.told_fields draft={@draft} can_admin={@can_admin} people={@people} id={@rule.id} />
        </div>
      </div>
      <p
        :if={@draft_error}
        class="alternera-page-note mt-2"
        style="color:var(--alternera-page-needed)"
      >
        {@draft_error}
      </p>
      <div :if={@can_admin} class="alternera-rule-foot">
        <span class="alternera-page-note">{changed_note(@rule, @draft)}</span>
        <.alternera_button
          :if={@rule.changed != []}
          id={"rule-reset-#{@rule.id}"}
          variant="outline"
          size="sm"
          phx-click="reset_rule"
        >
          Back to Alternera's numbers
        </.alternera_button>
        <.alternera_button
          id={"rule-discard-#{@rule.id}"}
          variant="secondary"
          size="sm"
          phx-click="discard"
        >
          Discard
        </.alternera_button>
        <.alternera_button id={"rule-save-#{@rule.id}"} type="submit" size="sm">Save</.alternera_button>
      </div>
    </form>

    <div :if={@rule.watched} class="mt-5" id={"rule-differ-#{@rule.id}"}>
      <p class="alternera-rule-h">Different limits for a system or host</p>
      <p :if={@rule.systems == []} class="alternera-page-note mb-2">
        All traffic is watched with the numbers above.
      </p>
      <table :if={@rule.systems != []} class="alternera-table alternera-table-compact mb-2">
        <tbody>
          <tr :for={s <- @rule.systems} id={"differ-#{@rule.id}-#{place_id(s.place)}"}>
            <td style="width:10rem">
              <b :if={is_nil(s.host)}>{s.system_name}</b>
              <code :if={s.host} class="text-xs">{s.host}</code>
              <small :if={s.host} class="block alternera-page-note">host, not named</small>
            </td>
            <td>
              <form
                id={"differ-form-#{@rule.id}-#{place_id(s.place)}"}
                phx-submit="save_differ"
                class="alternera-rule-inline"
              >
                <input type="hidden" name="place" value={s.place} />
                <select
                  name="watched"
                  class="alternera-input-xs"
                  disabled={!@can_admin}
                  aria-label={"Whether #{s.system_name} is watched"}
                >
                  <option value="true" selected={s.watched}>Watched with</option>
                  <option value="false" selected={not s.watched}>Not watched</option>
                </select>
                <.sentence
                  :if={s.watched}
                  rule={@rule}
                  values={s.numbers}
                  can_admin={@can_admin}
                  name="settings"
                  compact
                />
                <input
                  name="note"
                  value={s.note}
                  class="alternera-input-xs w-56"
                  placeholder="Why it differs"
                  disabled={!@can_admin}
                  aria-label={"Why #{s.system_name} differs"}
                />
                <.alternera_button
                  :if={@can_admin}
                  id={"differ-save-#{@rule.id}-#{place_id(s.place)}"}
                  type="submit"
                  size="xs"
                  variant="outline"
                >
                  Save
                </.alternera_button>
              </form>
            </td>
            <td class="text-right">
              <button
                :if={@can_admin}
                type="button"
                id={"differ-same-#{@rule.id}-#{place_id(s.place)}"}
                class="alternera-btn alternera-btn-xs alternera-btn-secondary"
                phx-click="same_as_rest"
                phx-value-place={s.place}
              >
                Use the usual limits
              </button>
            </td>
          </tr>
        </tbody>
      </table>
      <form :if={@can_admin} id={"differ-add-#{@rule.id}"} phx-change="add_differ">
        <select
          name="place"
          class="alternera-input-sm"
          aria-label="Add a system or a host that differs"
        >
          <option value="">Add a system or a host that differs…</option>
          <optgroup label="Systems">
            <option
              :for={system <- @systems}
              :if={not Enum.any?(@rule.systems, &(&1.place == system.id))}
              value={system.id}
            >
              {system.name}
            </option>
          </optgroup>
          <optgroup :if={@hosts != []} label="Hosts, not named">
            <option
              :for={host <- @hosts}
              :if={not Enum.any?(@rule.systems, &(&1.place == "host:" <> host))}
              value={"host:" <> host}
            >
              {host}
            </option>
          </optgroup>
        </select>
      </form>
    </div>
    """
  end

  attr :rule, :map, required: true
  attr :values, :map, required: true
  attr :can_admin, :boolean, required: true
  attr :name, :string, required: true
  attr :compact, :boolean, default: false

  # A rule's sentence with its numbers and choices as fields, named
  # `<name>[<key>]`.
  defp sentence(assigns) do
    assigns
    |> assign(:f, Map.take(assigns, [:rule, :values, :can_admin, :name, :compact]))
    |> sentence_for()
  end

  defp sentence_for(%{rule: %{id: "failing"}} = assigns) do
    ~H"""
    <span :if={not @compact}>More than</span><.num f={@f} key="share" />%
    <span :if={not @compact}>of calls to a system fail, counting</span><.pick f={@f} key="counting" /><span>, over</span><.num
      f={@f}
      key="window"
    />minutes, when there were at least<.num f={@f} key="min_calls" />calls<span :if={not @compact}>. It is over after</span><.num
      :if={not @compact}
      f={@f}
      key="over_after"
    /><span :if={not @compact}>quiet minutes.</span>
    """
  end

  defp sentence_for(%{rule: %{id: "slow"}} = assigns) do
    ~H"""
    <span>The</span><.pick f={@f} key="measure" /><span>takes more than</span><.num
      f={@f}
      key="times"
    /><span>times</span><.pick f={@f} key="against" /><span>(a fixed time of</span><.num
      f={@f}
      key="fixed_ms"
    /><span>ms), over</span><.num f={@f} key="window" /><span>minutes</span><span :if={not @compact}>. It is over after</span><.num
      :if={not @compact}
      f={@f}
      key="over_after"
    /><span :if={not @compact}>minutes back to usual.</span>
    """
  end

  defp sentence_for(%{rule: %{id: "quiet"}} = assigns) do
    ~H"""
    <span>No calls for</span><.num f={@f} key="hours" /><span>hours, counting</span><.pick
      f={@f}
      key="weekdays_only"
    /><span>, to a system that had calls on at least</span><.num f={@f} key="active_days" /><span>of the last 7 days.</span>
    """
  end

  defp sentence_for(%{rule: %{id: "certificate"}} = assigns) do
    ~H"""
    <.num f={@f} key="days" /><span>days before it runs out, again at</span><.num
      f={@f}
      key="again_at"
    /><span>and</span><.num f={@f} key="last_at" /><span>days.</span>
    """
  end

  defp sentence_for(%{rule: %{id: "not_inspected"}} = assigns) do
    ~H"""
    <span>No certificate could be made for at least</span><.num f={@f} key="count" /><span>HTTPS connections in</span><.num
      f={@f}
      key="window"
    /><span>minutes</span><span :if={not @compact}>. It is over after</span><.num
      :if={not @compact}
      f={@f}
      key="over_after"
    /><span :if={not @compact}>minutes without one.</span>
    """
  end

  defp sentence_for(assigns) do
    ~H"""
    <span>{hd(@rule.fields) |> elem(0) |> String.capitalize()}:</span><.num
      f={@f}
      key={elem(hd(@rule.fields), 0)}
    /><span>{elem(hd(@rule.fields), 3)[:unit]}</span>
    """
  end

  attr :f, :map, required: true
  attr :key, :string, required: true

  defp num(assigns) do
    {_key, _kind, _default, opts} = field(assigns.f.rule, assigns.key)

    assigns =
      assigns
      |> assign(:opts, opts)
      |> assign(Map.take(assigns.f, [:values, :can_admin, :name, :compact]))

    ~H"""
    <input
      type="number"
      name={"#{@name}[#{@key}]"}
      value={@values[@key]}
      min={@opts[:min]}
      max={@opts[:max]}
      class={
        if @compact,
          do: "alternera-input-xs alternera-rule-num",
          else: "alternera-input-sm alternera-rule-num"
      }
      disabled={!@can_admin}
      phx-debounce="400"
      aria-label={"#{String.replace(@key, "_", " ")}#{if @opts[:unit], do: ", in #{@opts[:unit]}"}"}
    />
    """
  end

  attr :f, :map, required: true
  attr :key, :string, required: true

  defp pick(assigns) do
    {_key, _kind, _default, opts} = field(assigns.f.rule, assigns.key)

    assigns =
      assigns
      |> assign(:options, opts[:options])
      |> assign(Map.take(assigns.f, [:values, :can_admin, :name, :compact]))

    ~H"""
    <select
      name={"#{@name}[#{@key}]"}
      class={if @compact, do: "alternera-input-xs", else: "alternera-input-sm"}
      disabled={!@can_admin}
      aria-label={String.replace(@key, "_", " ")}
    >
      <option
        :for={{value, label} <- @options}
        value={value}
        selected={to_string(@values[@key]) == value}
      >
        {label}
      </option>
    </select>
    """
  end

  attr :id, :string, required: true
  attr :preview, :any, required: true

  defp preview_box(assigns) do
    ~H"""
    <div id={@id} class="mt-4" aria-live="polite">
      <%= case @preview do %>
        <% :loading -> %>
          <p class="alternera-rule-h">Would have raised in the last 30 days: counting…</p>
          <div class="alternera-would" aria-hidden="true"><i :for={_ <- 1..30}></i></div>
        <% {:error, message} -> %>
          <p class="alternera-rule-h">Would have raised in the last 30 days</p>
          <p class="alternera-page-note">{message}</p>
        <% %{days: days, total: total, times: times} = shown -> %>
          <p class="alternera-rule-h">
            Would have raised in the last 30 days: {total} {if total == 1, do: "time", else: "times"}
          </p>
          <div
            class="alternera-would"
            role="img"
            aria-label={"Raised per day in the last 30 days: #{total} in all"}
          >
            <i
              :for={n <- days}
              data-hit={to_string(n > 0)}
              style={"height:#{if n > 0, do: min(8 + n * 8, 36), else: 2}px"}
            ></i>
          </div>
          <p class="alternera-page-note" style="font-size:12.5px">
            <%= if times == [] do %>
              Not once with these numbers.
            <% else %>
              {Enum.map_join(times, " · ", fn {at, system, text} ->
                "#{Calendar.strftime(at, "%d %b %H:%M")}: #{system}, #{text}"
              end)}
            <% end %>
          </p>
          <p :if={Map.get(shown, :cut_short)} id={"#{@id}-cut-short"} class="alternera-page-note">
            Counted over the newest {Preview.max_rows()
            |> Integer.to_string()
            |> String.replace(~r/\B(?=(\d{3})+$)/, ",")} recorded calls only: there were more.
          </p>
        <% _ -> %>
      <% end %>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :draft, :map, required: true
  attr :can_admin, :boolean, required: true
  attr :people, :list, required: true

  defp told_fields(assigns) do
    assigns = assign(assigns, :parts, @parts)

    ~H"""
    <p class="alternera-rule-h">Who is told</p>
    <div class="alternera-rule-checks">
      <label :for={{key, label} <- @parts}>
        <input type="hidden" name={"tell[#{key}]"} value="false" />
        <input
          type="checkbox"
          class="alternera-check mt-0.5"
          name={"tell[#{key}]"}
          value="true"
          checked={@draft["tell"][key]}
          disabled={!@can_admin}
        />
        <span>{label}</span>
      </label>
      <label>
        <input type="hidden" name="tell[mail]" value="false" />
        <input
          type="checkbox"
          class="alternera-check mt-0.5"
          name="tell[mail]"
          value="true"
          checked={@draft["tell"]["mail"]}
          disabled={!@can_admin}
        />
        <span>Mail people without a login<small>From the system's address; their answer lands in its conversation</small></span>
      </label>
      <div>
        <span class="text-sm">Also</span>
        <span :for={id <- @draft["also"] || []} class="inline-flex items-center gap-1 ml-2">
          <.alternera_badge color="gray">{person_name(@people, id)}</.alternera_badge>
          <button
            :if={@can_admin}
            type="button"
            class="alternera-icon-btn"
            phx-click="also_remove"
            phx-value-person={id}
            aria-label={"Do not tell #{person_name(@people, id)}"}
          >
            <.icon name="hero-x-mark" class="h-3.5 w-3.5" />
          </button>
        </span>
        <select
          :if={@can_admin}
          name="also_add"
          class="alternera-input-xs ml-2"
          aria-label="Also tell a person"
        >
          <option value="">Pick a person…</option>
          <option
            :for={person <- @people}
            :if={person.id not in (@draft["also"] || [])}
            value={person.id}
          >
            {person.name}
          </option>
        </select>
      </div>
    </div>

    <p class="alternera-rule-h mt-5">How urgent</p>
    <input type="hidden" name="urgency" value={@draft["urgency"]} />
    <div class="alternera-segmented" role="radiogroup" aria-label="How urgent" id={"urgency-#{@id}"}>
      <button
        :for={urgency <- ~w(low normal high)}
        type="button"
        role="radio"
        class="alternera-segment px-3"
        aria-checked={to_string(@draft["urgency"] == urgency)}
        phx-click="urgency"
        phx-value-urgency={urgency}
        disabled={!@can_admin}
      >
        {String.capitalize(urgency)}
      </button>
    </div>
    <p class="alternera-page-note mt-1" style="font-size:12.5px">
      Shown on the alert and in the list. Low is shown only in Alternera and mails nobody.
    </p>

    <p class="alternera-rule-h mt-5">Quiet hours</p>
    <div class="alternera-rule-inline text-sm">
      <input type="hidden" name="quiet[on]" value="false" />
      <label class="alternera-rule-inline">
        <input
          type="checkbox"
          class="alternera-check"
          name="quiet[on]"
          value="true"
          checked={@draft["quiet_on"]}
          disabled={!@can_admin}
        /> Do not mail between
      </label>
      <input
        type="time"
        name="quiet[from]"
        value={@draft["quiet_from"]}
        class="alternera-input-xs"
        disabled={!@can_admin}
        aria-label="Quiet from"
      /> and
      <input
        type="time"
        name="quiet[to]"
        value={@draft["quiet_to"]}
        class="alternera-input-xs"
        disabled={!@can_admin}
        aria-label="Quiet until"
      />
      <span class="alternera-page-note">(UTC)</span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :draft, :map, required: true
  attr :preview, :any, required: true
  attr :can_admin, :boolean, required: true
  attr :clients, :list, required: true
  attr :environments, :list, default: []
  attr :systems, :list, required: true
  attr :scope_options, :list, required: true
  attr :people, :list, required: true
  attr :draft_error, :string, default: nil

  defp own_form(assigns) do
    assigns = assign(assigns, answers: Draft.answers(), condition_types: Draft.condition_types())

    ~H"""
    <form id={"own-form-#{@id}"} phx-change="draft" phx-submit="save_own">
      <div class="alternera-rule-grid">
        <div class="alternera-rule-form">
          <span>Name of the rule</span>
          <input
            name="rule[name]"
            value={@draft["name"]}
            class="alternera-input-sm"
            placeholder="Payments are refused at checkout"
            disabled={!@can_admin}
            aria-label="Name"
          />
          <span>Watches traffic in</span>
          <div>
            <select
              id={"own-environment-#{@id}"}
              name="rule[environment]"
              class="alternera-input-sm"
              disabled={!@can_admin}
              aria-label="Watches traffic in"
            >
              <option value="" selected={@draft["environment"] in [nil, ""]}>Live</option>
              <option
                :for={environment <- @environments}
                value={environment.id}
                selected={@draft["environment"] == environment.id}
              >
                {environment.name}
              </option>
            </select>
            <p class="alternera-page-note mt-1">
              It works there at once when you save it; no release.
            </p>
          </div>
          <span class="self-start pt-1">Calls to or from</span>
          <div>
            <select
              id={"own-to-#{@id}"}
              name="rule[to]"
              class="alternera-input-sm"
              disabled={!@can_admin}
              aria-label="Calls to or from"
            >
              <optgroup :for={{group, options} <- @scope_options} label={group}>
                <option
                  :for={{label, value} <- options}
                  value={value}
                  selected={@draft["to"] == value}
                >
                  {label}
                </option>
              </optgroup>
              <option value="all" selected={@draft["to"] == "all"}>All traffic</option>
            </select>
            <p class="alternera-page-note mt-1" id={"own-about-#{@id}"}>
              {about_line(
                @draft["to"],
                Map.new(for {_g, opts} <- @scope_options, {l, v} <- opts, do: {v, l})
              )}
            </p>
          </div>
          <span class="self-start pt-1">Calls where</span>
          <div id={"own-conditions-#{@id}"} class="space-y-2">
            <div :if={@can_admin} class="flex items-center gap-2">
              <ConditionEditor.picker
                id={"own-add-condition-#{@id}"}
                types={Draft.condition_types()}
                target={nil}
                hook="ResetPicker"
                aria_label="Add a condition on the calls"
              />
            </div>
            <p :if={@draft["conditions"] == %{}} class="text-xs text-gray-500 dark:text-gray-400">
              No conditions: every one of these calls counts.
            </p>
            <ConditionEditor.rows
              id_prefix={"own-condition-#{@id}-"}
              conditions={@draft["conditions"]}
              target={nil}
              client_options={@clients}
              numbered_labels
            />
          </div>
          <span>Raise it when</span>
          <div class="alternera-rule-inline">
            <select
              name="rule[compare]"
              class="alternera-input-sm"
              disabled={!@can_admin}
              aria-label="More or fewer"
            >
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
              disabled={!@can_admin}
              aria-label="How many"
            />
            <select
              name="rule[unit]"
              class="alternera-input-sm"
              disabled={!@can_admin}
              aria-label="Calls or percent"
            >
              <option value="calls" selected={@draft["unit"] == "calls"}>calls</option>
              <option value="percent" selected={@draft["unit"] == "percent"}>% of calls</option>
            </select>
            <select
              name="rule[answer]"
              class="alternera-input-sm"
              disabled={!@can_admin}
              aria-label="Which answers"
            >
              <option :for={{v, l} <- Draft.answers()} value={v} selected={@draft["answer"] == v}>
                {l}
              </option>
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
              disabled={!@can_admin}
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
                disabled={!@can_admin}
                aria-label="Milliseconds"
              /> ms
            </span>
          </div>
          <span>Over</span>
          <div class="alternera-rule-inline">
            <input
              type="number"
              min="1"
              max="60"
              name="rule[window]"
              value={@draft["window"]}
              class="alternera-input-sm alternera-rule-num"
              phx-debounce="400"
              disabled={!@can_admin}
              aria-label="Minutes counted"
            /> minutes; over after
            <input
              type="number"
              min="1"
              name="rule[over_after]"
              value={@draft["over_after"]}
              class="alternera-input-sm alternera-rule-num"
              phx-debounce="400"
              disabled={!@can_admin}
              aria-label="Quiet minutes before it is over"
            /> quiet minutes
          </div>
          <span>The alert says</span>
          <input
            name="rule[text]"
            value={@draft["text"]}
            class="alternera-input-sm"
            placeholder="{count} payments were refused at checkout in {minutes} minutes"
            phx-debounce="400"
            disabled={!@can_admin}
            aria-label="What the alert says"
          />
        </div>
        <div>
          <.preview_box id={"own-preview-#{@id}"} preview={@preview} />
          <div class="mt-4">
            <.told_fields draft={@draft} can_admin={@can_admin} people={@people} id={"own-#{@id}"} />
          </div>
        </div>
      </div>
      <p
        :if={@draft_error}
        class="alternera-page-note mt-2"
        style="color:var(--alternera-page-needed)"
      >
        {@draft_error}
      </p>
      <div :if={@can_admin} class="alternera-rule-foot">
        <span class="alternera-page-note">
          {"{count}"}, {"{calls}"}, {"{minutes}"} and {"{system}"} are filled in when it is raised.
        </span>
        <.alternera_button
          :if={@id != "new"}
          id={"own-delete-#{@id}"}
          variant="danger-outline"
          size="sm"
          phx-click="delete_own"
          phx-value-id={@id}
          data-confirm="Delete this rule? Its open alerts stay until they are closed."
        >
          Delete
        </.alternera_button>
        <.alternera_button id={"own-discard-#{@id}"} variant="secondary" size="sm" phx-click="discard">Discard</.alternera_button>
        <.alternera_button id={"own-save-#{@id}"} type="submit" size="sm">
          {if @id == "new", do: "Add the rule", else: "Save"}
        </.alternera_button>
      </div>
    </form>
    """
  end
end
