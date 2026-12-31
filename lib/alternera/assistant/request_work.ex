defmodule Alternera.Assistant.RequestWork do
  @moduledoc """
  Which request an assistant conversation works on, and what follows from
  it: a change to a pipeline goes to that request's draft of it
  (`Pipelines.RequestDraft`), never by default to the pipeline itself or to
  the unsaved edits people share in the open editor (`Editing.Session`).

  The request is the one whose page the running turn was sent from
  (`put_page/2`, by the conversation's server as the turn starts), else the
  one the conversation was started or first used on
  (`Conversation.intake_id`). One that is built or declined counts only
  while its own page is where the user is: elsewhere the conversation has
  left it behind.

  `refusal/3` is the rule, decided from the call and not from the prompt.
  The tools ask it (`Mcp.PipelineTextTools`, `Mcp.EditingTools`,
  `Mcp.PipelinesTools` and the others that write a pipeline or its tests),
  and the conversation's server asks it before it shows a card, so that
  nobody is asked to allow a call that is refused anyway. Its text names
  the next call with the ids filled in, since a small model follows that
  where it does not follow a rule. `pipeline_itself: true` in the call, for
  a person who asked for the pipeline itself, lets it through; the server
  then always shows the card (`always_asks?/3`).

  An own alert rule about a pipeline the request changes is changed in the
  request draft too (`Alerts.DraftRules`), and there `pipeline_itself` lets
  nothing through: a person makes a rule live.

  That card is enforced where the call arrives, not left to the agent:
  `Plugs.McpNormalizeInput` runs such a call only when the person allowed that
  very call (`person_allowed/3`, `Permissions.take/3`).

  A key that is no conversation's works on no request here: an external
  client names one with `request`, or changes the pipeline as before.
  """

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Alerts.Settings
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.Permissions
  alias Alternera.Editing.ParticipantToken
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.Validations.NotByAssistant
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor
  alias Alternera.Work.RequestFlow

  @typedoc "The request a conversation works on."
  @type request :: %{
          id: String.t(),
          title: String.t(),
          status: atom(),
          open?: boolean(),
          tenant_id: String.t()
        }

  @text_tools ~w(save_pipeline_text update_pipeline)
  @many_tools ~w(save_pipeline_changes apply_api_definition_drift_fixes
                 create_pipeline_tests_from_traffic)
  @edit_tools ~w(apply_editing_ops apply_editing_text commit_editing_session)
  @test_tools ~w(update_pipeline_test delete_pipeline_test accept_pipeline_test_result
                 ignore_pipeline_test_field)
  @answer_tools ~w(update_pipeline_test_answer ignore_pipeline_test_update_field)
  @rule_tools ~w(save_own_alert_rule own_alert_rules)
  # `switch_migration` decides who answers clients, `start_simulation` sends a load.
  @moves ~w(discard_pipeline_draft submit_request change_request_status switch_migration
            start_simulation)
  # What changes which pipelines there are or serve traffic, past any draft.
  @live_tools ~w(create_pipeline_release activate_pipeline_release discard_pipeline_release
                 set_pipeline_release_control delete_pipeline create_pipeline_from_exchange
                 activate_compiled_pipelines deactivate_compiled_pipelines)

  @doc "What the tools say of their `pipeline_itself` argument."
  @spec itself_argument() :: String.t()
  def itself_argument,
    do: "true only if the user asked for the pipeline itself, not the request draft"

  @doc "The tools that take `pipeline_itself`: those `refusal/3` may refuse."
  @spec guarded_tools() :: [String.t()]
  def guarded_tools,
    do:
      @text_tools ++
        @many_tools ++
        @edit_tools ++
        @test_tools ++ @answer_tools ++ ~w(join_editing_session create_pipeline_test)

  # ── which request ───────────────────────────────────────────────────────

  @doc """
  Notes the request whose page a turn is sent from (nil: another page),
  called by the conversation's own server.
  """
  @spec put_page(String.t(), String.t() | nil) :: :ok
  def put_page(conversation_id, intake_id), do: Conversations.put_page(conversation_id, intake_id)

  @doc """
  The request the conversation of `actor`'s key works on, or nil: for a key
  that is no conversation's, and for a conversation on none. An error when
  it cannot be read, so that a write is refused rather than sent to the
  wrong place.
  """
  @spec current(term()) :: {:ok, request() | nil} | {:error, String.t()}
  def current(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) -> of_conversation(id)
      _other_key -> {:ok, nil}
    end
  end

  @doc "`current/1` for the conversation itself."
  @spec of_conversation(String.t()) :: {:ok, request() | nil} | {:error, String.t()}
  def of_conversation(conversation_id) do
    page = Conversations.page(conversation_id)

    case Ash.get(Conversation, conversation_id, authorize?: false, not_found_error?: false) do
      {:ok, %{tenant_id: tenant_id} = conversation} when is_binary(tenant_id) ->
        read(page, conversation.intake_id, tenant_id)

      # A key whose conversation is gone, or that has no tenant yet.
      {:ok, _none} ->
        {:ok, nil}

      {:error, error} ->
        unread("conversation #{conversation_id}", error)
    end
  end

  # The page's request first; one of another tenant is not found, and the
  # conversation's own stands.
  defp read(nil, own, tenant_id), do: own |> request(tenant_id) |> open_only()

  defp read(page, own, tenant_id) do
    case request(page, tenant_id) do
      {:ok, nil} -> read(nil, own, tenant_id)
      found -> found
    end
  end

  defp open_only({:ok, %{open?: false}}), do: {:ok, nil}
  defp open_only(result), do: result

  defp request(nil, _tenant_id), do: {:ok, nil}

  # As the system: which request it is decides where a write goes, whatever
  # the user may read; the tools read and write it as the user.
  defp request(id, tenant_id) do
    case Ash.get(Intake, id, tenant: tenant_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, intake} ->
        {:ok,
         %{
           id: to_string(intake.id),
           title: intake.title,
           status: intake.status,
           open?: intake.status in Flow.open(),
           tenant_id: tenant_id
         }}

      {:error, error} ->
        unread("request #{id}", error)
    end
  end

  defp unread(what, error) do
    Logger.error("[Assistant] #{what} not read for where a change goes: #{inspect(error)}")

    {:error,
     "Nothing was changed: which request this conversation works on could not be read. Try again."}
  end

  @doc """
  What `list_editing_sessions` says beside its list: these are unsaved edits,
  and for a conversation on a request where its own changes go. Nil for any
  other caller.
  """
  @spec sessions_note(term()) :: String.t() | nil
  def sessions_note(actor) do
    case current(actor) do
      {:ok, %{open?: true} = request} ->
        "These are the unsaved edits people have in the open editor, not the request drafts of " <>
          "#{inspect(request.title)}. Do not join them for the request: read its request draft " <>
          "with get_pipeline_text " <>
          Jason.encode!(%{request: request.id, pipeline_id: "<the pipeline's id>"}) <>
          " and save it with save_pipeline_text and the same two ids."

      # None, closed, or unread (logged).
      _none ->
        nil
    end
  end

  # ── the rule ────────────────────────────────────────────────────────────

  @doc """
  Why `tool` called with `args` (atom or string keys) is refused in a
  conversation that works on `request`: the text for the model, or nil when
  the call may go on.
  """
  @spec refusal(request() | nil, atom() | String.t(), map()) :: String.t() | nil
  def refusal(nil, _tool, _args), do: nil

  def refusal(request, tool, args) do
    tool = to_string(tool)
    if itself?(args) and tool not in @rule_tools, do: nil, else: refuse(request, tool, args)
  end

  @doc """
  `refusal/3` for the caller of a tool: `:ok`, or the refusal as an error,
  logged.
  """
  @spec check(atom(), map(), map()) :: :ok | {:error, String.t()}
  def check(tool, args, context) do
    with {:ok, request} <- current(Map.get(context, :actor)) do
      case refusal(request, tool, args) do
        nil ->
          :ok

        message ->
          Logger.warning("[Assistant] #{tool} refused on request #{request.id}: #{message}")
          {:error, message}
      end
    end
  end

  @doc """
  Whether a call the user must see goes to a card whatever they allowed
  before: a discard of a request's draft, a request submitted or moved,
  a migration switched (who answers clients), a failure of one decided,
  a simulation started,
  drafts started without a reviewed plan, a draft changed before its tests
  are agreed on, and, while the conversation works
  on `request`, a change of the pipeline itself, a new pipeline, a pipeline
  deleted and anything about its releases.
  """
  @spec always_asks?(request() | nil, String.t(), map()) :: boolean()
  def always_asks?(_request, tool, _args)
      when tool in @moves,
      do: true

  def always_asks?(_request, "create_pipeline_draft", args),
    do: true?(get(args, :without_plan))

  # A failure clients would get is accepted by a person, not by a grant.
  def always_asks?(_request, "decide_migration_differences", args),
    do: true?(get(args, :confirm_failure))

  def always_asks?(work, "save_pipeline_text", args) do
    without_agreed_tests?(args) or
      (work != nil and (itself?(args) or new_pipeline?("save_pipeline_text", args)))
  end

  def always_asks?(nil, _tool, _args), do: false
  def always_asks?(_request, tool, _args) when tool in @live_tools, do: true

  def always_asks?(_request, tool, args),
    do: tool in guarded_tools() and (itself?(args) or new_pipeline?(tool, args))

  # A save `refusal/3` lets through without `pipeline_itself` and that names
  # no request: a pipeline that is not there yet.
  defp new_pipeline?(tool, args) when tool in @text_tools,
    do: get(args, :request) in [nil, ""]

  defp new_pipeline?("commit_editing_session", args),
    do: match?({:ok, {_tenant_id, :pipeline, _id}}, ParticipantToken.document(get(args, :token)))

  defp new_pipeline?(_tool, _args), do: false

  @doc """
  Whether the person allowed this call of `tool` by the conversation, asked
  where the call arrives: `:not_asked` for a call that needs no such word,
  `:allowed` once for each card they allowed (it is used up here), else the
  refusal.
  """
  @spec person_allowed(String.t(), String.t(), map()) ::
          :not_asked | :allowed | {:error, String.t()}
  def person_allowed(conversation_id, tool, args) do
    with true <-
           tool in [
             "create_pipeline_draft",
             "decide_migration_differences" | @moves ++ @live_tools ++ guarded_tools()
           ],
         {:ok, work} <- of_conversation(conversation_id),
         true <- always_asks?(work, tool, args) do
      if Permissions.take(conversation_id, tool, args) do
        :allowed
      else
        Logger.warning(
          "[Assistant] conversation #{conversation_id}: #{tool} refused, the user was not asked"
        )

        {:error,
         "Nothing was done: the user has not allowed this call. They are asked about it " <>
           "each time, in the assistant sidebar."}
      end
    else
      false -> :not_asked
      {:error, message} -> {:error, message}
    end
  end

  @doc "Whether a call says that the person asked to change a draft before its tests are agreed on."
  @spec without_agreed_tests?(map()) :: boolean()
  def without_agreed_tests?(args), do: true?(get(args, :without_agreed_tests))

  @doc "Whether a call says that the person asked for the pipeline itself."
  @spec itself?(map()) :: boolean()
  def itself?(args), do: true?(get(args, :pipeline_itself))

  # Every spelling the tools' boolean arguments take for true
  # (`Ecto.Type.cast/2`): one missed here would run without the question.
  defp true?(value), do: value in [true, "true", "1"]

  @doc """
  The refusal of a `change_request_status` that is a person's step, so that
  nobody is asked to allow it; nil for any other call, and for a request
  that cannot be read (logged): the tool says so.
  """
  @spec persons_step(String.t(), map(), term(), String.t()) :: String.t() | nil
  def persons_step("change_request_status", args, user, tenant_id) do
    with "in_progress" <- to_string(get(args, :to)),
         id when is_binary(id) <- get(args, :request),
         {:ok, %Intake{status: status}} when status != :approved <-
           Submissions.get(tenant_id, user, id) do
      "The request is #{Flow.label(status)}: only an approved one can be started."
    else
      other when is_binary(other) -> NotByAssistant.refusal()
      _approved_or_unread -> nil
    end
  end

  def persons_step(_tool, _args, _user, _tenant_id), do: nil

  @doc """
  Why the assistant starts no draft of `intake` yet, or nil once it is
  approved and a person reviewed its plan as it is now. `Mcp.RequestDrafts`
  refuses with it.
  """
  @spec plan_first(Intake.t(), term()) :: String.t() | nil
  def plan_first(intake, user) do
    cond do
      match?({:reviewed, _check}, RequestFlow.plan_state(intake, user)) ->
        nil

      intake.status in [:draft, :submitted] ->
        "The request is #{Flow.label(intake.status)}: it is approved, then planned, before " <>
          "its drafts are started."

      # A person chose to go on without it.
      Plan.review_skipped?(intake) ->
        nil

      Plan.text(intake) == nil ->
        ~s|Write it with plan_request {"request": "#{intake.id}", "decisions": <the plan>}, | <>
          "then stop and ask the user to review it on the request's page, under Plan."

      true ->
        "It is not reviewed as it is now: stop, and ask the user to read it on the request's " <>
          "page, under Plan, and press The plan looks right."
    end
  end

  @doc "`plan_first/2` as the refusal of a call that would start a draft."
  @spec no_draft_yet(String.t()) :: String.t()
  def no_draft_yet(why),
    do:
      "Nothing was started: the plan comes first. " <>
        why <>
        " Only when the user says in words to go on without that: create_pipeline_draft with " <>
        "without_plan: true."

  @doc """
  The refusal of a `save_pipeline_text` that would start a request's draft
  before its plan is reviewed, so that no card is shown for it; nil for any
  other call, and where something cannot be read (logged): the tool decides.
  """
  @spec unplanned(String.t(), map(), term(), String.t()) :: String.t() | nil
  def unplanned("save_pipeline_text", args, user, tenant_id) do
    with id when is_binary(id) and id != "" <- get(args, :request),
         false <- itself?(args),
         %{id: pipeline_id} <- pipeline(%{tenant_id: tenant_id}, args),
         {:ok, %Intake{} = intake} <- Submissions.get(tenant_id, user, id),
         {:error, :not_found} <- Drafts.fetch(id, pipeline_id, user, tenant_id),
         why when is_binary(why) <- plan_first(intake, user) do
      no_draft_yet(why)
    else
      _other -> nil
    end
  end

  def unplanned(_tool, _args, _user, _tenant_id), do: nil

  @doc """
  Why the assistant does not change the text of `intake`'s drafts yet, with
  the call that comes first, or nil once every scenario the request changes
  has tests (or a note) a person agreed on as they are now
  (`Intakes.TestAgreements`), and for a request that has none or is not
  under that rule. Whether the tests pass is not asked.
  `Mcp.RequestDrafts` refuses with it.
  """
  @spec tests_first(Intake.t()) :: String.t() | nil
  def tests_first(intake) do
    if TestAgreements.applies?(intake) do
      case ScenarioChanges.judged(intake) do
        {:ok, entries, _tests} ->
          entries |> Enum.filter(&not_agreed?(&1.standing)) |> no_change_yet(intake)

        # Logged by `judged/1`.
        {:error, _error} ->
          "Nothing was saved: whether the request's tests are agreed on could not be read. " <>
            "Try again."
      end
    end
  end

  defp not_agreed?(standing),
    do: standing in [:no_test, :question] or TestAgreements.to_agree?(standing)

  defp no_change_yet([], _intake), do: nil

  defp no_change_yet(entries, intake) do
    by = Enum.group_by(entries, & &1.standing)

    next =
      cond do
        by[:question] ->
          "A scenario has an open question: stop, and ask the user to answer it. " <>
            listed(by[:question])

        by[:no_test] ->
          "Write a test for each scenario that has none, with save_pipeline_text and the same " <>
            "ids, tests and no text, then name it on its scenario: plan_request " <>
            ~s|{"request": "#{intake.id}", "scenarios": [{"id": <scenario id>, "tests": | <>
            "[<test id>]}]}. " <> listed(by[:no_test])

        true ->
          "Stop, tell the user what each test sends and checks, and ask them to agree on the " <>
            "request's page that the tests are right. " <> listed(entries)
      end

    "Nothing was saved: the tests come before the change, and a person agrees on them. " <>
      next <>
      " Only when the user says in words to change the draft before that: send the same call " <>
      "with without_agreed_tests: true."
  end

  defp listed(entries),
    do: "It is about: " <> Enum.map_join(entries, "; ", &"#{inspect(&1.text)} (#{&1.id})") <> "."

  @doc """
  The refusal of a `save_pipeline_text` that would change a request's draft
  before its tests are agreed on, so that no card is shown for it; nil for
  any other call, and where the request cannot be read: the tool decides.
  """
  @spec untested(String.t(), map(), term(), String.t()) :: String.t() | nil
  def untested("save_pipeline_text", args, user, tenant_id) do
    with id when is_binary(id) and id != "" <- get(args, :request),
         text when text not in [nil, ""] <- get(args, :text),
         false <- itself?(args) or without_agreed_tests?(args),
         {:ok, %Intake{} = intake} <- Submissions.get(tenant_id, user, id) do
      tests_first(intake)
    else
      _other -> nil
    end
  end

  def untested(_tool, _args, _user, _tenant_id), do: nil

  defp refuse(request, tool, args) when tool in @text_tools do
    # A new pipeline has no draft a request could hold.
    if get(args, :request) in [nil, ""] do
      with %{} = pipeline <- pipeline(request, args),
           do: "Nothing was saved. " <> to_draft(request, pipeline) <> itself(tool)
    end
  end

  defp refuse(request, tool, _args) when tool in @many_tools do
    "Nothing was saved. " <>
      works_on(request) <>
      " #{tool} changes the pipelines themselves. " <>
      if(request.open?,
        do:
          "Instead, for each pipeline to change, call save_pipeline_text " <>
            call(request, %{id: "<the pipeline's id>"}) <> ".",
        else: closed(request)
      ) <> itself(tool)
  end

  defp refuse(request, "join_editing_session", args) do
    kind = get(args, :kind) || "pipeline"
    id = get(args, :document_id)

    if kind == "pipeline" and get(args, :watch) != true and saved?(id) do
      pipeline = pipeline(request, %{pipeline_id: id}) || %{id: id, name: nil}
      open_editor("joined", request, pipeline) <> itself("join_editing_session")
    end
  end

  defp refuse(request, tool, args) when tool in @edit_tools do
    case ParticipantToken.document(get(args, :token)) do
      {:ok, {_tenant_id, :pipeline, id}} ->
        if saved?(id) do
          pipeline = pipeline(request, %{pipeline_id: id}) || %{id: id, name: nil}
          open_editor("changed", request, pipeline) <> itself(tool)
        end

      _other ->
        nil
    end
  end

  defp refuse(request, "create_pipeline_test", args) do
    pipeline =
      pipeline(request, args) || %{id: "<the pipeline's id>", name: nil}

    "Nothing was saved. " <>
      works_on(request) <>
      " A test for it goes in the request draft. " <>
      if(request.open?,
        do:
          "Call save_pipeline_text " <>
            tests_call(request, pipeline, "exchange: #{get(args, :exchange_id)}") <>
            " to write the test, from that exchange or by hand.",
        else: closed(request)
      ) <> itself("create_pipeline_test")
  end

  defp refuse(request, tool, args) when tool in @test_tools do
    case Drafts.of_test(to_string(get(args, :id)), request.tenant_id) do
      # A request's own test, or no test: the tool says so.
      {:ok, %{request_draft_id: id}} when is_binary(id) -> nil
      {:ok, nil} -> nil
      {:ok, %{pipeline_id: id}} -> own_test(request, tool, %{id: id, name: nil})
      {:error, _logged} -> own_test(request, tool, %{id: "<the pipeline's id>", name: nil})
    end
  end

  defp refuse(request, tool, _args) when tool in @answer_tools,
    do: own_test(request, tool, %{id: "<the pipeline's id>", name: nil})

  # A rule named by a request, or only listed, is the draft's or stays.
  defp refuse(request, tool, args) when tool in @rule_tools do
    with true <- get(args, :request) in [nil, ""],
         true <- tool == "save_own_alert_rule" or get(args, :delete) not in [nil, ""],
         [_ | _] = ids <- rule_pipelines(request, args),
         %{} = pipeline <- changed_by(request, ids) do
      "Nothing was changed. " <>
        works_on(request) <>
        " An alert rule about #{named(pipeline)} changes in its request draft and goes live " <>
        "with it. " <>
        if(request.open?,
          do:
            "Call #{tool} again with the same arguments and " <>
              Jason.encode!(%{request: request.id, pipeline_id: pipeline.id}) <> ".",
          else: closed(request)
        )
    else
      _none -> nil
    end
  end

  defp refuse(_request, _tool, _args), do: nil

  # The pipelines the rule is about, as it is saved and as the call makes it.
  defp rule_pipelines(request, args) do
    id = Enum.find([get(args, :id), get(args, :delete)], &(&1 not in [nil, ""]))

    saved =
      with id when id != nil <- id,
           {:ok, %{} = rule} <- Settings.own_rule(request.tenant_id, SystemActor.new(), id) do
        [rule.made_by, if(rule.scope == :pipeline, do: rule.ref)]
      else
        # None, or unread (logged): the tool says so.
        _none -> []
      end

    [get(args, :made_by), if(get(args, :scope) == "pipeline", do: get(args, :ref)) | saved]
    |> Enum.filter(&match?({:ok, _uuid}, Ecto.UUID.cast(&1)))
    |> Enum.uniq()
  end

  # The first of the pipelines `ids` that the request drafts or is about.
  defp changed_by(request, ids) do
    opts = [tenant: request.tenant_id, authorize?: false]

    with {:ok, intake} <-
           Ash.get(Intake, request.id, [load: [:intake_type_version, :links]] ++ opts),
         {:ok, drafts} <- Drafts.for_request(intake, SystemActor.new()) do
      held = Enum.map(drafts, &{&1.pipeline.id, &1.pipeline.name})

      Enum.find_value(held ++ Drafts.wanted(intake, Submissions.resolve_links(intake)), fn
        {id, name} -> if id in ids, do: %{id: id, name: name}
      end)
    else
      {:error, error} ->
        Logger.error(
          "[Assistant] what request #{request.id} changes was not read: #{inspect(error)}"
        )

        # Not known to be another pipeline's: the draft refuses one it is not.
        %{id: hd(ids), name: nil}
    end
  end

  defp own_test(request, tool, pipeline) do
    "Nothing was changed. " <>
      works_on(request) <>
      " This test is the pipeline's own, not one of the request draft. " <>
      if(request.open?,
        do:
          "Write the request's test instead: call save_pipeline_text " <>
            tests_call(request, pipeline, "<the test, as get_pipeline_text shows one>") <> ".",
        else: closed(request)
      ) <> itself(tool)
  end

  defp open_editor(done, request, pipeline) do
    "Nothing was #{done}. " <>
      works_on(request) <>
      " join_editing_session and the tools after it change the unsaved edits people have in the " <>
      "open editor of #{named(pipeline)}, which is not the request draft. " <>
      if(request.open?,
        do:
          "Next, call get_pipeline_text " <>
            Jason.encode!(%{request: request.id, pipeline_id: pipeline.id}) <>
            ", change its text, and save it with save_pipeline_text " <>
            call(request, pipeline) <>
            ". To only read the unsaved edits, join with watch: true.",
        else: closed(request)
      )
  end

  defp to_draft(request, pipeline) do
    works_on(request) <>
      " A change to #{named(pipeline)} goes in its request draft. " <>
      if request.open?,
        do:
          "Call save_pipeline_text " <>
            call(request, pipeline) <>
            ". That saves the request draft, and starts it if there is none; the pipeline " <>
            "itself stays as it is.",
        else: closed(request)
  end

  defp works_on(request),
    do: "This conversation works on the request #{inspect(request.title)} (#{request.id})."

  defp closed(request),
    do:
      "The request is #{Flow.label(request.status)}, so its request drafts cannot be changed: " <>
        "tell the user."

  defp itself(tool),
    do:
      " Only when the user asked in a message to change the pipeline itself and not the request " <>
        "draft: call #{tool} again with pipeline_itself: true."

  defp named(%{name: name}) when is_binary(name), do: "the pipeline #{inspect(name)}"
  defp named(_pipeline), do: "the pipeline"

  # The arguments, written out so that they can be copied into the call.
  defp call(request, pipeline),
    do:
      ~s({"request": "#{request.id}", "pipeline_id": "#{pipeline.id}", ) <>
        ~s("text": <the whole text>, "tests": <the tests>, ) <>
        ~s("expected_updated_at": <the updated_at get_pipeline_text returned>})

  defp tests_call(request, pipeline, tests),
    do:
      ~s({"request": "#{request.id}", "pipeline_id": "#{pipeline.id}", ) <>
        ~s("tests": "- name: <what it proves>\\n  #{tests}"})

  defp saved?(id), do: is_binary(id) and id != "" and not String.starts_with?(id, "new:")

  defp pipeline(request, args) do
    case Enum.find([get(args, :pipeline_id), get(args, :pipeline)], &(&1 not in [nil, ""])) do
      nil -> nil
      wanted -> find(request.tenant_id, to_string(wanted))
    end
  end

  defp find(tenant_id, wanted) do
    Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        case Explore.find_pipeline(pipelines, wanted) do
          {:ok, pipeline} -> %{id: to_string(pipeline.id), name: pipeline.name}
          # The tool itself says that there is none.
          {:error, _none} -> nil
        end

      {:error, error} ->
        Logger.error("[Assistant] pipelines of #{tenant_id} not read: #{inspect(error)}")
        %{id: wanted, name: nil}
    end
  end

  # The server sees a call's JSON (string keys), a tool its arguments.
  defp get(args, key), do: Map.get(args, key, Map.get(args, Atom.to_string(key)))

  # ── what each turn is told ──────────────────────────────────────────────

  @doc """
  What the model is told about the request with every message: its id, that
  pipeline changes go to its request drafts, which there are, and the
  request's stage and steps in the page's words (`Work.RequestFlow`), each
  open one with the call that does it or whose it is. Read as `user`.
  `names?: false` leaves out what people in the tenant wrote (titles,
  names and the steps, which hold them), for a turn with file tools. Nil
  without a request.
  """
  @spec briefing(request() | nil, term(), keyword()) :: String.t() | nil
  def briefing(request, user, opts \\ [])
  def briefing(nil, _user, _opts), do: nil

  def briefing(request, user, opts) do
    names? = Keyword.get(opts, :names?, true)
    title = if names?, do: " #{inspect(request.title)}", else: ""

    head =
      "This conversation works on the request#{title} (request #{request.id}, " <>
        "status #{Flow.label(request.status)})."

    case Submissions.get(request.tenant_id, user, request.id) do
      {:ok, %Intake{} = intake} ->
        rules =
          if request.open?,
            do: [rule(), drafts(intake, user, names?)],
            else: ["It is closed: its request drafts cannot be changed."]

        Enum.join([Enum.join([head | rules], " ") | steps(intake, user, names?)], "\n")

      other ->
        Logger.warning(
          "[Assistant] request #{request.id} not read for its turn: #{inspect(other)}"
        )

        head <> " " <> rule() <> " Read it with get_request."
    end
  end

  defp rule,
    do:
      "Every pipeline change and test for it goes in the request's own draft of the pipeline " <>
        "(a request draft): read it with get_pipeline_text and save it with save_pipeline_text, " <>
        "both with request and pipeline_id. Never save the pipeline itself or offer to, and " <>
        "never join the unsaved edits in the open editor."

  # The steps hold names people gave, so a turn with file tools reads them
  # with get_request instead.
  defp steps(_intake, _user, false), do: ["get_request returns its steps: follow them in order."]

  defp steps(intake, user, true) do
    case RequestFlow.told(intake, user) do
      %{steps: [_ | _] = steps, stage: stage, stages: stages} ->
        at = Enum.find_index(stages, &(&1 == stage)) + 1

        [
          "The request's page shows these steps to the user. Stage #{at} of #{length(stages)}, " <>
            "#{stage} (#{Enum.join(stages, ", ")}):"
        ] ++
          Enum.map(steps, &step_line/1) ++
          [
            "When the user asks to build, start or go on: do the step marked next, say in a few " <>
              "words which step you are on, and go on to the following one by yourself in the " <>
              "same turn. Stop at a step that is a person's. When the user asks to see the " <>
              "steps, these are the steps they mean.",
            "Read the request's answers and scenarios before you ask for a fact such as a " <>
              "status or an error code: it is often there. Use a step's own setting (its " <>
              "retry, say) rather than building it from other steps. End by saying which step " <>
              "the request is on and what is left, never by offering to save the pipeline itself."
          ]

      # Nothing left, or unread (logged).
      _none ->
        []
    end
  end

  defp step_line(step) do
    how = if step.state == "done", do: nil, else: step[:how]
    who = if step[:who] == "a person", do: " (a person's)", else: ""
    says = if step[:says], do: " " <> step.says, else: ""

    "#{step.number}. [#{step.state}] #{step.step}#{who}." <>
      says <> if(how, do: " How: " <> how, else: "")
  end

  defp drafts(intake, user, names?) do
    case Drafts.for_request(intake, user) do
      {:ok, []} ->
        "It has no request draft yet" <> to_start(intake, user) <> known(intake, names?)

      {:ok, entries} ->
        "Its request drafts: " <> Enum.map_join(entries, "; ", &line(&1, names?)) <> "."

      {:error, _logged} ->
        "Its request drafts could not be read now; get_request lists them."
    end
  end

  defp to_start(intake, user) do
    case plan_first(intake, user) do
      nil ->
        ": create_pipeline_draft with request starts them, and so does save_pipeline_text " <>
          "with request and pipeline_id."

      _why ->
        ", and none is started before the request is approved and a person has reviewed its " <>
          "plan. When the user asks for the change or its tests before that, prepare nothing " <>
          "yet: say which step comes first and ask whether to take it or to go on without a " <>
          "reviewed plan. Only when they have said to go on without: create_pipeline_draft with " <>
          "without_plan: true, then save the tests, and the change after them."
    end
  end

  defp known(intake, names?) do
    case Drafts.wanted(intake, Submissions.resolve_links(intake)) do
      [] ->
        ""

      pipelines ->
        " Pipelines it is about: " <>
          Enum.map_join(pipelines, ", ", fn {id, name} -> pipeline_label(id, name, names?) end) <>
          "."
    end
  end

  defp line(entry, names?) do
    behind =
      case entry.behind do
        0 -> ""
        1 -> ", the pipeline was saved once since"
        n -> ", the pipeline was saved #{n} times since"
      end

    pipeline_label(entry.pipeline.id, entry.pipeline.name, names?) <> behind
  end

  defp pipeline_label(id, name, true), do: "#{inspect(name)} (pipeline_id = #{id})"
  defp pipeline_label(id, _name, false), do: "pipeline_id = #{id}"
end
