defmodule Alternera.ExportImport.IntakeRecords do
  @moduledoc """
  Intake (spec 071, FR-018) in an export, format version 22: the tenant's
  intake types, each with every version of its fields, under
  `request_types/<key>.yaml`, and, only when the export asks for them
  (`requests: true`), its requests under `requests/<id>.yaml`.

  A user travels by email, since ids mean nothing in another tenant or
  install: a version's `author`, an intake's `requester` and `assignee`,
  a history entry's `actor` and an assignment's `assignee`. The import
  names a user only when a member of the target tenant has that email;
  otherwise the field is left empty.

  ## Intake types

  A type is matched by its `key`, then by its `default_key` (a tenant that
  already has its copy of a shipped type gets that copy updated, whatever
  its key there; the file's requests of that type land on the copy).
  Created when the tenant has neither.

  A stored version is never changed: requests are pinned to its fields.
  Each version of the file is matched to a version of the tenant's type
  by what it holds (its fields as `Form.normalize/1` leaves them and its
  decision keys), whatever its number. One no version of the type matches
  is added, in every mode, Create only included: under the file's number
  when the type has no version of that number, else under the next number
  after the type's highest, with the note "Imported: version N in the
  file" before the file's own. So two tenants whose version 1 differs
  both keep theirs, and a second import of the same file adds nothing.
  The file's requests are pinned through the same matching, in the
  preview and the apply alike.

  Under Create only a type the tenant has keeps its name, description,
  current version and archived state (skipped when it gains no version,
  updated when it does). Under the other modes they are set from the
  file, the current version being the tenant's version the file's current
  one was matched to; a type that holds every version and the same of
  those is Unchanged. Every write runs as the system actor through the
  resources' actions (`IntakeTypeVersion`'s create, `IntakeType`'s
  `:set_current_version`, `:archive`, `:restore`), so a version's author
  is not kept.

  ## Intakes

  An intake is written through `Intake`'s `:import` action as it was:
  title, answers, status, requester, assignee and submission time, pinned
  to its type (by key) and version (by number), with its history entries
  at their times and its links. An answer or a link that names a record
  (a system, environment, pipeline, API definition, site, client) names
  the tenant's record of that name when it has one, or keeps the name it
  had, shown as removed; a link to another intake of the file follows it.
  A check of a line of What should happen names its tests by pipeline and
  test name; the import names the tenant's test of those names (the
  archive's pipelines and tests land before the requests), and leaves out
  one the tenant lacks.
  A request carries its history and coming changes (format 26, each with
  who by email, when, source, an optional why and what it changed;
  systems in a change by key), its revision numbers and build number, and
  each link the revision it is built against; a type version carries what changes the decision.
  A document from before format 26 names the old statuses "needs
  information" and "done": they import as submitted and built.
  One whose type or version is neither in the tenant nor in the file is
  refused with that reason.

  A request the tenant already has is found by its id, else by its type,
  title and submission time, else by its type and submission time alone
  when exactly one request of the tenant has them (a request retitled
  since it was imported: an imported request gets a new id, and its
  submission time is kept to the microsecond). Under Create only it is
  left as it is. Under the other two modes it is rewritten from the file
  when it differs from what the import would write: every field the
  create writes, and its history entries, revisions and links, which are
  deleted and written again from the file in the same transaction (the
  file carries the whole history). What was changed in the tenant since
  is overwritten; `answer_sources` and `drafted_fields`, which do not
  travel, are kept. `request_ids/2` gives the other groups of the file
  (`ConversationRecords`, `WorkRecords`) the tenant's request for each
  request of the file.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeEvent
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.IntakeType
  alias Alternera.Intakes.IntakeTypeVersion
  alias Alternera.Intakes.Links
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Repo
  alias Alternera.Testing.PipelineTest

  @groups [:request_types, :requests]
  @empty_group %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}
  @reference_kinds %{
    "system" => :system,
    "environment" => :environment,
    "pipeline" => :pipeline,
    "api_definition" => :api_definition
  }

  @doc "The groups, in the order an import writes them; each is its archive directory."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "The archive entry name of a document, without directory or extension."
  @spec entry_name(atom(), map()) :: String.t()
  def entry_name(:request_types, doc), do: to_string(doc["key"])
  def entry_name(:requests, doc), do: to_string(doc["id"])

  @doc "The results an apply starts from."
  @spec empty_results() :: map()
  def empty_results, do: Map.new(@groups, &{&1, @empty_group})

  # ---- Export ------------------------------------------------------------------

  @doc """
  `{:ok, %{request_types: [doc], requests: [doc]}}` of the tenant, read as
  the system actor (every member reads intake), or `{:error, message}`
  (logged). The requests only with `requests: true`, and with `only: ids`
  only the requests of those ids (the Export page's ticked ones); the
  types are every one either way.
  """
  @spec export(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def export(tenant_id, opts \\ []) do
    with {:ok, types} <- read(IntakeType, tenant_id, load: [:versions]),
         {:ok, requests} <-
           read_intakes(tenant_id, Keyword.get(opts, :requests, false), Keyword.get(opts, :only)),
         {:ok, systems} <- read(Alternera.Landscape.ExternalSystem, tenant_id, []) do
      emails = emails(types, requests)
      # A system's id to its key and, under `:pipelines`, a pipeline's id to
      # its name: what a flow names travels by those.
      keys =
        systems
        |> Map.new(&{&1.id, &1.key})
        |> Map.put(:pipelines, flow_pipelines(tenant_id, requests))

      tests = checked_tests(tenant_id, requests)

      {:ok,
       %{
         request_types: types |> Enum.map(&type_doc(&1, emails)) |> Enum.sort_by(& &1["key"]),
         requests:
           requests |> Enum.map(&intake_doc(&1, emails, keys, tests)) |> Enum.sort_by(& &1["id"])
       }}
    end
  end

  defp read_intakes(_tenant_id, false, _only), do: {:ok, []}
  defp read_intakes(_tenant_id, true, []), do: {:ok, []}

  defp read_intakes(tenant_id, true, only) do
    query = if is_list(only), do: Ash.Query.filter(Intake, id in ^only), else: Intake

    read(query, tenant_id, load: [:intake_type, :intake_type_version, :events, :links, :versions])
  end

  defp read(resource, tenant_id, opts) do
    resource
    |> Ash.Query.load(Keyword.get(opts, :load, []))
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Export: failed to read #{inspect(resource)} of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the intake records could not be read"}
    end
  end

  # Every user the documents name, by id: their email.
  defp emails(types, requests) do
    ids =
      Enum.flat_map(types, fn type -> Enum.map(type.versions, & &1.author_id) end) ++
        Enum.flat_map(requests, fn intake ->
          [intake.requester_id, intake.assignee_id] ++
            Enum.flat_map(intake.events, &[&1.actor_id, &1.details["assignee_id"]]) ++
            Enum.map(intake.versions, & &1.saved_by_id)
        end)

    case ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, to_string(&1.email)})

          {:error, error} ->
            Logger.error("Export: failed to read the users requests name: #{inspect(error)}")
            %{}
        end
    end
  end

  defp type_doc(type, emails) do
    compact(%{
      "key" => type.key,
      "name" => type.name,
      "description" => type.description,
      "default_key" => type.default_key,
      "archived" => if(type.archived_at, do: true),
      "current_version" => type.current_version,
      "versions" =>
        type.versions
        |> Enum.sort_by(& &1.number)
        |> Enum.map(fn version ->
          compact(%{
            "number" => version.number,
            "fields" => version.fields,
            "note" => version.note,
            "decision_keys" => version.decision_keys,
            "author" => Map.get(emails, version.author_id),
            "created_at" => time(version.inserted_at)
          })
        end)
    })
  end

  # A request's systems travel by key, its flows with the pipeline that
  # runs them by name and the systems they name by key too.
  defp intake_doc(intake, emails, keys, tests) do
    compact(%{
      "id" => intake.id,
      "title" => intake.title,
      "description" => intake.description,
      "source_text" => intake.source_text,
      "systems" =>
        for(
          %{"id" => id} = system <- intake.systems,
          key = Map.get(keys, id),
          do: %{"system" => key, "role" => system["role"]}
        ),
      "flows" => keyed_value("_flows", intake.flows, keys),
      "data_rows" => intake.data_rows,
      # The builder's plan (format 24): the owners' yeses by system key.
      "review" => empty_map(intake.review),
      "estimate" => empty_map(intake.estimate),
      "decisions" => intake.decisions,
      # The hand-over message not sent yet: sent, it is in the conversation.
      "handover_draft" => intake.handover_draft,
      "yeses" =>
        empty_map(
          for {id, yes} <- intake.yeses || %{}, key = Map.get(keys, id), into: %{}, do: {key, yes}
        ),
      "yes_waived" => intake.yes_waived,
      # What checks each line of What should happen: its tests by pipeline
      # and test name, since ids mean nothing in another tenant.
      "checks" =>
        case intake.checks do
          [] ->
            nil

          checks ->
            Enum.map(checks, fn check ->
              check
              |> Map.delete("test_ids")
              |> Map.put(
                "tests",
                for(id <- check["test_ids"] || [], test = Map.get(tests, id), do: test)
              )
            end)
        end,
      "type" => intake.intake_type.key,
      "version" => intake.intake_type_version.number,
      "status" => to_string(intake.status),
      "answers" => intake.answers,
      "requester" => Map.get(emails, intake.requester_id),
      "assignee" => Map.get(emails, intake.assignee_id),
      "submitted_at" => time(intake.submitted_at),
      "created_at" => time(intake.inserted_at),
      "events" =>
        intake.events
        |> Enum.sort_by(& &1.inserted_at, DateTime)
        |> Enum.map(&event_doc(&1, emails)),
      "links" =>
        Enum.map(intake.links, fn link ->
          %{
            "kind" => to_string(link.kind),
            "target_id" => link.target_id,
            "name" => link.target_name,
            "via" => to_string(link.via),
            "built_version" => link.built_version
          }
        end)
    })
    |> Map.merge(versions_doc(intake, emails, keys))
  end

  # Its history (format 26): the newest revision's number, the one from
  # which a yes counts, the one it was built as of and the version its
  # latest build stamped; every revision and coming change.
  defp versions_doc(intake, emails, keys) do
    compact(%{
      "request_version" => intake.version,
      "decision_version" => intake.decision_version,
      "decision_changed_at" => time(intake.decision_changed_at),
      "built_version" => intake.built_version,
      "build_number" => if(intake.build_number > 0, do: intake.build_number),
      "versions" =>
        intake.versions
        |> Enum.sort_by(&{&1.number || 1_000_000, &1.inserted_at})
        |> Enum.map(&version_doc(&1, emails, keys))
    })
  end

  defp version_doc(version, emails, keys) do
    compact(%{
      "number" => version.number,
      "state" => to_string(version.state),
      "why" => version.why,
      "starts_on" => version.starts_on && Date.to_iso8601(version.starts_on),
      "changes" =>
        Map.new(version.changes, fn {key, change} ->
          {key,
           change
           |> Map.update("from", nil, &keyed_value(key, &1, keys))
           |> Map.update("to", nil, &keyed_value(key, &1, keys))}
        end),
      "decision_keys" => version.decision_keys,
      "source" => Map.delete(version.source || %{}, "message_id"),
      "by" => version.author_name,
      "saved_by" => Map.get(emails, version.saved_by_id),
      "applied_at" => time(version.applied_at),
      "task_made" => if(version.task_made, do: true),
      "created_at" => time(version.inserted_at)
    })
  end

  # A change of the systems names them by key, as the request does.
  defp keyed_value("_systems", systems, keys) when is_list(systems) do
    for %{"id" => id} = system <- systems,
        key = Map.get(keys, id),
        do: %{"system" => key, "role" => system["role"]}
  end

  defp keyed_value("_flows", flows, keys) when is_list(flows) do
    names = Map.get(keys, :pipelines, %{})

    for flow <- flows, is_map(flow) do
      flow
      |> Map.delete("pipeline_id")
      |> put_present("pipeline", Map.get(names, flow["pipeline_id"]))
      |> map_flow_systems(keys)
    end
  end

  defp keyed_value(_key, value, _keys), do: value

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # The pipelines the flows of the requests name, id to name. The versions'
  # flows are read too: a flow since removed still names its pipeline there.
  defp flow_pipelines(tenant_id, requests) do
    ids =
      for request <- requests,
          flows <- [request.flows | version_flows(request)],
          %{"pipeline_id" => id} when is_binary(id) and id != "" <- List.wrap(flows),
          uniq: true,
          do: id

    valid = Enum.filter(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1)))

    if valid == [] do
      %{}
    else
      Pipeline
      |> Ash.Query.filter(id in ^valid)
      |> Ash.Query.select([:id, :name])
      |> Ash.read(tenant: tenant_id, authorize?: false)
      |> case do
        {:ok, pipelines} ->
          Map.new(pipelines, &{to_string(&1.id), &1.name})

        {:error, error} ->
          Logger.error(
            "Export: failed to read the pipelines of the flows of #{tenant_id}: " <>
              inspect(error)
          )

          %{}
      end
    end
  end

  defp version_flows(%{versions: versions}) when is_list(versions) do
    for %{changes: %{"_flows" => change}} <- versions, side <- ["from", "to"], do: change[side]
  end

  defp version_flows(_request), do: []

  # A flow's `from`, `to` (lists) and `comes_through`, `goes_through`
  # (one each) system, through `keys` (an id to its key on export, a key to
  # its id on import). A system not in `keys` is kept as it was rather than
  # dropped: an empty `from`/`to` means Alternera itself and a missing
  # `comes_through` means a direct flow, so dropping would change what the
  # flow says. Kept, it names no system of the request, and the request
  # page says so ("starts at 1 system no longer in this request").
  defp map_flow_systems(flow, keys) do
    flow =
      Enum.reduce(~w(from to), flow, fn side, flow ->
        if is_list(flow[side]),
          do: Map.put(flow, side, Enum.map(flow[side], &Map.get(keys, &1, &1))),
          else: flow
      end)

    Enum.reduce(~w(comes_through goes_through), flow, fn key, flow ->
      case flow[key] do
        nil -> flow
        ref -> Map.put(flow, key, Map.get(keys, ref, ref))
      end
    end)
  end

  defp event_doc(event, emails) do
    details =
      case Map.pop(event.details || %{}, "assignee_id") do
        {nil, details} -> details
        {id, details} -> Map.put(details, "assignee", Map.get(emails, id))
      end

    compact(%{
      "kind" => to_string(event.kind),
      "from_status" => event.from_status && to_string(event.from_status),
      "to_status" => event.to_status && to_string(event.to_status),
      "note" => event.note,
      "details" => if(details == %{}, do: nil, else: details),
      "actor" => Map.get(emails, event.actor_id),
      "at" => time(event.inserted_at)
    })
  end

  defp time(nil), do: nil
  defp time(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp compact(doc), do: doc |> Enum.reject(fn {_k, v} -> v in [nil, []] end) |> Map.new()

  # ---- Preview -----------------------------------------------------------------

  @doc """
  What importing `types` and `requests` under `mode` would do: `{summary,
  changes, errors, warnings}`, the summary `%{request_types: %{create,
  update, skip}, requests: %{create, update, skip}}`.
  """
  @spec preview([map()], [map()], String.t(), atom()) ::
          {map(), [map()], [String.t()], [String.t()]}
  def preview([], [], _tenant_id, _mode), do: {%{}, [], [], []}

  def preview(types, requests, tenant_id, mode) do
    with {:ok, stored_types} <- stored_types(tenant_id),
         {:ok, stored_intakes} <- stored_intakes(tenant_id) do
      type_plan = Enum.map(types, &{&1, plan_type(&1, stored_types, mode)})
      known = known_versions(stored_types, types)
      stored_intakes = Map.put(stored_intakes, :type_keys, type_keys(stored_types, types))
      intake_plan = plan_intakes(requests, known, stored_intakes, tenant_id, mode)

      summary = %{
        request_types: count(type_plan),
        requests: count(intake_plan)
      }

      changes =
        for {doc, {action, _}} <- type_plan, action in [:create, :update] do
          %{
            resource_type: "request_type",
            name: to_string(doc["key"]),
            action: action,
            diff: %{},
            errors: []
          }
        end ++
          for {doc, {action, _}} <- intake_plan, action in [:create, :update] do
            %{
              resource_type: "request",
              name: to_string(doc["title"]),
              action: action,
              diff: %{},
              errors: []
            }
          end

      errors =
        for({doc, {:refused, reason}} <- type_plan, do: "request type #{doc["key"]}: #{reason}") ++
          for {doc, {:refused, reason}} <- intake_plan, do: "request #{doc["title"]}: #{reason}"

      # A version the tenant's type gains under another number than the file's.
      warnings =
        for {_doc, {:update, {type, mapping, _attrs?}}} <- type_plan,
            {version, {:new, number}} <- mapping,
            number != version.number do
          "request type #{type.key}: version #{version.number} of the file differs from " <>
            "version #{version.number} here and is added as version #{number}"
        end

      {summary, changes, errors, warnings}
    else
      {:error, message} -> {%{}, [], [message], []}
    end
  end

  defp count(plan) do
    %{
      create: Enum.count(plan, &match?({_, {:create, _}}, &1)),
      update: Enum.count(plan, &match?({_, {:update, _}}, &1)),
      skip: Enum.count(plan, &match?({_, {action, _}} when action in [:skip, :unchanged], &1))
    }
  end

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's intake types, then its requests, into `tenant_id`
  under `mode`, counting into `results` under `:request_types` and
  `:requests`. Runs as the system actor.
  """
  @spec apply(map(), [map()], [map()], String.t(), atom()) :: map()
  def apply(results, types, requests, tenant_id, mode) do
    results = Map.merge(empty_results(), results)

    results
    |> apply_types(types, tenant_id, mode)
    |> apply_intakes(requests, types, tenant_id, mode)
  end

  @doc """
  The tenant's request for each request of the file, by the id it has in
  the file: `%{file id => id here}`, found as the import finds it (see
  the module documentation). Read after `apply/5`, it holds the requests
  the import created too. A message, file or task of the file names its
  request by the file's id, and lands on this one.
  """
  @spec request_ids([map()], [map()], String.t()) :: %{String.t() => String.t()}
  def request_ids([], _types, _tenant_id), do: %{}

  def request_ids(requests, types, tenant_id) do
    with {:ok, stored_types} <- stored_types(tenant_id),
         {:ok, stored} <- stored_intakes(tenant_id) do
      stored = Map.put(stored, :type_keys, type_keys(stored_types, types))

      for %{"id" => id} = doc <- requests,
          is_binary(id),
          here = match(doc, stored),
          into: %{},
          do: {id, here}
    else
      {:error, _message} -> %{}
    end
  end

  defp apply_types(results, [], _tenant_id, _mode), do: results

  defp apply_types(results, types, tenant_id, mode) do
    case stored_types(tenant_id) do
      {:ok, stored} ->
        Enum.reduce(types, results, fn doc, acc ->
          name = to_string(doc["key"])

          case plan_type(doc, stored, mode) do
            {:create, _} ->
              written(acc, :request_types, :created, name, create_type(doc, tenant_id))

            {:update, {type, mapping, attrs?}} ->
              written(
                acc,
                :request_types,
                :updated,
                name,
                update_type(type, doc, mapping, attrs?)
              )

            {:unchanged, _} ->
              bump(acc, :request_types, :unchanged)

            {:skip, _} ->
              bump(acc, :request_types, :skipped)

            {:refused, reason} ->
              refused(acc, :request_types, name, reason)
          end
        end)

      {:error, message} ->
        failed_all(results, :request_types, types, message)
    end
  end

  defp apply_intakes(results, [], _types, _tenant_id, _mode), do: results

  defp apply_intakes(results, requests, types, tenant_id, mode) do
    with {:ok, stored_types} <- stored_types(tenant_id),
         {:ok, stored_intakes} <- stored_intakes(tenant_id) do
      # The types are written: each version of the file is one of the
      # tenant's now, found by what it holds.
      known = stored_types |> known_versions(types) |> Map.reject(&(elem(&1, 1) == :in_file))
      stored_intakes = Map.put(stored_intakes, :type_keys, type_keys(stored_types, types))
      users = member_ids(tenant_id)
      plan = plan_intakes(requests, known, stored_intakes, tenant_id, mode)

      # The new requests first: a link to another request of the file
      # follows it to the id it was given here.
      {results, made} =
        Enum.reduce(plan, {results, %{}}, fn
          {doc, {:create, version_id}}, {acc, made} ->
            case create_intake(doc, version_id, tenant_id, users) do
              {:ok, intake} ->
                {bump(acc, :requests, :created), Map.put(made, doc["id"], {intake, doc})}

              {:error, error} ->
                name = to_string(doc["title"])
                {written(acc, :requests, :created, name, {:error, error}), made}
            end

          {_doc, {:unchanged, _}}, {acc, made} ->
            {bump(acc, :requests, :unchanged), made}

          {doc, {:refused, reason}}, {acc, made} ->
            {refused(acc, :requests, to_string(doc["title"]), reason), made}

          {_doc, {:update, _}}, {acc, made} ->
            {acc, made}
        end)

      ids =
        for {doc, {action, %Intake{id: id}}} <- plan,
            action in [:update, :unchanged],
            into: Map.new(made, fn {source_id, {intake, _doc}} -> {source_id, intake.id} end),
            do: {doc["id"], id}

      results =
        Enum.reduce(made, results, fn {_source_id, {intake, doc}}, acc ->
          case create_links(intake, doc["links"] || [], ids, tenant_id) do
            :ok ->
              acc

            {:error, error} ->
              refused(acc, :requests, intake.title, "its links: #{message(error)}")
          end
        end)

      Enum.reduce(plan, results, fn
        {doc, {:update, stored}}, acc ->
          name = to_string(doc["title"])
          version_id = Map.fetch!(known, {doc["type"], doc["version"]})

          written(
            acc,
            :requests,
            :updated,
            name,
            update_intake(stored, doc, version_id, tenant_id, users, ids)
          )

        _other, acc ->
          acc
      end)
    else
      {:error, message} -> failed_all(results, :requests, requests, message)
    end
  end

  defp written(results, group, _count, name, {:error, error}) do
    Logger.error("Import: could not write #{group} #{name}: #{inspect(error)}")
    refused(results, group, name, message(error))
  end

  defp written(results, group, count, _name, {:ok, _record}), do: bump(results, group, count)

  defp bump(results, group, count), do: update_in(results, [group, count], &(&1 + 1))

  defp refused(results, group, name, reason) do
    Logger.warning("Import: #{group} #{name} refused: #{reason}")

    update_in(results, [group], fn g ->
      %{g | failed: g.failed + 1, errors: g.errors ++ ["#{name}: #{reason}"]}
    end)
  end

  defp failed_all(results, group, docs, message) do
    update_in(results, [group], fn g ->
      %{g | failed: g.failed + length(docs), errors: g.errors ++ [message]}
    end)
  end

  defp message(error) when is_binary(error), do: error
  defp message(error), do: ErrorMessage.human(error)

  # ---- Types -------------------------------------------------------------------

  defp stored_types(tenant_id) do
    with {:ok, types} <- read(IntakeType, tenant_id, load: [:versions]) do
      {:ok,
       %{
         by_key: Map.new(types, &{&1.key, &1}),
         by_default: types |> Enum.filter(& &1.default_key) |> Map.new(&{&1.default_key, &1})
       }}
    end
  end

  # `{:create, versions}`, `{:update, {type, mapping, attrs?}}` (it gains
  # a version, or, `attrs?`, its name, description, current version or
  # archived state are set from the file), `{:unchanged, type}`,
  # `{:skip, nil}` or `{:refused, reason}`.
  defp plan_type(doc, stored, mode) do
    with {:ok, versions} <- file_versions(doc) do
      case stored_type(doc, stored) do
        nil ->
          {:create, versions}

        type ->
          mapping = map_versions(type, versions)
          gains? = Enum.any?(mapping, &match?({_version, {:new, _number}}, &1))

          cond do
            mode == :create_only and gains? -> {:update, {type, mapping, false}}
            mode == :create_only -> {:skip, nil}
            not gains? and same_type?(type, doc, versions, mapping) -> {:unchanged, type}
            true -> {:update, {type, mapping, true}}
          end
      end
    end
  end

  defp stored_type(doc, stored),
    do: Map.get(stored.by_key, doc["key"]) || Map.get(stored.by_default, doc["default_key"])

  defp file_versions(%{"key" => key, "versions" => [_ | _] = versions}) when is_binary(key) do
    Enum.reduce_while(versions, {:ok, []}, fn
      %{"number" => number, "fields" => fields} = version, {:ok, acc}
      when is_integer(number) and number > 0 ->
        case Form.normalize(fields) do
          {:ok, cleaned} ->
            {:cont,
             {:ok,
              acc ++
                [
                  %{
                    number: number,
                    fields: cleaned,
                    note: version["note"],
                    decision_keys:
                      case version["decision_keys"] do
                        keys when is_list(keys) -> Enum.filter(keys, &is_binary/1)
                        _ -> ["_systems", "_data_rows"]
                      end
                  }
                ]}}

          {:error, messages} ->
            {:halt, {:refused, "version #{number}: #{Enum.join(messages, " ")}"}}
        end

      other, _acc ->
        {:halt, {:refused, "a version is not a number with fields: #{inspect(other, limit: 3)}"}}
    end)
  end

  defp file_versions(_doc), do: {:refused, "it has no key or no versions"}

  # Each version of the file with the tenant's version that holds the same
  # (`{:here, version}`), or the number it is added under (`{:new,
  # number}`): the file's own when the type has none of that number, else
  # the next after the highest.
  defp map_versions(type, versions) do
    {mapping, _taken} =
      Enum.reduce(versions, {[], MapSet.new(type.versions, & &1.number)}, fn version,
                                                                             {acc, taken} ->
        case Enum.find(type.versions, &same_version?(&1, version)) do
          nil ->
            number =
              if MapSet.member?(taken, version.number),
                do: Enum.max(taken) + 1,
                else: version.number

            {acc ++ [{version, {:new, number}}], MapSet.put(taken, number)}

          here ->
            {acc ++ [{version, {:here, here}}], taken}
        end
      end)

    mapping
  end

  defp same_version?(stored, version) do
    stored.fields == version.fields and
      Enum.sort(stored.decision_keys || []) == Enum.sort(version.decision_keys)
  end

  defp mapped_number({:here, version}), do: version.number
  defp mapped_number({:new, number}), do: number

  defp same_type?(type, doc, versions, mapping) do
    type.name == doc["name"] and type.description == doc["description"] and
      type.current_version == mapped_current(doc, versions, mapping) and
      not is_nil(type.archived_at) == (doc["archived"] == true)
  end

  defp current_version(doc, versions),
    do: doc["current_version"] || versions |> Enum.map(& &1.number) |> Enum.max()

  # The tenant's number of the file's current version.
  defp mapped_current(doc, versions, mapping) do
    current = current_version(doc, versions)

    case Enum.find(mapping, fn {version, _to} -> version.number == current end) do
      {_version, to} -> mapped_number(to)
      nil -> current
    end
  end

  defp create_type(doc, tenant_id) do
    {:ok, versions} = file_versions(doc)
    opts = system(tenant_id)

    attrs = %{
      key: doc["key"],
      name: doc["name"],
      description: doc["description"],
      default_key: doc["default_key"]
    }

    mapping = Enum.map(versions, &{&1, {:new, &1.number}})

    transaction(fn ->
      with {:ok, type} <- Ash.create(IntakeType, attrs, opts),
           :ok <- add_versions(type, mapping),
           {:ok, type} <- set_type_state(type, doc, versions, mapping) do
        type
      end
    end)
  end

  # The versions the type gains; with `attrs?` its name, description,
  # current version and archived state too (not under Create only).
  defp update_type(type, doc, mapping, attrs?) do
    {:ok, versions} = file_versions(doc)
    attrs = %{name: doc["name"], description: doc["description"]}

    transaction(fn ->
      with :ok <- add_versions(type, mapping),
           {:ok, type} <-
             if(attrs?, do: Ash.update(type, attrs, system(type.tenant_id)), else: {:ok, type}),
           {:ok, type} <-
             if(attrs?, do: set_type_state(type, doc, versions, mapping), else: {:ok, type}) do
        type
      end
    end)
  end

  defp add_versions(type, mapping) do
    opts = system(type.tenant_id)

    Enum.reduce_while(mapping, :ok, fn
      {version, {:new, number}}, :ok ->
        attrs =
          version
          |> Map.merge(%{intake_type_id: type.id, number: number})
          |> Map.put(:note, imported_note(version, number))

        case Ash.create(IntakeTypeVersion, attrs, opts) do
          {:ok, _version} -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end

      {_version, {:here, _stored}}, :ok ->
        {:cont, :ok}
    end)
  end

  # A version added under another number says which one it was.
  defp imported_note(%{number: number, note: note}, number), do: note

  defp imported_note(%{number: number, note: note}, _other) do
    said = "Imported: version #{number} in the file"
    if is_binary(note) and note != "", do: "#{said}. #{note}", else: said
  end

  # The type's current version and archived state, from the file.
  defp set_type_state(type, doc, versions, mapping) do
    opts = system(type.tenant_id)

    with {:ok, type} <-
           Ash.update(
             type,
             %{current_version: mapped_current(doc, versions, mapping)},
             Keyword.put(opts, :action, :set_current_version)
           ) do
      cond do
        doc["archived"] == true and is_nil(type.archived_at) ->
          Ash.update(type, %{}, Keyword.put(opts, :action, :archive))

        doc["archived"] != true and type.archived_at ->
          Ash.update(type, %{}, Keyword.put(opts, :action, :restore))

        true ->
          {:ok, type}
      end
    end
  end

  # `{type key in the file, version number in the file}` to the id of the
  # tenant's version that holds the same, `:in_file` for one the import
  # adds. A type the file does not carry is read by its key and numbers.
  defp known_versions(stored, file_types) do
    stored_versions =
      for type <- Map.values(stored.by_key), version <- type.versions, into: %{} do
        {{type.key, version.number}, version.id}
      end

    in_file =
      for %{"key" => key} = doc <- file_types,
          {:ok, versions} <- [file_versions(doc)],
          {version, to} <-
            (case stored_type(doc, stored) do
               nil -> Enum.map(versions, &{&1, {:new, &1.number}})
               type -> map_versions(type, versions)
             end),
          into: %{} do
        case to do
          {:here, here} -> {{key, version.number}, here.id}
          {:new, _number} -> {{key, version.number}, :in_file}
        end
      end

    Map.merge(stored_versions, in_file)
  end

  # A type's key in the file to its key here: they differ for the
  # tenant's copy of a shipped type found by its `default_key`.
  defp type_keys(stored, file_types) do
    for %{"key" => key} = doc <- file_types,
        type = stored_type(doc, stored),
        into: %{},
        do: {key, type.key}
  end

  # ---- Intakes -----------------------------------------------------------------

  defp stored_intakes(tenant_id) do
    Intake
    |> Ash.Query.select([:id, :title, :submitted_at, :intake_type_id])
    |> Ash.Query.load(intake_type: [:key])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, requests} ->
        {:ok,
         %{
           ids: MapSet.new(requests, & &1.id),
           keys:
             Map.new(requests, &{{&1.intake_type.key, &1.title, time(&1.submitted_at)}, &1.id}),
           # By type and submission time alone: a request retitled since.
           times:
             requests
             |> Enum.filter(& &1.submitted_at)
             |> Enum.group_by(&{&1.intake_type.key, time(&1.submitted_at)}, & &1.id)
         }}

      {:error, error} ->
        Logger.error("Import: failed to read the requests of #{tenant_id}: #{inspect(error)}")
        {:error, "the tenant's requests could not be read"}
    end
  end

  # The tenant's request a document of the file is: its id here, or nil.
  defp match(doc, stored) do
    type = Map.get(stored[:type_keys] || %{}, doc["type"], doc["type"])
    at = same_time(doc["submitted_at"])

    cond do
      MapSet.member?(stored.ids, doc["id"]) ->
        doc["id"]

      id = Map.get(stored.keys, {type, doc["title"], at}) ->
        id

      true ->
        case at && Map.get(stored.times, {type, at}) do
          [id] -> id
          _none_or_many -> nil
        end
    end
  end

  # A time of the file as `time/1` writes one read from the database.
  defp same_time(text) when is_binary(text) do
    case parse_time(text) do
      nil -> text
      at -> time(at)
    end
  end

  defp same_time(_other), do: nil

  # Each document with what the import does with it: `{:create, version
  # id}`, `{:update, the stored request}` (it differs from what the
  # import would write), `{:unchanged, the stored request or nil}` or
  # `{:refused, reason}`. Under Create only a request the tenant has is
  # unchanged whatever the file says.
  defp plan_intakes(requests, known, stored, tenant_id, mode) do
    plan = Enum.map(requests, &{&1, plan_intake(&1, known, stored)})

    if mode == :create_only do
      Enum.map(plan, fn
        {doc, {:matched, _id}} -> {doc, {:unchanged, nil}}
        other -> other
      end)
    else
      matched = for {_doc, {:matched, id}} <- plan, do: id
      records = stored_records(matched, tenant_id)
      users = member_ids(tenant_id)

      ids =
        for {doc, {:matched, id}} <- plan, into: %{}, do: {doc["id"], id}

      Enum.map(plan, fn
        {doc, {:matched, id}} ->
          {doc, compare_intake(doc, Map.get(records, id), known, users, ids, tenant_id)}

        other ->
          other
      end)
    end
  end

  defp stored_records([], _tenant_id), do: %{}

  defp stored_records(ids, tenant_id) do
    Intake
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.load([:events, :links, :versions])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, requests} ->
        Map.new(requests, &{&1.id, &1})

      {:error, error} ->
        Logger.error(
          "Import: failed to read the requests of #{tenant_id} the file matches: " <>
            inspect(error)
        )

        %{}
    end
  end

  defp compare_intake(_doc, nil, _known, _users, _ids, _tenant_id),
    do: {:refused, "the request here could not be read"}

  defp compare_intake(doc, stored, known, users, ids, tenant_id) do
    case Map.get(known, {doc["type"], doc["version"]}) do
      nil ->
        {:refused,
         "request type #{doc["type"]} version #{doc["version"]} is neither here nor in the file"}

      # Its version comes with the file: the request moves to it.
      :in_file ->
        {:update, stored}

      version_id ->
        if same_intake?(stored, doc, version_id, users, ids, tenant_id),
          do: {:unchanged, stored},
          else: {:update, stored}
    end
  end

  # Whether the import would write what the tenant holds: the request's
  # fields, its history entries, its revisions and its links.
  defp same_intake?(stored, doc, version_id, users, ids, tenant_id) do
    opts = system(tenant_id)
    system_ids = system_ids(tenant_id)

    with {:ok, version} <- Ash.get(IntakeTypeVersion, version_id, opts),
         {:ok, attrs} <- intake_attrs(doc, version, tenant_id, users),
         true <- Enum.all?(attrs, fn {key, value} -> same?(Map.get(stored, key), value) end),
         {:ok, events} <- events_attrs(stored, doc["events"] || [], users),
         true <- same_rows?(stored.events, events, &{norm(&1.inserted_at), norm(&1.kind)}),
         versions =
           stored
           |> Map.put(:version, attrs.version)
           |> version_rows(doc)
           |> Enum.map(&version_attrs(stored, &1, users, system_ids)),
         true <-
           same_rows?(stored.versions, versions, &{&1.number || 0, norm(&1.inserted_at)}),
         {:ok, links} <- links_attrs(stored, doc["links"] || [], ids, tenant_id) do
      same_rows?(stored.links, links, &{norm(&1.kind), &1.target_id})
    else
      _differs_or_unreadable -> false
    end
  end

  # The stored rows and the rows the import would write, each in the
  # same order, hold the same in every field the import writes.
  defp same_rows?(stored, wanted, order) do
    stored = Enum.sort_by(stored, order)
    wanted = Enum.sort_by(wanted, order)

    length(stored) == length(wanted) and
      stored
      |> Enum.zip(wanted)
      |> Enum.all?(fn {row, attrs} ->
        Enum.all?(attrs, fn {key, value} -> same?(Map.get(row, key), value) end)
      end)
  end

  defp same?(stored, wanted), do: norm(stored) == norm(wanted)

  # A value as it compares: a time by its instant, an atom by its name,
  # and nothing, an empty text, list and map all as nothing.
  defp norm(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp norm(%Date{} = date), do: Date.to_iso8601(date)
  defp norm(value) when is_boolean(value), do: value
  defp norm(nil), do: nil
  defp norm(""), do: nil
  defp norm(value) when is_atom(value), do: Atom.to_string(value)

  defp norm(list) when is_list(list) do
    case Enum.map(list, &norm/1) do
      [] -> nil
      list -> list
    end
  end

  defp norm(map) when is_map(map) and not is_struct(map) do
    map =
      for {key, value} <- map, value = norm(value), value != nil, into: %{} do
        {to_string(key), value}
      end

    if map == %{}, do: nil, else: map
  end

  defp norm(value), do: value

  defp plan_intake(%{"title" => title, "type" => type, "version" => number} = doc, known, stored)
       when is_binary(title) and is_binary(type) and is_integer(number) do
    cond do
      id = match(doc, stored) ->
        {:matched, id}

      not Map.has_key?(known, {type, number}) ->
        {:refused, "request type #{type} version #{number} is neither here nor in the file"}

      true ->
        {:create, Map.fetch!(known, {type, number})}
    end
  end

  defp plan_intake(_doc, _known, _stored),
    do: {:refused, "it has no title, type or version number"}

  defp create_intake(doc, version_id, tenant_id, users) do
    opts = system(tenant_id)

    transaction(fn ->
      with {:ok, version} <- Ash.get(IntakeTypeVersion, version_id, opts),
           {:ok, attrs} <- intake_attrs(doc, version, tenant_id, users),
           {:ok, intake} <- Ash.create(Intake, attrs, Keyword.put(opts, :action, :import)),
           :ok <- create_events(intake, doc["events"] || [], users, opts),
           :ok <- create_versions(intake, doc, users, tenant_id, opts) do
        warn_draft(intake, doc["draft_change"])
        intake
      end
    end)
  end

  # A request the tenant has, rewritten from the file: its fields, then
  # its history entries, revisions and links, the tenant's deleted and
  # the file's written, all in one transaction.
  defp update_intake(stored, doc, version_id, tenant_id, users, ids) do
    opts = system(tenant_id)

    transaction(fn ->
      with {:ok, version} <- Ash.get(IntakeTypeVersion, version_id, opts),
           {:ok, attrs} <- intake_attrs(doc, version, tenant_id, users),
           {:ok, intake} <- Ash.update(stored, attrs, Keyword.put(opts, :action, :import_update)),
           :ok <- delete_all(stored.events, opts),
           :ok <- delete_all(stored.versions, opts),
           :ok <- delete_all(stored.links, Keyword.put(opts, :context, %{import: true})),
           :ok <- create_events(intake, doc["events"] || [], users, opts),
           :ok <- create_versions(intake, doc, users, tenant_id, opts),
           :ok <- create_links(intake, doc["links"] || [], ids, tenant_id) do
        warn_draft(intake, doc["draft_change"])
        intake
      end
    end)
  end

  defp delete_all(records, opts) do
    Enum.reduce_while(records, :ok, fn record, :ok ->
      case Ash.destroy(record, opts) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # What the import writes on a request, new or already here.
  defp intake_attrs(doc, version, tenant_id, users) do
    with {:ok, status} <- status(doc["status"]) do
      {:ok,
       %{
         title: doc["title"],
         description: doc["description"],
         source_text: doc["source_text"],
         systems: request_systems(doc["systems"], tenant_id),
         flows: local_value("_flows", List.wrap(doc["flows"]), system_ids(tenant_id)),
         data_rows: List.wrap(doc["data_rows"]),
         review: doc["review"] || %{},
         estimate: doc["estimate"] || %{},
         decisions: doc["decisions"],
         handover_draft: prose(doc["handover_draft"]),
         yeses: request_yeses(doc["yeses"], tenant_id),
         yes_waived: doc["yes_waived"],
         checks: request_checks(doc["checks"], tenant_id),
         intake_type_id: version.intake_type_id,
         intake_type_version_id: version.id,
         answers: answers(version.fields, doc["answers"] || %{}, tenant_id),
         status: status,
         requester_id: Map.get(users, email(doc["requester"])),
         assignee_id: Map.get(users, email(doc["assignee"])),
         submitted_at: parse_time(doc["submitted_at"]),
         version: request_version(doc, status),
         decision_version: doc["decision_version"] || request_version(doc, status),
         decision_changed_at:
           parse_time(doc["decision_changed_at"]) || parse_time(doc["submitted_at"]),
         built_version: doc["built_version"] || if(status == :built, do: 1),
         build_number: build_number(doc, status)
       }}
    end
  end

  # A file from before build numbers: a request built once is version 1.
  defp build_number(%{"build_number" => n}, _status) when is_integer(n) and n > 0, do: n
  defp build_number(%{"built_version" => n}, _status) when is_integer(n), do: 1
  defp build_number(_doc, :built), do: 1
  defp build_number(_doc, _status), do: 0

  # A file written while requests held a draft change (between 20 and 23
  # Dec 2026, never released) may carry one; changes are written at once
  # now, so it has nowhere to go.
  defp warn_draft(_intake, nil), do: :ok

  defp warn_draft(intake, _draft) do
    Logger.warning(
      "Import: request #{intake.id} (#{intake.title}) came with an unsaved draft change; " <>
        "requests no longer hold one, so it was not imported"
    )
  end

  defp status(nil), do: {:ok, :draft}
  # The statuses before format 26.
  defp status("needs_information"), do: {:ok, :submitted}
  defp status("done"), do: {:ok, :built}

  defp status(text) do
    case Flow.parse(text) do
      nil -> {:error, "#{inspect(text)} is not a status"}
      status -> {:ok, status}
    end
  end

  # A reference answer names the tenant's record of that name when it has one.
  defp answers(fields, answers, tenant_id) when is_map(answers) do
    Enum.reduce(fields, answers, fn
      %{"type" => type, "key" => key}, acc when is_map_key(@reference_kinds, type) ->
        case Map.get(acc, key) do
          %{"name" => name} = answer when is_binary(name) ->
            case by_name(tenant_id, @reference_kinds[type], name) do
              nil -> acc
              id -> Map.put(acc, key, Map.put(answer, "id", id))
            end

          _other ->
            acc
        end

      _field, acc ->
        acc
    end)
  end

  defp answers(_fields, _answers, _tenant_id), do: %{}

  # A document from before format 26 has no version numbers: a submitted
  # request is at version 1.
  defp request_version(%{"request_version" => n}, _status) when is_integer(n), do: n
  defp request_version(_doc, :draft), do: 0
  defp request_version(_doc, _status), do: 1

  # The file's versions; a document from before format 26 has none, and a
  # submitted request gets its version 1.
  defp version_rows(_intake, %{"versions" => [_ | _] = list}), do: list

  defp version_rows(%{version: version}, doc) when version >= 1 do
    [
      %{
        "number" => 1,
        "state" => "saved",
        "why" => "Submitted",
        "source" => %{"kind" => "submit"},
        "applied_at" => doc["submitted_at"]
      }
    ]
  end

  defp version_rows(_intake, _doc), do: []

  defp create_versions(intake, doc, users, tenant_id, opts) do
    versions = version_rows(intake, doc)
    ids = system_ids(tenant_id)

    Enum.reduce_while(versions, :ok, fn version, :ok ->
      attrs = version_attrs(intake, version, users, ids)

      case Ash.create(Alternera.Intakes.IntakeVersion, attrs, Keyword.put(opts, :action, :import)) do
        {:ok, _} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp version_attrs(intake, version, users, ids) do
    %{
      intake_id: intake.id,
      number: version["number"],
      state: if(version["state"] == "coming", do: :coming, else: :saved),
      why: version["why"],
      starts_on: parse_date(version["starts_on"]),
      changes:
        Map.new(version["changes"] || %{}, fn {key, change} ->
          {key,
           change
           |> Map.update("from", nil, &local_value(key, &1, ids))
           |> Map.update("to", nil, &local_value(key, &1, ids))}
        end),
      decision_keys: List.wrap(version["decision_keys"]),
      source:
        Map.put(
          version["source"] || %{},
          "kind",
          get_in(version, ["source", "kind"]) || "import"
        ),
      author_name: version["by"],
      saved_by_id: Map.get(users, email(version["saved_by"])),
      applied_at: parse_time(version["applied_at"]),
      task_made: version["task_made"] == true,
      inserted_at: parse_time(version["created_at"]) || DateTime.utc_now()
    }
  end

  defp system_ids(tenant_id) do
    systems =
      case read(Alternera.Landscape.ExternalSystem, tenant_id, []) do
        {:ok, records} -> Map.new(records, &{&1.key, &1.id})
        {:error, _message} -> %{}
      end

    Map.put(systems, :pipelines, pipeline_ids(tenant_id))
  end

  # The tenant's pipelines, name to id: a flow names its pipeline by name.
  defp pipeline_ids(tenant_id) do
    Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, &{&1.name, to_string(&1.id)})

      {:error, error} ->
        Logger.error("Import: failed to read the pipelines of #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end

  defp local_value("_systems", systems, ids) when is_list(systems) do
    for %{"system" => key} = system <- systems,
        id = Map.get(ids, key),
        do: %{"id" => id, "role" => system["role"]}
  end

  defp local_value("_flows", flows, ids) when is_list(flows),
    do: for(flow <- flows, is_map(flow), do: flow |> local_pipeline(ids) |> map_flow_systems(ids))

  defp local_value(_key, value, _ids), do: value

  # A flow's pipeline by name is the tenant's pipeline of that name; one the
  # tenant has not got leaves the flow not built.
  defp local_pipeline(flow, ids) do
    {name, flow} = Map.pop(flow, "pipeline")

    flow
    |> Map.delete("pipeline_id")
    |> put_present(
      "pipeline_id",
      (is_binary(name) && Map.get(ids[:pipelines] || %{}, name)) || nil
    )
  end

  defp parse_date(text) when is_binary(text) do
    case Date.from_iso8601(text) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_date(_other), do: nil

  defp create_events(intake, events, users, opts) do
    with {:ok, rows} <- events_attrs(intake, events, users) do
      Enum.reduce_while(rows, :ok, fn attrs, :ok ->
        case Ash.create(IntakeEvent, attrs, opts) do
          {:ok, _event} -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  # The history entries the import writes, in the file's order.
  defp events_attrs(intake, events, users) do
    Enum.reduce_while(events, {:ok, []}, fn event, {:ok, rows} ->
      case one_of(event["kind"], IntakeEvent.kinds()) do
        {:ok, kind} ->
          attrs = %{
            intake_id: intake.id,
            kind: kind,
            from_status: old_status(event["from_status"]),
            to_status: old_status(event["to_status"]),
            note: event["note"],
            details: event_details(event["details"], users),
            actor_id: Map.get(users, email(event["actor"])),
            inserted_at: parse_time(event["at"]) || DateTime.utc_now()
          }

          {:cont, {:ok, rows ++ [attrs]}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp old_status("needs_information"), do: :submitted
  defp old_status("done"), do: :built
  defp old_status(status), do: Flow.parse(status)

  defp event_details(details, users) when is_map(details) do
    case Map.pop(details, "assignee") do
      {nil, details} -> details
      {email, details} -> Map.put(details, "assignee_id", Map.get(users, email(email)))
    end
  end

  defp event_details(_details, _users), do: %{}

  defp create_links(intake, links, ids, tenant_id) do
    opts = system(tenant_id) |> Keyword.put(:context, %{import: true})

    with {:ok, rows} <- links_attrs(intake, links, ids, tenant_id) do
      Enum.reduce_while(rows, :ok, fn attrs, :ok ->
        case Ash.create(IntakeLink, attrs, opts) do
          {:ok, _link} -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  # The links the import writes, each to the tenant's record.
  defp links_attrs(intake, links, ids, tenant_id) do
    Enum.reduce_while(links, {:ok, []}, fn link, {:ok, rows} ->
      with {:ok, kind} <- one_of(link["kind"], IntakeLink.kinds()),
           target_id when is_binary(target_id) <- link_target(kind, link, ids, tenant_id) do
        attrs = %{
          intake_id: intake.id,
          kind: kind,
          target_id: target_id,
          target_name: link["name"] || target_id,
          via: if(link["via"] == "assistant", do: :assistant, else: :manual),
          built_version: if(is_integer(link["built_version"]), do: link["built_version"])
        }

        {:cont, {:ok, rows ++ [attrs]}}
      else
        nil -> {:halt, {:error, "a link has no target"}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # Another intake of the file, else the tenant's record of that name, else
  # the id it had (the link then shows the object as removed).
  defp link_target(:intake, link, ids, tenant_id),
    do:
      Map.get(ids, link["target_id"]) || by_name(tenant_id, :intake, link["name"]) ||
        link["target_id"]

  defp link_target(kind, link, _ids, tenant_id),
    do: by_name(tenant_id, kind, link["name"]) || link["target_id"]

  defp by_name(_tenant_id, _kind, name) when not is_binary(name), do: nil

  defp by_name(tenant_id, kind, name) do
    {resource, field} = Links.source(kind)

    resource
    |> Ash.Query.do_filter(%{field => name})
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(2)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, [record]} ->
        record.id

      {:ok, _none_or_many} ->
        nil

      {:error, error} ->
        Logger.error(
          "Import: failed to look up #{kind} #{inspect(name)} in #{tenant_id}: #{inspect(error)}"
        )

        nil
    end
  end

  defp one_of(text, values) do
    case Enum.find(values, &(Atom.to_string(&1) == text)) do
      nil -> {:error, "#{inspect(text)} is not one of #{Enum.join(values, ", ")}"}
      value -> {:ok, value}
    end
  end

  # The target tenant's members by lower-cased email.
  defp member_ids(tenant_id) do
    UserTenantMembership
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        for %{user: %{id: id, email: email}} <- memberships, into: %{}, do: {email(email), id}

      {:error, error} ->
        Logger.error("Import: failed to read the members of #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end

  defp email(nil), do: nil
  defp email(email), do: email |> to_string() |> String.trim() |> String.downcase()

  defp parse_time(nil), do: nil
  defp parse_time(%DateTime{} = at), do: at

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      {:error, _} -> nil
    end
  end

  defp parse_time(_other), do: nil

  # A system the target tenant has not got (by key) is left out.
  defp request_systems(systems, tenant_id) when is_list(systems) and systems != [] do
    case read(Alternera.Landscape.ExternalSystem, tenant_id, []) do
      {:ok, records} ->
        ids = Map.new(records, &{&1.key, &1.id})

        for %{"system" => key} = system <- systems,
            id = Map.get(ids, key),
            do: %{"id" => id, "role" => system["role"]}

      {:error, _message} ->
        []
    end
  end

  defp request_systems(_systems, _tenant_id), do: []

  # The owners' yeses travel by system key; one whose system is not here is dropped.
  defp request_yeses(yeses, tenant_id) when is_map(yeses) and map_size(yeses) > 0 do
    case read(Alternera.Landscape.ExternalSystem, tenant_id, []) do
      {:ok, records} ->
        ids = Map.new(records, &{&1.key, &1.id})
        for {key, yes} <- yeses, id = Map.get(ids, key), into: %{}, do: {id, yes}

      {:error, _message} ->
        %{}
    end
  end

  defp request_yeses(_yeses, _tenant_id), do: %{}

  # The tests the checks of the requests name, by id: their pipeline's name
  # and their own.
  defp checked_tests(tenant_id, requests) do
    case requests |> Enum.flat_map(& &1.checks) |> Enum.flat_map(&(&1["test_ids"] || [])) do
      [] ->
        %{}

      ids ->
        PipelineTest
        |> Ash.Query.filter(id in ^Enum.uniq(ids))
        |> Ash.Query.load(:pipeline)
        |> Ash.read(tenant: tenant_id, authorize?: false)
        |> case do
          {:ok, tests} ->
            Map.new(tests, fn test ->
              {to_string(test.id),
               %{"pipeline" => test.pipeline && test.pipeline.name, "test" => test.name}}
            end)

          {:error, error} ->
            Logger.error(
              "Export: failed to read the tests the requests of #{tenant_id} check with: " <>
                inspect(error)
            )

            %{}
        end
    end
  end

  # A check's tests by pipeline and test name: the tenant's test of that
  # name on the pipeline of that name; one the tenant lacks is left out.
  defp request_checks(checks, tenant_id) when is_list(checks) and checks != [] do
    named = Enum.flat_map(checks, &List.wrap(&1["tests"]))
    ids = test_ids(named, tenant_id)

    for %{"line" => line} = check <- checks, is_binary(line) do
      %{
        "line" => line,
        "test_ids" =>
          for(
            %{"pipeline" => pipeline, "test" => test} <- List.wrap(check["tests"]),
            id = Map.get(ids, {pipeline, test}),
            do: id
          ),
        "note" => text_or_nil(check["note"]),
        "verdict" => text_or_nil(check["verdict"]),
        "holds" => check["holds"] != false
      }
    end
    |> Enum.uniq_by(& &1["line"])
  end

  defp request_checks(_checks, _tenant_id), do: []
  defp text_or_nil(text) when is_binary(text), do: text
  defp text_or_nil(_other), do: nil

  defp test_ids([], _tenant_id), do: %{}

  defp test_ids(_named, tenant_id) do
    PipelineTest
    |> Ash.Query.load(:pipeline)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        Map.new(tests, &{{&1.pipeline && &1.pipeline.name, &1.name}, to_string(&1.id)})

      {:error, error} ->
        Logger.error(
          "Import: failed to read the tests of #{tenant_id} for the requests' checks: " <>
            inspect(error)
        )

        %{}
    end
  end

  # A file's prose as text, or nothing when it holds something else.
  defp prose(text) when is_binary(text), do: text
  defp prose(_other), do: nil

  defp empty_map(map) when map == %{}, do: nil
  defp empty_map(map), do: map

  defp system(tenant_id), do: [actor: Alternera.SystemActor.new(), tenant: tenant_id]

  defp transaction(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:error, error} -> Repo.rollback(error)
        result -> result
      end
    end)
  end
end
