defmodule Alternera.Mcp.RequestDrafts do
  @moduledoc """
  A request's draft of a pipeline (`Pipelines.RequestDraft`, here always
  "request draft") through the pipeline text tools: `get_pipeline_text`,
  `check_pipeline_text`, `preview_pipeline` and `save_pipeline_text` with a
  `request`, and `create_pipeline_draft` and `discard_pipeline_draft`.

  `target/2` decides what a call is about and leaves it in the arguments
  as `:request_draft`: the request a `request` names, else, for a read in
  an assistant conversation, the request that conversation works on
  (`Assistant.RequestWork`). A call that says `pipeline_itself` is about the
  pipeline. The request is read as the caller, so another tenant's, or one
  the caller may not read, is not found.

  A save (`save/2`) starts the draft when the request holds none, linking
  the pipeline first when the request neither names nor links it
  (`Intakes.Drafts.take/3`), and only once everything it was given has been
  checked. It writes the draft through the resource's own `:update`: an
  open request, a tenant admin or a developer, the pipeline's save check,
  and the draft as it was read (`expected_updated_at`, which a text over an
  existing draft must give). The pipeline is never written.

  With a text, the request's tests must pass on it, as a pipeline's must
  when the pipeline is saved. Tests sent without a text are saved though
  they fail: a request's tests come before the change they prove. The
  assistant changes no text before a person agreed on those tests, unless
  they said to go on (`without_agreed_tests`, `RequestWork.tests_first/1`). The
  pipeline's own tests run on the draft too and are reported, but refuse
  nothing: the request may be there to change what they say. Every save then
  runs the tests as the request page does and stores the run, which is what
  counts as proof there. Whether a test is right is still a person's word
  (`Intakes.TestAgreements`), which nothing here gives.

  People may have the request draft open in the editor; a save that would
  leave their unsaved edits behind is refused as a pipeline's is
  (`Mcp.DraftGuard`).
  """

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Assistant.RequestWork
  alias Alternera.DataMasker
  alias Alternera.Editing.Document
  alias Alternera.Editing.Kinds
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Mcp.DraftGuard
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PipelineTestsText
  alias Alternera.Mcp.PipelineTextTools
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Plugins.Configuration.StepDefaults
  alias Alternera.TenantFeatures
  alias Alternera.Testing.PipelineTestApi
  alias Alternera.Testing.PipelineTests

  @typedoc """
  What a call on a request draft is about: the request, the draft it holds of
  the pipeline (nil for none yet), the pipeline as it is saved (`live`) and as
  the draft says (`pipeline`, the live one without a draft), and any draft of
  the request (`any`), which names it for a run on all of them.
  """
  @type target :: %{
          request: Intake.t(),
          entry: Drafts.entry() | nil,
          any: RequestDraft.t() | nil,
          live: Pipeline.t(),
          pipeline: Pipeline.t()
        }

  # ── what a call is about ────────────────────────────────────────────────

  @doc """
  `arguments` (with `pipeline_id` resolved, `PipelineTextTools.named/2`)
  with the request draft they are about under `:request_draft`, or as they
  came when they are about the pipeline.
  """
  @spec target(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def target(arguments, context) do
    itself? = RequestWork.itself?(arguments)

    cond do
      given?(arguments[:request]) and itself? ->
        {:error,
         "Give request for the request draft, or pipeline_itself for the pipeline itself, " <>
           "not both."}

      given?(arguments[:request]) ->
        named(arguments, arguments.request, context)

      itself? or not given?(arguments[:pipeline_id]) ->
        {:ok, arguments}

      true ->
        of_conversation(arguments, context)
    end
  end

  defp of_conversation(arguments, context) do
    with {:ok, %{} = work} <- RequestWork.current(Map.get(context, :actor)),
         :ok <- features_on(context.tenant),
         {:ok, %{request_draft: found} = targeted} <- named(arguments, work.id, context) do
      # A closed request that holds no draft of it has nothing to show.
      if found.entry || work.open?, do: {:ok, targeted}, else: {:ok, arguments}
    else
      {:ok, nil} -> {:ok, arguments}
      {:error, message} -> {:error, message}
    end
  end

  defp named(arguments, request_id, context) do
    with :ok <- features_on(context.tenant),
         :ok <- names_pipeline(arguments),
         {:ok, request} <- request(request_id, context),
         {:ok, live} <- PipelineTextTools.stored(arguments[:pipeline_id], context),
         {:ok, entries} <- entries(request, context) do
      entry = Enum.find(entries, &(&1.pipeline.id == to_string(live.id)))

      {:ok,
       Map.put(arguments, :request_draft, %{
         request: request,
         entry: entry,
         any: List.first(entries) && List.first(entries).draft,
         live: live,
         pipeline: if(entry, do: RequestDraft.pipeline(entry.draft, live), else: live)
       })}
    end
  end

  defp given?(value), do: value not in [nil, ""]

  defp names_pipeline(arguments) do
    if given?(arguments[:pipeline_id]),
      do: :ok,
      else:
        {:error,
         "Give pipeline_id (or pipeline, its name) beside request: a request has one draft " <>
           "of each pipeline it changes. A new pipeline has no request draft: save it without " <>
           "request."}
  end

  # The tools stay while Pipelines is on, so Requests is asked here, and
  # Pipelines for the two tools that go with Requests.
  defp features_on(tenant_id) do
    case Enum.find([:requests, :pipelines], &TenantFeatures.off?(tenant_id, &1)) do
      nil ->
        :ok

      feature ->
        {:error, "#{TenantFeatures.get(feature).name} is turned off for this tenant"}
    end
  end

  defp request(id, context) do
    case Submissions.get(context.tenant, Map.get(context, :actor), id) do
      {:ok, %Intake{} = request} ->
        {:ok, request}

      {:ok, nil} ->
        {:error, "Request not found: #{id}"}

      {:error, error} ->
        ErrorLog.log("read request #{id} for its draft", error)
        {:error, "Request not found: #{id}"}
    end
  end

  defp entries(request, context) do
    case Drafts.for_request(request, Map.get(context, :actor)) do
      {:ok, entries} -> {:ok, entries}
      # Logged by `for_request/2`.
      {:error, _error} -> {:error, "The request's drafts could not be read. Try again."}
    end
  end

  # ── reading ─────────────────────────────────────────────────────────────

  @doc "The request's own tests of the pipeline, `[]` without a draft."
  @spec tests(target(), map()) :: {:ok, [map()]} | {:error, term()}
  def tests(%{entry: nil}, _context), do: {:ok, []}

  def tests(%{entry: %{draft: draft}}, context),
    do: PipelineTestApi.request_draft_tests(draft, context)

  @doc "The tenant's pipelines with every draft of the request in place, as its tests run them."
  @spec pipelines(target(), map()) :: [map()]
  def pipelines(%{any: any}, context), do: PipelineTests.tenant_pipelines(context.tenant, any)

  @doc """
  `get_pipeline_text`'s result on a request draft: whose draft it is, how
  far behind, what the save check says of it, the pipeline's own tests, and
  the call that saves it.
  """
  @spec shown(map(), target(), map()) :: map()
  def shown(result, target, context) do
    result
    |> Map.put(:request_draft, summary(target))
    |> put_own_tests(target, context)
    |> put_errors(target, context)
    |> Map.update(:note, shown_note(target), &(shown_note(target) <> " " <> &1))
  end

  defp summary(%{entry: nil} = target), do: Map.put(whose(target), :started, false)

  defp summary(%{entry: entry} = target) do
    Map.merge(whose(target), %{
      started: true,
      behind: entry.behind,
      updated_at: entry.draft.updated_at,
      saved_by: entry.draft.saved_by_name,
      saved_at: entry.draft.saved_at
    })
  end

  defp whose(%{request: request}),
    do: %{
      request: request.id,
      request_title: request.title,
      status: request.status,
      open: open?(request)
    }

  defp shown_note(%{entry: nil} = target) do
    "The request #{inspect(target.request.title)} has no request draft of this pipeline yet: " <>
      "this is the pipeline's text." <>
      if(open?(target.request),
        do:
          " save_pipeline_text with #{ids(target)} starts the request draft and saves it " <>
            "there; the pipeline stays as it is.",
        else: closed(target.request)
      )
  end

  defp shown_note(%{entry: entry} = target) do
    "This is the request draft of the pipeline #{inspect(entry.pipeline.name)}, held by the " <>
      "request #{inspect(target.request.title)}, not the pipeline itself." <>
      if(open?(target.request),
        do:
          " Save it with save_pipeline_text, #{ids(target)} and expected_updated_at " <>
            "#{DateTime.to_iso8601(entry.draft.updated_at)}.",
        else: closed(target.request)
      ) <> behind_note(entry.behind)
  end

  defp behind_note(0), do: ""

  defp behind_note(behind),
    do:
      " The pipeline was saved #{times(behind)} since the draft was taken: tell the user, who " <>
        "brings it up to date on the request's page."

  defp times(1), do: "once"
  defp times(n), do: "#{n} times"

  defp ids(target), do: "request #{target.request.id} and pipeline_id #{target.live.id}"

  defp closed(request),
    do: " The request is #{Flow.label(request.status)}, so its drafts cannot be changed."

  defp put_own_tests(result, target, context) do
    case PipelineTestApi.pipeline_tests(to_string(target.live.id), context) do
      {:ok, []} ->
        result

      {:ok, tests} ->
        Map.put(result, :pipeline_tests, PipelineTestsText.render(tests, context))

      {:error, error} ->
        ErrorLog.log("read the tests of pipeline #{target.live.id} for a request draft", error)
        result
    end
  end

  # What a save of the draft as it stands would be refused for: a schema
  # or a called pipeline gone since. Nothing for a draft that would pass.
  defp put_errors(result, %{entry: nil}, _context), do: result

  defp put_errors(%{text: text} = result, target, context) do
    case PipelineTextTools.read_checked(text, to_string(target.live.id), context) do
      {:ok, _fields, _warnings} -> result
      {:error, message} -> Map.put(result, :errors, message)
    end
  end

  @doc """
  The open requests that hold a draft of `pipeline_id`, for a result about
  the pipeline itself: a client that named no request learns that a change
  may belong there. `[]` when there is none or Requests is off.
  """
  @spec elsewhere(String.t() | nil, map()) :: [map()]
  def elsewhere(nil, _context), do: []

  def elsewhere(pipeline_id, context) do
    with :ok <- features_on(context.tenant),
         {:ok, entries} <-
           Drafts.for_pipeline(to_string(pipeline_id), Map.get(context, :actor), context.tenant) do
      for entry <- entries,
          do: %{
            request: entry.request.id,
            request_title: entry.request.title,
            status: entry.request.status,
            behind: entry.behind
          }
    else
      # Off, or unread (logged): the answer about the pipeline stands.
      {:error, _reason} -> []
    end
  end

  @doc "`result` about the pipeline itself with `elsewhere/2` as `request_drafts`, and `says` in its note."
  @spec put_elsewhere(map(), String.t() | nil, map(), String.t()) :: map()
  def put_elsewhere(result, pipeline_id, context, says) do
    case elsewhere(pipeline_id, context) do
      [] ->
        result

      requests ->
        result
        |> Map.put(:request_drafts, requests)
        |> Map.update(:note, says, &(&1 <> " " <> says))
    end
  end

  @doc """
  `preview_pipeline` on a request draft: the draft with the fields given
  over it, in place of the pipeline.
  """
  @spec preview(map(), map()) :: {:ok, map()} | {:error, term()}
  def preview(%{request_draft: %{entry: %{}} = target} = arguments, context) do
    draft =
      target.pipeline |> Map.from_struct() |> Map.merge(ApiActions.given_fields(arguments))

    with {:ok, result} <-
           ApiActions.preview(Map.delete(arguments, :request_draft), context, draft: draft),
         do: {:ok, Map.put(result, :request_draft, summary(target))}
  end

  def preview(arguments, context),
    do: ApiActions.preview(Map.delete(arguments, :request_draft), context)

  # ── starting and discarding ─────────────────────────────────────────────

  @doc "`create_pipeline_draft`: the request draft's text, started when there was none."
  @spec start(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def start(arguments, context) do
    with {:ok, %{request_draft: target} = arguments} <- required(arguments, context),
         :ok <- open(target.request),
         :ok <- writer(target, context),
         :ok <- planned(target.request, target.entry, arguments, context),
         {:ok, target, how} <- started(target, context),
         {:ok, text} <-
           PipelineTextTools.get(%{arguments | request_draft: target}, context) do
      {:ok, Map.merge(text, how)}
    end
  end

  @doc """
  `create_pipeline_draft` without a pipeline: a draft of every pipeline the
  request names on its flows or links, those it has already kept. Without
  their texts: each is read with `get_pipeline_text`.
  """
  @spec start_all(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def start_all(%{request: request_id} = arguments, context) do
    with :ok <- features_on(context.tenant),
         {:ok, request} <- request(request_id, context),
         :ok <- open(request),
         :ok <- writer(%{request: request}, context),
         :ok <- planned(request, nil, arguments, context),
         {:ok, candidates} <- named_pipelines(request) do
      results =
        for {id, name} <- candidates do
          with {:ok, %{request_draft: target}} <-
                 named(%{pipeline_id: id}, request_id, context),
               {:ok, target, how} <- started(target, context) do
            Map.merge(how, %{
              pipeline_id: id,
              pipeline: name,
              updated_at: target.entry.draft.updated_at,
              behind: target.entry.behind
            })
          else
            {:error, message} -> %{pipeline_id: id, pipeline: name, error: message}
          end
        end

      {:ok,
       Map.merge(
         %{
           request: request.id,
           request_title: request.title,
           status: request.status,
           request_drafts: results,
           note: start_note(request)
         },
         left(request)
       )}
    end
  end

  # As the request's steps have it: the tests, a person's word on them, then
  # the change.
  defp start_note(request) do
    first =
      if RequestWork.tests_first(request),
        do:
          "Next come the tests, not the change: write one per scenario in these drafts with " <>
            "save_pipeline_text (request, pipeline_id, tests, no text), and stop for a person " <>
            "to agree on them. Change the drafts' text after that. ",
        else:
          "Next, for each: get_pipeline_text with request #{request.id} and its " <>
            "pipeline_id, change the text, and save_pipeline_text with the same two ids. "

    first <> "The pipelines themselves stay as they are."
  end

  defp named_pipelines(request) do
    case Drafts.wanted(request, Submissions.resolve_links(request)) do
      [] ->
        {:error,
         "The request names and links no pipeline. Find it with list_pipelines and call " <>
           "create_pipeline_draft with request and pipeline_id: that links it."}

      candidates ->
        {:ok, candidates}
    end
  end

  @doc """
  What the scenarios the request changes still lack, as `left`: a sentence,
  the scenarios without a test (id and text) and the call that links one.
  Empty when nothing is, or when the request changes no scenario.
  """
  @spec left(Intake.t()) :: map()
  def left(request) do
    case ScenarioChanges.judged(request) do
      {:ok, entries, _tests} ->
        by = Enum.group_by(entries, &group(&1.standing))
        untested = Map.get(by, :no_test, [])

        said =
          for {group, words} <- [
                no_test: "no test",
                question: "an open question",
                failing: "a failing test",
                cannot_run: "a test that cannot run",
                before_change:
                  "an agreed test that fails until the draft is changed, as it should",
                not_run: "a test that has not run",
                to_agree: "a test a person must still look at and agree on"
              ],
              count = length(Map.get(by, group, [])),
              count > 0,
              do: "#{scenarios(count)} #{words}"

        if said == [],
          do: %{},
          else: %{
            left:
              %{said: Enum.join(said, "; ") <> "."}
              |> put_untested(untested, request)
          }

      # Logged by `judged/1`.
      {:error, _error} ->
        %{}
    end
  end

  defp group(standing) do
    cond do
      TestAgreements.to_agree?(standing) -> :to_agree
      TestAgreements.proven?(standing) -> :proven
      true -> standing
    end
  end

  defp scenarios(1), do: "1 scenario has"
  defp scenarios(n), do: "#{n} scenarios have"

  defp put_untested(left, [], _request), do: left

  defp put_untested(left, untested, request) do
    Map.merge(left, %{
      without_a_test: Enum.map(untested, &%{id: &1.id, text: &1.text}),
      next:
        "Write one test for each with save_pipeline_text (request, pipeline_id, tests), " <>
          "then say which proves which with plan_request " <>
          ~s({"request": "#{request.id}", "scenarios": [{"id": <scenario id>, "tests": [<test id>]}]}.)
    })
  end

  # ── the request's tests, listed and run ─────────────────────────────────

  @doc "`list_pipeline_tests`, with a `request` for the tests of its draft."
  @spec list_tests(map(), map()) :: {:ok, map()} | {:error, term()}
  def list_tests(%{request: id} = arguments, context) when is_binary(id) and id != "" do
    with {:ok, %{request_draft: target}} <- required(arguments, context),
         {:ok, entry} <- held(target),
         do: PipelineTestApi.list_request_draft(entry.draft, context)
  end

  def list_tests(arguments, context),
    do: PipelineTestApi.list(Map.delete(arguments, :request), context)

  @doc """
  `run_pipeline_tests`, with the scope `{"request", "pipeline_id"}` for
  the tests of a request draft on that draft.
  """
  @spec run_tests(map(), map()) :: {:ok, map()} | {:error, term()}
  def run_tests(%{scope: %{"request" => request_id} = scope}, context) do
    arguments = %{request: request_id, pipeline_id: scope["pipeline_id"]}

    with {:ok, %{request_draft: target}} <- required(arguments, context),
         {:ok, entry} <- held(target),
         :ok <- open(target.request),
         {:ok, run} when run != nil <- PipelineTestApi.run_request_draft(entry.draft, context) do
      {:ok, Map.merge(run, left(target.request))}
    else
      {:ok, nil} -> {:error, "The request draft and its pipeline have no enabled test to run."}
      {:error, error} -> {:error, error}
    end
  end

  # The name the traffic tools have for a recorded call: with a pipeline_id it
  # would run the pipeline's own tests, and be read as the draft's.
  def run_tests(%{scope: %{"request_id" => _id}}, _context),
    do: {:error, "The scope of a request draft is {\"request\": id, \"pipeline_id\": id}."}

  def run_tests(arguments, context), do: PipelineTestApi.run(arguments, context)

  @doc "`discard_pipeline_draft`: the draft gone, with the request's tests of the pipeline."
  @spec discard(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def discard(arguments, context) do
    with {:ok, %{request_draft: target}} <- required(arguments, context),
         {:ok, entry} <- held(target),
         :ok <- open(target.request),
         :ok <- writer(target, context),
         :ok <- nobody_in(entry, false, context),
         {:ok, tests} <- read_tests(target, context) do
      case Drafts.discard(entry.draft, Map.get(context, :actor)) do
        :ok ->
          {:ok,
           %{
             discarded: true,
             request: target.request.id,
             pipeline_id: target.live.id,
             tests_discarded: Enum.map(tests, & &1.name),
             note: "The request draft and its tests are gone. The pipeline is as it was."
           }}

        {:error, error} ->
          {:error, "The request draft was not discarded: #{error_message(error)}"}
      end
    end
  end

  # The two tools are about a request draft whoever calls them.
  # `pipeline_id` takes the name too, as the card reads it.
  defp required(arguments, context) do
    {id, arguments} = Map.pop(arguments, :pipeline_id)
    arguments = if given?(id), do: Map.put(arguments, :pipeline, id), else: arguments

    with {:ok, arguments} <- PipelineTextTools.named(arguments, context),
         {:ok, targeted} <- target(Map.delete(arguments, :pipeline_itself), context) do
      if targeted[:request_draft],
        do: {:ok, targeted},
        else: {:error, "Give request (the request) and pipeline_id (or pipeline, its name)."}
    end
  end

  defp held(%{entry: nil} = target),
    do:
      {:error,
       "The request #{inspect(target.request.title)} has no request draft of " <>
         "#{inspect(target.live.name)}."}

  defp held(%{entry: entry}), do: {:ok, entry}

  defp started(%{entry: %{}} = target, _context),
    do: {:ok, target, %{started: false}}

  defp started(target, context) do
    actor = Map.get(context, :actor)
    pipeline_id = to_string(target.live.id)

    with {:ok, linked?} <- linked(target, pipeline_id, actor),
         {:ok, draft} <- take(target, pipeline_id, actor),
         {:ok, targeted} <- named(%{pipeline_id: pipeline_id}, target.request.id, context) do
      # The pipeline was saved between the read and the take: what the
      # caller checked was made from the version before.
      if draft.base_revision == target.live.revision,
        do: {:ok, targeted.request_draft, started_how(linked?)},
        else:
          {:error,
           "stale: the pipeline was saved while its request draft was started. The draft is " <>
             "there, as the pipeline is now, without your change: read it with " <>
             "get_pipeline_text and redo the change."}
    end
  end

  # Said only when this call did it: false would read as "not linked".
  defp started_how(true), do: %{started: true, newly_linked: true}
  defp started_how(false), do: %{started: true}

  defp linked(target, pipeline_id, actor) do
    candidates = Drafts.candidates(target.request, Submissions.resolve_links(target.request))

    if List.keymember?(candidates, pipeline_id, 0) do
      {:ok, false}
    else
      via = if conversation?(actor), do: :assistant, else: :manual

      case Submissions.link(target.request, actor, :pipeline, pipeline_id, via: via) do
        {:ok, _link} ->
          {:ok, true}

        {:error, error} ->
          ErrorLog.log("link pipeline #{pipeline_id} to request #{target.request.id}", error)
          {:error, "The pipeline was not linked to the request: #{error_message(error)}"}
      end
    end
  end

  defp take(target, pipeline_id, actor) do
    case Drafts.take(target.request, pipeline_id, actor) do
      {:ok, draft} -> {:ok, draft}
      # Logged by `take/3`.
      {:error, reason} -> {:error, "No request draft was started: #{error_message(reason)}"}
    end
  end

  defp conversation?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))

  # ── who, and when ───────────────────────────────────────────────────────

  defp open?(%{status: status}), do: status in Flow.open()

  defp open(request) do
    if open?(request) do
      :ok
    else
      Logger.warning("A draft of request #{request.id} not changed: it is #{request.status}")

      {:error,
       "The request #{inspect(request.title)} is #{Flow.label(request.status)}, so its request " <>
         "drafts cannot be changed. Nothing was saved."}
    end
  end

  # Asked before anything is run or linked; the writes ask again.
  defp writer(target, context) do
    actor = Map.get(context, :actor)

    changeset =
      RequestDraft
      |> Ash.Changeset.for_create(:take, %{}, tenant: context.tenant, actor: actor)
      |> Ash.Changeset.force_change_attribute(:tenant_id, context.tenant)

    if Ash.can?(changeset, actor) do
      :ok
    else
      Logger.warning(
        "A draft of request #{target.request.id} refused to a caller without the role"
      )

      {:error,
       "Only a tenant admin or a developer changes a request draft (the key's role counts too)."}
    end
  end

  # Where the request's steps ask for a plan (`Intakes.Steps`), the assistant
  # starts no draft before a person reviewed it, unless they said to go on.
  # A person on the page, and a client of its own, may.
  defp planned(_request, %{} = _entry, _arguments, _context), do: :ok

  defp planned(request, nil, arguments, context) do
    actor = Map.get(context, :actor)

    with false <- arguments[:without_plan] == true or not conversation?(actor),
         why when is_binary(why) <- RequestWork.plan_first(request, actor) do
      Logger.warning("[Assistant] no request draft on #{request.id}: its plan is not reviewed")
      {:error, RequestWork.no_draft_yet(why)}
    else
      _may -> :ok
    end
  end

  # As the plan: the tests come before the change (`Intakes.Steps`), for the
  # assistant alone.
  defp tests_agreed(request, arguments, context) do
    with true <- given?(arguments[:text]) and arguments[:without_agreed_tests] != true,
         true <- conversation?(Map.get(context, :actor)),
         why when is_binary(why) <- RequestWork.tests_first(request) do
      Logger.warning("[Assistant] a draft of #{request.id} not changed: its tests come first")
      {:error, why}
    else
      _may -> :ok
    end
  end

  defp nobody_in(nil, _force?, _context), do: :ok

  defp nobody_in(entry, force?, context),
    do:
      DraftGuard.check(
        context.tenant,
        :request_draft,
        to_string(entry.draft.id),
        force?,
        Map.get(context, :actor)
      )

  # ── saving ──────────────────────────────────────────────────────────────

  @doc "`save_pipeline_text` on the request draft in `arguments` (`target/2`)."
  @spec save(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def save(%{request_draft: target} = arguments, context) do
    with :ok <- open(target.request),
         :ok <- writer(target, context),
         :ok <- something(arguments),
         :ok <- planned(target.request, target.entry, %{}, context),
         :ok <- tests_agreed(target.request, arguments, context),
         {:ok, expected} <- expected(target, arguments),
         :ok <- nobody_in(target.entry, arguments[:force] == true, context),
         {:ok, change} <- read_text(arguments, context),
         {:ok, tested} <- tested(change, arguments, context),
         {:ok, target, how} <- started(target, context),
         {:ok, draft} <- write(change, target, expected, context) do
      saved_tests = save_tests(tested, draft, context)

      {:ok,
       %{
         saved: true,
         saved_in: "request draft",
         request: target.request.id,
         request_title: target.request.title,
         pipeline_id: target.live.id,
         name: draft_name(draft, target),
         updated_at: draft.updated_at,
         behind: target.entry.behind,
         warnings: change.warnings ++ PipelineTextTools.name_warnings(tested),
         tests: saved_tests,
         note:
           "Saved in the request draft. The pipeline itself and the unsaved edits in the open " <>
             "editor are as they were. A person looks at the draft and its tests on the " <>
             "request's page and releases it from there; say so, and do not say that the " <>
             "tests are agreed on." <> before_change(change, draft)
       }
       |> Map.merge(how)
       |> Map.merge(proof(draft, context))
       |> Map.merge(left(target.request))}
    end
  end

  defp before_change(%{text?: false}, %{save_number: 0}),
    do:
      " This draft is not changed yet, so a test of the change is expected to fail now: say " <>
        "which do. One that passes already is fine when its scenario says what must stay as it is."

  defp before_change(_change, _draft), do: ""

  defp something(arguments) do
    if given?(arguments[:text]) or given?(arguments[:tests]),
      do: :ok,
      else: {:error, "Nothing was saved: give text (the whole pipeline), tests, or both."}
  end

  # What the caller read: the draft's updated_at, or the pipeline's while
  # there is no draft. A text over a draft is the whole draft, so it must say.
  defp expected(target, arguments) do
    with {:ok, expected} <-
           DraftGuard.parse_expected_updated_at(
             arguments[:expected_updated_at],
             "save_pipeline_text"
           ) do
      current = target.pipeline.updated_at

      cond do
        expected != nil and DateTime.compare(expected, current) != :eq ->
          stale(target, current)

        expected == nil and target.entry != nil and given?(arguments[:text]) ->
          Logger.warning("save_pipeline_text: a text over a request draft came unread")

          {:error,
           "Nothing was saved: the request already has a request draft of this pipeline, " <>
             "which your text would replace. Read it with get_pipeline_text " <>
             "(#{ids(target)}), make your change in that text, and save it with " <>
             "expected_updated_at, the updated_at it returns."}

        true ->
          {:ok, expected}
      end
    end
  end

  defp stale(target, current) do
    {what, by} =
      case target.entry do
        nil -> {"pipeline", nil}
        entry -> {"request draft", entry.draft.saved_by_name}
      end

    who = if by, do: " by #{by}"
    Logger.warning("save_pipeline_text: stale #{what} on request #{target.request.id}")

    {:error,
     "stale: the #{what} was changed#{who} after you read it " <>
       "(updated_at: #{DateTime.to_iso8601(current)}). Nothing was saved. Read it again with " <>
       "get_pipeline_text (#{ids(target)}) and redo your change."}
  end

  # The text read and checked, as fields over the draft; without a text
  # the draft as it stands.
  defp read_text(%{request_draft: target} = arguments, context) do
    if given?(arguments[:text]) do
      with :ok <- no_mask(arguments.text, target, context),
           {:ok, fields, warnings} <-
             PipelineTextTools.read_checked(arguments.text, to_string(target.live.id), context) do
        fields = StepDefaults.stamp_new(fields, target.pipeline)

        {:ok,
         %{
           pipeline: PipelineTextTools.laid_over(target.pipeline, fields),
           text?: true,
           warnings: warnings
         }}
      end
    else
      {:ok, %{pipeline: target.pipeline, text?: false, warnings: []}}
    end
  end

  # A value shown masked, written back, would save its mask over it.
  defp no_mask(text, target, context) do
    mask = DataMasker.mask_value()

    if String.contains?(text, mask) and
         not String.contains?(PipelineTextTools.render(target.pipeline, context), mask) do
      Logger.warning("save_pipeline_text: a text for request #{target.request.id} held a mask")

      {:error,
       "Nothing was saved: the text holds #{mask}, which stands for a value masked for you " <>
         "and would be saved in its place. Use a variable reference, or the text as " <>
         "get_pipeline_text gives it."}
    else
      :ok
    end
  end

  # The request's tests, those written over the stored ones, on the text.
  # Without a text they are only read: `proof/2` runs them once saved.
  defp tested(change, arguments, context) do
    cond do
      not given?(arguments[:tests]) and not change.text? ->
        {:ok, nil}

      change.text? and given?(arguments[:tests]) ->
        with {:ok, tested} <- PipelineTextTools.tested(change.pipeline, arguments, context),
             :ok <- PipelineTextTools.all_passed(tested),
             do: {:ok, tested}

      change.text? ->
        {:ok, nil}

      true ->
        PipelineTextTools.written(change.pipeline, arguments, context)
    end
  end

  defp write(%{text?: false}, target, _expected, _context), do: {:ok, target.entry.draft}

  defp write(change, %{entry: %{draft: draft}} = target, _expected, context) do
    attrs = %{
      definition: change.pipeline |> Document.from_stored() |> Kinds.RequestDraft.definition(),
      # As it was read for this call: `expected/2` compared the caller's
      # with it, and the action compares it with the row, locked.
      expected_updated_at: draft.updated_at
    }

    case Ash.update(draft, attrs, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, saved} ->
        {:ok, saved}

      {:error, error} ->
        ErrorLog.log("save the draft of request #{target.request.id}", error)

        if Kinds.RequestDraft.stale?(error),
          do:
            {:error,
             "stale: the request draft was changed while this was saved. Nothing of your " <>
               "text was saved. Read it again with get_pipeline_text (#{ids(target)}) and " <>
               "redo your change."},
          else: {:error, "The request draft was not saved: #{error_message(error)}"}
    end
  end

  defp save_tests(nil, _draft, _context), do: []

  defp save_tests(%{drafts: drafts}, draft, context),
    do: PipelineTestsText.save(drafts, to_string(draft.pipeline_id), nil, context, draft.id)

  defp draft_name(%{definition: definition}, target),
    do: definition["name"] || target.live.name

  # The tests on the draft as it is saved now, stored as the request page's
  # own run is.
  defp proof(draft, context) do
    case PipelineTestApi.run_request_draft(draft, context) do
      {:ok, nil} ->
        %{tests_run: [], tests_passed: nil}

      {:ok, %{results: results}} ->
        mine = Enum.filter(results, &(&1.test == "request draft"))

        %{
          tests_run: results,
          tests_passed: mine != [] and Enum.all?(mine, &(&1.outcome == :passed))
        }

      {:error, error} ->
        ErrorLog.log("run the tests of request draft #{draft.id}", error)

        %{
          tests_passed: nil,
          tests_not_run: "Saved, but the tests could not be run: #{error_message(error)}"
        }
    end
  end

  defp read_tests(target, context) do
    case tests(target, context) do
      {:ok, tests} ->
        {:ok, tests}

      {:error, error} ->
        ErrorLog.log("read the tests of a draft of request #{target.request.id}", error)
        {:error, "The request's tests could not be read: #{error_message(error)}"}
    end
  end

  @doc "A refusal or an error as a sentence."
  @spec error_message(term()) :: String.t()
  def error_message(message) when is_binary(message), do: message

  def error_message(error) do
    case Drafts.refusal(error) do
      nil when is_exception(error) -> ErrorMessage.detailed(error)
      nil -> inspect(error)
      words -> words
    end
  end

  # ── the request's tests, one by one ─────────────────────────────────────

  @doc """
  Whether `tool` may write the test `test_id`: the conversation's rule
  (`RequestWork.check/3`), and for a request's test an open request.
  """
  @spec test_write(atom(), map(), map()) :: :ok | {:error, String.t()}
  def test_write(tool, arguments, context) do
    with :ok <- RequestWork.check(tool, arguments, context),
         {:ok, %{request_draft_id: id}} when is_binary(id) <-
           Drafts.of_test(to_string(arguments.id), context.tenant),
         {:ok, draft} <-
           Ash.get(RequestDraft, id, tenant: context.tenant, actor: Map.get(context, :actor)) do
      if Drafts.open?(draft),
        do: :ok,
        else: {:error, "The test belongs to a request that is closed, so it stays as it is."}
    else
      # The pipeline's own, or none: the tool goes on.
      {:ok, _own_or_none} ->
        :ok

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, error} ->
        ErrorLog.log("read whose test #{arguments.id} is", error)
        {:error, "Whose test this is could not be read. Nothing was changed; try again."}
    end
  end
end
