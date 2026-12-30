defmodule Alternera.ExportImport.AlertRecords do
  @moduledoc """
  Alerts (plan 072 phase 6) in an export, format version 25: each alert
  under `alerts/<id>.yaml` with its timeline, and the entries of "Solved
  before" (`Alerts.Entry`) under `alert_entries/<id>.yaml`, written
  together since an entry refers to alerts; and the tenant's alert rules
  under `alert_rules/<rule>.yaml`: a watched rule's setting (whether it
  is on, its numbers that differ from Alternera's, who is told, urgency,
  quiet hours and where it differs: a system by key, or an unnamed host)
  and each own rule (`own:<id>`).

  An id means nothing in another tenant, so what a document names says
  its name: a system its key, an environment its name, a user their
  email, a person their name (the people a rule also tells, `tell.also`,
  always stated, an empty list too), and a pipeline, API or client the
  name it has now beside its id (an own rule's `ref_current_name` and
  `made_by_name`, `current_name` on a thing an alert is about). An
  alert's number (`ALR-<n>`) is kept unless the tenant already has an
  alert with that number; then it takes the tenant's next one, and an
  entry's (`KB-<n>`) likewise. Who was told is carried as it was
  recorded, names and all.

  The import runs after the systems, people, pipelines, API definitions
  and clients, and writes the rules, then the alerts, then the entries:
  an alert names the own rule that raised it, and an entry the alert it
  was drafted from and the alerts of its uses, each as imported.

    * A rule is matched by its name (a watched rule's id; an own rule's
      id, or else its name in the environment it watches). Rules are
      the tenant admin's to change (`WatchRule`, `WatchRuleSystem`,
      `OwnRule`): for another importing actor they are skipped with a
      warning. A rule Alternera does not watch is refused, and so is an
      own rule on a pipeline, API, client, system or environment the
      tenant lacks, one with a scope Alternera does not know, and a
      watched rule that differs for a system the tenant lacks.
    * An alert is matched by its id, or by its first thing, key and
      opening time; one about a system that is in neither the tenant nor
      the file is refused with that reason.
    * An entry is matched by its id, or by its system and title; a new
      one whose system is in neither the tenant nor the file comes in
      with no system, and a warning says so.

  Under Create only what the tenant has is left as it is. Under the
  other two modes a rule is written over: an own rule takes every key
  the file states (the export states them all) and keeps the rest, and
  a watched rule's systems that differ become the file's when the file
  states `systems`, those it does not list removed. Of an alert or an
  entry the newer of the two wins, and an ended alert is never
  reopened: an alert takes the file's fields unless the tenant's ended
  or was last seen later than the file's (or is over when the file's
  is not), and an entry unless the tenant's was checked or last
  written later (or is checked when the file's is not). Either way the
  alert gains the events of the file it lacks and who was told, and
  the entry the file's additions, uses and history; nothing written
  only on the tenant is deleted. An entry the tenant has keeps its
  system when the file names none or one the tenant lacks, and where
  it shows when the file does not say. A user the file names who is
  not a member of the tenant, and a pipeline, API, client or person it
  lacks, is left unset with a warning.

  Nothing in a file raises: a document that is not a map, a rule's
  `settings` that are not a map, `systems` that are not a list of maps
  and a scope that is not known are refused with a reason; an event
  without a time that can be read and a use of an alert that is not in
  the tenant are left out with a warning. A rule with its systems, an
  alert with its events and an entry are each written in one
  transaction.

  Writes run as the system actor through the resources' `:import`,
  `:import_update`, `:add` and `:set` actions.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.{Client, EffectiveRole, User, UserTenantMembership}
  alias Alternera.ExportImport.ImportedBy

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
  alias Alternera.Landscape.{ExternalSystem, Person}
  alias Alternera.Pipelines.{ApiDefinition, Pipeline}
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.Testing.Environment

  @groups [:alerts, :alert_rules, :alert_entries]

  # An own rule's scopes, as a file says them.
  @scopes ~w(all system host api client pipeline)
  @scope_atoms Map.new(@scopes, &{&1, String.to_atom(&1)})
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
         {:ok, people} <- read(Ash.Query.select(Person, [:id, :name]), tenant_id, "people"),
         {:ok, names} <- names(tenant_id),
         {:ok, alerts} <- export_alerts(tenant_id, Keyword.get(opts, :alerts, true), names) do
      ctx = %{
        keys: rule_keys(systems, environments),
        people: Map.new(people, &{&1.id, &1.name}),
        names: names
      }

      differ = Enum.group_by(differ, & &1.rule)

      watched =
        rules
        |> Enum.map(& &1.rule)
        |> Kernel.++(Map.keys(differ))
        |> Enum.uniq()
        |> Enum.map(fn rule ->
          rule_doc(rule, Enum.find(rules, &(&1.rule == rule)), Map.get(differ, rule, []), ctx)
        end)

      docs = Enum.sort_by(watched ++ Enum.map(own, &own_doc(&1, ctx)), & &1["rule"])
      {:ok, Map.put(alerts, :alert_rules, docs)}
    end
  end

  # The tenant's pipelines, APIs and clients, each kind's names by id: an
  # id means nothing in another tenant, so what names one says its name.
  defp names(tenant_id) do
    with {:ok, pipelines} <-
           read(Ash.Query.select(Pipeline, [:id, :name]), tenant_id, "pipelines"),
         {:ok, apis} <-
           read(Ash.Query.select(ApiDefinition, [:id, :name]), tenant_id, "API definitions"),
         {:ok, clients} <-
           read(Ash.Query.select(Client, [:id, :display_name]), tenant_id, "clients") do
      {:ok,
       %{
         "pipeline" => Map.new(pipelines, &{&1.id, &1.name}),
         "api" => Map.new(apis, &{&1.id, &1.name}),
         "client" =>
           for(
             %{display_name: name} = client when is_binary(name) <- clients,
             into: %{},
             do: {client.id, name}
           )
       }}
    end
  end

  defp export_alerts(_tenant_id, false, _names), do: {:ok, %{}}

  defp export_alerts(tenant_id, true, names) do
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
         alerts:
           alerts |> Enum.map(&alert_doc(&1, systems, users, names)) |> Enum.sort_by(& &1["id"]),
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
  defp rule_doc(rule, row, differ, ctx) do
    %{
      "rule" => rule,
      "settings" => row && empty_nil(row.settings),
      "tell" => row && tell_doc(row.tell, ctx.people),
      "urgency" => row && row.urgency && to_string(row.urgency),
      "quiet_from" => row && row.quiet_from,
      "quiet_to" => row && row.quiet_to
    }
    |> compact()
    |> Map.merge(%{
      "enabled" => if(row, do: row.enabled, else: true),
      # Always stated, an empty list too: an import makes the places that
      # differ the file's only when the file says which they are.
      "systems" => differ_docs(differ, ctx.keys) || []
    })
  end

  # Who is told: the parts and mail as they are, the people named besides
  # them (`also`, ids) by name. The list is always stated, an empty one
  # too: an import leaves the people the target names alone only when the
  # file does not say.
  defp tell_doc(tell, people) do
    tell = tell || %{}

    also =
      tell
      |> Map.get("also")
      |> List.wrap()
      |> Enum.map(&Map.get(people, &1))
      |> Enum.filter(&is_binary/1)
      |> Enum.sort()

    tell |> Map.take(@tell_keys) |> Map.put("also", also)
  end

  # The places that differ: a system by its key, or an unnamed host.
  defp differ_docs(differ, keys) do
    differ
    |> Enum.filter(&(Map.has_key?(keys, &1.system_id) or is_binary(&1.host)))
    |> Enum.map(fn d ->
      %{
        "system" => d.system_id && keys[d.system_id],
        "host" => d.host,
        "settings" => empty_nil(d.settings),
        "note" => d.note
      }
      |> compact()
      # `compact/1` drops `false`, and the import reads a place without
      # `watched` as watched: a place switched off says so.
      |> then(&if(d.watched == false, do: Map.put(&1, "watched", false), else: &1))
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

  @own_attrs Enum.map(@own_keys, &to_string/1) ++ ["system", "environment"]

  # `ref` and `made_by` are ids of this tenant: the name each has now
  # travels beside it (`ref_current_name`, `made_by_name`), and an import
  # into another tenant finds its own by that name. Every key is stated,
  # nil, `[]` and false too: an import writes what the file states and
  # keeps the rest.
  defp own_doc(rule, %{keys: keys} = ctx) do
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
      "ref_current_name" =>
        if(rule.scope in [:pipeline, :api, :client],
          do: get_in(ctx.names, [to_string(rule.scope), rule.ref])
        ),
      "made_by_name" => rule.made_by && get_in(ctx.names, ["pipeline", rule.made_by]),
      "tell" => tell_doc(rule.tell, ctx.people)
    })
  end

  defp empty_nil(value) when value in [%{}, []], do: nil
  defp empty_nil(value), do: value

  defp about_doc(%{"kind" => "system", "ref" => id} = thing, systems, _names),
    do: %{"kind" => "system", "key" => Map.get(systems, id), "name" => thing["name"]}

  # A pipeline, API or client by id, with the name it had when the alert
  # was raised (`name`) and the one it has now (`current_name`), which an
  # import into another tenant finds its own by.
  defp about_doc(%{"kind" => kind, "ref" => id} = thing, _systems, names) do
    case get_in(names, [kind, id]) do
      nil -> Map.take(thing, ["kind", "ref", "name"])
      name -> thing |> Map.take(["kind", "ref", "name"]) |> Map.put("current_name", name)
    end
  end

  defp about_doc(thing, _systems, _names), do: Map.take(thing, ["kind", "ref", "name"])

  defp alert_doc(alert, systems, users, names) do
    compact(%{
      "id" => alert.id,
      "number" => alert.number,
      "title" => alert.title,
      "summary" => alert.summary,
      "key" => alert.key,
      "about" => Enum.map(alert.about, &about_doc(&1, systems, names)),
      "holder" => Map.get(users, alert.holder_id),
      "raised_by_kind" => to_string(alert.raised_by_kind),
      "raised_by" => alert.raised_by,
      "rule" => alert.rule,
      "urgency" => alert.urgency && to_string(alert.urgency),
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
  do: `{summary, changes, warnings}`. A system, pipeline, API, client or
  person the import is about to create (`file`: `:systems`, the documents
  with a key, and `:pipelines`, `:api_definitions`, `:clients` and
  `:people`, the names) counts as found.

  `opts`: `:mode` (default `:create_only`), `:actor` (who imports: the
  rules need a tenant admin; none is an import the proxy runs itself) and
  `:file_rules` (every rule of the file, when `rules` leaves some out: an
  alert's own rule is found through them).
  """
  @spec preview([map()], [map()], [map()], String.t(), map(), keyword()) ::
          {map(), [map()], [String.t()]}
  def preview(alerts, rules, entries, tenant_id, file, opts \\ [])
  def preview([], [], [], _tenant_id, _file, _opts), do: {%{}, [], []}

  def preview(alerts, rules, entries, tenant_id, file, opts) do
    with {:ok, ctx} <- context(tenant_id, file, opts),
         {:ok, settings} <- settings(tenant_id),
         {:ok, targets} <- targets(tenant_id, ctx.mode),
         {:ok, entry_targets} <- entry_targets(tenant_id) do
      rule_plan = plan_rules(rules, settings, ctx)

      # A rule about to be created stands for itself until it is written.
      own_ids =
        for {%{"rule" => "own:" <> id}, {:create, _attrs}, _warnings} <- rule_plan,
            into: own_ids(Keyword.get(opts, :file_rules, rules), settings),
            do: {id, id}

      alert_plan = Enum.map(alerts, &alert_plan(&1, targets, own_ids, ctx))

      # An alert about to be created stands for itself until it is written.
      alert_ids =
        for {%{"id" => file_id}, plan, _warnings} <- alert_plan,
            id = planned_id(plan, file_id),
            into: Map.new(entry_targets.alert_ids, &{&1, &1}),
            do: {file_id, id}

      entry_plan = Enum.map(entries, &entry_plan(&1, entry_targets, alert_ids, ctx))

      plans = [
        {"alert", &name/1, alert_plan},
        {"alert rule", &rule_name/1, rule_plan},
        {"alert entry", &entry_name/1, entry_plan}
      ]

      changes =
        for {type, namer, plan} <- plans,
            {doc, {action, _}, _warnings} when action in [:create, :update] <- plan,
            do: %{resource_type: type, name: namer.(doc), action: action, diff: %{}, errors: []}

      warnings =
        role_warnings(rules, ctx) ++
          for {_type, namer, plan} <- plans,
              {doc, action, warnings} <- plan,
              text <- refusal(action) ++ warnings,
              do: "#{namer.(doc)}: #{text}"

      edited = Enum.count(entry_plan, &match?({_doc, {:update, _}, _warnings}, &1))

      warnings =
        warnings ++ ImportedBy.changed_in_part(edited, "Solved before entries", ctx.by)

      warnings =
        for {what, plan} <- [{"alerts", alert_plan}, {"Solved before entries", entry_plan}],
            text <-
              plan
              |> Enum.count(&match?({_doc, {:skipped, _id}, _warnings}, &1))
              |> ImportedBy.left_alone(what),
            into: warnings,
            do: text

      summary =
        %{}
        |> put_summary(:alerts, alert_plan)
        |> put_summary(:alert_rules, rule_plan)
        |> put_summary(:alert_entries, entry_plan)

      {summary, changes, warnings}
    else
      {:error, message} -> {%{}, [], [message]}
    end
  end

  defp refusal({:refused, reason}), do: [reason]
  defp refusal(_plan), do: []

  defp planned_id({action, id}, _file_id) when action in [:unchanged, :skipped], do: id
  defp planned_id({:update, {stored, _attrs, _events}}, _file_id), do: stored.id
  defp planned_id({:create, _attrs}, file_id), do: file_id
  defp planned_id(_plan, _file_id), do: nil

  defp put_summary(summary, _group, []), do: summary

  defp put_summary(summary, group, plan) do
    count = fn actions ->
      Enum.count(plan, fn {_doc, {action, _}, _w} -> action in actions end)
    end

    Map.put(summary, group, %{
      create: count.([:create]),
      update: count.([:update]),
      skip: count.([:unchanged, :refused, :skipped])
    })
  end

  # What a refusal says of a file under `alerts/`, `alert_rules/` or
  # `alert_entries/` that holds no map (a scalar, a list).
  @not_document "it is not a document"

  defp name(doc) when not is_map(doc), do: "an alert of the file"

  defp name(doc) do
    case doc["number"] do
      number when is_integer(number) -> "alert ALR-#{number} #{inspect(doc["title"])}"
      _ -> "alert #{inspect(doc["title"])}"
    end
  end

  defp rule_name(doc) when not is_map(doc), do: "an alert rule of the file"
  defp rule_name(doc), do: "alert rule #{inspect(doc["name"] || doc["rule"])}"

  defp entry_name(doc) when not is_map(doc), do: "a Solved before entry of the file"

  defp entry_name(doc) do
    case doc["number"] do
      number when is_integer(number) ->
        "Solved before entry KB-#{number} #{inspect(doc["title"])}"

      _ ->
        "Solved before entry #{inspect(doc["title"])}"
    end
  end

  # ---- What the tenant has, to find things by ----------------------------------

  @rule_roles [:tenant_admin]
  @role_warning "the alert rules are left out: changing them needs the tenant admin role"

  # The tenant's systems by key, people by name, members by email and its
  # pipelines, APIs and clients by id and by name; with `file`, what the
  # import is about to create (`:in_file`). The environments by name
  # too, or `:any` when `file` does not say which it creates
  # (`:environments`, names): a preview that cannot know refuses none.
  defp context(tenant_id, file, opts) do
    with {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, environments} <-
           read(Ash.Query.select(Environment, [:id, :name]), tenant_id, "environments"),
         {:ok, people} <- read(Ash.Query.select(Person, [:id, :name]), tenant_id, "people"),
         {:ok, members} <- members(tenant_id),
         {:ok, names} <- names(tenant_id) do
      in_file = fn found, names ->
        Enum.reduce(names, found, &Map.put_new(&2, &1, :in_file))
      end

      {:ok,
       %{
         tenant_id: tenant_id,
         mode: Keyword.get(opts, :mode, :create_only),
         may_rules?: may_rules?(Keyword.get(opts, :actor), tenant_id),
         by: ImportedBy.of(Keyword.get(opts, :actor), tenant_id),
         members: members,
         systems:
           systems
           |> Map.new(&{&1.key, &1.id})
           |> in_file.(file |> Map.get(:systems, []) |> Enum.map(& &1["key"])),
         environments:
           case Map.fetch(file, :environments) do
             {:ok, names} -> environments |> Map.new(&{&1.name, &1.id}) |> in_file.(names)
             :error -> :any
           end,
         people: people |> Map.new(&{&1.name, &1.id}) |> in_file.(Map.get(file, :people, [])),
         things:
           Map.new(names, fn {kind, by_id} ->
             {kind,
              %{
                ids: MapSet.new(Map.keys(by_id)),
                names:
                  by_id
                  |> Map.new(fn {id, name} -> {name, id} end)
                  |> in_file.(Map.get(file, file_group(kind), []))
              }}
           end)
       }}
    end
  end

  defp file_group("pipeline"), do: :pipelines
  defp file_group("api"), do: :api_definitions
  defp file_group("client"), do: :clients

  # The rules are the tenant admin's to change (`WatchRule`'s, `OwnRule`'s
  # and `WatchRuleSystem`'s policies). No actor is an import the proxy runs
  # itself.
  defp may_rules?(nil, _tenant_id), do: true
  defp may_rules?(%{system: true}, _tenant_id), do: true
  defp may_rules?(actor, tenant_id), do: EffectiveRole.one_of?(actor, tenant_id, @rule_roles)

  defp role_warnings([], _ctx), do: []
  defp role_warnings(_rules, %{may_rules?: true}), do: []
  defp role_warnings(_rules, _ctx), do: [@role_warning]

  # The tenant's members by email, lower case: who an alert or an entry
  # may name.
  defp members(tenant_id) do
    UserTenantMembership
    |> Ash.Query.filter(tenant_id == ^tenant_id and disabled == false)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        {:ok,
         for(
           %{user: %{} = user} <- memberships,
           into: %{},
           do: {String.downcase(to_string(user.email)), user.id}
         )}

      {:error, error} ->
        Logger.error("Import: failed to read the members of #{tenant_id}: #{inspect(error)}")
        {:error, "the tenant's members could not be read"}
    end
  end

  # `{id, warnings}`: nobody when the file names nobody, `fallback` with a
  # warning when it names someone who is not a member here.
  defp member(ctx, email, what, fallback \\ nil)

  defp member(ctx, email, what, fallback) when is_binary(email) do
    case Map.get(ctx.members, String.downcase(email)) do
      nil ->
        kept = if fallback, do: "it keeps who it has here", else: "it comes in without"
        {fallback, ["#{what}, #{email}, is not a member of the tenant; #{kept}"]}

      id ->
        {id, []}
    end
  end

  defp member(_ctx, _email, _what, _fallback), do: {nil, []}

  # A pipeline, API or client of the file as the tenant's: the same id (an
  # import into the tenant it came from), or else the same name. `:error`
  # when the tenant has neither.
  defp thing_id(ctx, kind, id, names) do
    %{ids: ids, names: by_name} = Map.fetch!(ctx.things, kind)

    found =
      Enum.find_value(names, fn name ->
        here = is_binary(name) && Map.get(by_name, name)
        here && {name, here}
      end)

    case {MapSet.member?(ids, id), found} do
      {true, _found} -> {:ok, id}
      # One the import is about to create is named until then.
      {false, {name, :in_file}} -> {:ok, "name:" <> name}
      {false, {_name, here}} -> {:ok, here}
      {false, nil} -> :error
    end
  end

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's rule settings, alerts and Solved before entries into
  `tenant_id`, in that order, counting into `results` under `:alert_rules`,
  `:alerts` and `:alert_entries`, each with its `warnings`. A group with
  nothing to write is left out. `opts` as `preview/6`.
  """
  @spec apply(map(), [map()], [map()], [map()], String.t(), keyword()) :: map()
  def apply(results, alerts, rules, entries, tenant_id, opts \\ [])
  def apply(results, [], [], [], _tenant_id, _opts), do: results

  def apply(results, alerts, rules, entries, tenant_id, opts) do
    docs = %{alerts: alerts, alert_rules: rules, alert_entries: entries}

    groups =
      for {group, [_ | _]} <- docs,
          into: %{},
          do: {group, Map.put(@empty_group, :warnings, [])}

    results = Map.merge(groups, results)

    # Everything the file names has been written by now: nothing is
    # still to come, an environment neither.
    with {:ok, ctx} <- context(tenant_id, %{environments: []}, opts),
         {:ok, settings} <- settings(tenant_id) do
      {results, own_ids} =
        apply_rules(
          results,
          rules,
          settings,
          own_ids(Keyword.get(opts, :file_rules, rules), settings),
          ctx
        )

      {results, alert_ids} = apply_alerts(results, alerts, own_ids, ctx)
      apply_entries(results, entries, alert_ids, ctx)
    else
      {:error, message} ->
        Enum.reduce(docs, results, fn
          {_group, []}, acc -> acc
          {group, docs}, acc -> fail_all(acc, group, docs, message)
        end)
    end
  end

  defp apply_rules(results, [], _settings, own_ids, _ctx), do: {results, own_ids}

  defp apply_rules(results, rules, settings, own_ids, ctx) do
    results =
      Enum.reduce(role_warnings(rules, ctx), results, fn text, acc ->
        Logger.warning("Import into #{ctx.tenant_id}: #{text}")
        update_in(acc, [:alert_rules, :warnings], &(&1 ++ [text]))
      end)

    rules
    |> plan_rules(settings, ctx)
    |> Enum.reduce({results, own_ids}, fn {doc, plan, warnings}, {acc, ids} ->
      case plan do
        {:unchanged, _} ->
          {count(acc, :alert_rules, :unchanged), ids}

        {:skipped, _} ->
          {count(acc, :alert_rules, :skipped), ids}

        {:refused, reason} ->
          {refuse(acc, :alert_rules, rule_name(doc), reason), ids}

        {action, attrs} ->
          case write_rule(attrs, ctx.tenant_id) do
            {:ok, id} ->
              acc =
                acc
                |> count(:alert_rules, if(action == :create, do: :created, else: :updated))
                |> warn(:alert_rules, rule_name(doc), warnings)

              {acc, put_own_id(ids, doc, id)}

            {:error, error} ->
              Logger.error("Import: could not write #{rule_name(doc)}: #{inspect(error)}")
              {refuse(acc, :alert_rules, rule_name(doc), ErrorMessage.human(error)), ids}
          end
      end
    end)
  end

  defp put_own_id(ids, %{"rule" => "own:" <> file_id}, id) when is_binary(id),
    do: Map.put(ids, file_id, id)

  defp put_own_id(ids, _doc, _id), do: ids

  # Also gives the file's alert ids mapped to the tenant's: an alert is
  # not imported under its own id.
  defp apply_alerts(results, [], _own_ids, _ctx), do: {results, %{}}

  defp apply_alerts(results, alerts, own_ids, ctx) do
    case targets(ctx.tenant_id, ctx.mode) do
      {:ok, targets} ->
        Enum.reduce(alerts, {results, %{}}, fn doc, {acc, ids} ->
          {_doc, plan, warnings} = alert_plan(doc, targets, own_ids, ctx)
          apply_alert(plan, doc, warnings, {acc, ids}, ctx)
        end)

      {:error, message} ->
        {fail_all(results, :alerts, alerts, message), %{}}
    end
  end

  defp apply_alert({:create, attrs}, doc, warnings, {acc, ids}, ctx) do
    {events, _left_out} = doc |> ImportedBy.alert(ctx.by) |> file_events()

    case create(doc["number"], attrs, events ++ ImportedBy.alert_event(ctx.by), ctx.tenant_id) do
      {:ok, alert} ->
        acc = acc |> count(:alerts, :created) |> warn(:alerts, name(doc), warnings)
        {acc, put_id(ids, doc["id"], alert.id)}

      {:error, error} ->
        Logger.error("Import: could not write #{name(doc)}: #{inspect(error)}")
        {refuse(acc, :alerts, name(doc), ErrorMessage.human(error)), ids}
    end
  end

  defp apply_alert({:update, {stored, attrs, events}}, doc, warnings, {acc, ids}, ctx) do
    ids = put_id(ids, doc["id"], stored.id)

    case update(stored, attrs, events ++ ImportedBy.alert_event(ctx.by), ctx.tenant_id) do
      {:ok, _alert} ->
        {acc |> count(:alerts, :updated) |> warn(:alerts, name(doc), warnings), ids}

      {:error, error} ->
        Logger.error("Import: could not update #{name(doc)}: #{inspect(error)}")
        {refuse(acc, :alerts, name(doc), ErrorMessage.human(error)), ids}
    end
  end

  defp apply_alert({:unchanged, id}, doc, warnings, {acc, ids}, _ctx) do
    {acc |> count(:alerts, :unchanged) |> warn(:alerts, name(doc), warnings),
     put_id(ids, doc["id"], id)}
  end

  defp apply_alert({:skipped, id}, doc, _warnings, {acc, ids}, _ctx) do
    Logger.warning("Import: #{name(doc)} left as it is: the importer is no tenant admin")
    {count(acc, :alerts, :skipped), put_id(ids, doc["id"], id)}
  end

  defp apply_alert({:refused, reason}, doc, _warnings, {acc, ids}, _ctx),
    do: {refuse(acc, :alerts, name(doc), reason), ids}

  defp put_id(ids, file_id, id) when is_binary(file_id), do: Map.put(ids, file_id, id)
  defp put_id(ids, _file_id, _id), do: ids

  defp apply_entries(results, [], _alert_ids, _ctx), do: results

  defp apply_entries(results, entries, alert_ids, ctx) do
    case entry_targets(ctx.tenant_id) do
      {:ok, targets} ->
        # The tenant's alerts, under their own ids and under the file's.
        alert_ids = Map.merge(Map.new(targets.alert_ids, &{&1, &1}), alert_ids)

        Enum.reduce(entries, results, fn doc, acc ->
          {_doc, plan, warnings} = entry_plan(doc, targets, alert_ids, ctx)
          apply_entry(plan, doc, warnings, acc, ctx)
        end)

      {:error, message} ->
        fail_all(results, :alert_entries, entries, message)
    end
  end

  defp apply_entry({:create, attrs}, doc, warnings, acc, ctx) do
    history = ImportedBy.entry_history(attrs[:history], ctx.by, doc_moment(doc))
    attrs = Map.put(attrs, :history, history || [])

    case create_entry(doc, attrs, ctx.tenant_id) do
      {:ok, _entry} ->
        acc
        |> count(:alert_entries, :created)
        |> warn(:alert_entries, entry_name(doc), warnings)

      {:error, error} ->
        Logger.error("Import: could not write #{entry_name(doc)}: #{inspect(error)}")
        refuse(acc, :alert_entries, entry_name(doc), ErrorMessage.human(error))
    end
  end

  defp apply_entry({:update, {stored, attrs, _events}}, doc, warnings, acc, ctx) do
    # The entry holds the newer of the two from here on.
    written = latest([entry_moment(stored), doc_moment(doc)])

    {action, actor} =
      if ImportedBy.restores?(ctx.by),
        do: {:import_update, SystemActor.new()},
        else: {:edit, ctx.by.actor}

    attrs =
      Map.put(
        attrs,
        :history,
        ImportedBy.entry_history(attrs[:history] || stored.history, ctx.by, written)
      )

    case Ash.update(stored, attrs, action: action, actor: actor, tenant: ctx.tenant_id) do
      {:ok, _entry} ->
        acc
        |> count(:alert_entries, :updated)
        |> warn(:alert_entries, entry_name(doc), warnings)

      {:error, error} ->
        Logger.error("Import: could not update #{entry_name(doc)}: #{inspect(error)}")
        refuse(acc, :alert_entries, entry_name(doc), ErrorMessage.human(error))
    end
  end

  defp apply_entry({:unchanged, _id}, doc, warnings, acc, _ctx),
    do:
      acc |> count(:alert_entries, :unchanged) |> warn(:alert_entries, entry_name(doc), warnings)

  defp apply_entry({:skipped, _id}, doc, _warnings, acc, _ctx) do
    Logger.warning(
      "Import: #{entry_name(doc)} left as it is: the importer may not change what differs"
    )

    count(acc, :alert_entries, :skipped)
  end

  defp apply_entry({:refused, reason}, doc, _warnings, acc, _ctx),
    do: refuse(acc, :alert_entries, entry_name(doc), reason)

  defp count(results, group, counter), do: update_in(results, [group, counter], &(&1 + 1))

  defp warn(results, group, name, warnings) do
    Enum.reduce(warnings, results, fn warning, acc ->
      text = "#{name}: #{warning}"
      Logger.warning("Import: #{text}")
      update_in(acc, [group, :warnings], &(&1 ++ [text]))
    end)
  end

  # `{:ok, id}` of the own rule written, `{:ok, nil}` for a watched rule's
  # setting. The plan has checked the scope, the system and the
  # environment: the keys are `@own_attrs`' and the scope one of `@scopes`.
  defp write_rule(%{"name" => _} = attrs, tenant_id) do
    with {:ok, system_id} <- system_id(attrs["system"], tenant_id),
         {:ok, environment_id} <- environment_id(attrs["environment"], tenant_id),
         fields = own_fields(attrs, system_id, environment_id),
         {:ok, rule} <- write_own(attrs["id"], fields, tenant_id) do
      Live.changed(tenant_id)
      {:ok, rule.id}
    end
  end

  # A watched rule's setting and its places that differ, together or not
  # at all.
  defp write_rule(attrs, tenant_id) do
    opts = [actor: SystemActor.new(), tenant: tenant_id]

    written =
      Repo.transaction(fn ->
        with {:ok, _rule} <-
               Ash.create(WatchRule, Map.delete(attrs, :systems), [action: :set] ++ opts),
             :ok <- write_places(attrs.rule, attrs.systems, tenant_id, opts) do
          nil
        else
          {:error, error} -> Repo.rollback(error)
        end
      end)

    with {:ok, nil} <- written do
      Live.changed(tenant_id)
      {:ok, nil}
    end
  end

  defp own_fields(attrs, system_id, environment_id) do
    attrs
    |> Map.drop(["id", "system", "tell", "environment", "scope"])
    |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
    |> Map.merge(%{
      # A file that states no scope: the system's, or all traffic.
      scope: Map.get(@scope_atoms, attrs["scope"], if(system_id, do: :system, else: :all)),
      system_id: system_id,
      environment_id: environment_id,
      tell: attrs["tell"] || %{}
    })
  end

  # A new rule takes the resource's default for what the file leaves
  # nil; a rule the tenant has is written whole.
  defp write_own(nil, fields, tenant_id) do
    fields = Map.reject(fields, fn {_k, v} -> is_nil(v) end)
    Ash.create(OwnRule, fields, action: :import, actor: SystemActor.new(), tenant: tenant_id)
  end

  defp write_own(id, fields, tenant_id) do
    actor = SystemActor.new()

    with {:ok, rule} <- Ash.get(OwnRule, id, tenant: tenant_id, actor: actor),
         do: Ash.update(rule, fields, actor: actor, tenant: tenant_id)
  end

  # The places a watched rule differs for become the file's: those it
  # does not list are removed. A file that does not state them (`nil`)
  # leaves the tenant's.
  defp write_places(_rule, nil, _tenant_id, _opts), do: :ok

  defp write_places(rule, places, tenant_id, opts) do
    with {:ok, places} <- places_here(places, tenant_id),
         :ok <- drop_unlisted(rule, places, tenant_id, opts) do
      Enum.reduce_while(places, :ok, fn {system_id, host, place}, :ok ->
        attrs = %{
          rule: rule,
          system_id: system_id,
          host: host,
          watched: place["watched"] != false,
          settings: place["settings"] || %{},
          note: place["note"]
        }

        case Ash.create(WatchRuleSystem, attrs, opts) do
          {:ok, _} -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  # Each place as `{system_id, host, place}`: a system by its key, or a
  # host.
  defp places_here(places, tenant_id) do
    places
    |> Enum.reduce_while({:ok, []}, fn place, {:ok, acc} ->
      case system_id(place["system"], tenant_id) do
        {:ok, nil} -> {:cont, {:ok, [{nil, place["host"], place} | acc]}}
        {:ok, system_id} -> {:cont, {:ok, [{system_id, nil, place} | acc]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, places} -> {:ok, Enum.reverse(places)}
      error -> error
    end
  end

  defp drop_unlisted(rule, places, tenant_id, opts) do
    listed = MapSet.new(places, fn {system_id, host, _place} -> {system_id, host} end)

    with {:ok, rows} <-
           read(
             Ash.Query.filter(WatchRuleSystem, rule == ^rule),
             tenant_id,
             "systems that differ"
           ) do
      rows
      |> Enum.reject(&MapSet.member?(listed, {&1.system_id, &1.host}))
      |> Enum.reduce_while(:ok, fn row, :ok ->
        case Ash.destroy(row, opts) do
          :ok -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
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

  defp create(number, attrs, events, tenant_id) do
    opts = [actor: SystemActor.new(), tenant: tenant_id]

    Repo.transaction(fn ->
      # The lock `Alerts.Book` takes to number a new alert.
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["alerts:" <> tenant_id])
      attrs = Map.put(attrs, :number, number(number, tenant_id))

      with {:ok, alert} <- Ash.create(Alert, attrs, [action: :import] ++ opts),
           :ok <- events(alert, events, opts) do
        alert
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  # An alert the tenant has, brought up to the file: its fields, then the
  # events of the file its timeline lacks.
  defp update(stored, attrs, events, tenant_id) do
    opts = [actor: SystemActor.new(), tenant: tenant_id]

    Repo.transaction(fn ->
      with {:ok, alert} <- Ash.update(stored, attrs, [action: :import_update] ++ opts),
           :ok <- events(alert, events, opts) do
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

  # `events` are `file_events/1`'s: maps, each with a time.
  defp events(alert, events, opts) do
    Enum.reduce_while(events, :ok, fn event, :ok ->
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

  defp create_entry(doc, attrs, tenant_id) do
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
  # `{uses, warnings}`: one that says no alert is kept as it is, and one
  # of an alert that is not in the tenant (refused, or not in the file)
  # is left out, since its id would name nothing here.
  defp uses(uses, alert_ids) do
    case list_of_maps(uses) do
      nil ->
        {nil, []}

      uses ->
        {kept, lost} = uses |> Enum.map(&use_here(&1, alert_ids)) |> Enum.split_with(& &1)
        {kept, left_out(length(lost), "uses name an alert that is not in the tenant")}
    end
  end

  defp use_here(%{"alert_id" => id} = use, alert_ids) when not is_nil(id) do
    case Map.fetch(alert_ids, id) do
      {:ok, here} -> %{use | "alert_id" => here}
      :error -> nil
    end
  end

  defp use_here(use, _alert_ids), do: use

  defp left_out(0, _what), do: []
  defp left_out(count, what), do: ["#{count} of its #{what}; left out"]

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
  #
  # Each document with what the import does with it and what it warns of:
  # `{doc, plan, warnings}`, the plan `{:create, attrs}`, `{:update, …}`,
  # `{:unchanged, id}`, `{:refused, reason}` or, for a rule the importer
  # may not change, `{:skipped, :role}`, for an alert or an entry that
  # differs `{:skipped, id}` (`ImportedBy`). Under Create only a record the
  # tenant has is `:unchanged` whatever the file says.

  # The alerts' events are read only when a mode compares them.
  defp targets(tenant_id, mode) do
    query = if mode == :create_only, do: Alert, else: Ash.Query.load(Alert, [:events])

    with {:ok, alerts} <- read(query, tenant_id, "alerts") do
      {:ok,
       %{
         existing:
           Enum.reduce(alerts, %{}, fn alert, acc ->
             acc
             |> Map.put(alert.id, alert)
             |> Map.put({first_ref(alert.about), alert.key, time(alert.opened_at)}, alert)
           end)
       }}
    end
  end

  defp alert_plan(doc, _targets, _own_ids, _ctx) when not is_map(doc),
    do: {doc, {:refused, @not_document}, []}

  defp alert_plan(doc, targets, own_ids, ctx) do
    case resolve(doc, ctx) do
      {:ok, from, about_warnings} ->
        key = doc["key"] || doc["title"]
        {events, event_warnings} = file_events(doc)

        case Map.get(targets.existing, doc["id"]) ||
               Map.get(targets.existing, {first_ref(from.about), key, doc["opened_at"]}) do
          nil ->
            {attrs, warnings} =
              doc |> ImportedBy.alert(ctx.by) |> create_attrs(from, own_ids, ctx)

            {doc, {:create, attrs}, about_warnings ++ warnings ++ event_warnings}

          stored when ctx.mode == :create_only ->
            {doc, {:unchanged, stored.id}, []}

          stored ->
            stored_alert_plan(doc, stored, missing_events(events, stored), event_warnings, ctx)
        end

      {:refused, reason} ->
        {doc, {:refused, reason}, []}
    end
  end

  # What the import does with an alert the tenant has: `events` are the
  # file's that it lacks.
  defp stored_alert_plan(doc, stored, events, event_warnings, ctx) do
    {attrs, warnings} = update_attrs(doc, stored, ctx)

    cond do
      events == [] and same?(stored, attrs) ->
        {doc, {:unchanged, stored.id}, event_warnings}

      ImportedBy.restores?(ctx.by) ->
        {doc, {:update, {stored, attrs, events}}, warnings ++ event_warnings}

      true ->
        {doc, {:skipped, stored.id}, []}
    end
  end

  # The file's events that say when they happened. One without a time
  # that can be read is left out with a warning: it would match no event
  # the tenant has, and be added again by every import.
  defp file_events(doc) do
    {events, lost} =
      doc["events"]
      |> List.wrap()
      |> Enum.split_with(&(is_map(&1) and not is_nil(parse_time(&1["at"]))))

    {events, left_out(length(lost), "events say no time that can be read")}
  end

  defp create_attrs(doc, from, own_ids, ctx) do
    {holder_id, holder_warnings} = member(ctx, doc["holder"], "who has it")
    {rule, rule_warnings} = alert_rule(doc["rule"], own_ids)

    attrs =
      from
      |> Map.merge(%{
        title: doc["title"],
        summary: doc["summary"],
        key: doc["key"] || doc["title"],
        raised_by_kind: doc["raised_by_kind"],
        raised_by: doc["raised_by"],
        rule: rule,
        # Left out or unknown, the alert takes the default (normal).
        urgency: urgency(doc["urgency"]),
        closes_when: doc["closes_when"],
        state: doc["state"],
        told: list_of_maps(doc["told"]),
        data: if(is_map(doc["data"]), do: doc["data"]),
        opened_at: parse_time(doc["opened_at"]),
        last_seen_at: parse_time(doc["last_seen_at"]),
        ended_at: parse_time(doc["ended_at"]),
        ended_how: doc["ended_how"],
        quiet_until: parse_time(doc["quiet_until"]),
        holder_id: holder_id
      })
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    {attrs, holder_warnings ++ rule_warnings}
  end

  # The tenant's own rule for the file's; an own rule the tenant lacks
  # raised nothing here.
  defp alert_rule("own:" <> id = rule, own_ids) do
    case Map.get(own_ids, id) do
      nil -> {nil, ["the own rule that raised it (#{rule}) is not in the tenant; it names none"]}
      here -> {"own:" <> here, []}
    end
  end

  defp alert_rule(rule, _own_ids), do: {rule, []}

  # What an update writes on an alert. The newer of the two wins: when
  # the tenant's alert is the newer (`stored_newer?/2`), only who was
  # told is added to. Else it takes the file's fields, and one the file
  # leaves out is cleared, as on the alert it was exported from. Who was
  # told is added to, never taken from; what it is about, its key and
  # its rule stay.
  defp update_attrs(doc, stored, ctx) do
    have = stored.told || []
    told = have ++ ((list_of_maps(doc["told"]) || []) -- have)

    if stored_newer?(doc, stored),
      do: {%{told: told}, []},
      else: file_attrs(doc, stored, told, ctx)
  end

  defp file_attrs(doc, stored, told, ctx) do
    {holder_id, warnings} = member(ctx, doc["holder"], "who has it", stored.holder_id)

    {%{
       title: doc["title"] || stored.title,
       summary: doc["summary"],
       closes_when: doc["closes_when"],
       told: told,
       data: if(is_map(doc["data"]), do: doc["data"], else: stored.data && %{}),
       urgency: urgency(doc["urgency"]) || stored.urgency,
       state: doc["state"] || "open",
       last_seen_at: parse_time(doc["last_seen_at"]) || stored.last_seen_at,
       ended_at: parse_time(doc["ended_at"]),
       ended_how: doc["ended_how"],
       quiet_until: parse_time(doc["quiet_until"]),
       holder_id: holder_id
     }, warnings}
  end

  # The tenant's alert is over and the file's is not (an ended alert is
  # never reopened), or it ended or was last seen later than the file's
  # did: an older file then changes none of its fields.
  defp stored_newer?(doc, stored) do
    (stored.state == :over and doc["state"] != "over") or
      later?(
        latest([stored.ended_at, stored.last_seen_at]),
        latest([parse_time(doc["ended_at"]), parse_time(doc["last_seen_at"])])
      )
  end

  # The latest of the times; none when there is none.
  defp latest(times) do
    case Enum.filter(times, &is_struct(&1, DateTime)) do
      [] -> nil
      times -> Enum.max(times, DateTime)
    end
  end

  # A side that says no time is not the later one.
  defp later?(%DateTime{} = here, %DateTime{} = file), do: DateTime.compare(here, file) == :gt
  defp later?(_here, _file), do: false

  # The events of the file (`file_events/1`) the alert's timeline lacks.
  defp missing_events(events, stored) do
    have = MapSet.new(stored.events, &{to_string(&1.kind), &1.text, &1.detail, norm(&1.at)})

    Enum.reject(
      events,
      &MapSet.member?(have, {&1["kind"], &1["text"], &1["detail"], norm(parse_time(&1["at"]))})
    )
  end

  defp same?(stored, attrs),
    do: Enum.all?(attrs, fn {key, value} -> norm(Map.get(stored, key)) == norm(value) end)

  defp norm(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  defp norm(value) when is_atom(value) and not is_boolean(value) and not is_nil(value),
    do: to_string(value)

  defp norm(value), do: value

  defp first_ref([first | _]), do: About.ref(first)
  defp first_ref(_about), do: nil

  # What the alert is about: its systems by key (one the import has still
  # to create is named by its key until then), a host as it is, a
  # pipeline, API or client as the tenant's of that id or name. One of
  # those the tenant lacks keeps its name and the file's id, which names
  # nothing here, with a warning.
  defp resolve(%{"about" => [_ | _] = things}, ctx) do
    things
    |> Enum.reduce_while({:ok, [], []}, &resolve_thing(&1, &2, ctx))
    |> case do
      {:ok, about, warnings} -> {:ok, %{about: about, about_refs: About.refs(about)}, warnings}
      refused -> refused
    end
  end

  defp resolve(_doc, _ctx), do: {:refused, "it says nothing it is about"}

  defp resolve_thing(%{"kind" => "system", "key" => key} = thing, {:ok, acc, warnings}, ctx)
       when is_binary(key) do
    case Map.get(ctx.systems, key) do
      nil ->
        {:halt, {:refused, "its system #{key} is neither here nor in the file"}}

      :in_file ->
        {:cont,
         {:ok, acc ++ [About.thing("system", "key:" <> key, thing["name"] || key)], warnings}}

      id ->
        {:cont, {:ok, acc ++ [About.thing("system", id, thing["name"] || key)], warnings}}
    end
  end

  defp resolve_thing(%{"kind" => "host", "ref" => ref} = thing, {:ok, acc, warnings}, _ctx)
       when is_binary(ref) do
    {:cont, {:ok, acc ++ [About.thing("host", ref, thing["name"] || ref)], warnings}}
  end

  defp resolve_thing(%{"kind" => kind, "ref" => ref} = thing, {:ok, acc, warnings}, ctx)
       when is_binary(ref) and kind in ["pipeline", "api", "client"] do
    name = thing["name"] || ref

    case thing_id(ctx, kind, ref, [thing["current_name"], thing["name"]]) do
      {:ok, id} ->
        {:cont, {:ok, acc ++ [About.thing(kind, id, name)], warnings}}

      :error ->
        warning =
          "its #{About.kind_word(kind)} #{inspect(name)} is not in the tenant; " <>
            "it keeps the name and links to nothing"

        {:cont, {:ok, acc ++ [About.thing(kind, ref, name)], warnings ++ [warning]}}
    end
  end

  defp resolve_thing(_other, _acc, _ctx) do
    {:halt,
     {:refused,
      "a thing it is about is neither a system, a host, a pipeline, an API nor a client"}}
  end

  defp entry_targets(tenant_id) do
    with {:ok, entries} <- read(Entry, tenant_id, "Solved before entries"),
         {:ok, alerts} <- read(Ash.Query.select(Alert, [:id]), tenant_id, "alerts") do
      {:ok,
       %{
         alert_ids: Enum.map(alerts, & &1.id),
         existing:
           Enum.reduce(entries, %{}, fn entry, acc ->
             acc
             |> Map.put(entry.id, entry)
             |> Map.put({entry.system_id, entry.title}, entry)
           end)
       }}
    end
  end

  # An entry may have no system: a new one whose system is nowhere comes
  # in without it, with a warning. A system about to be created
  # (`:in_file`) matches no entry the tenant has.
  defp entry_plan(doc, _targets, _alert_ids, _ctx) when not is_map(doc),
    do: {doc, {:refused, @not_document}, []}

  defp entry_plan(doc, targets, alert_ids, ctx) do
    system = entry_system(doc["system"], ctx)
    {uses, use_warnings} = uses(doc["uses"], alert_ids)

    case Map.get(targets.existing, doc["id"]) ||
           Map.get(targets.existing, {system_here(system), doc["title"]}) do
      nil ->
        own = ImportedBy.entry(doc, ctx.by)
        uses = if ImportedBy.restores?(ctx.by), do: uses
        {attrs, warnings} = entry_attrs(own, system_here(system), nil, uses, alert_ids, ctx)

        {doc, {:create, Map.reject(attrs, fn {_k, v} -> is_nil(v) end)},
         lost_system(system, "it comes in with no system") ++ warnings ++ use_warnings}

      stored when ctx.mode == :create_only ->
        {doc, {:unchanged, stored.id}, []}

      stored ->
        {attrs, warnings} = entry_update(doc, system, stored, uses, alert_ids, ctx)

        cond do
          same?(stored, attrs) ->
            {doc, {:unchanged, stored.id}, use_warnings}

          ImportedBy.restores?(ctx.by) ->
            {doc, {:update, {stored, attrs, []}}, warnings ++ use_warnings}

          own = by_hand(stored, attrs, ctx.by) ->
            {doc, {:update, {stored, own, []}}, warnings}

          true ->
            {doc, {:skipped, stored.id}, []}
        end
    end
  end

  # What of an update the importer may write by hand: the entry's words, its
  # system and where it shows, or nil. An entry newer here than in the file
  # has none (`entry_update/6`).
  defp by_hand(stored, attrs, by) do
    changed =
      attrs
      |> Map.take([:title, :summary, :system_id, :shows_on, :over_when | Entry.sections()])
      |> Map.reject(fn {key, value} -> norm(Map.get(stored, key)) == norm(value) end)

    if changed != %{} and ImportedBy.may?(by, stored, :edit), do: changed
  end

  # The system an entry names: the tenant's (`{:ok, id}`), one that is
  # neither here nor in the file (`{:lost, key}`), or none said.
  defp entry_system(key, ctx) when is_binary(key) do
    case Map.get(ctx.systems, key) do
      nil -> {:lost, key}
      id -> {:ok, id}
    end
  end

  defp entry_system(_key, _ctx), do: :none

  defp system_here({:ok, id}), do: id
  defp system_here(_system), do: nil

  defp lost_system({:lost, key}, then),
    do: ["its system #{key} is neither here nor in the file; #{then}"]

  defp lost_system(_system, _then), do: []

  # What an update writes on an entry the tenant has. The newer of the
  # two wins: when the tenant's is the newer (`entry_newer?/2`) its
  # fields stay, and it only gains the file's additions, history and
  # uses, its own use of an alert kept. Else it takes the file's fields;
  # a system the file does not name, or names and the tenant lacks,
  # stays the one it has.
  defp entry_update(doc, system, stored, uses, alert_ids, ctx) do
    if entry_newer?(doc, stored) do
      {%{
         additions: added(stored.additions, list_of_maps(doc["additions"])),
         history: added(stored.history, list_of_maps(doc["history"])),
         uses: used_also(stored.uses, uses)
       }, []}
    else
      system_id = system_here(system) || stored.system_id
      {attrs, warnings} = entry_attrs(doc, system_id, stored, uses, alert_ids, ctx)
      {attrs, lost_system(system, "it keeps the system it has here") ++ warnings}
    end
  end

  # The tenant's entry is checked and the file's is not, or it was
  # checked or last written (its history) later than the file's was.
  defp entry_newer?(doc, stored) do
    (stored.state == :published and doc["state"] != "published") or
      later?(entry_moment(stored), doc_moment(doc))
  end

  defp entry_moment(entry), do: ImportedBy.entry_moment(entry.checked_at, entry.history || [])

  defp doc_moment(doc),
    do:
      ImportedBy.entry_moment(
        parse_time(doc["checked_at"]),
        list_of_maps(doc["history"]) || []
      )

  # What an import writes on an entry, with the file's uses as the
  # tenant's (`uses/2`). With the entry the tenant has (`stored`), its
  # additions, uses and history are added to, never taken from, a field
  # the file leaves out is cleared, and where it shows stays unless the
  # file says.
  defp entry_attrs(doc, system_id, stored, uses, alert_ids, ctx) do
    {checked_by_id, checked_warnings} =
      member(ctx, doc["checked_by"], "who checked it", held(stored, :checked_by_id))

    {written_by_id, written_warnings} =
      member(ctx, doc["written_by"], "who wrote it", held(stored, :written_by_id))

    attrs = %{
      title: doc["title"],
      summary: doc["summary"],
      recognise: doc["recognise"],
      why: doc["why"],
      todo: doc["todo"],
      not_to_do: doc["not_to_do"],
      over_when: doc["over_when"],
      state: doc["state"] || held_state(stored),
      drafted: doc["drafted"] == true,
      shows_on: string_list(doc["shows_on"]) || held(stored, :shows_on),
      additions: added(held(stored, :additions), list_of_maps(doc["additions"])),
      uses: used(held(stored, :uses), uses),
      history: added(held(stored, :history), list_of_maps(doc["history"])),
      checked_at: parse_time(doc["checked_at"]),
      system_id: system_id,
      from_alert_id: entry_from_alert(doc, stored, alert_ids),
      checked_by_id: checked_by_id,
      written_by_id: written_by_id
    }

    {attrs, checked_warnings ++ written_warnings}
  end

  # A field of the entry the tenant has; nothing for a new entry.
  defp held(nil, _field), do: nil
  defp held(stored, field), do: Map.fetch!(stored, field)

  defp held_state(nil), do: nil
  defp held_state(stored), do: to_string(stored.state)

  # The file's alert as the tenant's, else the one the entry already has.
  defp entry_from_alert(doc, stored, alert_ids) do
    (is_binary(doc["from_alert"]) && Map.get(alert_ids, doc["from_alert"])) ||
      held(stored, :from_alert_id) || nil
  end

  # The list the tenant has with what the file adds; a new entry takes
  # the file's as it is.
  defp added(nil, file), do: file
  defp added(have, file), do: have ++ ((file || []) -- have)

  # A use is one per alert: the file's replaces the tenant's of that
  # alert. One that says no alert replaces none, and is added once.
  defp used(nil, file), do: file

  defp used(have, file) do
    file = file || []

    if Enum.all?(file, &(&1 in have)) do
      have
    else
      named = for %{"alert_id" => id} when not is_nil(id) <- file, into: MapSet.new(), do: id
      kept = Enum.reject(have, &MapSet.member?(named, &1["alert_id"]))
      kept ++ (file -- kept)
    end
  end

  # The tenant's uses with the file's of the alerts it has none of.
  defp used_also(have, file) do
    named = for %{"alert_id" => id} when not is_nil(id) <- have, into: MapSet.new(), do: id
    have ++ Enum.reject(file || [], &(&1 in have or MapSet.member?(named, &1["alert_id"])))
  end

  # What the tenant has, in the shape `rule_plan/3` compares a document
  # with: the watched rules' settings by rule, the own rules by id.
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
          row = Enum.find(rules, &(&1.rule == rule))

          {rule,
           %{
             rule: rule,
             enabled: if(row, do: row.enabled, else: true),
             settings: (row && row.settings) || %{},
             tell: stored_tell(row && row.tell),
             urgency: row && row.urgency,
             quiet_from: row && row.quiet_from,
             quiet_to: row && row.quiet_to,
             systems: differ_docs(Map.get(differ, rule, []), keys) || []
           }}
        end)

      own =
        Enum.map(own, fn rule ->
          doc = own_doc(rule, %{keys: keys, people: %{}, names: %{}})

          {rule.id,
           doc
           |> Map.take(@own_attrs)
           |> Map.merge(%{
             "ref" => rule.ref,
             "made_by" => rule.made_by,
             "tell" => stored_tell(rule.tell)
           })}
        end)

      {:ok, %{watched: watched, own: own}}
    end
  end

  # Who is told as the tenant has it, the people named always stated.
  defp stored_tell(tell) do
    tell = tell || %{}

    tell
    |> Map.take(@tell_keys)
    |> Map.put("also", tell |> Map.get("also") |> List.wrap() |> Enum.sort())
  end

  # Who is told as the file has it, the people it names by name as the
  # tenant's people; one the tenant lacks is left out with a warning. A
  # file that does not say who is named (`also`) leaves the tenant's.
  defp tell_attrs(tell, stored, ctx) do
    tell = if is_map(tell), do: tell, else: %{}

    {also, warnings} =
      case tell["also"] do
        names when is_list(names) ->
          Enum.reduce(names, {[], []}, fn name, {ids, warnings} ->
            case Map.get(ctx.people, name) do
              nil ->
                {ids,
                 warnings ++
                   ["#{inspect(name)}, whom it also tells, is not among the tenant's people"]}

              :in_file ->
                {ids ++ ["name:" <> name], warnings}

              id ->
                {ids ++ [id], warnings}
            end
          end)

        _not_stated ->
          {(stored && stored["also"]) || [], []}
      end

    {tell |> Map.take(@tell_keys) |> Map.put("also", Enum.sort(also)), warnings}
  end

  defp plan_rules(rules, _settings, %{may_rules?: false}),
    do: Enum.map(rules, &{&1, {:skipped, :role}, []})

  defp plan_rules(rules, settings, ctx), do: Enum.map(rules, &rule_plan(&1, settings, ctx))

  # The file's own rules as the tenant's, by the file's id.
  defp own_ids(rules, settings) do
    for %{"rule" => "own:" <> id} = doc <- rules,
        {target_id, _attrs} <- [own_target(id, doc, settings)],
        into: %{},
        do: {id, target_id}
  end

  # An own rule is the tenant's rule of the same id (an import into the
  # tenant it came from) or else of the same name; one that is neither is
  # created under a new id, as an id is unique across every tenant. A copy
  # of a rule in another environment has the same name, so the name is
  # matched in the environment the rule watches.
  defp own_target(id, doc, settings) do
    List.keyfind(settings.own, id, 0) ||
      Enum.find(settings.own, fn {_id, own} ->
        own["name"] == doc["name"] and own["environment"] == doc["environment"]
      end)
  end

  @ref_scopes ~w(pipeline api client)

  # The keys a rule always has a value for: a file that says nil for one
  # says nothing.
  @own_required ~w(name conditions compare amount unit answer window over_after enabled urgency)

  defp rule_plan(doc, _settings, _ctx) when not is_map(doc),
    do: {doc, {:refused, @not_document}, []}

  defp rule_plan(%{"rule" => "own:" <> id} = doc, settings, ctx) do
    target = own_target(id, doc, settings)

    cond do
      not is_map_key(doc, "name") ->
        {doc, {:refused, "an own rule needs a name"}, []}

      target && ctx.mode == :create_only ->
        {doc, {:unchanged, elem(target, 0)}, []}

      true ->
        stated = own_stated(doc, target)

        with :ok <- own_scope(stated),
             :ok <- named(stated["system"], ctx.systems, "system"),
             :ok <- named(stated["environment"], ctx.environments, "environment"),
             {:ok, ref} <- own_ref(stated, doc, ctx) do
          own_rule_plan(doc, stated, ref, target, ctx)
        else
          {:refused, reason} -> {doc, {:refused, reason}, []}
        end
    end
  end

  defp rule_plan(doc, settings, ctx) do
    rule = doc["rule"]
    target = Map.get(settings.watched, rule)

    with %{} = known <- is_binary(rule) && Rules.get(rule),
         {:ok, given} <- rule_settings(doc["settings"]),
         {:ok, numbers} <- Rules.cast(known, given),
         {:ok, places} <- rule_places(doc["systems"], ctx) do
      if target && ctx.mode == :create_only,
        do: {doc, {:unchanged, rule}, []},
        else: watched_rule_plan(doc, numbers, places, target, ctx)
    else
      {:error, message} -> {doc, {:refused, message}, []}
      _unknown -> {doc, {:refused, "Alternera watches no such rule"}, []}
    end
  end

  defp rule_settings(nil), do: {:ok, %{}}
  defp rule_settings(settings) when is_map(settings), do: {:ok, settings}
  defp rule_settings(_other), do: {:error, "its settings are not a map of numbers"}

  # The places the file says a watched rule differs for, each in the
  # shape `differ_docs/2` gives the tenant's; `nil` when the file does
  # not state them. One that is no map, or names a system the tenant
  # lacks or neither a system nor a host, refuses the rule.
  defp rule_places(nil, _ctx), do: {:ok, nil}

  defp rule_places(places, ctx) when is_list(places) do
    places
    |> Enum.reduce_while({:ok, []}, fn place, {:ok, acc} ->
      case place(place, ctx) do
        {:ok, place} -> {:cont, {:ok, [place | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, places} -> {:ok, Enum.sort_by(places, &(&1["system"] || &1["host"]))}
      error -> error
    end
  end

  defp rule_places(_other, _ctx), do: {:error, "its systems are not a list"}

  defp place(%{"settings" => settings}, _ctx) when not is_map(settings) and not is_nil(settings),
    do: {:error, "the settings of a place where it differs are not a map"}

  defp place(%{"system" => key} = place, ctx) when is_binary(key) do
    if is_map_key(ctx.systems, key),
      do: {:ok, place_doc(place, key, nil)},
      else: {:error, "the system #{inspect(key)} is not in the tenant"}
  end

  defp place(%{"system" => other}, _ctx) when not is_nil(other),
    do: {:error, "the system #{inspect(other)} is not in the tenant"}

  defp place(%{"host" => host} = place, _ctx) when is_binary(host),
    do: {:ok, place_doc(place, nil, host)}

  defp place(_other, _ctx),
    do: {:error, "a place where it differs names neither a system nor a host"}

  defp place_doc(place, key, host) do
    %{
      "system" => key,
      "host" => host,
      "settings" => empty_nil(place["settings"]),
      "note" => place["note"]
    }
    |> compact()
    |> then(&if(place["watched"] == false, do: Map.put(&1, "watched", false), else: &1))
  end

  # What the file states of an own rule, over what the tenant's rule of
  # that name has: a key the file leaves out stays as it is.
  defp own_stated(doc, target) do
    stated =
      doc
      |> Map.take(@own_attrs)
      |> Map.reject(fn {key, value} -> is_nil(value) and key in @own_required end)

    case target do
      {_id, stored} -> Map.merge(stored, stated)
      nil -> stated
    end
  end

  # A scope is one Alternera knows; a file that states none takes the
  # system's or all traffic (`own_fields/3`).
  defp own_scope(%{"scope" => scope}) when scope in @scopes, do: :ok

  defp own_scope(%{"scope" => scope}) do
    {:refused,
     "its scope #{inspect(scope)} is none of #{Enum.join(@scopes, ", ")}, so it would watch nothing"}
  end

  defp own_scope(_stated), do: :ok

  # The system or environment a rule names is the tenant's, or one the
  # import is about to create.
  defp named(nil, _known, _what), do: :ok
  defp named(name, :any, _what) when is_binary(name), do: :ok
  defp named(name, known, _what) when is_binary(name) and is_map_key(known, name), do: :ok

  defp named(name, _known, what),
    do: {:refused, "the #{what} #{inspect(name)} is not in the tenant"}

  # An own rule whose scope resolved: created, updated or left as it is.
  defp own_rule_plan(doc, stated, ref, target, ctx) do
    {made_by, made_by_warnings} = own_made_by(doc, stated, ctx)

    {tell, tell_warnings} =
      tell_attrs(doc["tell"], target && elem(target, 1)["tell"], ctx)

    attrs = Map.merge(stated, %{"ref" => ref, "made_by" => made_by, "tell" => tell})

    case target do
      {target_id, ^attrs} ->
        {doc, {:unchanged, target_id}, []}

      {target_id, _} ->
        {doc, {:update, Map.put(attrs, "id", target_id)}, made_by_warnings ++ tell_warnings}

      nil ->
        {doc, {:create, attrs}, made_by_warnings ++ tell_warnings}
    end
  end

  # A watched rule the file may write: created, updated or left as it
  # is. Places the file does not state (`nil`) are the tenant's.
  defp watched_rule_plan(doc, numbers, places, target, ctx) do
    {tell, warnings} = tell_attrs(doc["tell"], target && target.tell, ctx)

    attrs = %{
      rule: doc["rule"],
      enabled: doc["enabled"] != false,
      settings: numbers,
      tell: tell,
      urgency: urgency(doc["urgency"]),
      quiet_from: doc["quiet_from"],
      quiet_to: doc["quiet_to"],
      systems: places
    }

    cond do
      is_nil(target) ->
        {doc, {:create, attrs}, warnings}

      %{attrs | systems: places || target.systems} == target ->
        {doc, {:unchanged, doc["rule"]}, []}

      true ->
        {doc, {:update, attrs}, warnings}
    end
  end

  # What an own rule's calls go to or come from, as the tenant's: a host
  # as it is, a pipeline, API or client by id or else by name. A rule on
  # one the tenant lacks would count nothing, and is refused.
  defp own_ref(%{"scope" => scope} = stated, doc, ctx) when scope in @ref_scopes do
    names = [doc["ref_current_name"], stated["ref_name"]]

    case is_binary(stated["ref"]) && thing_id(ctx, scope, stated["ref"], names) do
      {:ok, id} ->
        {:ok, id}

      _unresolved ->
        named = Enum.find(names, stated["ref"], &is_binary/1)

        {:refused,
         "its #{About.kind_word(scope)} #{inspect(named)} is not in the tenant, " <>
           "so it would count no calls"}
    end
  end

  defp own_ref(stated, _doc, _ctx), do: {:ok, stated["ref"]}

  # The pipeline whose calls alone it counts; one the tenant lacks is left
  # out, and the rule counts the calls any pipeline made. A file that
  # does not say keeps the tenant's.
  defp own_made_by(%{"made_by" => id} = doc, _stated, ctx) when is_binary(id) do
    case thing_id(ctx, "pipeline", id, [doc["made_by_name"]]) do
      {:ok, here} ->
        {here, []}

      :error ->
        {nil,
         [
           "the pipeline #{inspect(doc["made_by_name"] || id)} whose calls it counts is not " <>
             "in the tenant; it counts the calls any pipeline made"
         ]}
    end
  end

  defp own_made_by(doc, stated, _ctx) when not is_map_key(doc, "made_by"),
    do: {stated["made_by"], []}

  defp own_made_by(_doc, _stated, _ctx), do: {nil, []}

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
