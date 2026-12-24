defmodule Alternera.ExportImport.AlertRecords do
  @moduledoc """
  Alerts (plan 072 phase 6) in an export, format version 25: each alert
  under `alerts/<id>.yaml` with its timeline, written only when the export
  carries the requests (`requests: true`), since alerts, like tasks, are
  the record of what happened; and the tenant's alert rules under
  `alert_rules/<rule>.yaml`, written with every Export all: a watched
  rule's setting (whether it is on, its numbers that differ from
  Alternera's, who is told, urgency, quiet hours and where it differs: a
  system by key, or an unnamed host) and each own rule (`own:<id>`, what
  its calls go to or come from: a system by key, or the host or id). Who
  is told carries the parts and mail; the people a rule names besides
  them stay behind, since people travel by name. And the entries of "Solved
  before" (`Alerts.Entry`) under `alert_entries/<id>.yaml`, written
  whenever the alerts are, since an entry refers to alerts.

  What an alert is about travels as a list (`about`): a system by key, a
  host as it is, a pipeline, API or client by id with its name; who has
  it as a user's email. Its number (`ALR-<n>`) is kept unless the tenant already
  has an alert with that number; then it takes the tenant's next one. Who
  was told is carried as it was recorded, names and all. An entry carries
  its system by key, the alert it was drafted from by that alert's id,
  and who wrote and checked it by email; its number (`KB-<n>`) is kept
  unless taken, as an alert's is.

  The import runs after the systems and people, and after the tasks. An
  alert the tenant already has (the same id, or the same first thing, key
  and opening time) is left as it is; one about a system that is in
  neither the tenant nor the file is refused with that reason. A rule's setting is
  written over the tenant's; a rule Alternera does not watch is refused.
  The entries come last, so that the alert an entry was drafted from, and
  the alerts its uses name, point at the alerts as imported. An entry the
  tenant already has (the same id, or the same system and title) is left
  as it is; one whose system is in neither the tenant nor the file comes
  in with no system, and a warning says so.
  Writes run as the system actor through the resources' `:import`, `:add`
  and `:set` actions.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.User

  alias Alternera.Alerts.{
    About,
    Alert,
    AlertEvent,
    Entry,
    Live,
    OwnRule,
    Rules,
    WatchRule,
    WatchRuleSystem
  }

  alias Alternera.ErrorMessage
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.Testing.Environment

  @groups [:alerts, :alert_rules, :alert_entries]
  @empty_group %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}

  @doc "The groups, in the order an import writes them; each is its archive directory."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "The archive entry name of a document."
  @spec entry_name(atom(), map()) :: String.t()
  def entry_name(:alert_rules, doc), do: to_string(doc["rule"])
  def entry_name(_group, doc), do: to_string(doc["id"])

  # ---- Export ------------------------------------------------------------------

  @doc """
  `{:ok, %{alert_rules: [doc], alerts: [doc], alert_entries: [doc]}}` of
  the tenant, read as the system actor, or `{:error, message}` (logged).
  The alerts and the Solved before entries only with `alerts: true` (the
  default).
  """
  @spec export(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def export(tenant_id, opts \\ []) do
    with {:ok, rules} <- read(WatchRule, tenant_id, "alert rules"),
         {:ok, differ} <- read(WatchRuleSystem, tenant_id, "systems that differ"),
         {:ok, own} <- read(OwnRule, tenant_id, "own alert rules"),
         {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, environments} <- read(Environment, tenant_id, "environments"),
         {:ok, alerts} <- export_alerts(tenant_id, Keyword.get(opts, :alerts, true)) do
      keys = rule_keys(systems, environments)
      differ = Enum.group_by(differ, & &1.rule)

      watched =
        rules
        |> Enum.map(& &1.rule)
        |> Kernel.++(Map.keys(differ))
        |> Enum.uniq()
        |> Enum.map(fn rule ->
          rule_doc(rule, Enum.find(rules, &(&1.rule == rule)), Map.get(differ, rule, []), keys)
        end)

      docs = Enum.sort_by(watched ++ Enum.map(own, &own_doc(&1, keys)), & &1["rule"])
      {:ok, Map.put(alerts, :alert_rules, docs)}
    end
  end

  defp export_alerts(_tenant_id, false), do: {:ok, %{}}

  defp export_alerts(tenant_id, true) do
    with {:ok, alerts} <- read(Ash.Query.load(Alert, [:events]), tenant_id, "alerts"),
         {:ok, entries} <- read(Entry, tenant_id, "Solved before entries"),
         {:ok, systems} <- read(ExternalSystem, tenant_id, "systems") do
      systems = Map.new(systems, &{&1.id, &1.key})

      users =
        alerts
        |> Enum.map(& &1.holder_id)
        |> Kernel.++(Enum.flat_map(entries, &[&1.checked_by_id, &1.written_by_id]))
        |> emails()

      {:ok,
       %{
         alerts: alerts |> Enum.map(&alert_doc(&1, systems, users)) |> Enum.sort_by(& &1["id"]),
         alert_entries:
           entries |> Enum.map(&entry_doc(&1, systems, users)) |> Enum.sort_by(& &1["id"])
       }}
    end
  end

  defp read(query, tenant_id, what) do
    case Ash.read(query, tenant: tenant_id, authorize?: false) do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Alert records: failed to read the #{what} of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the #{what} could not be read"}
    end
  end

  defp emails(ids) do
    case ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :email])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, to_string(&1.email)})

          {:error, error} ->
            Logger.error("Export: failed to read the users of alerts: #{inspect(error)}")
            %{}
        end
    end
  end

  @tell_keys ~w(decides looks_after is_told mail)

  # `compact/1` drops `false`, so a rule switched off is written after it.
  defp rule_doc(rule, row, differ, keys) do
    %{
      "rule" => rule,
      "settings" => row && empty_nil(row.settings),
      "tell" => row && empty_nil(Map.take(row.tell, @tell_keys)),
      "urgency" => row && row.urgency && to_string(row.urgency),
      "quiet_from" => row && row.quiet_from,
      "quiet_to" => row && row.quiet_to,
      "systems" => differ_docs(differ, keys)
    }
    |> compact()
    |> Map.put("enabled", if(row, do: row.enabled, else: true))
  end

  # The places that differ: a system by its key, or an unnamed host.
  defp differ_docs(differ, keys) do
    differ
    |> Enum.filter(&(Map.has_key?(keys, &1.system_id) or is_binary(&1.host)))
    |> Enum.map(fn d ->
      compact(%{
        "system" => d.system_id && keys[d.system_id],
        "host" => d.host,
        "watched" => d.watched,
        "settings" => empty_nil(d.settings),
        "note" => d.note
      })
    end)
    |> Enum.sort_by(&(&1["system"] || &1["host"]))
    |> empty_nil()
  end

  @own_keys ~w(name scope ref ref_name made_by conditions compare amount unit answer status slower_ms window over_after
               text enabled urgency quiet_from quiet_to)a

  # Systems by key, and environments by name under `{:environment, id}`.
  defp rule_keys(systems, environments) do
    systems
    |> Map.new(&{&1.id, &1.key})
    |> Map.merge(Map.new(environments, &{{:environment, &1.id}, &1.name}))
  end

  defp own_doc(rule, keys) do
    rule
    |> Map.take(@own_keys)
    |> Map.new(fn {k, v} ->
      {to_string(k),
       if(is_atom(v) and not is_boolean(v) and not is_nil(v), do: to_string(v), else: v)}
    end)
    |> Map.merge(%{
      "rule" => "own:" <> rule.id,
      "system" => rule.system_id && keys[rule.system_id],
      # By name, as systems go by key: nil is Live.
      "environment" => rule.environment_id && keys[{:environment, rule.environment_id}],
      "tell" => empty_nil(Map.take(rule.tell, @tell_keys))
    })
    |> compact()
    |> Map.put("enabled", rule.enabled)
  end

  defp empty_nil(value) when value in [%{}, []], do: nil
  defp empty_nil(value), do: value

  defp about_doc(%{"kind" => "system", "ref" => id} = thing, systems),
    do: %{"kind" => "system", "key" => Map.get(systems, id), "name" => thing["name"]}

  defp about_doc(thing, _systems), do: Map.take(thing, ["kind", "ref", "name"])

  defp alert_doc(alert, systems, users) do
    compact(%{
      "id" => alert.id,
      "number" => alert.number,
      "title" => alert.title,
      "summary" => alert.summary,
      "key" => alert.key,
      "about" => Enum.map(alert.about, &about_doc(&1, systems)),
      "holder" => Map.get(users, alert.holder_id),
      "raised_by_kind" => to_string(alert.raised_by_kind),
      "raised_by" => alert.raised_by,
      "rule" => alert.rule,
      "closes_when" => alert.closes_when,
      "state" => to_string(alert.state),
      "told" => alert.told,
      "data" => if(alert.data == %{}, do: nil, else: alert.data),
      "opened_at" => time(alert.opened_at),
      "last_seen_at" => time(alert.last_seen_at),
      "ended_at" => time(alert.ended_at),
      "ended_how" => alert.ended_how,
      "quiet_until" => time(alert.quiet_until),
      "events" =>
        alert.events
        |> Enum.sort_by(& &1.at, DateTime)
        |> Enum.map(
          &compact(%{
            "kind" => to_string(&1.kind),
            "text" => &1.text,
            "detail" => &1.detail,
            "at" => time(&1.at)
          })
        )
    })
  end

  defp entry_doc(entry, systems, users) do
    compact(%{
      "id" => entry.id,
      "number" => entry.number,
      "title" => entry.title,
      "summary" => entry.summary,
      "recognise" => entry.recognise,
      "why" => entry.why,
      "todo" => entry.todo,
      "not_to_do" => entry.not_to_do,
      "over_when" => entry.over_when,
      "state" => to_string(entry.state),
      "drafted" => entry.drafted,
      "shows_on" => entry.shows_on,
      "additions" => entry.additions,
      "uses" => entry.uses,
      "history" => entry.history,
      "checked_at" => time(entry.checked_at),
      "system" => Map.get(systems, entry.system_id),
      "from_alert" => entry.from_alert_id,
      "checked_by" => Map.get(users, entry.checked_by_id),
      "written_by" => Map.get(users, entry.written_by_id)
    })
  end

  defp time(nil), do: nil
  defp time(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp compact(doc), do: doc |> Enum.reject(fn {_k, v} -> v in [nil, [], false] end) |> Map.new()

  # ---- Preview -----------------------------------------------------------------

  @doc """
  What importing `alerts`, `rules` and the Solved before `entries` would
  do: `{summary, changes, errors}`. A system the import is about to create
  counts as found.
  """
  @spec preview([map()], [map()], [map()], String.t(), map()) :: {map(), [map()], [String.t()]}
  def preview([], [], [], _tenant_id, _file), do: {%{}, [], []}

  def preview(alerts, rules, entries, tenant_id, file) do
    with {:ok, targets} <- targets(tenant_id),
         {:ok, settings} <- settings(tenant_id),
         {:ok, entry_targets} <- entry_targets(tenant_id) do
      targets = add_file_systems(targets, file)
      entry_targets = %{entry_targets | systems: targets.systems}
      alert_plan = Enum.map(alerts, &{&1, plan(&1, targets)})
      rule_plan = Enum.map(rules, &{&1, rule_plan(&1, settings)})
      entry_plan = Enum.map(entries, &{&1, entry_plan(&1, entry_targets)})

      changes =
        for(
          {doc, {:create, _}} <- alert_plan,
          do: %{resource_type: "alert", name: name(doc), action: :create, diff: %{}, errors: []}
        ) ++
          for(
            {doc, {action, _}} when action in [:create, :update] <- rule_plan,
            do: %{
              resource_type: "alert rule",
              name: rule_name(doc),
              action: action,
              diff: %{},
              errors: []
            }
          ) ++
          for {doc, {:create, _}} <- entry_plan,
              do: %{
                resource_type: "alert entry",
                name: entry_name(doc),
                action: :create,
                diff: %{},
                errors: []
              }

      errors =
        for({doc, {:refused, reason}} <- alert_plan, do: "#{name(doc)}: #{reason}") ++
          for({doc, {:refused, reason}} <- rule_plan, do: "#{rule_name(doc)}: #{reason}") ++
          for {doc, {:create, %{warning: warning}}} when is_binary(warning) <- entry_plan,
              do: "#{entry_name(doc)}: #{warning}"

      summary =
        %{}
        |> put_summary(:alerts, alert_plan)
        |> put_summary(:alert_rules, rule_plan)
        |> put_summary(:alert_entries, entry_plan)

      {summary, changes, errors}
    else
      {:error, message} -> {%{}, [], [message]}
    end
  end

  defp put_summary(summary, _group, []), do: summary

  defp put_summary(summary, group, plan) do
    Map.put(summary, group, %{
      create: Enum.count(plan, &match?({_, {:create, _}}, &1)),
      update: Enum.count(plan, &match?({_, {:update, _}}, &1)),
      skip: Enum.count(plan, &match?({_, {action, _}} when action in [:unchanged, :refused], &1))
    })
  end

  defp name(doc) do
    case doc["number"] do
      number when is_integer(number) -> "alert ALR-#{number} #{inspect(doc["title"])}"
      _ -> "alert #{inspect(doc["title"])}"
    end
  end

  defp rule_name(doc), do: "alert rule #{inspect(doc["rule"])}"

  defp entry_name(doc) do
    case doc["number"] do
      number when is_integer(number) ->
        "Solved before entry KB-#{number} #{inspect(doc["title"])}"

      _ ->
        "Solved before entry #{inspect(doc["title"])}"
    end
  end

  defp add_file_systems(targets, file) do
    systems =
      file
      |> Map.get(:systems, [])
      |> Enum.reduce(targets.systems, fn doc, acc -> Map.put_new(acc, doc["key"], :in_file) end)

    %{targets | systems: systems}
  end

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's alerts, rule settings and Solved before entries into
  `tenant_id`, counting into `results` under `:alerts`, `:alert_rules` and
  `:alert_entries` (which also lists its `warnings`).
  """
  @spec apply(map(), [map()], [map()], [map()], String.t()) :: map()
  def apply(results, [], [], [], _tenant_id), do: results

  def apply(results, alerts, rules, entries, tenant_id) do
    groups =
      @groups
      |> Map.new(fn group -> {group, @empty_group} end)
      |> Map.update!(:alert_entries, &Map.put(&1, :warnings, []))

    {results, alert_ids} =
      results
      |> then(&Map.merge(groups, &1))
      |> apply_alerts(alerts, tenant_id)

    results
    |> apply_rules(rules, tenant_id)
    |> apply_entries(entries, alert_ids, tenant_id)
  end

  # Also gives the file's alert ids mapped to the tenant's: an alert is
  # not imported under its own id.
  defp apply_alerts(results, [], _tenant_id), do: {results, %{}}

  defp apply_alerts(results, alerts, tenant_id) do
    with {:ok, targets} <- targets(tenant_id),
         {:ok, users} <- users(alerts) do
      Enum.reduce(alerts, {results, %{}}, fn doc, {acc, ids} ->
        case plan(doc, targets) do
          {:create, from} ->
            case create(doc, from, users, tenant_id) do
              {:ok, alert} ->
                {update_in(acc, [:alerts, :created], &(&1 + 1)), put_id(ids, doc["id"], alert.id)}

              {:error, error} ->
                Logger.error("Import: could not write #{name(doc)}: #{inspect(error)}")
                {refuse(acc, :alerts, name(doc), ErrorMessage.human(error)), ids}
            end

          {:unchanged, id} ->
            {update_in(acc, [:alerts, :unchanged], &(&1 + 1)), put_id(ids, doc["id"], id)}

          {:refused, reason} ->
            {refuse(acc, :alerts, name(doc), reason), ids}
        end
      end)
    else
      {:error, message} -> {fail_all(results, :alerts, alerts, message), %{}}
    end
  end

  defp put_id(ids, file_id, id) when is_binary(file_id), do: Map.put(ids, file_id, id)
  defp put_id(ids, _file_id, _id), do: ids

  defp apply_entries(results, [], _alert_ids, _tenant_id), do: results

  defp apply_entries(results, entries, alert_ids, tenant_id) do
    with {:ok, targets} <- entry_targets(tenant_id),
         {:ok, users} <- users(entries, ["checked_by", "written_by"]) do
      # The tenant's alerts, under their own ids and under the file's.
      alert_ids = Map.merge(Map.new(targets.alert_ids, &{&1, &1}), alert_ids)

      Enum.reduce(entries, results, fn doc, acc ->
        case entry_plan(doc, targets) do
          {:create, from} ->
            acc = entry_warning(acc, doc, from)

            case create_entry(doc, from, users, alert_ids, tenant_id) do
              {:ok, _entry} ->
                update_in(acc, [:alert_entries, :created], &(&1 + 1))

              {:error, error} ->
                Logger.error("Import: could not write #{entry_name(doc)}: #{inspect(error)}")
                refuse(acc, :alert_entries, entry_name(doc), ErrorMessage.human(error))
            end

          {:unchanged, _id} ->
            update_in(acc, [:alert_entries, :unchanged], &(&1 + 1))
        end
      end)
    else
      {:error, message} -> fail_all(results, :alert_entries, entries, message)
    end
  end

  defp entry_warning(results, doc, %{warning: warning}) when is_binary(warning) do
    text = "#{entry_name(doc)}: #{warning}"
    Logger.warning("Import: #{text}")
    update_in(results, [:alert_entries, :warnings], &(&1 ++ [text]))
  end

  defp entry_warning(results, _doc, _from), do: results

  defp apply_rules(results, [], _tenant_id), do: results

  defp apply_rules(results, rules, tenant_id) do
    case settings(tenant_id) do
      {:ok, settings} ->
        Enum.reduce(rules, results, fn doc, acc ->
          case rule_plan(doc, settings) do
            {:unchanged, _} ->
              update_in(acc, [:alert_rules, :unchanged], &(&1 + 1))

            {:refused, reason} ->
              refuse(acc, :alert_rules, rule_name(doc), reason)

            {action, attrs} ->
              write_rule(acc, doc, action, attrs, tenant_id)
          end
        end)

      {:error, message} ->
        fail_all(results, :alert_rules, rules, message)
    end
  end

  defp write_rule(acc, doc, action, attrs, tenant_id) do
    case write_rule(attrs, tenant_id) do
      :ok ->
        count = if action == :create, do: :created, else: :updated
        update_in(acc, [:alert_rules, count], &(&1 + 1))

      {:error, error} ->
        Logger.error("Import: could not write #{rule_name(doc)}: #{inspect(error)}")
        refuse(acc, :alert_rules, rule_name(doc), ErrorMessage.human(error))
    end
  end

  defp write_rule(%{"name" => _} = attrs, tenant_id) do
    actor = SystemActor.new()

    with {:ok, system_id} <- system_id(attrs["system"], tenant_id),
         {:ok, environment_id} <- environment_id(attrs["environment"], tenant_id) do
      fields =
        attrs
        |> Map.drop(["id", "system", "tell", "environment"])
        |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
        |> Map.update(:scope, if(system_id, do: :system, else: :all), &String.to_existing_atom/1)
        |> Map.merge(%{
          system_id: system_id,
          environment_id: environment_id,
          tell: attrs["tell"] || %{}
        })

      result =
        case attrs["id"] do
          nil ->
            Ash.create(OwnRule, fields, action: :import, actor: actor, tenant: tenant_id)

          id ->
            with {:ok, rule} <- Ash.get(OwnRule, id, tenant: tenant_id, actor: actor),
                 do: Ash.update(rule, fields, actor: actor, tenant: tenant_id)
        end

      with {:ok, _rule} <- result do
        Live.changed(tenant_id)
        :ok
      end
    end
  end

  defp write_rule(attrs, tenant_id) do
    actor = SystemActor.new()

    with {:ok, _rule} <-
           Ash.create(WatchRule, Map.delete(attrs, :systems),
             action: :set,
             actor: actor,
             tenant: tenant_id
           ) do
      attrs.systems
      |> Enum.reduce_while(:ok, fn d, :ok ->
        host = d["host"]

        with {:ok, system_id} when is_binary(system_id) or is_binary(host) <-
               system_id(d["system"], tenant_id),
             {:ok, _} <-
               Ash.create(
                 WatchRuleSystem,
                 %{
                   rule: attrs.rule,
                   system_id: system_id,
                   host: if(is_nil(system_id), do: host),
                   watched: d["watched"] != false,
                   settings: d["settings"] || %{},
                   note: d["note"]
                 },
                 actor: actor,
                 tenant: tenant_id
               ) do
          {:cont, :ok}
        else
          {:ok, nil} ->
            {:halt, {:error, "the system #{inspect(d["system"])} is not in the tenant"}}

          {:error, error} ->
            {:halt, {:error, error}}
        end
      end)
      |> tap(fn _ -> Live.changed(tenant_id) end)
    end
  end

  defp system_id(nil, _tenant_id), do: {:ok, nil}

  defp system_id(key, tenant_id) do
    case read(Ash.Query.filter(ExternalSystem, key == ^key), tenant_id, "system #{key}") do
      {:ok, [system | _]} -> {:ok, system.id}
      {:ok, []} -> {:error, "the system #{inspect(key)} is not in the tenant"}
      {:error, message} -> {:error, message}
    end
  end

  # An own rule's environment by name; none is Live.
  defp environment_id(nil, _tenant_id), do: {:ok, nil}

  defp environment_id(name, tenant_id) do
    case read(Ash.Query.filter(Environment, name == ^name), tenant_id, "environment #{name}") do
      {:ok, [environment | _]} -> {:ok, environment.id}
      {:ok, []} -> {:error, "the environment #{inspect(name)} is not in the tenant"}
      {:error, message} -> {:error, message}
    end
  end

  defp fail_all(results, group, docs, message) do
    results
    |> update_in([group, :failed], &(&1 + length(docs)))
    |> update_in([group, :errors], &(&1 ++ [message]))
  end

  defp refuse(results, group, name, reason) do
    results
    |> update_in([group, :failed], &(&1 + 1))
    |> update_in([group, :errors], &(&1 ++ ["#{name}: #{reason}"]))
  end

  defp users(docs, fields \\ ["holder"]) do
    wanted =
      docs
      |> Enum.flat_map(fn doc -> Enum.map(fields, &doc[&1]) end)
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.uniq()

    if wanted == [] do
      {:ok, %{}}
    else
      User
      |> Ash.Query.filter(fragment("lower(?::text)", email) in ^wanted)
      |> Ash.Query.select([:id, :email])
      |> Ash.read(authorize?: false)
      |> case do
        {:ok, users} ->
          {:ok, Map.new(users, &{String.downcase(to_string(&1.email)), &1.id})}

        {:error, error} ->
          Logger.error("Import: failed to read the users of alerts or entries: #{inspect(error)}")
          {:error, "the users the alerts or entries name could not be read"}
      end
    end
  end

  defp user(users, email) when is_binary(email), do: Map.get(users, String.downcase(email))
  defp user(_users, _email), do: nil

  defp create(doc, from, users, tenant_id) do
    opts = [actor: SystemActor.new(), tenant: tenant_id]

    attrs =
      from
      |> Map.merge(%{
        title: doc["title"],
        summary: doc["summary"],
        key: doc["key"] || doc["title"],
        raised_by_kind: doc["raised_by_kind"],
        raised_by: doc["raised_by"],
        rule: doc["rule"],
        closes_when: doc["closes_when"],
        state: doc["state"],
        told: list_of_maps(doc["told"]),
        data: if(is_map(doc["data"]), do: doc["data"]),
        opened_at: parse_time(doc["opened_at"]),
        last_seen_at: parse_time(doc["last_seen_at"]),
        ended_at: parse_time(doc["ended_at"]),
        ended_how: doc["ended_how"],
        quiet_until: parse_time(doc["quiet_until"]),
        holder_id: user(users, doc["holder"])
      })
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    Repo.transaction(fn ->
      # The lock `Alerts.Book` takes to number a new alert.
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["alerts:" <> tenant_id])
      attrs = Map.put(attrs, :number, number(doc["number"], tenant_id))

      with {:ok, alert} <- Ash.create(Alert, attrs, [action: :import] ++ opts),
           :ok <- events(alert, doc["events"], opts) do
        alert
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  # The file's number, unless the tenant has an alert with it: then the next.
  defp number(number, tenant_id) when is_integer(number) and number > 0 do
    %{rows: rows} =
      Repo.query!("SELECT 1 FROM alerts WHERE tenant_id = $1 AND number = $2", [
        Ecto.UUID.dump!(tenant_id),
        number
      ])

    if rows == [], do: number, else: next_number(tenant_id)
  end

  defp number(_number, tenant_id), do: next_number(tenant_id)

  defp next_number(tenant_id) do
    %{rows: [[n]]} =
      Repo.query!("SELECT COALESCE(MAX(number), 0) + 1 FROM alerts WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant_id)
      ])

    n
  end

  defp events(alert, events, opts) do
    events
    |> List.wrap()
    |> Enum.reduce_while(:ok, fn event, :ok ->
      attrs =
        %{
          alert_id: alert.id,
          kind: event["kind"],
          text: event["text"],
          detail: event["detail"],
          at: parse_time(event["at"])
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      case Ash.create(AlertEvent, attrs, [action: :add] ++ opts) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp create_entry(doc, from, users, alert_ids, tenant_id) do
    attrs =
      %{
        title: doc["title"],
        summary: doc["summary"],
        recognise: doc["recognise"],
        why: doc["why"],
        todo: doc["todo"],
        not_to_do: doc["not_to_do"],
        over_when: doc["over_when"],
        state: doc["state"],
        drafted: doc["drafted"] == true,
        shows_on: string_list(doc["shows_on"]),
        additions: list_of_maps(doc["additions"]),
        uses: uses(doc["uses"], alert_ids),
        history: list_of_maps(doc["history"]),
        checked_at: parse_time(doc["checked_at"]),
        system_id: from.system_id,
        from_alert_id:
          if(is_binary(doc["from_alert"]), do: Map.get(alert_ids, doc["from_alert"])),
        checked_by_id: user(users, doc["checked_by"]),
        written_by_id: user(users, doc["written_by"])
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    Repo.transaction(fn ->
      # The lock `SolvedBefore` takes to number a new entry.
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["kb:" <> tenant_id])
      attrs = Map.put(attrs, :number, entry_number(doc["number"], tenant_id))

      case Ash.create(Entry, attrs,
             action: :import,
             actor: SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, entry} -> entry
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  # A use names its alert by id: the file's id becomes the tenant's.
  defp uses(uses, alert_ids) do
    case list_of_maps(uses) do
      nil ->
        nil

      uses ->
        Enum.map(uses, &Map.update(&1, "alert_id", nil, fn id -> Map.get(alert_ids, id, id) end))
    end
  end

  defp string_list(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp string_list(_other), do: nil

  # The file's number, unless the tenant has an entry with it: then the next.
  defp entry_number(number, tenant_id) when is_integer(number) and number > 0 do
    %{rows: rows} =
      Repo.query!("SELECT 1 FROM alert_entries WHERE tenant_id = $1 AND number = $2", [
        Ecto.UUID.dump!(tenant_id),
        number
      ])

    if rows == [], do: number, else: next_entry_number(tenant_id)
  end

  defp entry_number(_number, tenant_id), do: next_entry_number(tenant_id)

  defp next_entry_number(tenant_id) do
    %{rows: [[n]]} =
      Repo.query!("SELECT COALESCE(MAX(number), 0) + 1 FROM alert_entries WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant_id)
      ])

    n
  end

  defp list_of_maps(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp list_of_maps(_other), do: nil

  # ---- Plans -------------------------------------------------------------------

  defp targets(tenant_id) do
    with {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, alerts} <- read(Alert, tenant_id, "alerts") do
      {:ok,
       %{
         systems: Map.new(systems, &{&1.key, &1.id}),
         existing:
           Enum.reduce(alerts, %{}, fn alert, acc ->
             acc
             |> Map.put(alert.id, alert.id)
             |> Map.put({first_ref(alert.about), alert.key, time(alert.opened_at)}, alert.id)
           end)
       }}
    end
  end

  defp plan(doc, targets) do
    with {:ok, from} <- resolve(doc, targets) do
      key = doc["key"] || doc["title"]

      case Map.get(targets.existing, doc["id"]) ||
             Map.get(targets.existing, {first_ref(from.about), key, doc["opened_at"]}) do
        nil -> {:create, from}
        id -> {:unchanged, id}
      end
    end
  end

  defp first_ref([first | _]), do: About.ref(first)
  defp first_ref(_about), do: nil

  # What the alert is about, its systems by key; a system the import has
  # still to create is named by its key until then.
  defp resolve(%{"about" => [_ | _] = things}, targets) do
    things
    |> Enum.reduce_while({:ok, []}, fn
      %{"kind" => "system", "key" => key} = thing, {:ok, acc} when is_binary(key) ->
        case Map.get(targets.systems, key) do
          nil ->
            {:halt, {:refused, "its system #{key} is neither here nor in the file"}}

          :in_file ->
            {:cont, {:ok, acc ++ [About.thing("system", "key:" <> key, thing["name"] || key)]}}

          id ->
            {:cont, {:ok, acc ++ [About.thing("system", id, thing["name"] || key)]}}
        end

      %{"kind" => kind, "ref" => ref} = thing, {:ok, acc}
      when is_binary(ref) and kind in ["host", "pipeline", "api", "client"] ->
        {:cont, {:ok, acc ++ [About.thing(kind, ref, thing["name"] || ref)]}}

      _other, _acc ->
        {:halt,
         {:refused,
          "a thing it is about is neither a system, a host, a pipeline, an API nor a client"}}
    end)
    |> case do
      {:ok, about} -> {:ok, %{about: about, about_refs: About.refs(about)}}
      refused -> refused
    end
  end

  defp resolve(_doc, _targets), do: {:refused, "it says nothing it is about"}

  defp entry_targets(tenant_id) do
    with {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, entries} <- read(Entry, tenant_id, "Solved before entries"),
         {:ok, alerts} <- read(Ash.Query.select(Alert, [:id]), tenant_id, "alerts") do
      {:ok,
       %{
         systems: Map.new(systems, &{&1.key, &1.id}),
         alert_ids: Enum.map(alerts, & &1.id),
         existing:
           Enum.reduce(entries, %{}, fn entry, acc ->
             acc
             |> Map.put(entry.id, entry.id)
             |> Map.put({entry.system_id, entry.title}, entry.id)
           end)
       }}
    end
  end

  # An entry may have no system: one whose system is nowhere comes in
  # without it, with a warning. A system about to be created (`:in_file`)
  # matches no entry the tenant has.
  defp entry_plan(doc, targets) do
    from =
      case doc["system"] do
        key when is_binary(key) ->
          case Map.get(targets.systems, key) do
            nil ->
              %{
                system_id: nil,
                warning:
                  "its system #{key} is neither here nor in the file; it comes in with no system"
              }

            id ->
              %{system_id: id}
          end

        _ ->
          %{system_id: nil}
      end

    case Map.get(targets.existing, doc["id"]) ||
           Map.get(targets.existing, {from.system_id, doc["title"]}) do
      nil -> {:create, from}
      id -> {:unchanged, id}
    end
  end

  # What the tenant has, in the shape `rule_plan/2` compares a document
  # with.
  defp settings(tenant_id) do
    with {:ok, rules} <- read(WatchRule, tenant_id, "alert rules"),
         {:ok, differ} <- read(WatchRuleSystem, tenant_id, "systems that differ"),
         {:ok, own} <- read(OwnRule, tenant_id, "own alert rules"),
         {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, environments} <- read(Environment, tenant_id, "environments") do
      keys = rule_keys(systems, environments)
      differ = Enum.group_by(differ, & &1.rule)

      watched =
        rules
        |> Enum.map(& &1.rule)
        |> Kernel.++(Map.keys(differ))
        |> Enum.uniq()
        |> Map.new(fn rule ->
          doc =
            rule_doc(rule, Enum.find(rules, &(&1.rule == rule)), Map.get(differ, rule, []), keys)

          {:create, attrs} = rule_plan(doc, %{watched: %{}, own: []})
          {rule, attrs}
        end)

      own =
        Enum.map(own, fn rule ->
          {:create, attrs} = rule_plan(own_doc(rule, keys), %{watched: %{}, own: []})
          {rule.id, attrs}
        end)

      {:ok, %{watched: watched, own: own, systems: Map.new(systems, &{&1.key, &1.id})}}
    end
  end

  # An own rule is the tenant's rule of the same id (an import into the
  # tenant it came from) or else of the same name; one that is neither is
  # created under a new id, as an id is unique across every tenant.
  defp rule_plan(%{"rule" => "own:" <> id} = doc, settings) do
    attrs = Map.take(doc, Enum.map(@own_keys, &to_string/1) ++ ["tell", "system", "environment"])

    # A copy of a rule in another environment has the same name, so the
    # name is matched in the environment the rule watches.
    target =
      List.keyfind(settings.own, id, 0) ||
        Enum.find(settings.own, fn {_id, own} ->
          own["name"] == doc["name"] and own["environment"] == doc["environment"]
        end)

    case target do
      _ when not is_map_key(doc, "name") -> {:refused, "an own rule needs a name"}
      {_id, ^attrs} -> {:unchanged, doc["rule"]}
      {target_id, _} -> {:update, Map.put(attrs, "id", target_id)}
      nil -> {:create, attrs}
    end
  end

  defp rule_plan(doc, settings) do
    rule = doc["rule"]

    with %{} = known <- is_binary(rule) && Rules.get(rule),
         {:ok, _numbers} <- Rules.cast(known, doc["settings"] || %{}) do
      watched_plan(rule, doc, settings)
    else
      {:error, message} -> {:refused, message}
      _unknown -> {:refused, "Alternera watches no such rule"}
    end
  end

  defp watched_plan(rule, doc, settings) do
    attrs = %{
      rule: rule,
      enabled: doc["enabled"] != false,
      settings: doc["settings"] || %{},
      tell: Map.take(doc["tell"] || %{}, @tell_keys),
      urgency: urgency(doc["urgency"]),
      quiet_from: doc["quiet_from"],
      quiet_to: doc["quiet_to"],
      systems: doc["systems"] || []
    }

    case Map.get(settings.watched, rule) do
      nil -> {:create, attrs}
      ^attrs -> {:unchanged, rule}
      _ -> {:update, attrs}
    end
  end

  defp urgency(text) when text in ~w(low normal high), do: String.to_existing_atom(text)
  defp urgency(_text), do: nil

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp parse_time(_other), do: nil
end
