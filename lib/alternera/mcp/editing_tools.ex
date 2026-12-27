defmodule Alternera.Mcp.EditingTools do
  @moduledoc """
  MCP tools that put an agent in a pipeline's or a test's shared editing draft
  (`Alternera.Editing.Session`) as a lease participant: join, read what the
  others did, apply operations, preview, save, leave.

  ## Previewing a draft

  `preview_editing_draft` runs `Pipelines.ApiActions.preview/3` on the
  joined pipeline draft as it stands (`Editing.Document.to_stored/1`, every
  field the draft's own), against `exchange_id`, else the stored
  pipeline's linked exchange, else the draft's: what `preview_pipeline`
  answers for a stored pipeline, masked for the caller.
  `preview_editing_draft_outcomes` runs the same preview with
  `outcomes_only: true`: whether it matched and what each step did,
  without a value from the exchange. The assistant's conversation key gets
  the first only when the tenant lets it read traffic, the second always
  (`Assistant.ToolScope`). A test draft has no preview here.

  ## A pipeline draft as text

  `join_editing_session` with `text: true` gives a pipeline draft as its
  YAML text (`ExportImport.PipelineText`) in place of the document, and
  `apply_editing_text` takes the whole text back: read and checked as a
  save would check it (nothing changes when it fails), laid over the
  draft (`Editing.Document.from_fields/2`) and applied as the operations
  that lead there (`Editing.Diff`), so the people in the draft see each
  change as an agent's operation. One call, where operations take a model
  several: the text is the edit format models get right most often.

  ## The token

  `join_editing_session` returns a `token`: url-safe Base64 (no padding) of
  `tenant_id|kind|document_id|participant_id`. It carries no secret; every call
  checks that its tenant is the caller's, that its participant id is a lease
  participant (`mcp:...`) and that the session still has that participant, joined by
  the caller: the same user with the same API key. Participant ids are listed to
  every participant, so a token built from another agent's id is refused. A token
  whose session or participant is gone (left, lease run out, session closed) is
  `editing_session_gone`; the agent joins again.

  Results are JSON-safe: atoms become strings, a refused operation
  `{:invalid, msg}` becomes `%{"invalid" => msg}`.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Assistant.RequestWork
  alias Alternera.Editing.Diff
  alias Alternera.Editing.Document
  alias Alternera.Editing.Kind
  alias Alternera.Editing.ParticipantToken
  alias Alternera.Editing.RenameApply
  alias Alternera.Editing.RenamePlan
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingAccess
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PipelineTextTools
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Settings
  alias Alternera.Testing.PipelineTestApi

  @body_fields ~w(request_text_body request_binary_body response_text_body response_binary_body)
  @body_cut 64 * 1024

  @itself_argument RequestWork.itself_argument()

  actions do
    action :list_editing_sessions, :map do
      description "Pipeline, test and API definition drafts people or agents are editing now."

      argument :kind, :string do
        description ~s|Document kind, "pipeline", "test" or "api_definition"; omit for all|
      end

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context),
             {:ok, kinds} <- list_kinds(input.arguments[:kind]) do
          kinds = Enum.filter(kinds, &(feature_on(tenant_id, &1) == :ok))

          sessions =
            tenant_id
            |> Sessions.list()
            |> Enum.filter(&(&1.kind in kinds))

          {:ok,
           jsonify(%{
             sessions: sessions,
             count: length(sessions),
             note: RequestWork.sessions_note(Map.get(context, :actor))
           })}
        else
          {:error, message} -> {:error, message}
        end
      end
    end

    action :join_editing_session, :map do
      description "Join a pipeline's, test's or API definition's shared draft: the unsaved " <>
                    "changes the user sees. A pipeline's draft holds no tests: to change both, " <>
                    "use save_pipeline_text with tests."

      argument :kind, :string, description: "pipeline (default), test or api_definition"

      argument :document_id, :string do
        description "The pipeline's or test's id; omit to start a draft of a new one"
      end

      argument :watch, :boolean do
        description "true to only read (any member); false (default) to edit"
        default false
      end

      argument :text, :boolean do
        description "true for a pipeline or API definition draft as YAML text"
        default false
      end

      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context),
             {:ok, kind} <- check_kind(input.arguments[:kind]),
             :ok <- feature_on(tenant_id, kind),
             :ok <- RequestWork.check(:join_editing_session, input.arguments, context) do
          join(tenant_id, kind, context.actor, input.arguments)
        else
          {:error, message} -> {:error, message}
        end
      end
    end

    action :get_editing_changes, :map do
      description "What changed in a joined draft after `since_rev`."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"
      argument :since_rev, :integer, allow_nil?: false, description: "The rev you have"

      argument :tests, :boolean do
        description "Run the pipeline's tests on the draft"
        default false
      end

      run fn input, context ->
        with_session(context, input.arguments.token, "get editing changes", fn pid,
                                                                               participant_id ->
          case Session.changes_since(pid, participant_id, input.arguments.since_rev) do
            {:ok, changes} ->
              changes
              |> Map.put(:resync, false)
              |> then(&if(input.arguments.tests, do: asked_tests(&1, pid, context), else: &1))
              |> jsonify()
              |> then(&{:ok, &1})

            {:resync, snapshot} ->
              {:ok, jsonify(%{resync: true, snapshot: cut_bodies(snapshot, snapshot.kind)})}

            {:error, reason} ->
              session_error("get editing changes", reason)
          end
        end)
      end
    end

    action :apply_editing_ops, :map do
      description "Apply operations to a joined draft."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :ops, {:array, :map},
        allow_nil?: false,
        description: "Operations, at most 100, applied in order"

      argument :base_rev, :integer,
        allow_nil?: false,
        description: "The rev you last saw; `others` is what happened after it"

      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with_session(context, input.arguments.token, "apply editing ops", fn pid,
                                                                             participant_id ->
          with :ok <- RequestWork.check(:apply_editing_ops, input.arguments, context),
               :ok <- Document.check_inline_steps(input.arguments.ops),
               {:ok, result} <-
                 Session.apply_many(
                   pid,
                   participant_id,
                   input.arguments.ops,
                   input.arguments.base_rev
                 ) do
            {:ok, jsonify(result)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, reason} -> session_error("apply editing ops", reason)
          end
        end)
      end
    end

    action :apply_editing_text, :map do
      description "Change a joined pipeline or API definition draft to what its YAML text " <>
                    "says. A pipeline draft holds the pipeline, not its tests."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :text, :string,
        allow_nil?: false,
        constraints: [trim?: false],
        description: "The whole YAML text, as join_editing_session (text: true) gives it"

      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <- RequestWork.check(:apply_editing_text, input.arguments, context),
             do: apply_text(context, input.arguments)
      end
    end

    action :commit_editing_session, :map do
      description """
      Save a joined draft as the pipeline or test. When the draft renames a
      name other pipelines use (an input parameter their Call or For each
      steps pass, an inner parameter the pipelines inside fill, a context
      name the pipelines inside read, a variable or a store a step writes),
      nothing is saved at first: the answer is `committed: false` with
      `renamed`, `affected` (each affected pipeline's places old and new and
      what the plan is not sure of) and `notes` (what stays as it is either
      way). Commit again with `update` to say which to update in the same
      save.
      """

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :close, :boolean do
        description "true to leave after saving"
        default false
      end

      argument :update, :string do
        description ~s|For a rename other pipelines use: "all" to update every affected pipeline in the same save, "none" to save this pipeline alone, or the affected pipelines' ids, comma-separated, to update those. Omit to be shown them first.|
      end

      argument :carry_into_drafts, :boolean do
        description "With pipelines updated: also carry the rename into their open drafts with unsaved changes (default true)"
        default true
      end

      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with_session(context, input.arguments.token, "commit editing session", fn pid,
                                                                                  participant_id ->
          with :ok <- RequestWork.check(:commit_editing_session, input.arguments, context),
               do: commit_with_renames(pid, participant_id, input.arguments, context)
        end)
      end
    end

    action :focus_editing_session, :map do
      description "Say what you are about to work on in a joined draft."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :node, :string do
        description ~s|Where: a step's or condition's id, "meta" for the document's own fields, a response header row's id, "request_headers" or "query_params"|
      end

      argument :field, :string do
        description ~s|The field in it (a field name, "settings", "condition", "header" or an entry's name); omit for the whole node|
      end

      argument :note, :string do
        description "What you are doing there, a few words (at most 200 characters), e.g. \"translating the script output\""
      end

      run fn input, context ->
        with_session(context, input.arguments.token, "focus editing session", fn pid,
                                                                                 participant_id ->
          args = input.arguments

          case Session.working_on(pid, participant_id, args[:node], args[:field], args[:note]) do
            :ok -> {:ok, %{"ok" => true}}
            {:error, reason} -> session_error("focus editing session", reason)
          end
        end)
      end
    end

    action :leave_editing_session, :map do
      description "Leave a joined draft."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      run fn input, context ->
        with_session(context, input.arguments.token, "leave editing session", fn pid,
                                                                                 participant_id ->
          :ok = Session.leave(pid, participant_id)
          {:ok, %{"ok" => true}}
        end)
      end
    end

    action :preview_editing_draft, :map do
      description "Preview a joined pipeline draft against a recorded exchange."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :exchange_id, :uuid,
        description: "The recorded exchange to run against (default: the linked exchange)"

      run fn input, context ->
        preview_draft(context, input.arguments, "preview editing draft", [])
      end
    end

    action :preview_editing_draft_outcomes, :map do
      description "What each step of a joined pipeline draft does, without recorded values."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :exchange_id, :uuid,
        description: "The recorded exchange to run against (default: the linked exchange)"

      run fn input, context ->
        preview_draft(context, input.arguments, "preview editing draft outcomes",
          outcomes_only: true
        )
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reading and watching are for any member; editing is refused by the
    # session itself for a key below developer (`:denied`).
    policy action([
             :list_editing_sessions,
             :join_editing_session,
             :get_editing_changes,
             :apply_editing_ops,
             :apply_editing_text,
             :commit_editing_session,
             :leave_editing_session,
             :focus_editing_session,
             :preview_editing_draft,
             :preview_editing_draft_outcomes
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # ── preview ─────────────────────────────────────────────────────────────

  # The draft is read from its session; the preview runs outside the
  # session call, so a slow preview is not taken for a session that is gone.
  defp preview_draft(context, arguments, operation, opts) do
    with {:ok, snapshot} <-
           with_session(context, arguments.token, operation, fn pid, _participant_id ->
             {:ok, Session.snapshot(pid)}
           end),
         :ok <- pipeline_draft(snapshot, operation) do
      draft = Document.to_stored(snapshot.document)

      {pipeline_id, exchange_id} =
        case snapshot.document_id do
          "new:" <> _ -> {nil, arguments[:exchange_id] || draft[:source_exchange_id]}
          id -> {id, arguments[:exchange_id]}
        end

      ApiActions.preview(
        %{pipeline_id: pipeline_id, exchange_id: exchange_id},
        context,
        Keyword.put(opts, :draft, draft)
      )
    end
  end

  defp pipeline_draft(%{kind: :pipeline}, _operation), do: :ok

  defp pipeline_draft(%{kind: kind}, operation) do
    ErrorLog.log(operation, {:not_a_pipeline_draft, kind})
    {:error, "not_a_pipeline: only a pipeline draft has a preview"}
  end

  # ── text ────────────────────────────────────────────────────────────────

  # The text read and checked as a save would check it, then laid over the
  # draft (`Document.from_fields/2`): the operations from the draft to it
  # (`Editing.Diff`) are applied as if the agent had made each, so the
  # people in the draft see what changed, not a new document.
  defp apply_text(context, %{token: token, text: text}) do
    operation = "apply editing text"

    with_session(context, token, operation, fn pid, participant_id ->
      snapshot = Session.snapshot(pid)

      if snapshot.kind == :api_definition,
        do: apply_definition_text(pid, participant_id, snapshot, text, operation),
        else: apply_pipeline_text(pid, participant_id, snapshot, text, context, operation)
    end)
  end

  # An API definition's text is one field of its draft
  # (`ApiDefinitions.DraftDocument`): set as a whole, the later write
  # winning; the draft marks text that does not read as YAML.
  defp apply_definition_text(pid, participant_id, snapshot, text, operation) do
    ops =
      if snapshot.document["source"] == text,
        do: [],
        else: [%{"type" => "set_field", "field" => "source", "value" => text}]

    case apply_ops(pid, participant_id, ops, snapshot.rev) do
      {:ok, rev, failed} ->
        errors = Session.snapshot(pid).errors

        {:ok,
         jsonify(%{
           changes: length(ops) - length(failed),
           rev: rev,
           failed: failed,
           errors: errors
         })}

      {:error, reason} ->
        session_error(operation, reason)
    end
  end

  defp apply_pipeline_text(pid, participant_id, snapshot, text, context, operation) do
    with :ok <- pipeline_draft(snapshot, operation),
         {:ok, fields, warnings} <-
           PipelineTextTools.read_for_draft(text, stored_id(snapshot.document_id), context) do
      wanted =
        fields
        |> Map.put("source_exchange_id", snapshot.document["source_exchange_id"])
        |> Document.from_fields(snapshot.document)

      %{ops: ops, refused: refused} = Diff.diff(snapshot.document, wanted)

      case apply_ops(pid, participant_id, ops, snapshot.rev) do
        {:ok, rev, failed} ->
          changes = length(ops) - length(failed)

          {:ok,
           %{
             changes: changes,
             rev: rev,
             failed: failed ++ Enum.map(refused, &failure/1),
             warnings: warnings
           }
           |> with_tests(pid, context, changes > 0)
           |> jsonify()}

        {:error, reason} ->
          session_error(operation, reason)
      end
    end
  end

  defp stored_id("new:" <> _), do: nil
  defp stored_id(id), do: id

  # ── the pipeline's tests on the draft ───────────────────────────────────

  # `apply_editing_text` answers, when it changed the draft, with what the
  # pipeline's tests say of the draft as it now stands
  # (`PipelineTestApi.draft_summary/3`), so an agent learns at once that it
  # broke one. One call is a whole change, so the tests run once for it;
  # `apply_editing_ops`, an operation or a few at a time, leaves them to
  # `get_editing_changes` with `tests: true` once its operations are done. Read after the
  # edit, in this process: a slow run holds no session call. A test draft,
  # a new pipeline (no tests yet) and an edit that changed nothing carry
  # none.
  defp with_tests(result, _pid, _context, false = _changed?), do: result

  defp with_tests(result, pid, context, true) do
    case draft_tests(pid, context, "apply editing text") do
      nil -> result
      tests -> Map.put(result, :tests, tests)
    end
  end

  defp draft_tests(pid, context, operation) do
    case Session.snapshot(pid) do
      %{kind: :pipeline, document_id: "new:" <> _} ->
        nil

      %{kind: :pipeline, document_id: id, document: document} ->
        summarize(id, document, context, operation)

      _test_draft ->
        nil
    end
  end

  # The tests run outside the session: an exit in them (a step's task
  # timing out) is the tests', never the session's, so it is answered as
  # skipped, not as `editing_session_gone` (`with_session/4` would take it
  # for one, after the edit had landed).
  defp summarize(id, document, context, operation) do
    case PipelineTestApi.draft_summary(id, Document.to_stored(document), context) do
      {:ok, summary} ->
        summary

      {:error, error} ->
        ErrorLog.log(operation, {:draft_tests, error})
        message = if is_exception(error), do: Exception.message(error), else: inspect(error)
        %{skipped: "the tests could not be run: #{message}"}
    end
  catch
    :exit, reason ->
      ErrorLog.log(operation, {:draft_tests_exit, reason})
      %{skipped: "the tests did not finish: #{inspect(reason)}"}
  end

  # `get_editing_changes` with `tests: true`: the tests on demand (after
  # `apply_editing_ops`, or a change someone else made); a draft with
  # none to run says so in `tests`.
  defp asked_tests(changes, pid, context) do
    case draft_tests(pid, context, "get editing changes") do
      nil ->
        Map.put(changes, :tests, %{skipped: "only a saved pipeline's draft has tests to run"})

      tests ->
        Map.put(changes, :tests, tests)
    end
  end

  # At most 100 operations a call (`Session.apply_many/4`).
  defp apply_ops(_pid, _participant_id, [], rev), do: {:ok, rev, []}

  defp apply_ops(pid, participant_id, ops, rev) do
    ops
    |> Enum.chunk_every(100)
    |> Enum.reduce_while({:ok, rev, []}, fn chunk, {:ok, rev, failed} ->
      case Session.apply_many(pid, participant_id, chunk, rev) do
        {:ok, %{results: results, rev: rev}} ->
          more =
            for {op, result} <- Enum.zip(chunk, results), result != :applied, do: {op, result}

          {:cont, {:ok, rev, failed ++ Enum.map(more, &failure/1)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp failure({op, reason}) do
    ErrorLog.log("apply editing text", {:not_applied, op["type"], reason})
    %{op: op["type"], node: op["id"] || op["field"], reason: reason}
  end

  # ── join ────────────────────────────────────────────────────────────────

  defp join(tenant_id, kind, actor, args) do
    mode = if args[:watch] == true, do: :watch, else: :edit

    key =
      case args[:document_id] do
        id when is_binary(id) and id != "" -> Sessions.key(tenant_id, kind, id)
        _ -> Sessions.new_key(tenant_id, kind)
      end

    with :ok <- reads_test_drafts(kind, actor, tenant_id),
         :ok <- known_document(key, actor),
         {:ok, _pid, participant_id, snapshot} <- open_and_join(key, actor, mode, kind) do
      {_tenant, kind, document_id} = key

      result =
        snapshot
        |> Map.drop([:key, :kind])
        |> cut_bodies(kind)
        |> as_text(kind, args[:text] == true, actor, tenant_id)
        |> Map.merge(%{
          token: ParticipantToken.encode(tenant_id, kind, document_id, participant_id),
          mode: mode,
          kind: kind
        })

      {:ok, jsonify(result)}
    end
  end

  # A pipeline draft's document as text, when asked for: a fraction of its
  # JSON, and what apply_editing_text takes back.
  defp as_text(%{document: document} = result, :pipeline, true, actor, tenant_id) do
    result
    |> Map.delete(:document)
    |> Map.put(
      :text,
      PipelineTextTools.render_document(document, %{actor: actor, tenant: tenant_id})
    )
  end

  # An API definition's draft: its YAML text as `text`, the settings left
  # in `document`.
  defp as_text(%{document: document} = result, :api_definition, true, _actor, _tenant_id) do
    result
    |> Map.put(:document, Map.delete(document, "source"))
    |> Map.put(:text, document["source"])
  end

  defp as_text(result, _kind, _text?, _actor, _tenant_id), do: result

  # An existing document's id must be one of the tenant's: a session for a
  # foreign or invented id would otherwise be started and fail to load.
  # A test's draft is the test as stored, the recorded headers, query
  # values and bodies it was made from included, and the operations of the
  # people in it carry the values they type. The editor masks what it
  # shows; this tool would hand them over as they are. So an actor who
  # reads the tenant's data masked (`MaskingAccess.scope/2`, the
  # assistant's conversation key below `:unmasked` included) does not
  # join one while the tenant masks anything: the test tools
  # (`get_test`, `update_test`) read and write it masked.
  defp reads_test_drafts(:test, actor, tenant_id) do
    if MaskingAccess.unmasked?(actor, tenant_id) or not masks_anything?(tenant_id) do
      :ok
    else
      ErrorLog.log("join test draft", {:masked_reader, tenant_id})

      {:error,
       "forbidden: a test's draft holds the values it recorded, which this tenant masks " <>
         "for you; read and change the test with get_test and update_test instead"}
    end
  end

  defp reads_test_drafts(_kind, _actor, _tenant_id), do: :ok

  defp masks_anything?(tenant_id) do
    Settings.get_mask_headers(tenant_id) != [] or
      Settings.get_mask_query_params(tenant_id) != [] or
      Settings.get_mask_body_patterns(tenant_id) != []
  end

  defp known_document({tenant_id, _kind, "new:" <> _}, _actor) when is_binary(tenant_id),
    do: :ok

  defp known_document({tenant_id, kind, id}, actor) do
    noun = Kind.module(kind).noun()

    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Ash.get(Kind.module(kind).resource(), uuid,
               actor: actor,
               tenant: tenant_id,
               not_found_error?: false
             ) do
          {:ok, %{}} ->
            :ok

          {:ok, nil} ->
            {:error, "not_found: no #{noun} #{id} in this tenant"}

          {:error, error} ->
            ErrorLog.log("find #{noun} to join", error)
            {:error, "Failed to find the #{noun}: #{inspect(error)}"}
        end

      :error ->
        {:error, "not_found: #{inspect(id)} is not a #{noun} id"}
    end
  end

  # Opened and joined in one (`Sessions.open_and_join/4`): a session that
  # idles out between the two is opened again.
  defp open_and_join(key, actor, mode, kind) do
    case Sessions.open_and_join(key, actor, lease: true, mode: mode) do
      {:ok, pid, participant_id, snapshot} ->
        {:ok, pid, participant_id, snapshot}

      {:error, {:editor_cap, names}} ->
        ErrorLog.log("join editing session", {:editor_cap, names})

        {:error,
         "editor_cap: #{Enum.join(names, ", ")} is editing this draft and the licence allows " <>
           "one editor at a time. Join with watch: true to read along, or wait"}

      {:error, :denied} ->
        ErrorLog.log("join editing session", :denied)

        {:error,
         "denied: this API key may not edit #{Kind.module(kind).noun()}s (#{editor_roles(kind)}); " <>
           "join with watch: true to read"}

      {:error, :crash_loop} ->
        ErrorLog.log("join editing session", :crash_loop)

        {:error,
         "crash_loop: this editing session crashed several times in the last minute and is not " <>
           "started again for now. Try again in a minute"}

      {:error, reason} ->
        ErrorLog.log("open and join editing session", reason)
        {:error, "Could not open or join the editing session: #{inspect(reason)}"}
    end
  end

  # ── token and session ───────────────────────────────────────────────────

  # A save that renames a name other pipelines use: shown first (`update`
  # omitted), else saved with the pipelines it names
  # (`Editing.RenameApply`), in one transaction.
  defp commit_with_renames(pid, participant_id, arguments, context) do
    case kind_of_session(pid) do
      :pipeline ->
        case RenamePlan.for_session(pid, context.tenant, context.actor) do
          :none ->
            commit(pid, participant_id, arguments, context, nil)

          {:ok, edited, changes, items} ->
            answer_affected(pid, participant_id, arguments, context, {edited, changes, items})

          {:error, message} ->
            {:error, message}
        end

      _test ->
        commit(pid, participant_id, arguments, context, nil)
    end
  end

  defp kind_of_session(pid) do
    case Session.snapshot(pid) do
      %{kind: kind} when kind in [:pipeline, "pipeline"] -> :pipeline
      _other -> :other
    end
  end

  defp answer_affected(pid, participant_id, arguments, context, {edited, changes, items} = plan) do
    case chosen(arguments[:update], items) do
      :ask ->
        {:ok,
         jsonify(%{
           committed: false,
           renamed:
             Enum.map(changes, fn {kind, old, new} -> %{kind: kind, from: old, to: new} end),
           affected: Enum.map(items, &affected_json(&1, changes)),
           notes: RenamePlan.general_notes(edited, changes),
           next:
             ~s|Commit again with update: "all", "none" or the ids of the pipelines to update in the same save.|
         })}

      {:error, message} ->
        {:error, message}

      yes ->
        carry? = arguments[:carry_into_drafts] != false

        choices =
          Map.new(items, fn item ->
            {RenameApply.key(item), %{update?: RenameApply.key(item) in yes, carry?: carry?}}
          end)

        writes = RenameApply.rename_writes(items, choices, edited, changes, context.actor)

        commit(pid, participant_id, arguments, context, {plan, choices, writes})
    end
  end

  defp chosen(nil, _items), do: :ask
  defp chosen("all", items), do: Enum.map(items, &RenameApply.key/1)
  defp chosen("none", _items), do: []

  defp chosen(ids, items) when is_binary(ids) do
    asked = ids |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    known = Enum.map(items, &RenameApply.key/1)

    case asked -- known do
      [] -> asked
      unknown -> {:error, "Not affected by this rename: #{Enum.join(unknown, ", ")}"}
    end
  end

  defp affected_json(item, changes) do
    new_names = Map.new(changes, fn {kind, old, new} -> {{kind, old}, new} end)

    places = fn sites, where ->
      Enum.map(
        sites,
        &%{
          in: where,
          step: &1.node,
          kind: &1.kind,
          role: &1.role,
          name: &1.name,
          becomes: new_names[{&1.kind, &1.name}]
        }
      )
    end

    %{
      id: RenameApply.key(item),
      name: item.name,
      places:
        places.((item.stored && item.stored.sites) || [], "saved") ++
          places.((item.draft && item.draft.sites) || [], "draft"),
      editing: item.draft && (item.draft.editing || []),
      notes: item.notes
    }
  end

  defp commit(pid, participant_id, arguments, context, renaming) do
    close = arguments[:close] == true
    writes = if renaming, do: elem(renaming, 2), else: []

    case Session.commit(pid, participant_id, close: close, with: writes) do
      {:ok, info} ->
        info =
          case renaming do
            {{_edited, changes, items}, choices, _writes} ->
              RenameApply.settled(info, items, choices, changes)

            nil ->
              info
          end

        {:ok, jsonify(Map.put(info, :committed, true))}

      {:error, {:base_moved, info}} ->
        {:ok, jsonify(%{committed: false, base_moved: base_moved(context.tenant, pid, info)})}

      {:error, {:with, index, reason}} ->
        ErrorLog.log("commit editing session", {:refused, index, reason})

        {:ok, jsonify(%{committed: false, refused: refused(renaming, index, reason)})}

      {:error, reason} ->
        session_error("commit editing session", reason)
    end
  end

  defp refused({{_edited, _changes, items}, choices, _writes}, index, reason) do
    item =
      items
      |> Enum.filter(&match?(%{update?: true}, Map.get(choices, RenameApply.key(&1))))
      |> Enum.at(index)

    %{
      id: item && RenameApply.key(item),
      name: item && item.name,
      message: refusal_text(reason),
      next: "Nothing was saved. Commit again without this pipeline, or fix it first."
    }
  end

  defp refusal_text({:pipeline, _id, error}), do: Alternera.ErrorMessage.human(error)
  defp refusal_text({:draft, _id, _error}), do: "its draft changed meanwhile"
  defp refusal_text(other), do: inspect(other)

  defp with_session(context, token, operation, fun) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, pid, participant_id} <- resolve(token, tenant_id, context.actor, operation) do
      try do
        fun.(pid, participant_id)
      catch
        # A slow call (a save) may still finish: rejoining as if the session
        # were gone could redo work it has already stored.
        :exit, {:timeout, _call} = reason ->
          ErrorLog.log(operation, {:session_timeout, reason})
          busy()

        :exit, reason ->
          ErrorLog.log(operation, {:session_exit, reason})
          gone()
      end
    end
  end

  # The session behind the token, when it runs and still has the participant,
  # and the caller is who joined as it.
  defp resolve(token, tenant_id, actor, operation) do
    with {:ok, {^tenant_id, _kind, _id} = key, participant_id} <- ParticipantToken.decode(token),
         pid when is_pid(pid) <- Sessions.lookup(key),
         true <- held_by?(pid, participant_id, actor) do
      {:ok, pid, participant_id}
    else
      _ ->
        ErrorLog.log(operation, :editing_session_gone)
        gone()
    end
  end

  defp held_by?(pid, participant_id, actor) do
    Session.held_by?(pid, participant_id, actor)
  catch
    :exit, _ -> false
  end

  defp busy do
    {:error,
     "editing_session_busy: the session did not answer in time and may still finish the " <>
       "call. Call get_editing_changes with your token to see whether it landed before you " <>
       "retry"}
  end

  defp gone do
    {:error,
     "editing_session_gone: the session or your place in it is gone (left, idle too long, or " <>
       "closed). Call join_editing_session again"}
  end

  defp session_error(operation, reason) do
    ErrorLog.log(operation, reason)

    case reason do
      :rate_limited ->
        {:error, "rate_limited: more than 20 calls a second; slow down"}

      :too_many ->
        {:error, "too_many: at most 100 operations in one call"}

      reason when reason in [:not_joined, :unknown] ->
        gone()

      :watching ->
        {:error, "watching: you joined with watch: true; join again to edit"}

      :denied ->
        {:error, "denied: this API key may not edit this document"}

      %{__exception__: true} = error ->
        {:error, "validation: #{Exception.message(error)}"}

      other ->
        {:error, "#{operation} failed: #{inspect(other)}"}
    end
  end

  # What the outside save did: the version row's changes.
  defp base_moved(tenant_id, pid, info) do
    kind = pid |> Session.snapshot() |> Map.fetch!(:kind)

    diff =
      with id when not is_nil(id) <- Map.get(info, :version_id),
           {:ok, version} <-
             Ash.get(Kind.module(kind).version_resource(), id,
               authorize?: false,
               tenant: tenant_id
             ) do
        version.changes
      else
        nil ->
          nil

        {:error, error} ->
          ErrorLog.log("read the version behind base_moved", error)
          nil
      end

    Map.put(info, :diff, diff)
  end

  defp tenant(%{tenant: tenant_id}) when is_binary(tenant_id), do: {:ok, tenant_id}
  defp tenant(_context), do: {:error, "No tenant selected; use switch_tenant first"}

  defp check_kind(kind) when kind in [nil, "pipeline"], do: {:ok, :pipeline}
  defp check_kind("test"), do: {:ok, :test}
  defp check_kind("api_definition"), do: {:ok, :api_definition}

  defp check_kind(kind),
    do:
      {:error,
       ~s|Unsupported kind #{inspect(kind)}; "pipeline", "test" or "api_definition" | <>
         "can be edited together"}

  # The tools stay while either feature is on, so each kind is asked.
  defp feature_on(tenant_id, kind) do
    feature = if kind == :test, do: :tests, else: :pipelines

    if Alternera.TenantFeatures.off?(tenant_id, feature),
      do: {:error, "#{Alternera.TenantFeatures.get(feature).name} is turned off for this tenant"},
      else: :ok
  end

  defp list_kinds(nil), do: {:ok, [:pipeline, :test, :api_definition]}

  defp list_kinds(kind) do
    with {:ok, kind} <- check_kind(kind), do: {:ok, [kind]}
  end

  defp editor_roles(:pipeline), do: "it needs the tenant_admin or developer role"
  defp editor_roles(:test), do: "it needs the tenant_admin or developer role"
  defp editor_roles(:api_definition), do: "it needs the tenant_admin or developer role"

  # A test's body over 64 KiB is left out of results (the draft keeps it).
  defp cut_bodies(%{document: %{} = document} = result, :test),
    do: %{result | document: cut_document(document)}

  defp cut_bodies(result, _kind), do: result

  defp cut_document(document) do
    Enum.reduce(@body_fields, document, fn field, doc ->
      case doc[field] do
        body when is_binary(body) and byte_size(body) > @body_cut ->
          Map.put(doc, field, %{"truncated" => true, "size" => byte_size(body)})

        _ ->
          doc
      end
    end)
  end

  # ── JSON-safe results ───────────────────────────────────────────────────

  defp jsonify(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp jsonify(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp jsonify(%Date{} = value), do: Date.to_iso8601(value)
  defp jsonify(%Decimal{} = value), do: Decimal.to_string(value)
  defp jsonify(%{__struct__: _} = value), do: value |> Map.from_struct() |> jsonify()
  defp jsonify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), jsonify(v)} end)
  defp jsonify(list) when is_list(list), do: Enum.map(list, &jsonify/1)
  defp jsonify({:invalid, message}), do: %{"invalid" => jsonify(message)}
  defp jsonify({:editor_cap, names}), do: %{"editor_cap" => jsonify(names)}
  defp jsonify(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonify()
  defp jsonify(value) when is_nil(value) or is_boolean(value), do: value
  defp jsonify(value) when is_atom(value), do: Atom.to_string(value)
  defp jsonify(value) when is_pid(value) or is_reference(value), do: inspect(value)
  defp jsonify(value), do: value
end
