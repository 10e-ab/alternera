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
  each link the revision it is built against, and the spec it changes by
  name with the landscape it last met the spec at (`spec`, `spec_base`:
  `ExportImport.RequestSpecs`, linked after the specs are written by
  `link_specs/5`); a type version carries what changes the decision.
  A document from before format 26 names the old statuses "needs
  information" and "done": they import as submitted and built.
  One whose type or version is neither in the tenant nor in the file is
  refused with that reason.

  A request also carries what the assistant wrote and no person has
  changed since (`drafted_fields`), when it was created (`created_at`,
  kept by a request the import creates), each revision's saves
  (`steps`, their systems by key and flows by pipeline name as its
  `changes`) and who made each link (`created_by`, by email). The
  message an answer was taken from (`answer_sources`, answer key to
  message id) and the message a revision came from (`source.message_id`)
  travel as the message's id in the file. The messages are written after
  the requests, so `link_messages/6` points both at the messages here
  once they are (`ConversationRecords.message_ids/3`): an answer that is
  what the file says, or a revision the file carries, whose message is
  none or not one of the tenant's gets the file's; one that names a
  message of the tenant is left. It writes only on a request the import
  created or updated: under Create only a request the tenant has is left
  as it is, and under the other two modes a request that holds what the
  file says, but names no message of the tenant where the file names one
  of the file's or the tenant's, differs and is an update. Until then an
  imported revision names no message, and an update keeps the sources of
  the answers it does not change. A file without `drafted_fields` (written before it travelled)
  leaves the tenant's as it is.

  A request the tenant already has is found by its id, else by its type,
  title and submission time, else by its type and submission time alone
  when exactly one request of the tenant has them (a request retitled
  since it was imported: an imported request gets a new id, and its
  submission time is kept to the microsecond). Each request of the tenant
  is one request of the file at most (`matches/2`): of several with the
  same type, title and submission time, drafts called "New request" for
  one, a document takes the one created when its own was, and a draft
  whose creation time is not here is created. Under Create only it is
  left as it is. Under the other two modes it is rewritten from the file
  when it differs from what the import would write: every field the
  create writes, and its history entries, revisions and links, which are
  deleted and written again from the file in the same transaction (the
  file carries the whole history). What was changed in the tenant since
  is overwritten. `request_ids/2` gives the other groups of the file
  (`ConversationRecords`, `WorkRecords`) the tenant's request for each
  request of the file.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Changes.InTenant
  alias Alternera.Changes.Transaction
  alias Alternera.ErrorMessage
  alias Alternera.ExportImport.FlowDocs
  alias Alternera.ExportImport.ImportedBy
  alias Alternera.ExportImport.RequestSpecs
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeEvent
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.IntakeType
  alias Alternera.Intakes.IntakeTypeVersion
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Specs.ScenarioRows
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

      tests = proving_tests(tenant_id, requests)
      scenarios = changed_scenarios(tenant_id, requests)
      # The spec a request changes travels by name.
      specs = if requests == [], do: %{}, else: RequestSpecs.names(tenant_id)

      {:ok,
       %{
         request_types: types |> Enum.map(&type_doc(&1, emails)) |> Enum.sort_by(& &1["key"]),
         requests:
           requests
           |> Enum.map(
             &(&1
               |> intake_doc(emails, keys, tests, scenarios)
               |> Map.merge(RequestSpecs.doc(&1, specs, keys)))
           )
           |> Enum.sort_by(& &1["id"])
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
            Enum.flat_map(intake.events, &[&1.actor_id, named_assignee(&1, intake.tenant_id)]) ++
            Enum.map(intake.versions, & &1.saved_by_id) ++
            Enum.map(intake.links, & &1.created_by_id)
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
  defp intake_doc(intake, emails, keys, tests, scenarios) do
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
      # `confirmed` (the requester's word that what was built works) is not
      # exported: it names a user by id. Its `:confirmed` history entry is,
      # with the history.
      "section_checks" => empty_map(intake.section_checks),
      "estimate" => empty_map(intake.estimate),
      # Whether the requester asked for an estimate before the build; who
      # accepted it (`estimate_accepted`) names a user and is not exported.
      "estimate_wanted" => intake.estimate_wanted == true,
      "analysis" => intake.analysis,
      "decisions" => intake.decisions,
      # The hand-over message not sent yet: sent, it is in the conversation.
      "handover_draft" => intake.handover_draft,
      "yeses" =>
        empty_map(
          for {id, yes} <- intake.yeses || %{}, key = Map.get(keys, id), into: %{}, do: {key, yes}
        ),
      "yes_waived" => intake.yes_waived,
      # The scenarios the request changes in its spec: a row's tests by
      # pipeline and test name and the spec's scenario by its sentence,
      # since ids mean nothing in another tenant.
      "scenario_changes" =>
        case intake.scenario_changes do
          [] ->
            nil

          rows ->
            Enum.map(rows, fn row ->
              row
              |> Map.drop(["test_ids", "scenario_id"])
              |> put_present("scenario", Map.get(scenarios, row["scenario_id"]))
              |> put_present(
                "tests",
                for(id <- row["test_ids"] || [], test = Map.get(tests, id), do: test)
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
          put_present(
            %{
              "kind" => to_string(link.kind),
              "target_id" => link.target_id,
              "name" => link.target_name,
              "via" => to_string(link.via),
              "built_version" => link.built_version
            },
            "created_by",
            Map.get(emails, link.created_by_id)
          )
        end),
      # Answer key to the id of the message the answer was taken from.
      "answer_sources" => empty_map(intake.answer_sources || %{})
    })
    # Written when empty too: a file without the key was written before
    # it travelled, and leaves the tenant's as it is.
    |> Map.put("drafted_fields", intake.drafted_fields || [])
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
      "changes" => keyed_changes(version.changes, keys),
      # The saves folded into the revision, each with its changes as `changes`.
      "steps" =>
        for(
          %{} = step <- version.steps || [],
          do: Map.update(step, "changes", %{}, &keyed_changes(&1, keys))
        ),
      "decision_keys" => version.decision_keys,
      # With the id of the message it came from, as the file has it
      # (`link_messages/6`).
      "source" => version.source || %{},
      "by" => version.author_name,
      "saved_by" => Map.get(emails, version.saved_by_id),
      "applied_at" => time(version.applied_at),
      "task_made" => if(version.task_made, do: true),
      "created_at" => time(version.inserted_at)
    })
  end

  defp keyed_changes(%{} = changes, keys) do
    Map.new(changes, fn {key, change} ->
      {key,
       change
       |> Map.update("from", nil, &keyed_value(key, &1, keys))
       |> Map.update("to", nil, &keyed_value(key, &1, keys))}
    end)
  end

  defp keyed_changes(_other, _keys), do: %{}

  # A change of the systems names them by key, as the request does.
  defp keyed_value("_systems", systems, keys) when is_list(systems) do
    for %{"id" => id} = system <- systems,
        key = Map.get(keys, id),
        do: %{"system" => key, "role" => system["role"]}
  end

  defp keyed_value("_flows", flows, keys) when is_list(flows), do: FlowDocs.keyed(flows, keys)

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
  update, skip}, requests: %{create, update, skip}}`. `messages` are the
  file's conversation messages, which a request's answers and revisions
  may name (`link_messages/6`).
  """
  @spec preview([map()], [map()], String.t(), atom(), [map()], term()) ::
          {map(), [map()], [String.t()], [String.t()]}
  def preview(types, requests, tenant_id, mode, messages \\ [], actor \\ nil)
  def preview([], [], _tenant_id, _mode, _messages, _actor), do: {%{}, [], [], []}

  def preview(types, requests, tenant_id, mode, messages, actor) do
    by = ImportedBy.of(actor, tenant_id)

    with {:ok, stored_types} <- stored_types(tenant_id),
         {:ok, stored_intakes} <- stored_intakes(tenant_id) do
      type_plan = Enum.map(types, &{&1, plan_type(&1, stored_types, mode, by)})
      known = known_versions(stored_types, if(ImportedBy.builds?(by), do: types, else: []))
      stored_intakes = matched(stored_intakes, stored_types, types, requests)
      intake_plan = plan_intakes(requests, known, stored_intakes, tenant_id, mode, messages, by)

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

      left_alone = Enum.count(intake_plan, &match?({_doc, {:skipped, _request}}, &1))

      warnings =
        warnings ++
          ImportedBy.types_left_out(types, by) ++
          ImportedBy.changed_in_part(
            Enum.count(intake_plan, &match?({_doc, {:update, _request}}, &1)),
            "requests",
            by
          ) ++ ImportedBy.left_alone(left_alone, "requests")

      {summary, changes, errors, warnings}
    else
      {:error, message} -> {%{}, [], [message], []}
    end
  end

  defp count(plan) do
    %{
      create: Enum.count(plan, &match?({_, {:create, _}}, &1)),
      update: Enum.count(plan, &match?({_, {:update, _}}, &1)),
      skip:
        Enum.count(
          plan,
          &match?({_, {action, _}} when action in [:skip, :skipped, :unchanged], &1)
        )
    }
  end

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's intake types, then its requests, into `tenant_id`
  under `mode`, counting into `results` under `:request_types` and
  `:requests`. Runs as the system actor.
  """
  @spec apply(map(), [map()], [map()], String.t(), atom()) :: map()
  def apply(results, types, requests, tenant_id, mode),
    do: results |> apply_written(types, requests, tenant_id, mode) |> elem(0)

  @doc """
  `apply/5` that also answers the ids, here, of the requests it created
  or updated: the ones `link_messages/6` may write on. `messages` are the
  file's conversation messages (see `preview/5`), and `actor` who
  imports: what of the file is written is as far as they may
  (`ImportedBy`).
  """
  @spec apply_written(map(), [map()], [map()], String.t(), atom(), [map()], term()) ::
          {map(), MapSet.t(String.t())}
  def apply_written(results, types, requests, tenant_id, mode, messages \\ [], actor \\ nil) do
    results = Map.merge(empty_results(), results)
    by = ImportedBy.of(actor, tenant_id)

    results
    |> apply_types(types, tenant_id, mode, by)
    |> apply_intakes(requests, types, tenant_id, mode, messages, by)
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
      stored = matched(stored, stored_types, types, requests)

      for %{"id" => id} = doc <- requests,
          is_binary(id),
          here = match(doc, stored),
          into: %{},
          do: {id, here}
    else
      {:error, _message} -> %{}
    end
  end

  @doc """
  Points the file's requests at the messages here, once the conversations
  are written: `request_ids` is `request_ids/3` and `message_ids` the
  tenant's message for each message of the file
  (`ConversationRecords.message_ids/3`). Only a request this import
  created or updated is written on (`written`, from `apply_written/6`):
  one it skipped or found unchanged is left as it is, so Create only
  writes on no request the tenant had, and the counts say what was
  written. For each of those an answer that is what the file says gets
  the file's source message, and a revision the file carries (the same
  number, or made at the same instant) the message it came from, each
  only where the request here names none or one that is not a message of
  the tenant, the request's own row and its revisions' in one
  transaction. A failure is logged and listed under the results'
  `:requests` errors.
  """
  @spec link_messages(
          map(),
          [map()],
          %{String.t() => String.t()},
          map(),
          String.t(),
          MapSet.t(String.t())
        ) :: map()
  def link_messages(results, requests, request_ids, message_ids, tenant_id, written) do
    linked =
      for %{"id" => id} = doc <- requests,
          here = Map.get(request_ids, id),
          MapSet.member?(written, here),
          names_message?(doc),
          do: {doc, here}

    with [_ | _] <- linked,
         {:ok, here} <- tenant_messages(tenant_id) do
      stored = stored_records(Enum.map(linked, &elem(&1, 1)), tenant_id)
      # A message of the file by the id it has here; one the tenant has
      # under the file's id (the same tenant) is itself.
      local = fn id -> Map.get(message_ids, id) || (MapSet.member?(here, id) && id) || nil end
      stale? = stale(here)

      Enum.reduce(linked, results, fn {doc, id}, acc ->
        link_stored(acc, Map.get(stored, id), doc, {local, stale?}, tenant_id)
      end)
    else
      _none_or_unread -> results
    end
  end

  @doc """
  Names the spec each request of the file changes, once the specs are
  written (`ExportImport.RequestSpecs.link/6`): only on a request this
  import created or updated (`written`).
  """
  @spec link_specs(map(), [map()], %{String.t() => String.t()}, String.t(), MapSet.t(String.t())) ::
          map()
  def link_specs(results, requests, request_ids, tenant_id, written) do
    if Enum.any?(requests, &is_binary(&1["spec"])),
      do:
        RequestSpecs.link(
          results,
          requests,
          request_ids,
          tenant_id,
          written,
          system_ids(tenant_id)
        ),
      else: results
  end

  # Whether a request here names no message, or one that is not a message
  # of the tenant.
  defp stale(here), do: fn id -> is_nil(id) or not MapSet.member?(here, id) end

  defp link_stored(results, nil, _doc, _messages, _tenant_id), do: results

  defp link_stored(results, request, doc, messages, tenant_id) do
    case link_request(request, doc, messages, tenant_id) do
      :ok ->
        results

      {:error, error} ->
        Logger.error(
          "Import: could not name the messages request #{request.id} of #{tenant_id} was " <>
            "taken from: #{inspect(error)}"
        )

        link_failed(results, to_string(doc["title"]), error)
    end
  end

  # A file edited by hand may hold anything under these keys: only a map
  # of sources and a revision that is a document are read.
  defp names_message?(doc),
    do: map_size(file_sources(doc)) > 0 or Enum.any?(file_versions_naming(doc))

  defp file_sources(%{"answer_sources" => %{} = sources}), do: sources
  defp file_sources(_doc), do: %{}

  defp file_answers(%{"answers" => %{} = answers}), do: answers
  defp file_answers(_doc), do: %{}

  # The file's revisions that name the message they came from.
  defp file_versions_naming(doc) do
    for %{"source" => %{"message_id" => id}} = version <- List.wrap(doc["versions"]),
        is_binary(id),
        do: version
  end

  defp link_failed(%{requests: %{errors: errors} = group} = results, name, error) do
    line = "#{name}: the messages it was taken from were not named: #{message(error)}"
    %{results | requests: %{group | errors: errors ++ [line]}}
  end

  defp link_failed(results, _name, _error), do: results

  # The ids of the tenant's messages. Logged when unread.
  defp tenant_messages(tenant_id) do
    Alternera.Conversations.Message
    |> Ash.Query.select([:id])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, messages} ->
        {:ok, MapSet.new(messages, & &1.id)}

      {:error, error} ->
        Logger.error("Import: failed to read the messages of #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  # The request's row and its revisions' are separate writes: both or
  # neither.
  defp link_request(request, doc, messages, tenant_id) do
    opts = system(tenant_id)
    sources = linked_sources(request, doc, messages)
    versions = linked_versions(request, doc, messages)

    result =
      transaction(fn ->
        with :ok <- link_sources(request, sources, opts) do
          Enum.reduce_while(versions, :ok, &link_version(&1, &2, opts))
        end
      end)

    with {:ok, _linked} <- result, do: :ok
  end

  # Whether `link_messages/6` would write on `request`: it then differs
  # from the file, and an update writes it (`plan_intakes/6`).
  defp links?(request, doc, messages) do
    linked_sources(request, doc, messages) != (request.answer_sources || %{}) or
      linked_versions(request, doc, messages) != []
  end

  # The request's sources with the file's for each answer that is what the
  # file says and names no message of the tenant.
  defp linked_sources(request, doc, {local, stale?}) do
    answers = file_answers(doc)
    stored_answers = request.answers || %{}

    for {key, id} <- file_sources(doc),
        is_binary(id),
        here = local.(id),
        stale?.(Map.get(request.answer_sources || %{}, key)),
        same_answer?(Map.get(stored_answers, key), Map.get(answers, key)),
        into: request.answer_sources || %{},
        do: {key, here}
  end

  # The request's revisions the file names a message for, each with that
  # message here, where the revision names none of the tenant's.
  defp linked_versions(request, doc, {local, stale?}) do
    for version <- file_versions_naming(doc),
        here = local.(version["source"]["message_id"]),
        %{} = row <- [stored_version(request.versions, version)],
        stale?.(Map.get(row.source || %{}, "message_id")),
        do: {row, here}
  end

  defp link_version({row, here}, :ok, opts) do
    row
    |> Ash.Changeset.for_update(:update, %{}, opts)
    |> Ash.Changeset.force_change_attribute(
      :source,
      Map.put(row.source || %{}, "message_id", here)
    )
    |> Ash.update()
    |> case do
      {:ok, _row} -> {:cont, :ok}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp link_sources(request, sources, opts) do
    if sources == (request.answer_sources || %{}) do
      :ok
    else
      request
      |> Ash.Changeset.for_update(:import_update, %{}, opts)
      |> Ash.Changeset.force_change_attribute(:answer_sources, sources)
      |> Ash.update()
      |> case do
        {:ok, _request} -> :ok
        {:error, error} -> {:error, error}
      end
    end
  end

  # The tenant's revision a revision of the file is: the same number, or
  # for a coming change (no number yet) the one made at the same instant.
  defp stored_version(versions, %{"number" => number}) when is_integer(number),
    do: Enum.find(versions, &(&1.number == number))

  defp stored_version(versions, version) do
    case parse_time(version["created_at"]) do
      nil ->
        nil

      at ->
        Enum.find(
          versions,
          &(is_nil(&1.number) and DateTime.compare(&1.inserted_at, at) == :eq)
        )
    end
  end

  defp apply_types(results, [], _tenant_id, _mode, _by), do: results

  defp apply_types(results, types, tenant_id, mode, by) do
    case stored_types(tenant_id) do
      {:ok, stored} ->
        Enum.reduce(types, results, fn doc, acc ->
          name = to_string(doc["key"])

          case plan_type(doc, stored, mode, by) do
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

  defp apply_intakes(results, [], _types, _tenant_id, _mode, _messages, _by),
    do: {results, MapSet.new()}

  defp apply_intakes(results, requests, types, tenant_id, mode, messages, by) do
    with {:ok, stored_types} <- stored_types(tenant_id),
         {:ok, stored_intakes} <- stored_intakes(tenant_id) do
      # The types are written: each version of the file is one of the
      # tenant's now, found by what it holds.
      known = stored_types |> known_versions(types) |> Map.reject(&(elem(&1, 1) == :in_file))
      stored_intakes = matched(stored_intakes, stored_types, types, requests)
      users = member_ids(tenant_id)
      plan = plan_intakes(requests, known, stored_intakes, tenant_id, mode, messages, by)

      # The new requests first: a link to another request of the file
      # follows it to the id it was given here.
      {results, made} =
        Enum.reduce(plan, {results, %{}}, fn
          {doc, {:create, version_id}}, {acc, made} ->
            doc = ImportedBy.request(doc, by)

            case create_intake(doc, version_id, tenant_id, users, by) do
              {:ok, intake} ->
                {bump(acc, :requests, :created), Map.put(made, doc["id"], {intake, doc})}

              {:error, error} ->
                name = to_string(doc["title"])
                {written(acc, :requests, :created, name, {:error, error}), made}
            end

          {_doc, {:unchanged, _}}, {acc, made} ->
            {bump(acc, :requests, :unchanged), made}

          {doc, {:skipped, _}}, {acc, made} ->
            Logger.warning(
              "Import: request #{doc["title"]} left as it is: the importer may not change what differs"
            )

            {bump(acc, :requests, :skipped), made}

          {doc, {:refused, reason}}, {acc, made} ->
            {refused(acc, :requests, to_string(doc["title"]), reason), made}

          {_doc, {:update, _}}, {acc, made} ->
            {acc, made}
        end)

      ids =
        for {doc, {action, %Intake{id: id}}} <- plan,
            action in [:update, :unchanged, :skipped],
            into: Map.new(made, fn {source_id, {intake, _doc}} -> {source_id, intake.id} end),
            do: {doc["id"], id}

      results =
        Enum.reduce(made, results, fn {_source_id, {intake, doc}}, acc ->
          case create_links(intake, doc["links"] || [], ids, tenant_id, users) do
            :ok ->
              acc

            {:error, error} ->
              refused(acc, :requests, intake.title, "its links: #{message(error)}")
          end
        end)

      created = MapSet.new(made, fn {_source_id, {intake, _doc}} -> intake.id end)

      Enum.reduce(plan, {results, created}, fn
        {doc, {:update, stored}}, {acc, written} when by != nil and not by.restores? ->
          # Not `written`: the messages and the spec a request names are
          # not what a person edits on it.
          result = edit_intake(stored, by_hand(stored, doc, known, tenant_id, by), tenant_id, by)
          {written(acc, :requests, :updated, to_string(doc["title"]), result), written}

        {doc, {:update, stored}}, {acc, written} ->
          name = to_string(doc["title"])
          version_id = Map.fetch!(known, {doc["type"], doc["version"]})
          result = update_intake(stored, doc, version_id, tenant_id, users, ids, by)

          {written(acc, :requests, :updated, name, result), put_written(written, result)}

        _other, acc ->
          acc
      end)
    else
      {:error, message} -> {failed_all(results, :requests, requests, message), MapSet.new()}
    end
  end

  defp put_written(written, {:ok, %{id: id}}), do: MapSet.put(written, id)
  defp put_written(written, _error), do: written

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
  defp plan_type(doc, stored, mode, by) do
    if ImportedBy.builds?(by), do: plan_type(doc, stored, mode), else: {:skip, nil}
  end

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
        case fields |> renamed_sections() |> Form.normalize() do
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

  # The Landscape section was "Systems and data" in files written before
  # the tab was renamed: such a field is read under the new name, so it is
  # on its tab and a version the tenant has compares equal.
  @renamed_sections %{"Systems and data" => "Landscape"}

  defp renamed_sections(fields) when is_list(fields) do
    Enum.map(fields, fn
      %{"section" => section} = field when is_map_key(@renamed_sections, section) ->
        %{field | "section" => Map.fetch!(@renamed_sections, section)}

      field ->
        field
    end)
  end

  defp renamed_sections(fields), do: fields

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
    |> Ash.Query.select([:id, :title, :submitted_at, :inserted_at, :intake_type_id])
    |> Ash.Query.load(intake_type: [:key])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, requests} ->
        # The oldest first, so that requests no field tells apart are taken
        # in the same order by every import.
        requests = Enum.sort_by(requests, &{time(&1.inserted_at), &1.id})

        {:ok,
         %{
           ids: MapSet.new(requests, & &1.id),
           keys:
             Enum.group_by(
               requests,
               &{&1.intake_type.key, &1.title, time(&1.submitted_at)},
               &{&1.id, time(&1.inserted_at)}
             ),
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

  # The stored requests with the file's types' keys here and the request of
  # the tenant each document of the file is (`matches/2`).
  defp matched(stored, stored_types, types, requests) do
    stored = Map.put(stored, :type_keys, type_keys(stored_types, types))
    Map.put(stored, :matched, matches(requests, stored))
  end

  # The tenant's request for each document of the file that is one, by the
  # document: each request of the tenant is given to one document at most,
  # so two requests of the file never land on the same request here. The
  # documents whose id is here take theirs first. The others take, in the
  # file's order, a request of their type, title and submission time that
  # no document has taken: the one created when the document's was
  # (`created_at`, kept by a request the import creates), else, for a
  # submitted request or a document without `created_at`, the oldest. A
  # draft whose creation time is not here is another draft of that title,
  # and is created. Last, by type and submission time alone when exactly
  # one such request is left.
  defp matches(requests, stored) do
    docs = Enum.filter(requests, &is_map/1)
    {by_id, others} = Enum.split_with(docs, &MapSet.member?(stored.ids, &1["id"]))
    taken = Map.new(by_id, &{&1, &1["id"]})

    {taken, _claimed} =
      Enum.reduce(others, {taken, MapSet.new(Map.values(taken))}, fn doc, {taken, claimed} ->
        # A document stated twice, word for word, is one request: the
        # second keeps what the first took, and claims no other.
        case not is_map_key(taken, doc) && match_free(doc, stored, claimed) do
          false -> {taken, claimed}
          nil -> {taken, claimed}
          id -> {Map.put(taken, doc, id), MapSet.put(claimed, id)}
        end
      end)

    taken
  end

  defp match_free(doc, stored, claimed) do
    type = Map.get(stored[:type_keys] || %{}, doc["type"], doc["type"])
    at = same_time(doc["submitted_at"])
    created = same_time(doc["created_at"])

    free =
      for {id, made} <- Map.get(stored.keys, {type, doc["title"], at}, []),
          not MapSet.member?(claimed, id),
          do: {id, made}

    same_creation = created && Enum.find_value(free, fn {id, made} -> made == created && id end)

    cond do
      same_creation ->
        same_creation

      free != [] and (at != nil or created == nil) ->
        free |> hd() |> elem(0)

      free != [] ->
        nil

      true ->
        case at && Enum.reject(Map.get(stored.times, {type, at}, []), &(&1 in claimed)) do
          [id] -> id
          _none_or_many -> nil
        end
    end
  end

  # The tenant's request a document of the file is: its id here, or nil.
  defp match(doc, stored), do: Map.get(stored.matched, doc)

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
  # `{:refused, reason}`. An update the importer may not make is
  # `{:skipped, the stored request}`. Under Create only a request the tenant has is
  # unchanged whatever the file says. A request that holds what the file
  # says but for a message the import would name on it (`links?/3`: the
  # file names a message of the file or of the tenant where the request
  # names none of the tenant's) is an update, so that the count says what
  # is written.
  defp plan_intakes(requests, known, stored, tenant_id, mode, messages, by) do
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

      nameable = nameable_messages(requests, messages, tenant_id)

      Enum.map(plan, fn
        {doc, {:matched, id}} ->
          {doc,
           doc
           |> compare_intake(Map.get(records, id), known, users, ids, tenant_id)
           |> differs_by_message(doc, nameable)
           |> may_update(doc, known, tenant_id, by)}

        other ->
          other
      end)
    end
  end

  defp may_update({:update, stored} = update, doc, known, tenant_id, by) do
    if ImportedBy.restores?(by) or by_hand(stored, doc, known, tenant_id, by) != {%{}, %{}},
      do: update,
      else: {:skipped, stored}
  end

  defp may_update(plan, _doc, _known, _tenant_id, _by), do: plan

  @planned [:estimate, :analysis, :decisions, :handover_draft]

  # What the file changes on a request the tenant has that the importer may
  # change by hand: `{values, plan}`, the values by `Intakes.Versions`' keys
  # (a part or an answer) and the builder's fields. Nothing where the file
  # follows another version of the type: only a restore moves a request to it.
  defp by_hand(stored, doc, known, tenant_id, by) do
    with id when id == stored.intake_type_version_id <-
           Map.get(known, {doc["type"], doc["version"]}),
         {:ok, version} <- Ash.get(IntakeTypeVersion, id, system(tenant_id)),
         {:ok, attrs} <- intake_attrs(doc, version, tenant_id, %{}) do
      write = if stored.version >= 1, do: :apply_version, else: :edit

      {
        if(ImportedBy.may?(by, stored, write), do: own_values(stored, attrs, version), else: %{}),
        if(ImportedBy.may?(by, stored, :plan),
          do:
            for(
              key <- @planned,
              not same?(Map.get(stored, key), attrs[key]),
              into: %{},
              do: {key, attrs[key]}
            ),
          else: %{}
        )
      }
    else
      {:error, error} ->
        Logger.error("Import: could not compare request #{stored.id}: #{inspect(error)}")
        {%{}, %{}}

      _another_version ->
        {%{}, %{}}
    end
  end

  defp own_values(stored, attrs, version) do
    parts =
      for {key, field} <- Versions.parts(),
          not same_by_hand?(field, stored, attrs[field]),
          into: %{},
          do: {key, part(field, stored, attrs[field])}

    for %{"key" => key} <- version.fields,
        not same_answer?(Map.get(stored.answers || %{}, key), Map.get(attrs.answers, key)),
        into: parts,
        do: {key, Map.get(attrs.answers, key)}
  end

  # A scenario's mark of the build it landed in is the build's.
  defp same_by_hand?(:scenario_changes, stored, wanted) do
    bare = fn rows ->
      for row <- List.wrap(rows), do: Map.drop(row, ["scenario_id", "landed_build"])
    end

    same?(bare.(stored.scenario_changes), bare.(wanted))
  end

  defp same_by_hand?(field, stored, wanted), do: same_field?(field, stored, wanted)

  # Rows as an editor sends them: the ids of flows and data are the
  # tenant's, and a scenario keeps the spec's scenario it names here.
  defp part(field, _stored, rows) when field in [:flows, :data_rows], do: without_ids(rows)

  defp part(:scenario_changes, stored, rows) do
    named =
      for %{"scenario_id" => id} = row <- stored.scenario_changes || [],
          into: %{},
          do: {row["id"], id}

    for row <- rows do
      case Map.get(named, row["id"]) do
        nil -> row
        id -> Map.put(row, "scenario_id", id)
      end
    end
  end

  defp part(_field, _stored, value), do: value

  # A request changed as the importer would by hand: a draft directly, a
  # submitted one as its next version. The mail a new version sends is why
  # it is written last.
  defp edit_intake(stored, {values, plan}, tenant_id, by) do
    transaction(fn ->
      with {:ok, intake} <-
             if(plan == %{}, do: {:ok, stored}, else: Submissions.plan(stored, by.actor, plan)),
           :ok <- imported(intake, by, system(tenant_id)),
           {:ok, intake} <- write_values(intake, values, by.actor),
           do: intake
    end)
  end

  defp write_values(intake, values, _actor) when values == %{}, do: {:ok, intake}

  defp write_values(%Intake{version: version} = intake, values, actor) when version >= 1 do
    with {:ok, %{intake: intake}} <-
           Versions.write(intake, actor, values, why: "Imported from a file"),
         do: {:ok, intake}
  end

  defp write_values(intake, values, actor) do
    {parts, answers} = Map.split(values, Map.keys(Versions.parts()))

    attrs =
      parts
      |> Map.new(fn {key, value} -> {Versions.parts()[key], value} end)
      |> Map.put(:answers, Map.merge(intake.answers || %{}, answers))

    Ash.update(intake, attrs, action: :edit, actor: actor, tenant: intake.tenant_id)
  end

  # What `link_messages/6` will resolve a message of the file with, before
  # the messages are written: one in the file's conversation, or one the
  # tenant has under the file's id. Nothing when no request names a
  # message or the tenant's could not be read (logged).
  defp nameable_messages(requests, messages, tenant_id) do
    with true <- Enum.any?(requests, &(is_map(&1) and names_message?(&1))),
         {:ok, here} <- tenant_messages(tenant_id) do
      in_file = for %{"id" => id} <- messages, is_binary(id), into: MapSet.new(), do: id

      local = fn id ->
        if MapSet.member?(in_file, id) or MapSet.member?(here, id), do: id
      end

      {local, stale(here)}
    else
      _none_or_unread -> nil
    end
  end

  defp differs_by_message({:unchanged, %Intake{} = stored} = same, doc, {_, _} = nameable),
    do: if(links?(stored, doc, nameable), do: {:update, stored}, else: same)

  defp differs_by_message(compared, _doc, _nameable), do: compared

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
         attrs = Map.merge(attrs, drafted(doc)),
         true <- Enum.all?(attrs, fn {key, value} -> same_field?(key, stored, value) end),
         true <- RequestSpecs.same?(stored, doc, tenant_id),
         {:ok, events} <- events_attrs(stored, doc["events"] || [], users),
         true <-
           same_rows?(
             without_imports(stored.events),
             without_imports(events),
             &{norm(&1.inserted_at), norm(&1.kind)}
           ),
         versions =
           stored
           |> Map.put(:version, attrs.version)
           |> version_rows(doc)
           |> Enum.map(&version_attrs(stored, &1, users, system_ids)),
         true <-
           same_rows?(
             Enum.map(stored.versions, &without_message/1),
             versions,
             &{&1.number || 0, norm(&1.inserted_at)}
           ),
         {:ok, links} <- links_attrs(stored, doc["links"] || [], ids, tenant_id, users) do
      same_rows?(stored.links, Enum.map(links, &link_compared/1), &{norm(&1.kind), &1.target_id})
    else
      _differs_or_unreadable -> false
    end
  end

  # The history without who imported the request: the tenant's own.
  defp without_imports(events), do: Enum.reject(events, &(&1.kind == :imported))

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

  # A flow's or a data row's id is the tenant's own once the request is
  # matched to its spec (`RequestSpecs.link/6`): the rows are compared
  # without it.
  defp same_field?(key, stored, wanted) when key in [:flows, :data_rows],
    do: same?(without_ids(Map.get(stored, key)), without_ids(wanted))

  # The spec's scenario a row changes is named after the specs are
  # written (`RequestSpecs.link/6`), so the rows are compared without it.
  defp same_field?(:scenario_changes, stored, wanted) do
    bare = fn rows -> for row <- List.wrap(rows), do: Map.delete(row, "scenario_id") end
    same?(bare.(stored.scenario_changes), bare.(wanted))
  end

  defp same_field?(key, stored, wanted), do: same?(Map.get(stored, key), wanted)

  defp without_ids(rows), do: for(row <- List.wrap(rows), do: without_id(row))

  # A revision without the message it came from: the import writes it
  # without one, and `link_messages/6` names the message here afterwards.
  defp without_message(version),
    do: %{version | source: Map.delete(version.source || %{}, "message_id")}

  # Who made a link is compared only when the file names a member here: a
  # link made here by someone the file does not name is no difference.
  defp link_compared(%{created_by_id: nil} = attrs), do: Map.delete(attrs, :created_by_id)
  defp link_compared(attrs), do: attrs

  # What the assistant wrote and no person has changed since, when the
  # file says (a file written before it travelled does not).
  defp drafted(%{"drafted_fields" => fields}) when is_list(fields),
    do: %{drafted_fields: Enum.filter(fields, &is_binary/1)}

  defp drafted(_doc), do: %{}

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

  defp create_intake(doc, version_id, tenant_id, users, by) do
    opts = system(tenant_id)

    transaction(fn ->
      with {:ok, version} <- Ash.get(IntakeTypeVersion, version_id, opts),
           {:ok, attrs} <- intake_attrs(doc, version, tenant_id, users),
           {:ok, intake} <-
             Intake
             |> Ash.Changeset.for_create(:import, attrs, opts)
             # Not what an action accepts: when it was created, and what
             # the assistant drafted.
             |> force(
               doc
               |> drafted()
               |> Map.put(:inserted_at, parse_time(doc["created_at"]))
             )
             |> Ash.create(),
           :ok <- create_events(intake, doc["events"] || [], users, opts),
           :ok <- imported(intake, by, opts),
           :ok <- create_versions(intake, doc, users, tenant_id, opts) do
        warn_draft(intake, doc["draft_change"])
        intake
      end
    end)
  end

  # A request the tenant has, rewritten from the file: its fields, then
  # its history entries, revisions and links, the tenant's deleted and
  # the file's written, all in one transaction. The entries that say who
  # imported it stay, and gain this import's.
  defp update_intake(stored, doc, version_id, tenant_id, users, ids, by) do
    opts = system(tenant_id)

    transaction(fn ->
      with {:ok, version} <- Ash.get(IntakeTypeVersion, version_id, opts),
           {:ok, attrs} <- intake_attrs(doc, version, tenant_id, users),
           {:ok, intake} <-
             stored
             |> Ash.Changeset.for_update(:import_update, attrs, opts)
             |> force(
               doc
               |> drafted()
               |> Map.put(:answer_sources, kept_sources(stored, attrs.answers))
             )
             |> Ash.update(),
           :ok <- delete_all(without_imports(stored.events), opts),
           :ok <- delete_all(stored.versions, opts),
           :ok <- delete_all(stored.links, Keyword.put(opts, :context, %{import: true})),
           :ok <- create_events(intake, file_history(doc), users, opts),
           :ok <- imported(intake, by, opts),
           :ok <- create_versions(intake, doc, users, tenant_id, opts),
           :ok <- create_links(intake, doc["links"] || [], ids, tenant_id, users) do
        warn_draft(intake, doc["draft_change"])
        intake
      end
    end)
  end

  # An update keeps the tenant's own entries on imports, not the file's.
  defp file_history(doc),
    do: doc["events"] |> List.wrap() |> Enum.reject(&(&1["kind"] == "imported"))

  # The entry of the request's history that says who imported it.
  defp imported(_intake, nil, _opts), do: :ok

  defp imported(intake, by, opts) do
    attrs = %{intake_id: intake.id, kind: :imported, actor_id: by.id}
    with {:ok, _event} <- Ash.create(IntakeEvent, attrs, opts), do: :ok
  end

  defp force(changeset, attrs) do
    Enum.reduce(attrs, changeset, fn
      {_key, nil}, changeset -> changeset
      {key, value}, changeset -> Ash.Changeset.force_change_attribute(changeset, key, value)
    end)
  end

  # The message each answer was taken from, for the answers the update
  # leaves as they are: one it changes is no longer what its message said
  # (as `Changes.KeepSources` has it for an edit).
  defp kept_sources(stored, answers) do
    before = stored.answers || %{}

    for {key, id} <- stored.answer_sources || %{},
        same_answer?(Map.get(before, key), Map.get(answers || %{}, key)),
        into: %{},
        do: {key, id}
  end

  # A reference answer names its record by an id that differs between
  # tenants: the same answer but for that.
  defp same_answer?(a, b), do: norm(without_id(a)) == norm(without_id(b))

  defp without_id(%{} = answer), do: Map.delete(answer, "id")
  defp without_id(answer), do: answer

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
         section_checks: doc["section_checks"] || %{},
         estimate: doc["estimate"] || %{},
         estimate_wanted: doc["estimate_wanted"] == true,
         analysis: doc["analysis"],
         decisions: doc["decisions"],
         handover_draft: prose(doc["handover_draft"]),
         yeses: request_yeses(doc["yeses"], tenant_id),
         yes_waived: doc["yes_waived"],
         scenario_changes: request_scenarios(doc, tenant_id),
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
  # An entry that is no document (a file edited by hand) is not a version.
  defp version_rows(_intake, %{"versions" => [_ | _] = list}), do: Enum.filter(list, &is_map/1)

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
      changes: local_changes(version["changes"], ids),
      decision_keys: List.wrap(version["decision_keys"]),
      # Without the message it came from: the messages are written after
      # the requests (`link_messages/6`).
      source:
        (version["source"] || %{})
        |> Map.delete("message_id")
        |> Map.put("kind", get_in(version, ["source", "kind"]) || "import"),
      author_name: version["by"],
      saved_by_id: Map.get(users, email(version["saved_by"])),
      applied_at: parse_time(version["applied_at"]),
      task_made: version["task_made"] == true,
      inserted_at: parse_time(version["created_at"]) || DateTime.utc_now()
    }
    |> Map.merge(version_steps(version, ids))
  end

  # The saves folded into the revision, when the file carries them.
  defp version_steps(%{"steps" => [_ | _] = steps}, ids) do
    %{
      steps:
        for(
          %{} = step <- steps,
          do: Map.update(step, "changes", %{}, &local_changes(&1, ids))
        )
    }
  end

  defp version_steps(_version, _ids), do: %{}

  defp local_changes(%{} = changes, ids) do
    Map.new(changes, fn {key, change} ->
      {key,
       change
       |> Map.update("from", nil, &local_value(key, &1, ids))
       |> Map.update("to", nil, &local_value(key, &1, ids))}
    end)
  end

  defp local_changes(_other, _ids), do: %{}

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

  defp local_value("_flows", flows, ids) when is_list(flows), do: FlowDocs.local(flows, ids)

  defp local_value(_key, value, _ids), do: value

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

  # `details` is a free map, so the id in it is looked up only when it is
  # somebody of the tenant.
  defp named_assignee(%{details: %{"assignee_id" => id}}, tenant_id) when is_binary(id),
    do: if(InTenant.user?(id, tenant_id), do: id)

  defp named_assignee(_event, _tenant_id), do: nil

  defp event_details(details, users) when is_map(details) do
    # An id in the file is another installation's, or anybody's: only the
    # address names a user, looked up among the tenant's members.
    case details |> Map.delete("assignee_id") |> Map.pop("assignee") do
      {nil, details} -> details
      {email, details} -> Map.put(details, "assignee_id", Map.get(users, email(email)))
    end
  end

  defp event_details(_details, _users), do: %{}

  defp create_links(intake, links, ids, tenant_id, users) do
    opts = system(tenant_id) |> Keyword.put(:context, %{import: true})

    with {:ok, rows} <- links_attrs(intake, links, ids, tenant_id, users) do
      Enum.reduce_while(rows, :ok, fn attrs, :ok ->
        # Who made the link is not what the create accepts (it names its
        # actor, and the import's is the system).
        {created_by, attrs} = Map.pop(attrs, :created_by_id)

        IntakeLink
        |> Ash.Changeset.for_create(:create, attrs, opts)
        |> force(%{created_by_id: created_by})
        |> Ash.create()
        |> case do
          {:ok, _link} -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  # The links the import writes, each to the tenant's record, made by the
  # member of the tenant with the email the file gives.
  defp links_attrs(intake, links, ids, tenant_id, users) do
    Enum.reduce_while(links, {:ok, []}, fn link, {:ok, rows} ->
      with {:ok, kind} <- one_of(link["kind"], IntakeLink.kinds()),
           target_id when is_binary(target_id) <- link_target(kind, link, ids, tenant_id) do
        attrs = %{
          intake_id: intake.id,
          kind: kind,
          target_id: target_id,
          target_name: link["name"] || target_id,
          via: if(link["via"] == "assistant", do: :assistant, else: :manual),
          built_version: if(is_integer(link["built_version"]), do: link["built_version"]),
          created_by_id: Map.get(users, email(link["created_by"]))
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

  # The tests the scenario changes of the requests name, by id: their
  # pipeline's name and their own.
  defp proving_tests(tenant_id, requests) do
    case requests
         |> Enum.flat_map(& &1.scenario_changes)
         |> Enum.flat_map(&(&1["test_ids"] || [])) do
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
              "Export: failed to read the tests the requests of #{tenant_id} prove their " <>
                "scenarios with: #{inspect(error)}"
            )

            %{}
        end
    end
  end

  # The spec scenarios the requests' scenario changes name, id to sentence.
  defp changed_scenarios(tenant_id, requests) do
    case for request <- requests,
             %{"scenario_id" => id} <- request.scenario_changes,
             uniq: true,
             do: id do
      [] ->
        %{}

      ids ->
        Alternera.Specs.Scenario
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :text])
        |> Ash.read(tenant: tenant_id, authorize?: false)
        |> case do
          {:ok, scenarios} ->
            Map.new(scenarios, &{to_string(&1.id), &1.text})

          {:error, error} ->
            Logger.error(
              "Export: failed to read the scenarios the requests of #{tenant_id} change: " <>
                inspect(error)
            )

            %{}
        end
    end
  end

  # A request's scenario changes as the tenant holds them: a row's tests
  # by pipeline and test name (one the tenant lacks is left out). The
  # spec's scenario a row changes is named once the specs are written
  # (`RequestSpecs.link/6`). A row the request cannot hold (no sentence,
  # no kind) is left out, and that is logged.
  defp request_scenarios(%{"scenario_changes" => rows}, tenant_id)
       when is_list(rows) and rows != [] do
    rows = Enum.filter(rows, &is_map/1)
    ids = test_ids(Enum.flat_map(rows, &List.wrap(&1["tests"])), tenant_id)

    rows =
      for row <- rows do
        row
        |> Map.drop(["tests", "scenario", "scenario_id"])
        |> Map.put(
          "test_ids",
          for(
            %{"pipeline" => pipeline, "test" => test} <- List.wrap(row["tests"]),
            id = Map.get(ids, {pipeline, test}),
            do: id
          )
        )
      end

    case ScenarioRows.normalize(rows, [], import: true) do
      {:ok, rows} ->
        rows

      {:error, message} ->
        Logger.warning(
          "Import: the scenario changes of a request of #{tenant_id} are left out: #{message}"
        )

        []
    end
  end

  # A file from before scenario changes (format 29): each check with a
  # test, a note or a verdict is a scenario the request adds, not placed.
  defp request_scenarios(%{"checks" => checks}, tenant_id) when is_list(checks) do
    rows =
      for %{"line" => line} = check <- checks,
          is_binary(line),
          note = check_note(check),
          List.wrap(check["tests"]) != [] or note != nil do
        %{"kind" => "added", "text" => line, "tests" => check["tests"], "note" => note}
      end

    request_scenarios(%{"scenario_changes" => rows}, tenant_id)
  end

  defp request_scenarios(_doc, _tenant_id), do: []

  defp check_note(check) do
    case Enum.filter([check["verdict"], check["note"]], &(is_binary(&1) and &1 != "")) do
      [] -> nil
      parts -> Enum.join(parts, "\n")
    end
  end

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
          "Import: failed to read the tests of #{tenant_id} for the requests' scenarios: " <>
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

  defp transaction(fun), do: Transaction.run(Intake, fun)
end
