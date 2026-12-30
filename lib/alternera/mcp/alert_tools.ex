defmodule Alternera.Mcp.AlertTools do
  @moduledoc """
  MCP tools for alerts (plan 072 phase 6).

    * `list_alerts`: the tenant's alerts, narrowed by state, what they are
      about, window and words.
    * `get_alert`: one alert by `ALR-<n>` or id, with its timeline, who was
      told and the same alert before.
    * `raise_alert`: raise an alert about one or more things (or raise the
      open one with the same sentence again), as the assistant or a person.
    * `update_alert`: take it, give it back, keep it quiet, add a note,
      close it with how it ended, or open it again.
    * `alert_rules`: Alternera's watched rules with the tenant's numbers,
      who is told, urgency and the systems that differ; a tenant admin
      changes them.
    * `own_alert_rules`, `save_own_alert_rule`: the tenant's own rules on
      calls to or from a system, an unnamed host, an API, a client, a
      pipeline or all traffic; a tenant admin adds, changes and deletes
      them. With `request` and `pipeline_id` they are the rules as that
      request's draft of the pipeline makes them (`Alerts.DraftRules`): a
      developer changes them there too, the live rules stay as they are, and
      a tenant admin makes them live with the draft, never the assistant. In
      a conversation on a request, a rule about a pipeline the request
      changes is refused without them (`Assistant.RequestWork.refusal/3`).

  A thing an alert is about is written `system:<key or id>`,
  `host:<host>`, `pipeline:<id>`, `api:<id>` or `client:<id>`; a bare
  word is a system's key.
    * `search_solved_before`: Solved before entries (plan 072 phase 7) by
      words, a system or an alert they would show on.
    * `get_solved_before`: one entry with its sections, its additions
      waiting for a check and how it has done.
    * `draft_solved_before`: draft a new entry, or additions to one, for a
      person to check.

  Each tool runs as the key's user under the alerts' policies.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{About, Book, DraftRules, Entry, Rules, Settings, SolvedBefore}
  alias Alternera.Assistant.RequestWork
  alias Alternera.ErrorMessage
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PipelineTextTools
  alias Alternera.Mcp.RequestDrafts
  alias Alternera.Mcp.ToolFailure

  @in_request "Use this request's draft: goes live with it"
  @of_pipeline "With request: its pipeline"

  @members [:tenant_admin, :developer, :log_viewer]

  json_api do
    type "alert-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/alerts/search", :list_alerts
      route :get, "/alerts/:alert/details", :get_alert
      route :post, "/alerts", :raise_alert
      route :patch, "/alerts/:alert", :update_alert
      route :post, "/alert-rules", :alert_rules
      route :post, "/own-alert-rules/manage", :own_alert_rules
      route :post, "/own-alert-rules", :save_own_alert_rule
      route :get, "/solved-before/search", :search_solved_before
      route :get, "/solved-before/:entry/details", :get_solved_before
      route :post, "/solved-before", :draft_solved_before
    end
  end

  actions do
    action :list_alerts, :map do
      description "The tenant's alerts, newest first: what is happening, what it is about, what raised it, its state, who has it and how it ended."

      argument :state, :string, description: "open or over; both when left out"

      argument :about, :string, description: "Only about this thing, written as for raise_alert"

      argument :days, :integer, description: "Opened in the last n days (default 30)"

      argument :query, :string,
        description: "Words the alert, its system or what raised it must contain"

      run fn input, context ->
        with_context(context, "list_alerts", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, about} <- maybe_thing(tenant_id, actor, args[:about]),
               {:ok, alerts} <-
                 Book.list(tenant_id, actor,
                   state: state(args[:state]),
                   about: about && About.ref(about),
                   days: args[:days] || 30
                 ) do
            alerts = filter_words(alerts, args[:query])
            {:ok, %{alerts: Enum.map(alerts, &summary/1), count: length(alerts)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("list the alerts", error)
          end
        end)
      end
    end

    action :get_alert, :map do
      description "One alert by ALR-<n> or id: what is happening, what it is about, its timeline, who was told, and the same alert before with how each ended."

      argument :alert, :string, allow_nil?: false, description: "ALR-<n>, its number or its id"

      run fn input, context ->
        with_context(context, "get_alert", fn tenant_id, actor ->
          with {:ok, alert} <- get(tenant_id, actor, input.arguments.alert),
               {:ok, before} <- Book.before(alert, actor) do
            {:ok,
             alert
             |> summary()
             |> Map.merge(%{
               closes_when: alert.closes_when,
               data: alert.data,
               told: Enum.map(alert.told, &Map.take(&1, ["name", "why", "how", "at"])),
               events:
                 Enum.map(
                   alert.events,
                   &%{at: &1.at, kind: &1.kind, text: &1.text, detail: &1.detail}
                 ),
               before:
                 Enum.map(before, fn old ->
                   %{
                     alert: Book.label(old),
                     opened_at: old.opened_at,
                     lasted: Book.say_duration(Book.lasted(old)),
                     ended_how: old.ended_how
                   }
                 end)
             })}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the alert", error)
          end
        end)
      end
    end

    action :raise_alert, :map do
      description "Raise an alert about one or more things, in a sentence; the first is what it is mainly about. While an alert with the same sentence about that first thing is open, it is raised again instead of a second one."

      argument :about, {:array, :string},
        allow_nil?: false,
        description:
          "What it is about: system:<key>, host:<host>, pipeline:<id>, api:<id>, client:<id>, or a system's key"

      argument :title, :string, allow_nil?: false, description: "What is happening, in a sentence"

      argument :summary, :string,
        description: "The detail: since when, what fails, what is affected"

      argument :closes_when, :string, description: "When it is over, in words"

      run fn input, context ->
        with_context(context, "raise_alert", fn tenant_id, actor ->
          args = input.arguments
          {kind, by} = raiser(actor)

          with {:ok, about} <- things(tenant_id, actor, args.about),
               true <- about != [] || {:error, "Say what the alert is about"},
               {:ok, alert, how} <-
                 Book.raise_alert(tenant_id, about, actor, %{
                   "title" => args.title,
                   "summary" => args[:summary],
                   "closes_when" => args[:closes_when],
                   "raised_by_kind" => kind,
                   "raised_by" => by
                 }) do
            {:ok, alert |> summary_without_loads() |> Map.put(:raised, how)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("raise the alert", error)
          end
        end)
      end
    end

    action :update_alert, :map do
      description "Work on an alert: take it (you have it), give it back, keep it quiet for some minutes, add a note to its timeline, close it with how it ended, or open it again."

      argument :alert, :string, allow_nil?: false, description: "ALR-<n>, its number or its id"
      argument :take, :boolean, description: "true: you have it; false: nobody has it"
      argument :quiet_minutes, :integer, description: "Keep it quiet for this many minutes"
      argument :note, :string, description: "A line for its timeline"
      argument :close, :string, description: "Close it, saying how it ended"
      argument :reopen, :boolean, description: "Open an alert that is over again"

      run fn input, context ->
        with_context(context, "update_alert", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, alert} <- get(tenant_id, actor, args.alert),
               :ok <-
                 step(args[:take], fn take ->
                   Book.take(alert, actor, if(take, do: user_of(actor)))
                 end),
               :ok <- step(args[:quiet_minutes], &Book.quiet(alert, actor, &1)),
               :ok <- step(args[:note], &Book.note(alert, actor, &1)),
               :ok <- step(args[:reopen] || nil, fn _ -> Book.reopen(alert, actor) end),
               :ok <- step(args[:close], &Book.end_alert(alert, actor, "Closed by hand: " <> &1)),
               {:ok, alert} <- get(tenant_id, actor, alert.id) do
            {:ok, summary(alert)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("change the alert", error)
          end
        end)
      end
    end

    action :alert_rules, :map do
      description "Alternera's watched rules with the tenant's numbers, who is told, how urgent, quiet hours and the systems that differ. A tenant admin changes one: give rule and any of enabled, settings, reset, tell, urgency, quiet_from, quiet_to; give system as well to set how that system differs (system_watched, system_settings, system_note) or system_same to make it like the rest."

      argument :rule, :string,
        description: "failing, slow, quiet, certificate, unreachable or queue"

      argument :enabled, :boolean

      argument :settings, :map,
        description: "Numbers and choices by field key, as `fields` lists them"

      argument :reset, :boolean, description: "True: back to Alternera's numbers"

      argument :tell, :map,
        description:
          "Who is told: decides, looks_after, is_told, mail (true or false), also (person ids)"

      argument :urgency, :string, description: "low, normal or high"

      argument :quiet_from, :string, description: "Quiet hours start, HH:MM UTC (empty for none)"

      argument :quiet_to, :string, description: "Quiet hours end, HH:MM UTC"
      argument :system, :string, description: "A system's key or id, to set how it differs"
      argument :system_watched, :boolean, description: "False: not watched there"
      argument :system_settings, :map, description: "The system's own numbers, by field key"
      argument :system_note, :string, description: "Why the system differs"
      argument :system_same, :boolean, description: "True: like the rest again"

      run fn input, context ->
        with_context(context, "alert_rules", fn tenant_id, actor ->
          args = input.arguments

          with :ok <- change_rule(tenant_id, actor, args),
               {:ok, rules} <- Settings.rules(tenant_id, actor) do
            {:ok, %{rules: Enum.map(rules, &rule_view/1)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read or change the rules", error)
          end
        end)
      end
    end

    action :own_alert_rules, :map do
      description "The tenant's own alert rules: conditions on the calls to a system (or every system), counted live. Give delete with a rule's id to delete it (a tenant admin). With request and pipeline_id: the pipeline's rules as that request's draft makes them."

      argument :delete, :string, description: "A rule's id"
      argument :request, :string, description: @in_request
      argument :pipeline_id, :string, description: @of_pipeline

      run fn input, context ->
        with_context(context, "own_alert_rules", fn tenant_id, actor ->
          delete = input.arguments[:delete]

          with :ok <- RequestWork.check(:own_alert_rules, input.arguments, context),
               {:ok, draft} <- rules_draft(input.arguments, context),
               :ok <- delete_own(draft, tenant_id, actor, delete),
               {:ok, rules} <- own_listed(draft, tenant_id, actor) do
            {:ok, Map.merge(%{rules: rules}, in_draft(draft))}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read or delete own rules", error)
          end
        end)
      end
    end

    action :save_own_alert_rule, :map do
      description "Add an own alert rule, or change one (give id), a tenant admin: which calls (scope and conditions, all of which hold), and when it is raised: compare more/fewer than amount calls or percent of them with that answer over window minutes. With request and pipeline_id it is changed in that request's draft of the pipeline, by a developer too, and goes live with the draft."

      argument :id, :string, description: "The rule to change"
      argument :name, :string

      argument :scope, :string, description: "all, system, host, api, client or pipeline"

      argument :system, :string, description: "A system's key or id, for scope system"

      argument :ref, :string,
        description: "The host, or the API's, client's or pipeline's id, for those scopes"

      argument :made_by, :string,
        description: "Only calls this pipeline (id) made; \"\" for any. Not with scope pipeline"

      argument :environment, :string,
        description: "The environment (id) it watches; \"\" or none for Live"

      argument :conditions, {:array, :map},
        description:
          ~s(All must hold, e.g. [{"type": "path", "operator": "starts_with", "pattern": "/v1/charges"}, {"type": "method", "value": "POST"}]; types also url, header, query, protocol, port, client_ip, client)

      argument :compare, :string, description: "more or fewer"
      argument :amount, :integer, description: "The number of calls, or the percent"
      argument :unit, :string, description: "calls or percent"
      argument :answer, :string, description: "status, 4xx, 5xx, refused, slower or any"
      argument :status, :integer, description: "For answer status"
      argument :slower_ms, :integer, description: "For answer slower"
      argument :window, :integer, description: "Minutes counted, 1 to 60"
      argument :over_after, :integer, description: "Minutes without it before the alert is over"

      argument :text, :string,
        description: "What the alert says; may hold {count}, {calls}, {minutes}, {system}"

      argument :enabled, :boolean
      argument :tell, :map, description: "As for alert_rules"
      argument :urgency, :string, description: "low, normal or high"
      argument :request, :string, description: @in_request
      argument :pipeline_id, :string, description: @of_pipeline

      run fn input, context ->
        with_context(context, "save_own_alert_rule", fn tenant_id, actor ->
          args = input.arguments

          with :ok <- RequestWork.check(:save_own_alert_rule, args, context),
               {:ok, draft} <- rules_draft(args, context),
               {:ok, attrs} <- own_input(tenant_id, actor, args),
               {:ok, rule} <- save_own(draft, tenant_id, actor, args[:id], attrs) do
            {:ok, Map.merge(%{rule: rule}, in_draft(draft))}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("save the own rule", error)
          end
        end)
      end
    end

    action :search_solved_before, :map do
      description "Solved before: what went wrong before, why and what ended it. Search by words, a system, or the alert it would show on (the entries linked to the alert first, then those with words like it). Published entries only unless drafts is true."

      argument :query, :string, description: "Words every entry found must contain"
      argument :system, :string, description: "Only this system's entries (id or key)"
      argument :alert, :string, description: "ALR-<n>: the published entries this alert shows"

      argument :drafts, :boolean,
        default: false,
        description: "Also drafts and entries with additions waiting for a check"

      run fn input, context ->
        with_context(context, "search_solved_before", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, system} <- maybe_system(tenant_id, actor, args[:system]),
               {:ok, entries} <-
                 SolvedBefore.list(tenant_id, actor,
                   query: args[:query],
                   system_id: system && system.id
                 ),
               {:ok, entries} <- for_alert(tenant_id, actor, args[:alert], entries) do
            entries =
              if args[:drafts], do: entries, else: Enum.filter(entries, &(&1.state == :published))

            {:ok, %{entries: Enum.map(entries, &entry_summary/1), count: length(entries)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("search Solved before", error)
          end
        end)
      end
    end

    action :get_solved_before, :map do
      description "One Solved before entry by KB-<n> or id: its five sections, where it shows, the additions waiting for a check, each alert it was used on and how it changed."

      argument :entry, :string, allow_nil?: false, description: "KB-<n>, its number or its id"

      run fn input, context ->
        with_context(context, "get_solved_before", fn tenant_id, actor ->
          case SolvedBefore.get(tenant_id, actor, input.arguments.entry) do
            {:ok, entry} ->
              {:ok,
               entry
               |> entry_summary()
               |> Map.merge(Map.new(Entry.sections(), &{&1, Map.get(entry, &1)}))
               |> Map.merge(%{
                 additions:
                   Enum.map(entry.additions, &Map.take(&1, ["id", "section", "text", "source"])),
                 uses: entry.uses,
                 history: entry.history
               })}

            {:error, :not_found} ->
              {:error, "Entry not found: #{input.arguments.entry}"}

            {:error, error} ->
              failed("read the entry", error)
          end
        end)
      end
    end

    action :draft_solved_before, :map do
      description "Draft for Solved before, for a person to check before it shows on an alert. Without entry: a new entry (title, system, the five sections; todo is one step a line). With entry: additions to it, each a section and the text to add, with where it came from. Name the alert it was drafted from."

      argument :entry, :string,
        description: "KB-<n> of the entry to propose additions to; leave out for a new entry"

      argument :alert, :string, description: "ALR-<n> of the alert it was drafted from"
      argument :title, :string, description: "A new entry: what goes wrong, in one sentence"
      argument :summary, :string, description: "A new entry: what happens, in a sentence or two"

      argument :system, :string,
        description: "A new entry: its system (key or id); the alert's when left out"

      argument :recognise, :string, description: "How to recognise it"
      argument :why, :string, description: "Why it happens"
      argument :todo, :string, description: "What to do, one step a line"
      argument :not_to_do, :string, description: "What not to do"
      argument :over_when, :string, description: "How you know it is over"

      argument :additions, {:array, :map},
        description:
          "With entry: [{section: recognise|why|todo|not_to_do|over_when, text, source}], source saying where it came from"

      argument :note, :string,
        description: "One line for the entry's history: what was drafted and from what"

      run fn input, context ->
        with_context(context, "draft_solved_before", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, alert} <- maybe_alert(tenant_id, actor, args[:alert]),
               {:ok, drafted} <- draft(tenant_id, actor, args, alert),
               {:ok, entry} <- SolvedBefore.get(tenant_id, actor, drafted.id) do
            {:ok,
             entry
             |> entry_summary()
             |> Map.put(:waiting_for, "a person's check on Solved before")}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("draft for Solved before", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, Map.get(context, :actor))
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  defp failed(what, error) do
    ErrorLog.log(what, error)
    {:error, "Failed to #{what}: #{ErrorMessage.detailed(error)}"}
  end

  defp get(tenant_id, actor, ref) do
    case Book.get(tenant_id, actor, ref) do
      {:error, :not_found} -> {:error, "Alert not found: #{ref}"}
      other -> other
    end
  end

  defp state("open"), do: :open
  defp state("over"), do: :over
  defp state(_other), do: nil

  defp maybe_system(_tenant_id, _actor, nil), do: {:ok, nil}

  defp maybe_system(tenant_id, actor, id) do
    case Systems.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "System not found: #{id}"}
      other -> other
    end
  end

  defp things(tenant_id, actor, refs) do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, acc} ->
      case maybe_thing(tenant_id, actor, ref) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, thing} -> {:cont, {:ok, acc ++ [thing]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  # A thing as `kind:ref`, or a bare system key.
  defp maybe_thing(_tenant_id, _actor, ref) when ref in [nil, ""], do: {:ok, nil}

  defp maybe_thing(tenant_id, actor, ref) do
    case String.split(ref, ":", parts: 2) do
      ["host", host] when host != "" ->
        {:ok, About.host(String.downcase(String.trim(host)))}

      [kind, id] when kind in ["pipeline", "api", "client"] ->
        {:ok, About.thing(kind, id, name_of(tenant_id, kind, id))}

      ["system", key] ->
        with {:ok, system} <- maybe_system(tenant_id, actor, key), do: {:ok, About.system(system)}

      _key ->
        with {:ok, system} <- maybe_system(tenant_id, actor, ref), do: {:ok, About.system(system)}
    end
  end

  defp name_of(tenant_id, kind, id) do
    table = %{"pipeline" => "pipelines", "api" => "api_definitions", "client" => "clients"}[kind]
    column = if kind == "client", do: "display_name", else: "name"

    with {:ok, uuid} <- Ecto.UUID.dump(id),
         {:ok, %{rows: [[name]]}} <-
           Alternera.Repo.query(
             "SELECT #{column} FROM #{table} WHERE id = $1 AND tenant_id = $2",
             [
               uuid,
               Ecto.UUID.dump!(tenant_id)
             ]
           ) do
      name
    else
      _other -> "#{kind} #{String.slice(id, 0, 8)}"
    end
  end

  defp filter_words(alerts, nil), do: alerts

  defp filter_words(alerts, text) do
    words = text |> String.downcase() |> String.split(~r/\s+/, trim: true)

    Enum.filter(alerts, fn alert ->
      hay =
        [
          alert.title,
          alert.summary,
          alert.raised_by
          | Enum.map(alert.about, & &1["name"])
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> String.downcase()

      Enum.all?(words, &String.contains?(hay, &1))
    end)
  end

  defp summary(alert) do
    %{
      alert: Book.label(alert),
      id: alert.id,
      title: alert.title,
      summary: alert.summary,
      about: Enum.map(alert.about, &%{kind: &1["kind"], ref: &1["ref"], name: &1["name"]}),
      raised_by: %{kind: alert.raised_by_kind, by: alert.raised_by, rule: alert.rule},
      state: alert.state,
      quiet_until: alert.quiet_until,
      has_it: holder(alert),
      opened_at: alert.opened_at,
      ended_at: alert.ended_at,
      ended_how: alert.ended_how,
      lasted: Book.say_duration(Book.lasted(alert))
    }
  end

  defp summary_without_loads(alert), do: summary(%{alert | holder: nil})

  defp holder(%{holder: %{email: _} = holder}), do: MemberName.shown(holder)
  defp holder(_alert), do: nil

  # The assistant raises as the assistant; a key or a person as that person.
  defp raiser(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) -> {:assistant, "The assistant"}
      _ -> {:person, actor && actor |> Map.get(:email) |> to_string()}
    end
  end

  defp user_of(%{id: _} = actor), do: actor
  defp user_of(_actor), do: nil

  defp step(nil, _fun), do: :ok

  defp step(value, fun) do
    case fun.(value) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp change_rule(tenant_id, actor, %{rule: rule} = args) when is_binary(rule) do
    attrs =
      args
      |> Map.take([:enabled, :settings, :reset, :tell, :quiet_from, :quiet_to])
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    with {:ok, attrs} <- urgency(attrs, args[:urgency]),
         {:ok, _} <-
           if(attrs == %{},
             do: {:ok, nil},
             else: Settings.set_rule(tenant_id, actor, rule, attrs)
           ) do
      change_rule_system(tenant_id, actor, rule, args)
    end
  end

  defp change_rule(_tenant_id, _actor, _args), do: :ok

  defp change_rule_system(_tenant_id, _actor, _rule, %{system: nil}), do: :ok

  defp change_rule_system(tenant_id, actor, rule, %{system: ref} = args) when is_binary(ref) do
    with {:ok, system} <- maybe_system(tenant_id, actor, ref) do
      if args[:system_same] do
        Settings.drop_rule_system(tenant_id, actor, rule, system.id) |> ok()
      else
        attrs =
          %{
            watched: args[:system_watched],
            settings: args[:system_settings],
            note: args[:system_note]
          }
          |> Map.reject(fn {_k, v} -> is_nil(v) end)

        Settings.set_rule_system(tenant_id, actor, rule, system.id, attrs) |> ok()
      end
    end
  end

  defp change_rule_system(_tenant_id, _actor, _rule, _args), do: :ok

  defp ok({:ok, _}), do: :ok
  defp ok(:ok), do: :ok
  defp ok(other), do: other

  defp urgency(attrs, nil), do: {:ok, attrs}

  defp urgency(attrs, text) when text in ~w(low normal high),
    do: {:ok, Map.put(attrs, :urgency, String.to_existing_atom(text))}

  defp urgency(_attrs, text), do: {:error, "urgency is low, normal or high, not #{text}"}

  defp rule_view(rule) do
    %{
      rule: rule.id,
      what: rule.what,
      when: Rules.sentence(rule, rule.numbers),
      watched: rule.watched,
      enabled: rule.enabled,
      numbers: rule.numbers,
      changed_from_alternera: rule.changed,
      fields:
        Enum.map(rule.fields, fn {key, kind, default, opts} ->
          %{key: key, kind: kind, default: default}
          |> Map.merge(Map.new(Keyword.take(opts, [:min, :max, :unit])))
          |> then(
            &if(opts[:options],
              do:
                Map.put(
                  &1,
                  :options,
                  Enum.map(opts[:options], fn {v, l} -> %{value: v, label: l} end)
                ),
              else: &1
            )
          )
        end),
      tell: rule.tell,
      urgency: rule.urgency,
      quiet_hours: rule.quiet_from && %{from: rule.quiet_from, to: rule.quiet_to},
      systems_that_differ:
        Enum.map(rule.systems, fn s ->
          %{
            system_id: s.system_id,
            system: s.system_name,
            watched: s.watched,
            numbers: s.numbers,
            note: s.note
          }
        end)
    }
  end

  defp own_view(rule) do
    %{
      id: rule.id,
      name: rule.name,
      scope: rule.scope,
      system: rule.system && rule.system.name,
      system_id: rule.system_id,
      ref: rule.ref,
      ref_name: rule.ref_name,
      made_by: rule.made_by,
      environment_id: rule.environment_id,
      conditions: rule.conditions,
      raised_when: %{
        compare: rule.compare,
        amount: rule.amount,
        unit: rule.unit,
        answer: rule.answer,
        status: rule.status,
        slower_ms: rule.slower_ms,
        window: rule.window,
        over_after: rule.over_after
      },
      text: rule.text,
      enabled: rule.enabled,
      tell: rule.tell,
      urgency: rule.urgency,
      created_by: rule.created_by
    }
  end

  # The request's draft of the pipeline the rules are to be read and changed
  # in; nil for the live rules.
  defp rules_draft(arguments, context) do
    # `pipeline_id` may be a name.
    about = %{request: arguments[:request], pipeline: arguments[:pipeline_id]}

    with {:ok, about} <- PipelineTextTools.named(about, context),
         {:ok, about} <- RequestDrafts.target(about, context) do
      case about do
        %{request_draft: %{entry: %{draft: draft}}} ->
          {:ok, draft}

        %{request_draft: %{request: request, live: pipeline}} ->
          {:error,
           "The request #{inspect(request.title)} has no request draft of #{pipeline.name} yet. " <>
             "Start it first: create_pipeline_draft " <>
             Jason.encode!(%{request: request.id, pipeline_id: pipeline.id})}

        _live ->
          {:ok, nil}
      end
    end
  end

  defp in_draft(nil), do: %{}

  defp in_draft(_draft),
    do: %{
      in: "request draft",
      note:
        "These are the rules as the request draft makes them. The live rules stay as they are " <>
          "until a tenant admin makes the draft live; the assistant cannot."
    }

  defp own_listed(nil, tenant_id, actor) do
    with {:ok, rules} <- Settings.own_rules(tenant_id, actor),
         do: {:ok, Enum.map(rules, &own_view/1)}
  end

  defp own_listed(draft, _tenant_id, actor) do
    with {:ok, entries} <- DraftRules.of_draft(draft, actor),
         do: {:ok, Enum.map(entries, &draft_view/1)}
  end

  defp draft_view(%{row: nil, rule: rule}), do: Map.put(own_view(rule), :in_draft, "unchanged")

  defp draft_view(%{row: row, rule: rule} = entry) do
    said = %{add: "new", change: "changed", remove: "removed"}
    view = Map.put(own_view(rule), :in_draft, said[row.kind])
    view = if row.kind == :change, do: Map.put(view, :changes, Map.keys(row.fields)), else: view

    # For a person to settle on the draft's Alerts tab.
    if entry.conflicts == [], do: view, else: Map.put(view, :conflicts, entry.conflicts)
  end

  defp delete_own(_draft, _tenant_id, _actor, nil), do: :ok
  defp delete_own(nil, tenant_id, actor, id), do: delete_own(tenant_id, actor, id)
  defp delete_own(draft, _tenant_id, actor, id), do: DraftRules.remove(draft, id, actor)

  defp delete_own(tenant_id, actor, id) do
    case Settings.own_rule(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Own rule not found: #{id}"}
      {:ok, rule} -> Settings.delete_own_rule(rule, actor)
      other -> other
    end
  end

  @own_atoms %{
    scope: ~w(all system host api client pipeline),
    compare: ~w(more fewer),
    unit: ~w(calls percent),
    answer: ~w(status 4xx 5xx refused slower any),
    urgency: ~w(low normal high)
  }

  defp own_input(tenant_id, actor, args) do
    plain =
      args
      |> Map.take([
        :name,
        :ref,
        :made_by,
        :conditions,
        :amount,
        :status,
        :slower_ms,
        :window,
        :over_after,
        :text,
        :enabled,
        :tell
      ])
      |> Map.reject(fn {_k, v} -> is_nil(v) end)
      # "" takes the pipeline away: calls made by any.
      |> Map.replace(:made_by, if(args[:made_by] != "", do: args[:made_by]))
      # "" is Live, as none is.
      |> then(
        &if(Map.has_key?(args, :environment) and not is_nil(args[:environment]),
          do: Map.put(&1, :environment_id, if(args[:environment] != "", do: args[:environment])),
          else: &1
        )
      )

    with {:ok, attrs} <- own_atoms(plain, args),
         do: own_system(tenant_id, actor, attrs, args[:system])
  end

  defp own_atoms(attrs, args) do
    Enum.reduce_while(@own_atoms, {:ok, attrs}, fn {key, allowed}, {:ok, acc} ->
      case args[key] do
        nil ->
          {:cont, {:ok, acc}}

        value ->
          if value in allowed,
            do: {:cont, {:ok, Map.put(acc, key, String.to_existing_atom(value))}},
            else: {:halt, {:error, "#{key} is one of #{Enum.join(allowed, ", ")}"}}
      end
    end)
  end

  defp own_system(_tenant_id, _actor, attrs, nil), do: {:ok, attrs}
  defp own_system(_tenant_id, _actor, attrs, ""), do: {:ok, Map.put(attrs, :system_id, nil)}

  defp own_system(tenant_id, actor, attrs, ref) do
    with {:ok, system} <- maybe_system(tenant_id, actor, ref),
         do: {:ok, Map.put(attrs, :system_id, system.id)}
  end

  defp save_own(nil, tenant_id, actor, id, attrs) do
    with {:ok, rule} <- save_own(tenant_id, actor, id, attrs), do: {:ok, own_view(rule)}
  end

  defp save_own(draft, _tenant_id, actor, id, attrs) do
    with {:ok, entry} <- DraftRules.save(draft, id, attrs, actor), do: {:ok, draft_view(entry)}
  end

  defp save_own(tenant_id, actor, nil, attrs),
    do: Settings.create_own_rule(tenant_id, actor, attrs)

  defp save_own(tenant_id, actor, id, attrs) do
    case Settings.own_rule(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Own rule not found: #{id}"}
      {:ok, rule} -> Settings.update_own_rule(rule, actor, attrs)
      other -> other
    end
  end

  # --- Solved before -------------------------------------------------

  @sections ~w(recognise why todo not_to_do over_when)

  defp for_alert(_tenant_id, _actor, nil, entries), do: {:ok, entries}

  defp for_alert(tenant_id, actor, ref, entries) do
    with {:ok, alert} <- get(tenant_id, actor, ref) do
      {linked, close} = SolvedBefore.for_alert(alert, actor, entries)
      {:ok, linked ++ close}
    end
  end

  defp maybe_alert(_tenant_id, _actor, nil), do: {:ok, nil}
  defp maybe_alert(tenant_id, actor, ref), do: get(tenant_id, actor, ref)

  defp draft(tenant_id, actor, %{entry: ref} = args, alert) when is_binary(ref) do
    additions = args[:additions] || []

    cond do
      additions == [] ->
        {:error, "Give the additions: a section and the text to add for each"}

      Enum.any?(additions, &(to_string(&1["section"] || &1[:section]) not in @sections)) ->
        {:error, "Each addition needs a section: one of #{Enum.join(@sections, ", ")}"}

      true ->
        with {:ok, entry} <- get_entry(tenant_id, actor, ref) do
          SolvedBefore.draft(tenant_id, actor, %{
            entry: entry,
            additions: additions,
            from_alert_id: alert && alert.id,
            note: args[:note]
          })
        end
    end
  end

  defp draft(tenant_id, actor, args, alert) do
    with :ok <-
           if(args[:title] in [nil, ""], do: {:error, "A new entry needs a title"}, else: :ok),
         {:ok, system} <- maybe_system(tenant_id, actor, args[:system]) do
      SolvedBefore.draft(tenant_id, actor, %{
        title: args[:title],
        summary: args[:summary],
        system_id: (system && system.id) || (alert && About.first_system_id(alert.about)),
        recognise: args[:recognise],
        why: args[:why],
        todo: args[:todo],
        not_to_do: args[:not_to_do],
        over_when: args[:over_when],
        shows_on: if(alert, do: [alert.key], else: []),
        from_alert_id: alert && alert.id,
        note: args[:note]
      })
    end
  end

  defp get_entry(tenant_id, actor, ref) do
    case SolvedBefore.get(tenant_id, actor, ref) do
      {:error, :not_found} -> {:error, "Entry not found: #{ref}"}
      other -> other
    end
  end

  defp entry_summary(entry) do
    {used, helped} = SolvedBefore.worked(entry)

    %{
      entry: SolvedBefore.label(entry),
      id: entry.id,
      title: entry.title,
      summary: entry.summary,
      system:
        (match?(%{key: _}, entry.system) && %{key: entry.system.key, name: entry.system.name}) ||
          nil,
      state: entry.state,
      drafted: entry.drafted,
      additions_waiting: length(entry.additions),
      shows_on: entry.shows_on,
      used: used,
      helped: helped
    }
  end
end
