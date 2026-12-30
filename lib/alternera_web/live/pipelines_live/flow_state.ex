defmodule AlterneraWeb.PipelinesLive.FlowState do
  @moduledoc """
  What the flow view of a pipeline shows, read once: the pipeline's flow
  (`PipelinesLive.FlowGraph`), the pipelines that may wrap it
  (`Pipelines.Nesting.wrappers/2`, outermost first, each with its own
  flow), the names of the pipelines its Call steps run, and what the
  viewer has picked (the step whose details are open, whether the wrappers
  are drawn). The flow page (`PipelinesLive.Flow`) and the Workbench's flow
  tab (`Workbench.PipelineFlowItem`) both hold one and draw it with
  `PipelinesLive.FlowComponents`.

  The wrappers are the save's static answer: a `:matches` wrapper takes
  every request this pipeline takes, a `:may_match` one some of them (a
  header or query condition, a regex). Which actually run is the request's
  (`Pipelines.Runner`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.MemberName
  alias Alternera.Changes.Meta
  alias Alternera.Editing.Document
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.SessionWatch
  alias Alternera.Editing.StepRename
  alias Alternera.Intakes.DraftCalls
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.Access
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.AsyncRunSteps
  alias Alternera.Pipelines.Callers
  alias Alternera.Pipelines.ExchangeExecutions
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.JsonPaths
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.RecordedCalls
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.ResponseCacheStores
  alias Alternera.Pipelines.Responses
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.Components.CacheOutcome
  alias AlterneraWeb.Components.ExchangeChanges
  alias AlterneraWeb.EditingFeedback
  alias AlterneraWeb.Live.Shared.PipelineEditorHost
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.PipelinesLive.Editor.SessionBridge
  alias AlterneraWeb.PipelinesLive.EditorTree
  alias AlterneraWeb.PipelinesLive.FlowAlerts
  alias AlterneraWeb.PipelinesLive.FlowCallInputs
  alias AlterneraWeb.PipelinesLive.FlowContextValues
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowExecutionMode
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowInputs
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequest
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowRuns
  alias AlterneraWeb.PipelinesLive.FlowStepChanges
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.FlowTriggers
  alias AlterneraWeb.PipelinesLive.FlowVersions
  alias AlterneraWeb.PipelinesLive.LastMatch
  alias AlterneraWeb.PipelinesLive.LoopPipeline
  alias AlterneraWeb.PipelinesLive.PreviewSetup
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.TestWriteAccess

  # The tabs whose diagram shows the Preview's exchange run through the
  # pipeline as drawn.
  @preview_tabs [:configuration, :executions]

  @type wrapper :: %{
          pipeline: map(),
          class: :matches | :may_match,
          scope: String.t(),
          flow: FlowGraph.t()
        }
  @typedoc """
  The exchange Configuration previews on, chosen as the editor's preview
  chooses it: the exchange the flow was opened from (`:opened`, the
  editor's preview exchange or an exchange's executions, `build/3`'s
  `exchange:`), else the pipeline's linked exchange (`:source`), else its
  last match in the day (`:last`); and every execution recorded for it,
  read once (`ExchangeExecutions.load/3`), the wrappers' among them.
  """
  @type preview :: %{
          kind: :opened | :selected | :source | :last,
          exchange_id: String.t(),
          at: DateTime.t() | nil,
          exchange: term(),
          executions: [struct()]
        }

  @typedoc """
  A Call step's callee drawn inside it (the Called pipelines switch):
  the called pipeline, its flow under a scope of its own (`"c0"`, …, one
  per Call step, so a pipeline called twice is drawn twice), and the
  order it was found in (a caller before its callees).
  """
  @type call_frame :: %{pipeline: map(), scope: String.t(), flow: FlowGraph.t(), index: integer()}

  @typedoc """
  The saved state a flow opened at a revision draws (`read_revision/5`):
  the revision asked for (`number`), the pipeline's revision now
  (`current`, nil when it was deleted), when that save happened
  (`saved_at`), and `missing?` when no version holds the revision and the
  flow shows the pipeline as it is now instead. While `number` is
  `current` the flow is the ordinary one; once a save moves the pipeline
  on, it stays at `number` (`refresh/2`) and is read only
  (`historical?/1`).
  """
  @type revision :: %{
          number: pos_integer(),
          current: pos_integer() | nil,
          saved_at: DateTime.t() | nil,
          missing?: boolean()
        }

  @typedoc """
  The save the flow draws (`last_save/1`), for the edit bar: the
  pipeline's revision, when it was saved and who saved it (the email of
  the user the latest version names, else its API key's name; nil when no
  version names one). Nil for a new pipeline and for an earlier revision,
  which `revision` describes.
  """
  @type saved :: %{
          revision: pos_integer(),
          at: DateTime.t() | nil,
          by: String.t() | nil
        }

  @type t :: %{
          pipeline: map(),
          tenant_id: String.t(),
          flow: FlowGraph.t(),
          wrappers: [wrapper()],
          responses_around: [map()],
          responses_proxy: [Responses.proxy_answer()],
          callers: [%{id: String.t(), name: String.t()}],
          triggers: [FlowTriggers.row()],
          called: %{String.t() => String.t()},
          script_called: %{String.t() => %{id: String.t(), name: String.t()}},
          can_write?: boolean(),
          can_replay?: boolean(),
          main_flows: [%{id: String.t(), name: String.t(), revision: pos_integer()}],
          request_drafts: %{String.t() => %{name: String.t(), pipeline: map(), role: :request}},
          show_wrappers?: boolean(),
          hidden_wrappers: MapSet.t(String.t()),
          ignore_cache?: boolean(),
          draft:
            %{
              session: pid(),
              participant_id: String.t(),
              dirty?: boolean(),
              changes: non_neg_integer(),
              errors: %{String.t() => [String.t()]},
              conditions: [map()]
            }
            | nil,
          editing?: boolean(),
          close_warning: boolean(),
          own_client: String.t() | nil,
          edit_notice: {:info | :warning | :error, String.t()} | nil,
          edit_gen: non_neg_integer(),
          field_refusal:
            %{
              path: String.t(),
              field: String.t(),
              value: String.t(),
              message: String.t(),
              gen: non_neg_integer()
            }
            | nil,
          save_tried?: boolean(),
          rename_wizard: AlterneraWeb.PipelinesLive.RenameWizard.t() | nil,
          resolve_confirm: :take_theirs | :overwrite | nil,
          overwrite?: boolean(),
          typed_host: String.t() | nil,
          unseen_draft?: boolean(),
          view_only?: boolean(),
          details_tab: :configuration | :tests | :alerts | :executions | :history,
          alerts: AlterneraWeb.PipelinesLive.FlowAlerts.t(),
          pipeline_panel: :selection | :pipeline,
          tests: FlowTests.t() | nil,
          executions: FlowExecutions.t() | nil,
          executions_window: FlowExecutions.window(),
          history_page: pos_integer(),
          tests_page: pos_integer(),
          calls: %{String.t() => call_frame()},
          show_calls?: boolean(),
          call_overrides: %{String.t() => boolean()},
          show_result?: boolean(),
          versions: AlterneraWeb.PipelinesLive.FlowVersions.t() | nil,
          layout: :canvas | :parallel | :text,
          parallel: FlowParallel.t(),
          history: AlterneraWeb.PipelinesLive.FlowHistory.t() | nil,
          starter_due: String.t() | nil,
          last_match: {:ok, map()} | :none | :error | nil,
          preview_choice: :opened | :selected | :source | :last | nil,
          drawn_from: map(),
          opened_exchange_id: String.t() | nil,
          preview: preview() | :none | nil,
          selected: FlowGraph.view_node() | nil,
          deleted?: boolean(),
          follow_timer: reference() | nil,
          marks_seen: MapSet.t(String.t()),
          revision: revision() | nil,
          saved: saved() | nil,
          access_live: :saved | :not_released | {:revision, pos_integer(), map()} | :error,
          access_roster: map() | nil,
          created: String.t() | nil,
          seed: map(),
          seed_notice: String.t() | nil,
          seed_pipeline: Pipeline.t() | nil
        }

  @doc """
  A new pipeline's flow, not saved yet: a blank pipeline
  (`Live.Shared.PipelineEditorHost.blank_pipeline/1`, the editor's) in a draft of its
  own (`Editing.Sessions.new_key/2`; `document_id`, `"new:<uuid>"`, opens
  the one a Workbench tab started with), in edit mode. Its id is the
  draft's document id, so `draft_key/1` finds the draft as it finds a
  saved pipeline's. While it is new (`new?/1`) nothing is read by its id:
  it has no wrappers, last match or tests, and its Preview is the exchange
  the seed connects (none without one). Save creates it
  (`FlowEditing.save/2`, `created`).

  `seed` is what the new pipeline starts from (`"from_exchange"`, a
  recorded exchange, `PipelineEditorHost.new_pipeline/4`): the draft opens
  on it, and what the seed could not give is the state's `seed_notice`.
  The pipeline it starts as is `seed_pipeline`, which the editor of the
  Parallel and Text layouts is given (`FlowParallel.editor_assigns/4`):
  its preview runs on the exchange the seed links. A draft already open
  (a reload) keeps what it holds.
  """
  @spec new_pipeline(String.t(), term(), String.t() | nil, map()) ::
          {:ok, t()} | {:error, String.t()}
  def new_pipeline(tenant_id, user, document_id \\ nil, seed \\ %{}) do
    document_id = document_id || elem(Sessions.new_key(tenant_id, :pipeline), 2)
    {start, notice} = PipelineEditorHost.new_pipeline(seed, user, tenant_id)

    # A seeded pipeline's changes are measured against a blank one, so
    # what the seed filled in is unsaved and Create is offered at once.
    opts = [seed: start_seed(start), base_seed: SessionBridge.blank_base(tenant_id)]

    case Sessions.open(Sessions.key(tenant_id, :pipeline, document_id), opts) do
      {:ok, _pid} ->
        pipeline =
          start
          |> Map.from_struct()
          |> Map.drop([:__meta__, :__metadata__])
          |> Map.put(:id, document_id)

        {:ok,
         pipeline
         |> build(user, new: true)
         |> Map.merge(%{seed: seed, seed_notice: notice, seed_pipeline: start})
         |> FlowEditing.start(user)}

      {:error, {:draft_ended, info}} ->
        Logger.warning("Pipeline flow: the draft #{document_id} ended: #{inspect(info)}")
        {:error, FlowParallel.ended_message(info.by, info.outcome)}

      {:error, reason} ->
        Logger.error(
          "Pipeline flow: no draft for a new pipeline in #{tenant_id}: #{inspect(reason)}"
        )

        {:error, "Could not start a new pipeline."}
    end
  end

  # What a new pipeline may be seeded from (`new_pipeline/4`).
  @seed_params ["from_exchange", "from_operation"]

  @doc """
  The seed among `params` (a key's query, the page's parameters): the
  parameters a new pipeline starts from (`"from_exchange"`, or
  `"from_operation"`, an API definition's operation as
  `ApiDefinitions.PipelineSeed.seed_value/2` writes it), the empty
  ones and anything else left out.
  """
  @spec seed_params(map()) :: map()
  def seed_params(params) do
    params
    |> Map.take(@seed_params)
    |> Map.reject(fn {_name, value} -> value in [nil, ""] end)
    |> Map.new(fn {name, value} -> {name, to_string(value)} end)
  end

  # What the new pipeline's draft opens on: a seeded pipeline's fields as
  # the editor would seed its own draft (`Editor.SessionBridge.new_seed/1`),
  # a blank one's defaults.
  defp start_seed(%{name: nil} = blank), do: SessionBridge.blank_seed(blank)
  defp start_seed(seeded), do: SessionBridge.new_seed(seeded)

  @doc """
  The session options the flow's draft starts with if it has to start
  again, after its session idled out: a new pipeline's as
  `new_pipeline/4` first opened it (its seed, measured against a blank
  pipeline, so a seeded draft stays unsaved), nothing for a saved one.
  """
  @spec draft_open_opts(t()) :: keyword()
  def draft_open_opts(%{pipeline: %{id: "new:" <> _uuid}, tenant_id: tenant_id} = state) do
    start = state.seed_pipeline || PipelineEditorHost.blank_pipeline(tenant_id)
    [seed: start_seed(start), base_seed: SessionBridge.blank_base(tenant_id)]
  end

  def draft_open_opts(_state), do: [seed: %{}]

  @doc """
  How a new pipeline's draft ended (`Editing.EndedDrafts`): `{:ok, info}`,
  or `:error` for a saved pipeline and a draft still open.
  """
  @spec ended_draft(t()) :: {:ok, map()} | :error
  def ended_draft(state) do
    if new?(state), do: Sessions.ended(draft_key(state)), else: :error
  end

  @doc "Whether the flow is of a pipeline not saved yet (`new_pipeline/4`)."
  @spec new?(t() | map()) :: boolean()
  def new?(%{pipeline: pipeline}), do: new?(pipeline)
  def new?(%{id: "new:" <> _uuid}), do: true
  def new?(_saved), do: false

  @doc """
  Reads pipeline `id` as `user` in `tenant_id` and builds its state.
  `{:error, :not_found}` when there is none the user may read there.
  `request_draft:` (a request's id) reads that request's draft of it
  (`FlowRequestDraft`), `{:error, :no_draft}` when it holds none.
  """
  @spec read(String.t(), term(), String.t() | nil, keyword()) :: {:ok, t()} | {:error, term()}
  def read(id, user, tenant_id, opts \\ []) do
    # With its saved step outputs, which `build/3` takes, in the same read.
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id, load: [:step_outputs]) do
      {:ok, pipeline} ->
        with {:ok, pipeline} <-
               FlowRequestDraft.lay_over(pipeline, Keyword.get(opts, :request_draft), user),
             do: build_beside(pipeline, user, opts)

      {:error, error} ->
        if not_found?(error) do
          {:error, :not_found}
        else
          Logger.error("Pipeline flow: failed to read pipeline #{id}: #{inspect(error)}")
          {:error, error}
        end
    end
  end

  defp build_beside(pipeline, user, opts) do
    with {:ok, pipeline} <-
           FlowRequestDraft.mark(pipeline, Keyword.get(opts, :beside_draft), user),
         do: {:ok, build(pipeline, user, opts)}
  end

  @doc """
  Pipeline `id` as it was at `revision` (`Pipelines.Revisions`), read as
  `user` in `tenant_id`: what an exchange's pipeline ran as, so its flow is
  the one that ran and not the one saved since. At the pipeline's current
  revision this is `read/4`. Otherwise the flow is read only: no draft, no
  step edits, and a save of the pipeline does not redraw it. With
  `exchange:` the wrappers and callees are drawn at the revisions that
  exchange recorded for them too (`applied_pipeline_revisions`), the
  others as they are now.

  A deleted pipeline is drawn from its versions when `user` may read the
  tenant (`deleted?`). A revision no version holds (a pipeline saved before
  its versions were kept) draws the pipeline as it is now, with `missing?`.
  `{:error, :not_found}` when there is neither.
  """
  @spec read_revision(String.t(), pos_integer(), term(), String.t() | nil, keyword()) ::
          {:ok, t()} | {:error, term()}
  def read_revision(id, revision, user, tenant_id, opts \\ []) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id, load: [:step_outputs]) do
      {:ok, %{revision: ^revision} = pipeline} ->
        marker = %{number: revision, current: revision, saved_at: nil, missing?: false}
        revisions = exchange_revisions(Keyword.get(opts, :exchange), user, pipeline.tenant_id)
        build_beside(pipeline, user, Keyword.merge(opts, revision: marker, revisions: revisions))

      {:ok, pipeline} ->
        at_revision(id, revision, pipeline, user, pipeline.tenant_id, opts)

      {:error, error} ->
        cond do
          not not_found?(error) ->
            Logger.error("Pipeline flow: failed to read pipeline #{id}: #{inspect(error)}")
            {:error, error}

          is_binary(tenant_id) and EffectiveRole.at_least?(user, tenant_id, :log_viewer) ->
            at_revision(id, revision, nil, user, tenant_id, opts)

          true ->
            {:error, :not_found}
        end
    end
  end

  @doc """
  The name `read_revision/5` would draw pipeline `id` at `revision` under,
  without building its state: what the page's render before its socket
  connects needs (`PipelinesLive.Flow`). The same reads decide it, without
  the step outputs: `{:ok, name}`, `{:error, :not_found}` when
  `read_revision/5` finds neither the pipeline nor its version, or the
  read's error.
  """
  @spec revision_name(String.t(), pos_integer(), term(), String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, term()}
  def revision_name(id, revision, user, tenant_id) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, %{revision: ^revision} = pipeline} ->
        {:ok, pipeline.name}

      {:ok, pipeline} ->
        name_at_revision(pipeline.tenant_id, id, revision, pipeline)

      {:error, error} ->
        cond do
          not not_found?(error) ->
            Logger.error("Pipeline flow: failed to read pipeline #{id}: #{inspect(error)}")
            {:error, error}

          is_binary(tenant_id) and EffectiveRole.at_least?(user, tenant_id, :log_viewer) ->
            name_at_revision(tenant_id, id, revision, nil)

          true ->
            {:error, :not_found}
        end
    end
  end

  # As `at_revision/6` names it: the version's name, else the live
  # pipeline's (nil when it was deleted: not found).
  defp name_at_revision(tenant_id, id, revision, live) do
    case Revisions.fetch(tenant_id, id, revision) do
      {:ok, at_revision, _saved_at} -> {:ok, at_revision.name}
      {:error, :not_found} when not is_nil(live) -> {:ok, live.name}
      {:error, error} -> {:error, error}
    end
  end

  # The pipeline at `revision` drawn from its version; `live` is the
  # pipeline as it is now, nil when it was deleted.
  defp at_revision(id, revision, live, user, tenant_id, opts) do
    case Revisions.fetch(tenant_id, id, revision) do
      {:ok, pipeline, saved_at} ->
        marker = %{
          number: revision,
          current: live && live.revision,
          saved_at: saved_at,
          missing?: false
        }

        revisions = exchange_revisions(Keyword.get(opts, :exchange), user, tenant_id)

        opts = Keyword.merge(opts, revision: marker, revisions: revisions)

        with {:ok, state} <- build_beside(pipeline, user, opts),
             do: {:ok, %{state | deleted?: is_nil(live)}}

      {:error, :not_found} when not is_nil(live) ->
        marker = %{number: revision, current: live.revision, saved_at: nil, missing?: true}
        build_beside(live, user, Keyword.put(opts, :revision, marker))

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  # The revisions exchange `id` recorded for the pipelines that ran on it,
  # `%{}` without one (or when it cannot be read, which is logged).
  defp exchange_revisions(id, user, tenant_id) when is_binary(id) do
    case Ash.get(HttpExchange, id, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        Map.get(exchange, :applied_pipeline_revisions) || %{}

      {:error, error} ->
        Logger.warning(
          "Pipeline flow: the pipeline revisions of exchange #{id} not read, its wrappers " <>
            "and callees are drawn as they are now: #{inspect(error)}"
        )

        %{}
    end
  end

  defp exchange_revisions(_id, _user, _tenant_id), do: %{}

  # The tenant's other pipelines, at the revisions asked for. A new
  # pipeline has no wrappers and draws no callee yet: nothing is read by
  # its id, which is no pipeline's.
  defp other_pipelines(_pipeline, true = _new?, _user, _opts), do: []

  defp other_pipelines(pipeline, false = _new?, user, opts) do
    pipeline
    |> tenant_pipelines(user)
    |> at_revisions(Keyword.get(opts, :revisions, %{}), pipeline.tenant_id)
  end

  # A private pipeline's callers (`Pipelines.Private`, `Callers`): the
  # other pipelines whose Call steps run it, by name. Any other pipeline
  # is reached by its traffic, and the flow lists no callers.
  defp callers(pipeline, others) do
    if Private.private?(pipeline) do
      pipeline
      |> Callers.callers_in(others)
      |> Enum.map(&%{id: to_string(&1.id), name: &1.name})
      |> Enum.sort_by(& &1.name)
    else
      []
    end
  end

  @doc """
  Whether the pipeline as drawn is private (`Pipelines.Private`): it
  matches no request and runs only from Call steps, which the flow draws
  as such (`FlowComponents`).
  """
  @spec private?(t()) :: boolean()
  def private?(%{drawn_from: drawn}), do: Private.private?(drawn)

  # The last match the Preview offers; a private pipeline's is the last
  # call into it, as no request matches it (`LastMatch.fetch_call/4`).
  defp fetch_last_match(state, user) do
    id = to_string(state.pipeline.id)

    if private?(state),
      do: LastMatch.fetch_call(id, Enum.map(state.callers, & &1.id), user, state.tenant_id),
      else: LastMatch.fetch(id, user, state.tenant_id)
  end

  defp wrappers(pipeline, others) do
    pipeline
    |> Nesting.wrappers(others)
    |> Enum.with_index()
    |> Enum.map(fn {%{pipeline: wrapper, class: class}, index} ->
      scope = "w#{index}"

      %{
        pipeline: wrapper,
        class: class,
        scope: scope,
        flow: FlowGraph.build(wrapper, scope: scope)
      }
    end)
  end

  # The pipeline with its saved step outputs (`Pipeline.step_outputs`, a
  # private attribute a read does not select): the Preview's dry run uses
  # them as the editor's preview does (`PreviewSetup.pipeline/2`). Without
  # them it runs those steps dry.
  defp with_step_outputs(%Pipeline{step_outputs: %Ash.NotLoaded{}} = pipeline, user) do
    case Ash.load(pipeline, [:step_outputs], actor: user, tenant: pipeline.tenant_id) do
      {:ok, loaded} ->
        loaded

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the step outputs of pipeline #{pipeline.id}: " <>
            inspect(error)
        )

        %{pipeline | step_outputs: %{}}
    end
  end

  defp with_step_outputs(pipeline, _user), do: pipeline

  @doc "The state of a pipeline already read, as `user` sees it."
  @spec build(map(), term(), keyword()) :: t()
  def build(pipeline, user, opts \\ []) do
    tenant_id = pipeline.tenant_id
    new? = new?(pipeline)
    # A new pipeline has no row to read them from.
    pipeline = if new?, do: pipeline, else: with_step_outputs(pipeline, user)
    revision = Keyword.get(opts, :revision)
    # A revision that is not the saved one is read only: nobody edits it.
    # `read_only: true` draws the saved one so too, its draft left alone
    # (Executions' As recorded, `FlowExecutionMode`).
    view_only? = Keyword.get(opts, :read_only, false) == true
    historical? = locked?(revision, view_only?)
    read = if historical?, do: nil, else: open_draft(pipeline, user)
    draft = draft_of(read)
    drawn_from = if draft, do: draft.document, else: pipeline
    flow = FlowGraph.build(drawn_from)
    new_or_historical? = new? or historical?

    others = other_pipelines(pipeline, new?, user, opts)
    wrappers = wrappers(pipeline, others)
    callers = callers(pipeline, others)

    {calls, called} = calls_and_called(pipeline, flow, wrappers, others, user)

    # The mount's memberships (`:mount_memberships`), when the page passes
    # them: the role checks below answer from them instead of reading the
    # membership row each. Only a mount passes them.
    memberships = Keyword.get(opts, :memberships)

    can_write? =
      not historical? and FlowRequestDraft.open?(pipeline) and
        PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id, memberships))

    state = %{
      pipeline: pipeline,
      tenant_id: tenant_id,
      flow: flow,
      wrappers: wrappers,
      # What the wrappers and the proxy may answer, for the
      # pipeline's list of possible responses (`ResponsesList`).
      responses_around: Responses.wrapped(wrappers),
      responses_proxy: Responses.proxy(pipeline, tenant_id),
      callers: callers,
      triggers: FlowTriggers.load(pipeline, new?, user),
      called: called,
      script_called: script_called(flow, wrappers, calls, pipeline.tenant_id, user),
      can_write?: can_write?,
      # The tenant's clients, for the Pipeline panel's access block
      # (`FlowPipelinePanel`), read here once rather than on each render.
      access_roster: access_roster_of(drawn_from, wrappers, can_write?, tenant_id, user),
      # The offers of a replay (`FlowExecutions.replay/3`, which reads it again).
      can_replay?: not historical? and can_replay?(pipeline, user, tenant_id, memberships),
      # The main flows a private pipeline is sent through
      # (`FlowExecutions.send_through/3`), and of a request's draft
      # (`FlowRequestDraft`) the request's other drafts, which the preview calls.
      main_flows: main_flows(pipeline, new_or_historical?, others, user),
      request_drafts: request_drafts(pipeline, historical?, user),
      show_wrappers?: false,
      hidden_wrappers: MapSet.new(),
      # The Preview's "Ignore cached entries" (`toggle_ignore_cache/1`).
      ignore_cache?: false,
      selected: nil,
      deleted?: false,
      # Drawn read only by Executions at the revision an execution ran on
      # (`FlowExecutionMode`): no draft is drawn, followed or observed.
      view_only?: view_only?,
      draft: draft && Map.delete(draft, :document),
      unseen_draft?: not historical? and unseen_draft?(read, pipeline),
      details_tab: :configuration,
      # Alerts (`FlowAlerts`): the open count the view's button shows.
      alerts: FlowAlerts.initial(pipeline, tenant_id, user, new_or_historical?),
      # Configuration with a step picked: its details or the pipeline's
      # (`show_pipeline_panel/3`).
      pipeline_panel: :selection,
      # What the switcher offers (`FlowVersions`).
      versions: FlowVersions.load(to_string(pipeline.id), user, tenant_id),
      tests: nil,
      executions: nil,
      executions_window: FlowExecutions.default_window(),
      history_page: 1,
      tests_page: 1,
      preview: nil,
      calls: calls,
      show_calls?: false,
      call_overrides: %{},
      show_result?: true,
      # The canvas, or Parallel: the editor's cards (`FlowParallel`).
      layout: :canvas,
      parallel: FlowParallel.new(),
      history: nil,
      starter_due: nil,
      opened_exchange_id: Keyword.get(opts, :exchange),
      last_match: nil,
      preview_choice: nil,
      drawn_from: drawn_from,
      follow_timer: nil,
      marks_seen: MapSet.new(),
      revision: revision,
      saved: saved_of(pipeline, new_or_historical?),
      # Whether the saved access block is the one clients meet
      # (`Releases.live_access/1`); a new pipeline or an old revision has
      # nothing to say.
      access_live: access_live_of(pipeline, new_or_historical?),
      editing?: false,
      close_warning: false,
      own_client: nil,
      edit_notice: nil,
      edit_gen: 0,
      # A node field's value the draft refused, kept in its field with why
      # (`FlowEditing.set_node/5`) until that field takes a value or the
      # fields are drawn anew (`edit_gen`).
      field_refusal: nil,
      save_tried?: false,
      # Save's question about the pipelines a renamed input reaches
      # (`RenameWizard`), nil when not asked.
      rename_wizard: nil,
      # The divergence row's open question (`FlowEditing.confirm_resolve/2`).
      resolve_confirm: nil,
      # Save is an Overwrite (`FlowEditing.resolve/3`): `force: true`.
      overwrite?: false,
      typed_host: nil,
      created: nil,
      created_by: nil,
      # A new pipeline's seed, what it could not give and the pipeline it
      # starts as (`new_pipeline/4`).
      seed: %{},
      seed_notice: nil,
      seed_pipeline: nil
    }

    state
    |> put_preview(new?, user, opts)
    |> read_tests(user, new_or_historical?, memberships)
  end

  # A request's draft runs what is sent through it while its request is open.
  defp can_replay?(pipeline, user, tenant_id, memberships) do
    FlowRequestDraft.open?(pipeline) and
      TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id, memberships))
  end

  defp main_flows(_pipeline, true = _new_or_historical?, _others, _user), do: []

  defp main_flows(pipeline, false = _new_or_historical?, others, user) do
    %{id: id, tenant_id: tenant_id} = pipeline
    request_id = FlowRequestDraft.request_id(pipeline)

    cond do
      not Private.private?(pipeline) ->
        []

      request_id != nil ->
        DraftCalls.main_flows(request_id, to_string(id), user, tenant_id)

      true ->
        DraftCalls.saved_main_flows(to_string(id), [pipeline | others], user, tenant_id)
    end
  end

  defp request_drafts(pipeline, historical?, user) do
    request_id = FlowRequestDraft.request_id(pipeline)

    if request_id != nil and not historical? do
      others =
        DraftCalls.others(request_id, to_string(pipeline.id), user, pipeline.tenant_id)

      Map.new(others, fn {id, %{pipeline: draft} = other} ->
        {id, Map.merge(other, %{pipeline: PreviewSetup.pipeline(draft, draft), role: :request})}
      end)
    else
      %{}
    end
  end

  # What a dry run calls in place of the saved pipelines.
  defp called_drafts(state),
    do: Map.new(state.request_drafts, fn {id, %{pipeline: pipeline}} -> {id, pipeline} end)

  defp saved_of(_pipeline, true), do: nil

  # A request's draft has saves of its own, which the edit bar tells.
  defp saved_of(pipeline, _new_or_historical?),
    do: if(FlowRequestDraft.draft?(pipeline), do: nil, else: last_save(pipeline))

  # Read when the panel can show them: a member who may edit the block, or
  # a block (its own or a wrapper's) whose clients the panel names.
  defp access_roster_of(drawn_from, wrappers, can_write?, tenant_id, user) do
    if can_write? or Access.restricted?(drawn_from) or
         Enum.any?(wrappers, &Access.restricted?(&1.pipeline)),
       do: AccessFields.roster(tenant_id, user),
       else: nil
  end

  defp access_live_of(_pipeline, true), do: :saved

  defp access_live_of(pipeline, _new_or_historical?),
    do: if(FlowRequestDraft.draft?(pipeline), do: :saved, else: Releases.live_access(pipeline))

  # A read-only drawing of Executions' (`FlowExecutionMode`) keeps what it
  # carried from the flow as opened: the read gives it neither.
  defp keep_view_only(fresh, %{view_only?: true} = state),
    do: %{
      fresh
      | can_write?: state.can_write? and FlowRequestDraft.open?(fresh),
        saved: state.saved
    }

  defp keep_view_only(fresh, _state), do: fresh

  # Read only: an earlier revision, or the saved one drawn so (`read_only:`).
  defp locked?(_revision, true), do: true
  defp locked?(revision, false), do: historical?(revision)

  # The pipeline's revision and save time, and who saved it: the user or
  # API key the latest version names, when that version is this revision.
  defp last_save(%{revision: revision} = pipeline)
       when is_integer(revision) and revision > 0 do
    %{revision: revision, at: Map.get(pipeline, :updated_at), by: saved_by(pipeline)}
  end

  defp last_save(_pipeline), do: nil

  defp saved_by(%{id: id, revision: revision, tenant_id: tenant_id}) do
    query =
      Pipeline.Version
      |> Ash.Query.filter(version_source_id == ^to_string(id))
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
      |> Ash.Query.limit(1)
      |> Ash.Query.load(:user)

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, [%{changes: %{"revision" => ^revision}} = version]} ->
        version_author(version)

      {:ok, _none_or_older} ->
        nil

      {:error, error} ->
        Logger.error(
          "Pipeline flow: the latest version of pipeline #{id} not read: #{inspect(error)}"
        )

        nil
    end
  end

  defp version_author(%{user: %{email: email} = user}) when not is_nil(email),
    do: MemberName.shown(user)

  defp version_author(%{api_key_name: name}) when is_binary(name) and name != "",
    do: "API key #{name}"

  defp version_author(_version), do: nil

  @doc """
  The revision the preview's exchange went through when it is not the
  one the flow draws: `{ran, drawn}`, else nil (no exchange, or one
  recorded before revisions, `Revisions.of_exchange/2`). Steps added or
  changed since have no recorded calls on that exchange, so the dry run
  can answer otherwise than the exchange did.
  """
  @spec preview_revision_gap(t()) ::
          {pos_integer(), pos_integer() | {:draft, pos_integer()}} | nil
  def preview_revision_gap(%{preview: %{exchange: %{} = exchange}, pipeline: pipeline} = state) do
    ran = Revisions.of_exchange(exchange, to_string(pipeline.id))

    {revision, drawn} =
      if FlowRequestDraft.drawn?(state) do
        base = FlowRequestDraft.row(state).base_revision
        {base, {:draft, base}}
      else
        revision = Map.get(pipeline, :revision)
        {revision, revision}
      end

    if is_integer(revision) and is_integer(ran) and ran != revision, do: {ran, drawn}
  end

  def preview_revision_gap(_state), do: nil

  # The tests are read on opening, for **Tests** to say what fails; the
  # host then runs them on what is drawn, on any tab (`take_run/1`).
  defp read_tests(state, _user, true, _memberships), do: state

  defp read_tests(state, user, false, memberships),
    do: FlowTests.ensure(state, user, memberships)

  # The preview's exchange, read now: Configuration previews the pipeline
  # on it live. A refresh hands over the one it has. A new pipeline has no
  # last match, but one seeded from an exchange previews on that exchange
  # before it is saved, as the card shows it connected.
  defp put_preview(state, true = _new?, user, _opts) do
    state = %{state | last_match: :none}

    if linked_exchange_id(state),
      do: load_preview(state, user),
      else: %{state | preview: :none}
  end

  defp put_preview(state, false = _new?, user, opts) do
    case Keyword.fetch(opts, :preview) do
      {:ok, preview} -> %{state | preview: preview}
      :error -> load_preview(state, user, Keyword.get(opts, :memberships))
    end
  end

  # The callees drawn inside the Call and Script steps (`callee_frames/2`)
  # and the names of every pipeline a drawn Call step calls, id => name.
  defp calls_and_called(pipeline, flow, wrappers, others, user) do
    calls =
      callee_frames(
        [{pipeline, flow} | Enum.map(wrappers, &{&1.pipeline, &1.flow})],
        Map.new(others, &{to_string(&1.id), &1})
      )

    called_ids =
      [flow | Enum.map(wrappers, & &1.flow) ++ Enum.map(Map.values(calls), & &1.flow)]
      |> Enum.flat_map(&FlowGraph.called_ids/1)
      |> Enum.uniq()

    {calls, called_names(called_ids, pipeline.tenant_id, user)}
  end

  # What the drawn flows' Script steps name to `pipeline.call`, each by the
  # id or name the script wrote, that the user can read: the step links to
  # those, and draws them inside it as a Call step does (`callee_frames/2`).
  defp script_called(flow, wrappers, calls, tenant_id, user) do
    [flow | Enum.map(wrappers, & &1.flow) ++ Enum.map(Map.values(calls), & &1.flow)]
    |> Enum.flat_map(&FlowGraph.script_targets/1)
    |> Enum.uniq()
    |> read_script_called(tenant_id, user)
  end

  defp read_script_called([], _tenant_id, _user), do: %{}

  defp read_script_called(targets, tenant_id, user) do
    ids = Enum.filter(targets, &match?({:ok, _uuid}, Ecto.UUID.cast(&1)))

    Pipeline
    |> Ash.Query.filter(name in ^targets or id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        for pipeline <- pipelines,
            id = to_string(pipeline.id),
            key <- [id, pipeline.name],
            into: %{},
            do: {key, %{id: id, name: pipeline.name}}

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the pipelines scripts call " <>
            "#{inspect(targets)}: #{inspect(error)}"
        )

        %{}
    end
  end

  # The pipelines the drawn flows' Call steps call, and those their Script
  # steps name to `pipeline.call`, and theirs in turn, each under its own
  # scope, by the full path of the Call step that calls it or the Script's
  # key for it (`FlowGraph.callee_nodes/1`, `call_frame()`). A Script's
  # target is an id or a name, so the tenant's pipelines are looked up by
  # both. A callee already on the way down (a pipeline that calls itself,
  # or back) and anything past @max_call_depth levels is not drawn: its
  # step stays a plain step.
  @max_call_depth 4

  defp callee_frames(roots, pipelines) do
    pipelines =
      Enum.reduce(pipelines, pipelines, fn {_id, pipeline}, by ->
        Map.put_new(by, pipeline.name, pipeline)
      end)

    queue =
      Enum.flat_map(roots, fn {pipeline, flow} ->
        for {key, target} <- FlowGraph.callee_nodes(flow),
            do: {key, target, [to_string(pipeline.id)], 1}
      end)

    expand_calls(queue, pipelines, %{}, 0)
  end

  defp expand_calls([], _pipelines, frames, _next), do: frames

  defp expand_calls([{path, target, above, depth} | rest], pipelines, frames, next) do
    case Map.fetch(pipelines, to_string(target)) do
      {:ok, callee} when depth <= @max_call_depth ->
        id = to_string(callee.id)

        if id in above do
          expand_calls(rest, pipelines, frames, next)
        else
          scope = "c#{next}"
          flow = FlowGraph.build(callee, scope: scope)
          frame = %{pipeline: callee, scope: scope, flow: flow, index: next}

          inner =
            for {inner_path, inner_target} <- FlowGraph.callee_nodes(flow),
                do: {inner_path, inner_target, [id | above], depth + 1}

          expand_calls(rest ++ inner, pipelines, Map.put(frames, path, frame), next + 1)
        end

      _missing_or_too_deep ->
        expand_calls(rest, pipelines, frames, next)
    end
  end

  # The pipeline's draft when `user` has it open in an editor
  # (`Editing.Session.participant_of/2`, on this instance): the editor's participant
  # (`participant_id`) the flow's step edits are applied as, whether the draft
  # has unsaved changes (`dirty?`), and its document in the stored shape.
  # Nil when nobody, or somebody else, has it open; `:busy` when the
  # session does not answer within `draft_read_ms/0`: the flow (a page
  # mounting, the Workbench) draws the saved pipeline rather than wait on a
  # busy one, and asks it nothing more (`unseen_draft?/2`). 1 s; read at
  # runtime from `:flow_draft_read_ms` (through `ScopedEnv`, so an async
  # test of a busy session can wait less in its own process tree).
  defp draft_read_ms, do: Alternera.ScopedEnv.get(:flow_draft_read_ms, 1_000)

  # The participants this process joined the draft as (`Session.participants_of_process/3`);
  # none when the session does not answer in time (logged).
  defp own_clients(session) do
    Session.participants_of_process(session, self(), draft_read_ms())
  catch
    :exit, reason ->
      Logger.warning(
        "Pipeline flow: the page's own participants in a draft not read: #{inspect(reason)}"
      )

      []
  end

  defp open_draft(pipeline, user) do
    key = draft_key(pipeline)

    with pid when is_pid(pid) <- Sessions.lookup(key),
         participant_id when is_binary(participant_id) <-
           Session.participant_of(pid, user, draft_read_ms()) do
      snapshot = Session.snapshot(pid, draft_read_ms())

      %{
        session: pid,
        participant_id: participant_id,
        dirty?: unsaved?(snapshot),
        changes: length(snapshot.changes || []),
        change_items: snapshot.changes || [],
        participants: snapshot.participants || [],
        # This page's own participants (an editor it draws): who is in the draft
        # is everyone else, another window of the same user included.
        own: own_clients(pid),
        errors: snapshot.errors || %{},
        # The match conditions with their editing ids (`"_eid"`), which
        # the stored form drops: what the flow's match editor names.
        conditions: List.wrap(snapshot.document["conditions"]),
        # The containers as the session holds them, by step id: their
        # branches, catches and conditions keep their editing ids, which the
        # flow's container editor names (`FlowContainerPanel`).
        containers: containers(snapshot.document),
        # Who saved the pipeline outside the draft while it held unsaved
        # changes, nil while nobody did: the edit bar says so.
        diverged: snapshot.diverged,
        document: Document.to_stored(snapshot.document)
      }
    else
      _none -> nil
    end
  catch
    :exit, reason ->
      Logger.warning(
        "Pipeline flow: the draft of pipeline #{pipeline.id} could not be read: #{inspect(reason)}"
      )

      :busy
  end

  defp draft_of(%{} = draft), do: draft
  defp draft_of(_none_or_busy), do: nil

  defp containers(document) do
    for section <- Flow.names(),
        {node, _path} <- document |> Map.get(section) |> List.wrap() |> Node.flatten(section),
        Node.container?(node),
        is_binary(node["id"]),
        into: %{},
        do: {node["id"], node}
  end

  # A draft put back as it was saved is still marked dirty: it holds no
  # change (`Editing.DraftDiff`), so it has nothing to save or discard.
  defp unsaved?(snapshot), do: snapshot.dirty == true and snapshot.changes not in [nil, []]

  # A draft of the pipeline with unsaved changes that the flow does not
  # draw: nobody's editor of the user's is in it (someone else edits, or
  # the user left it). The flow says so; Edit joins it and draws it. Not
  # asked of a session that just did not answer (`open_draft/2`'s `:busy`).
  defp unseen_draft?(%{} = _drawn, _pipeline), do: false
  defp unseen_draft?(:busy, _pipeline), do: false
  defp unseen_draft?(nil, %{id: "new:" <> _uuid}), do: false

  defp unseen_draft?(nil, pipeline) do
    case Sessions.lookup(draft_key(pipeline)) do
      nil -> false
      pid -> pid |> Session.snapshot(draft_read_ms()) |> unsaved?()
    end
  catch
    :exit, reason ->
      Logger.warning(
        "Pipeline flow: the draft of pipeline #{pipeline.id} could not be read: #{inspect(reason)}"
      )

      false
  end

  @doc """
  Whether a flow's `revision` (`t:revision/0`) is an earlier saved state
  than the pipeline's: drawn from its version, read only, no draft.
  """
  @spec historical?(revision() | t() | nil) :: boolean()
  def historical?(%{revision: revision}), do: historical?(revision)
  def historical?(%{missing?: true}), do: false
  def historical?(%{number: number, current: current}), do: number != current
  def historical?(_none), do: false

  # The other pipelines at the revisions an exchange recorded for them
  # (`read_revision/5`), each read from its version; one whose revision is
  # its current one, or whose version is not kept, stays as it is now.
  defp at_revisions(others, revisions, _tenant_id) when map_size(revisions) == 0, do: others

  defp at_revisions(others, revisions, tenant_id) do
    Enum.map(others, fn other ->
      case Map.get(revisions, to_string(other.id)) do
        revision when is_integer(revision) and revision != other.revision ->
          case Revisions.fetch(tenant_id, to_string(other.id), revision) do
            {:ok, earlier, _saved_at} -> earlier
            {:error, _not_kept_or_logged} -> other
          end

        _same_or_none ->
          other
      end
    end)
  end

  @doc """
  The state read again for the same pipeline, keeping what the viewer
  picked: the wrappers drawn or not, and the open step while it is still
  there. A flow at a revision reads that revision again.
  """
  @spec refresh(t(), term()) :: t()
  # A new pipeline is only its draft.
  def refresh(%{pipeline: %{id: "new:" <> _uuid}} = state, user), do: follow_draft(state, user)

  def refresh(state, user) do
    opts =
      [
        exchange: state.opened_exchange_id,
        preview: state.preview,
        read_only: Map.get(state, :view_only?, false)
      ] ++ FlowRequestDraft.read_opts(state)

    reread =
      case state.revision do
        %{number: number} ->
          read_revision(to_string(state.pipeline.id), number, user, state.tenant_id, opts)

        nil ->
          read(state.pipeline.id, user, state.tenant_id, opts)
      end

    case reread do
      {:ok, fresh} ->
        fresh =
          %{
            fresh
            | show_wrappers?: state.show_wrappers?,
              hidden_wrappers: hidden_wrappers(state),
              ignore_cache?: ignore_cache?(state),
              show_calls?: state.show_calls?,
              call_overrides: state.call_overrides,
              show_result?: state.show_result?,
              layout: state.layout,
              parallel: state.parallel,
              history: state.history,
              starter_due: state.starter_due,
              last_match: state.last_match,
              preview_choice: state.preview_choice,
              details_tab: state.details_tab,
              tests: state.tests,
              executions: state.executions,
              executions_window: state.executions_window,
              history_page: state.history_page,
              tests_page: state.tests_page,
              preview: state.preview,
              follow_timer: state.follow_timer,
              marks_seen: state.marks_seen,
              editing?: state.editing?,
              close_warning: state.close_warning,
              own_client: state.own_client,
              edit_notice: state.edit_notice,
              edit_gen: state.edit_gen,
              field_refusal: state.field_refusal,
              save_tried?: state.save_tried?,
              typed_host: state.typed_host,
              can_replay?: Map.get(state, :can_replay?, fresh.can_replay?)
          }
          |> keep_view_only(state)
          |> redo_dry_run(user)
          |> FlowAlerts.keep(state, user)

        if state.selected, do: select_again(fresh, state.selected.path, user), else: fresh

      {:error, :not_found} ->
        %{state | deleted?: true}

      # The request's draft was discarded: the host, told of it, leaves.
      {:error, :no_draft} ->
        state

      {:error, _logged} ->
        state
    end
  end

  @doc """
  Puts new settings on the step `node` (`select/2`'s node: its `path`,
  `pipeline_id`, `step_id` and `plugin`), as `user`, and nothing else.

    * With the pipeline's draft open in `user`'s editor (`draft`), the
      change goes into that draft as a `set_settings` operation applied as
      the editor's participant: the editor shows it as the user's own unsaved
      edit, and saving stays the editor's. `{:ok, :draft}`.
    * Otherwise the pipeline is read again and written with
      `expected_updated_at` set to the time it had when this flow read
      it, so a pipeline changed since (a save in the editor, an import)
      is refused rather than overwritten: `{:error, :changed}`. The
      resource's own checks run as on any save; their refusal comes back
      as one sentence. `{:ok, :saved}`.

  A directional plugin's `direction` is the section's and is not stored.
  """
  @spec save_step(t(), map(), map(), term()) ::
          {:ok, :draft | :saved} | {:error, :changed | String.t()}
  def save_step(%{draft: %{} = draft} = state, %{step_id: step_id} = node, settings, user)
      when is_binary(step_id) do
    if node.pipeline_id == to_string(state.pipeline.id) do
      [op | follow] =
        settings_ops(draft, step_id, node.plugin, stored_settings(node.plugin, settings))

      case apply_to_draft(draft, op) do
        {:ok, _rev} ->
          apply_follow(draft, follow)
          {:ok, :draft}

        {:error, :gone} ->
          Logger.warning(
            "Pipeline flow: step #{step_id} not put in the draft of #{state.pipeline.id}: " <>
              "it is no longer there"
          )

          {:error, "This step is no longer in your draft: someone removed it in the editor."}

        {:error, :gone, reason} ->
          Logger.warning(
            "Pipeline flow: the draft of #{state.pipeline.id} is gone: #{inspect(reason)}"
          )

          {:error, "The editor's draft closed. Open the flow again to save the step."}

        {:error, reason} ->
          Logger.warning(
            "Pipeline flow: step #{step_id} not put in the draft of " <>
              "#{state.pipeline.id}: #{inspect(reason)}"
          )

          {:error, "The draft refused the change (#{inspect(reason)})."}
      end
    else
      write_step(state, node.pipeline_id, node.path, settings, node.plugin, user)
    end
  end

  def save_step(state, node, settings, user),
    do: write_step(state, node.pipeline_id, node.path, settings, node.plugin, user)

  @doc """
  Apply to steps… in a Configuration step's review of a changed step
  default (`ConfigurationEditor.StepDefaultsReview`): per step id of the
  drawn pipeline, its new On error and timeout, put in the draft (the flow
  redraws from it as from any edit). A step gone meanwhile is skipped and
  logged.
  """
  @spec apply_step_defaults(t(), %{String.t() => map()}) :: :ok | {:error, String.t()}
  def apply_step_defaults(%{draft: %{} = draft} = state, changes) do
    ops =
      for {id, values} <- changes, {field, value} <- values do
        %{"type" => "set_node", "id" => id, "field" => field, "value" => value}
      end

    Enum.reduce_while(ops, :ok, fn op, :ok ->
      case apply_to_draft(draft, op) do
        {:ok, _rev} ->
          {:cont, :ok}

        {:error, :gone} ->
          Logger.warning(
            "Pipeline flow: step #{op["id"]} of #{state.pipeline.id} gone before its step default applied"
          )

          {:cont, :ok}

        {:error, :gone, reason} ->
          Logger.warning(
            "Pipeline flow: the draft of #{state.pipeline.id} is gone: #{inspect(reason)}"
          )

          {:halt,
           {:error, "The editor's draft closed. Open the flow again to apply the defaults."}}

        {:error, reason} ->
          Logger.warning(
            "Pipeline flow: a step default not put in the draft of #{state.pipeline.id}: " <>
              inspect(reason)
          )

          {:halt, {:error, "The draft refused the change (#{inspect(reason)})."}}
      end
    end)
  end

  def apply_step_defaults(state, _changes) do
    Logger.warning("Pipeline flow: step defaults for #{state.pipeline.id} with no draft open")
    {:error, "Edit the pipeline to apply the defaults."}
  end

  # The step's new settings, and what follows a key of its output renamed
  # in its declaration (`StepRename.output_renames/3`): the step's own
  # text and To rows in the same `set_settings`, the readers of the old
  # key in the draft after it (`StepRename.output_ops/5`). Then a variable
  # or a store the step writes under a new name takes the draft's own uses
  # along the same way (`StepRename.write_follow/4`).
  defp settings_ops(draft, step_id, plugin, settings) do
    with {:ok, document} <- draft_document(draft.session),
         %{} = stored <- draft_node(document, step_id) do
      step = %{"id" => step_id, "plugin" => plugin, "settings" => stored["settings"] || %{}}
      {own, readers} = output_follow(document, step, settings)
      {own, more} = StepRename.write_follow(document, step, own, readers)
      [%{"type" => "set_settings", "id" => step_id, "settings" => own} | readers ++ more]
    else
      _no_step -> [%{"type" => "set_settings", "id" => step_id, "settings" => settings}]
    end
  end

  defp output_follow(document, %{"id" => step_id} = step, settings) do
    case StepRename.output_renames(document, step, settings) do
      [] ->
        {settings, []}

      renames ->
        own =
          Enum.reduce(renames, %{step | "settings" => settings}, fn {output, old, new}, acc ->
            StepRename.rename_own_output(acc, output, old, new)
          end)

        readers =
          for {output, old, new} <- renames,
              op <- StepRename.output_ops(document, step_id, output, old, new),
              not (op["type"] == "set_settings" and op["id"] == step_id),
              do: op

        {own["settings"], readers}
    end
  end

  # The operations after the step's own, each on its own: one the draft
  # refuses (a reader changed meanwhile) is logged and the rest still go.
  defp apply_follow(draft, ops) do
    Enum.each(ops, fn op ->
      case apply_to_draft(draft, op) do
        {:ok, _rev} ->
          :ok

        other ->
          Logger.warning(
            "Pipeline flow: a renamed name's reader #{inspect(op["id"])} not moved: #{inspect(other)}"
          )
      end
    end)
  end

  @doc """
  **Make it a pipeline** on the For each `node` of the draft
  (`LoopPipeline`): the steps it holds become a private pipeline, and the
  draft's step calls that pipeline. `{:ok, pipeline}`, or `{:error,
  message}` with the draft as it was. The For each must be a step of this
  pipeline's draft.
  """
  @spec make_loop_pipeline(t(), map(), map(), term()) :: {:ok, map()} | {:error, String.t()}
  def make_loop_pipeline(
        %{pipeline: %{__metadata__: %{request_draft: %{}}}},
        _node,
        _settings,
        _user
      ) do
    Logger.warning("Pipeline flow: Make it a pipeline refused in a request's draft")
    {:error, FlowRequestDraft.refusal("Make it a pipeline")}
  end

  def make_loop_pipeline(
        %{draft: %{session: session} = draft} = state,
        %{step_id: step_id} = node,
        settings,
        user
      )
      when is_binary(step_id) do
    with {:ok, document} <- draft_document(session),
         %{} = loop <- draft_node(document, step_id),
         {:ok, pipeline} <-
           loop
           |> Document.stored_node()
           |> LoopPipeline.create(loop_source(document), loop_opts(state, user)),
         :ok <- put_loop_call(draft, node, settings, pipeline) do
      {:ok, pipeline}
    else
      nil ->
        Logger.warning("Pipeline flow: no For each #{step_id} in the draft to make a pipeline")
        {:error, "This step is no longer in your draft."}

      {:error, message} ->
        {:error, message}
    end
  end

  def make_loop_pipeline(_state, _node, _settings, _user) do
    Logger.warning("Pipeline flow: Make it a pipeline asked for outside a draft")
    {:error, "Open the step on Configuration to change it."}
  end

  defp draft_document(session) do
    {:ok, Session.snapshot(session, draft_read_ms()).document}
  catch
    :exit, reason ->
      Logger.warning("Pipeline flow: the draft could not be read: #{inspect(reason)}")
      {:error, "The editor's draft closed. Open the flow again."}
  end

  defp loop_opts(state, user), do: [tenant_id: state.tenant_id, actor: user]

  # A draft's document is string-keyed once it has been through a session's
  # store, atom-keyed from a seed.
  defp loop_source(document) do
    Map.new([:name, :host_pattern, :labels], fn key ->
      {key, Map.get(document, key, Map.get(document, Atom.to_string(key)))}
    end)
  end

  defp draft_node(document, id) do
    Enum.find_value(Flow.keys(), fn key ->
      document
      |> Flow.get(key)
      |> Node.flatten(key)
      |> Enum.find_value(fn {node, _path} -> if Node.id(node) == id, do: node end)
    end)
  end

  defp put_loop_call(draft, node, settings, pipeline) do
    settings = LoopPipeline.call_settings(stored_settings(node.plugin, settings), pipeline)

    # `drop_steps` asks for an inline loop, so it goes first.
    ops = [
      %{"type" => "drop_steps", "id" => node.step_id},
      %{"type" => "set_settings", "id" => node.step_id, "settings" => settings}
    ]

    Enum.reduce_while(ops, :ok, fn op, :ok ->
      case apply_to_draft(draft, op) do
        {:ok, _rev} ->
          {:cont, :ok}

        other ->
          Logger.error(
            "Pipeline flow: #{op["type"]} on #{node.step_id} after pipeline #{pipeline.id} " <>
              "was created: #{inspect(other)}"
          )

          {:halt, {:error, "The pipeline was made, but the draft did not take the change."}}
      end
    end)
  end

  # The draft's editing session may have stopped since the flow read it.
  defp apply_to_draft(draft, op) do
    Session.apply(draft.session, draft.participant_id, op)
  catch
    :exit, reason -> {:error, :gone, reason}
  end

  defp write_step(state, pipeline_id, path, settings, plugin_id, user) do
    if FlowRequestDraft.draft?(state) do
      Logger.warning(
        "Pipeline flow: step #{path} of pipeline #{pipeline_id} not saved from a request's draft"
      )

      {:error, FlowRequestDraft.refusal("Saving this step here")}
    else
      write_live_step(state, pipeline_id, path, settings, plugin_id, user)
    end
  end

  defp write_live_step(state, pipeline_id, path, settings, plugin_id, user) do
    {_scope, local} =
      split_scope(path)

    [section | _rest] = String.split(local, "/", parts: 2)
    seen = drawn_pipeline(state, pipeline_id)

    with %{} <- seen || {:error, "that pipeline is not in this flow"},
         key when is_atom(key) <- section_key(section),
         {:ok, pipeline} <- Ash.get(Pipeline, pipeline_id, actor: user, tenant: state.tenant_id),
         :ok <- unchanged(pipeline, seen),
         {:ok, list} <- put_settings(Flow.get(pipeline, key), section, local, settings, plugin_id) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{key => list, expected_updated_at: seen.updated_at},
        actor: user,
        tenant: state.tenant_id
      )
      |> Ash.update()
      |> case do
        {:ok, _saved} ->
          Alternera.Pipelines.clear_cache(state.tenant_id)
          {:ok, :saved}

        {:error, error} ->
          Logger.warning(
            "Pipeline flow: the save of step #{path} of pipeline #{pipeline_id} was refused: " <>
              inspect(error)
          )

          {:error, Alternera.ErrorMessage.human(error)}
      end
    else
      {:error, :changed} = changed ->
        changed

      {:error, message} when is_binary(message) ->
        Logger.warning(
          "Pipeline flow: step #{path} of pipeline #{pipeline_id} not saved: #{message}"
        )

        {:error, message}

      other ->
        Logger.error(
          "Pipeline flow: step #{path} of pipeline #{pipeline_id} not saved: #{inspect(other)}"
        )

        {:error, "The step could not be saved."}
    end
  end

  defp drawn_pipeline(state, pipeline_id) do
    [state.pipeline | Enum.map(drawn_frames(state), & &1.pipeline)]
    |> Enum.find(&(to_string(&1.id) == to_string(pipeline_id)))
  end

  # The wrappers' and the callees' frames, each with its scope.
  defp drawn_frames(state), do: state.wrappers ++ Map.values(state.calls)

  @doc "The flow's pipeline and every frame drawn with it, as `%{pipeline, flow}`."
  @spec frames(t()) :: [map()]
  def frames(state), do: [%{pipeline: state.pipeline, flow: state.flow} | drawn_frames(state)]

  defp drawn_flows(state), do: [state.flow | Enum.map(drawn_frames(state), & &1.flow)]

  defp section_key("before"), do: :before
  defp section_key("implementation"), do: :implementation
  defp section_key("after"), do: :after
  defp section_key("on_error"), do: :on_error
  defp section_key(_other), do: {:error, "not a section of the flow"}

  defp unchanged(pipeline, seen) do
    if pipeline.updated_at == seen.updated_at, do: :ok, else: {:error, :changed}
  end

  # The section's stored nodes with the step at `path` holding `settings`
  # (its direction left out); `{:error, _}` when no step is there.
  defp put_settings(nodes, section, path, settings, plugin_id) do
    if Enum.any?(Node.flatten(nodes, section), fn {node, node_path} ->
         node_path == path and Node.type(node) == :step
       end) do
      {:ok,
       Node.map_tree(nodes, section, fn node, node_path ->
         if node_path == path,
           do: Map.put(node, "settings", stored_settings(plugin_id, settings)),
           else: node
       end)}
    else
      {:error, "the step is no longer there"}
    end
  end

  defp stored_settings(plugin_id, settings) do
    case StepKinds.fetch(plugin_id) do
      {:ok, plugin} ->
        if Map.get(StepKinds.meta(plugin), :directional, false) == true,
          do: Map.delete(settings, "direction"),
          else: settings

      :error ->
        settings
    end
  end

  @doc """
  The flow previewing another opened exchange (a Flow link with an
  exchange to a tab already open): the Preview is read again when shown.
  """
  @spec open_exchange(t(), String.t() | nil) :: t()
  def open_exchange(%{opened_exchange_id: id} = state, id), do: state

  def open_exchange(state, id),
    do: %{state | opened_exchange_id: id, preview: nil, preview_choice: nil}

  @doc """
  Shows the toolbar's Configuration, Tests, Executions or History tab. Configuration
  previews the pipeline live: its exchange and executions are read the
  first time. `"preview"`, the tab Configuration replaced, shows
  Configuration.
  """
  @spec show_details_tab(t(), String.t(), term()) :: t()
  # Executions drew another revision than the flow's own: entered again,
  # it reads its list and keeps the drawing when the pick ran on the same
  # revision (`FlowExecutionMode.reenter/3`); any other tab draws the flow
  # as opened first (`FlowExecutionMode.go_home/2`).
  def show_details_tab(%{executions: %{home: %{}} = held} = state, "executions", user),
    do:
      state
      |> FlowExecutions.enter(user)
      |> FlowExecutionMode.reenter(held, user)

  def show_details_tab(%{executions: %{home: %{}}} = state, tab, user),
    do:
      state
      |> FlowExecutionMode.go_home(user)
      |> Map.put(:details_tab, :configuration)
      |> show_details_tab(tab, user)

  def show_details_tab(%{history: %{}} = state, tab, user) when tab != "history",
    do: state |> FlowHistory.leave(user) |> show_details_tab(tab, user)

  def show_details_tab(%{selected: %{kind: :test_end}} = state, tab, user) when tab != "tests",
    do: show_details_tab(%{state | selected: nil}, tab, user)

  def show_details_tab(state, "preview", user), do: show_details_tab(state, "configuration", user)

  # Tests (`FlowTests`): the pipeline's tests, read again; the
  # host starts their run (`FlowTests.take_run/1`). A step's details close,
  # for the tests' list. Tests edits only tests: edit mode stops on the way
  # in, and the draft stays drawn, for the tests to run on. It shows only
  # tests too: Parallel and Text draw the pipeline, so they end here and go
  # on as the test's own (`FlowTestEditing.layout/1`).
  def show_details_tab(state, "tests", user) do
    if historical?(state) or new?(state) do
      state
    else
      layout = state.layout

      state
      |> FlowEditing.stand_down()
      |> FlowParallel.set_layout("canvas", user)
      |> FlowParallel.select_step(user)
      |> FlowTests.reload(user)
      |> then(&if(layout == :canvas, do: &1, else: FlowTests.show_layout(&1, layout)))
      |> Map.merge(%{details_tab: :tests, selected: nil})
    end
  end

  # Alerts (`FlowAlerts`): the pipeline's alerts and the rules about it
  # beside the diagram; not for a new pipeline, nor at an earlier revision.
  def show_details_tab(state, "alerts", user), do: FlowAlerts.enter(state, user)

  # Executions (`FlowExecutionsPanel`): the pipeline's newest executions,
  # read each time; not for a new pipeline, nor at an earlier revision. The
  # diagram shows the execution picked As recorded, or a preview of it
  # (`FlowExecutionMode`), and edits nothing: edit mode stops on the way
  # in, as for History.
  def show_details_tab(state, "executions", user) do
    if new?(state) or historical?(state) do
      state
    else
      state
      |> FlowEditing.stand_down()
      |> ensure_preview(user)
      |> FlowExecutions.enter(user)
      |> FlowExecutionMode.enter(user)
    end
  end

  # History (`FlowHistoryPanel`): the pipeline's versions, with Restore (a
  # request's draft compared with them, without);
  # not for a new pipeline, nor at an earlier revision. A step's details
  # close, for the list.
  # History edits nothing: edit mode stops on the way in (the draft and its
  # changes stay).
  def show_details_tab(state, "history", user) do
    if new?(state) or not history?(),
      do: state,
      else: state |> FlowEditing.stand_down() |> FlowHistory.enter(user)
  end

  def show_details_tab(state, _configuration, user) do
    state = if state.preview == nil, do: load_preview(state, user), else: state
    FlowEditing.settle(%{state | details_tab: :configuration}, user)
  end

  @doc """
  The body step `node` gets on the preview's exchange, as the dry run
  traced it (masked, as the flow shows it): `{:ok, body, side}` for a
  step of this pipeline that ran on its side's body, `{:error, why}`
  otherwise. Matched by the step's id as well as its path, so a dry run
  from before the step was put there gives nothing.
  """
  @spec step_input(t(), map()) :: {:ok, binary(), :request | :response} | {:error, String.t()}
  def step_input(%{preview: %{dry: {:ok, result}}}, %{path: path, step_id: id})
      when is_binary(id) do
    result
    |> PreviewSetup.outcomes()
    |> Enum.find_value({:error, "the dry run has not reached this step's body yet"}, fn
      %{id: ^id, path: outcome_path, changes: %{kind: :body, side: side, body: %{before: body}}}
      when is_binary(body) and body != "" ->
        if to_string(outcome_path) == path, do: {:ok, body, side}

      _other ->
        nil
    end)
  end

  def step_input(_state, _node), do: {:error, "there is no exchange to preview against"}

  # A template's value is shown up to this many characters.
  @template_value_chars 2_000

  @doc """
  What each template the step `node`'s settings hold gave in the dry run
  (`Pipelines.Preview`'s `templates`, masked for the viewer), for its
  editor's fields to show on hover: `%{template => {:ok, text} | {:error,
  message}}`, every phase's merged, a value over a refusal; a text cut to
  `@template_value_chars`. `%{}` without a dry run or before it reached the
  step. Matched by the step's id as well as its path, as `step_input/2`.
  """
  @spec template_values(t(), map()) :: %{String.t() => {:ok, String.t()} | {:error, String.t()}}
  def template_values(%{preview: %{}} = state, %{path: path, step_id: id})
      when is_binary(id) do
    case templates_dry(state) do
      {:ok, result} -> templates_of(result, path, id)
      _none -> %{}
    end
  end

  def template_values(_state, _node), do: %{}

  @doc """
  Where the step editors' template values come from (`template_values/2`):
  `:preview`, the Preview's dry run; `:recorded`, As recorded, the dry run
  of the same exchange made only for them (`hover_dry`), which may differ
  from what the execution recorded where a template reads what an earlier
  step gave; nil before either is in.
  """
  @spec templates_source(t()) :: :preview | :recorded | nil
  def templates_source(%{preview: %{}} = state) do
    case templates_dry(state) do
      {:ok, _result} -> if recorded_view?(state), do: :recorded, else: :preview
      _none -> nil
    end
  end

  def templates_source(_state), do: nil

  # As recorded draws the recording and keeps no dry run (`dry`), but runs
  # one for the template values alone (`hover_dry`, `dry_ran/2`).
  defp templates_dry(%{preview: preview} = state) do
    if recorded_view?(state), do: Map.get(preview, :hover_dry), else: Map.get(preview, :dry)
  end

  defp templates_of(result, path, id) do
    result
    |> PreviewSetup.outcomes()
    |> Enum.filter(fn outcome ->
      match?(%{id: ^id, templates: %{}}, outcome) and to_string(outcome.path) == path
    end)
    |> Enum.reduce(%{}, fn outcome, values ->
      Map.merge(values, outcome.templates, fn
        _template, {:ok, _text} = value, {:error, _message} -> value
        _template, _value, later -> later
      end)
    end)
    |> Map.new(fn
      {template, {:ok, text}} -> {template, {:ok, cut_value(text)}}
      entry -> entry
    end)
  end

  defp cut_value(text) do
    if String.length(text) > @template_value_chars,
      do: String.slice(text, 0, @template_value_chars) <> "…",
      else: text
  end

  @doc """
  The preview exchange's request or response body as recorded, when it is
  stored as text: `{:ok, body}` or `{:error, why}`.
  """
  @spec recorded_body(t(), :request | :response) :: {:ok, binary()} | {:error, String.t()}
  def recorded_body(%{preview: %{exchange: %{} = exchange}}, side) do
    field = if side == :request, do: :request_text_body, else: :response_text_body

    case Map.get(exchange, field) do
      body when is_binary(body) and body != "" -> {:ok, body}
      _none -> {:error, "the recorded #{side} body is empty or not stored as text"}
    end
  end

  def recorded_body(_state, _side), do: {:error, "there is no exchange to preview against"}

  @doc "Whether this installation keeps pipeline versions to show (the `version_history` feature)."
  @spec history?() :: boolean()
  def history?, do: Alternera.Licensing.feature_enabled?(:version_history)

  @doc """
  The editor's "Preview against" options for this flow
  (`PipelinesLive.PreviewPanel.selector/1`), in the order shown: the
  linked exchange (`:source`, disabled and labelled none without one),
  the exchange the flow was opened with (`:opened`, unless it is the
  linked one or the one picked), the execution picked in Executions
  (`:selected`, unless it is the linked one) and the last match in the
  day (`:last`), each `%{kind, exchange_id, at}`. With no option chosen
  the preview takes the first offered by `@default_choice`, not by this
  order: the exchange the flow was opened with comes before the linked one.
  """
  @spec preview_options(t()) :: [map()]
  def preview_options(state) do
    linked = linked_exchange_id(state)
    {link, picked} = FlowExecutions.link_and_pick(state)

    opened =
      if link in [nil, linked, picked],
        do: [],
        else: [%{kind: :opened, exchange_id: link, at: exchange_time(link)}]

    selected =
      if picked in [nil, linked],
        do: [],
        else: [%{kind: :selected, exchange_id: picked, at: exchange_time(picked)}]

    source =
      case linked do
        id when is_binary(id) -> [%{kind: :source, exchange_id: id, at: exchange_time(id)}]
        _none -> [%{kind: :source, exchange_id: nil, at: nil, disabled: true}]
      end

    last =
      case state.last_match do
        {:ok, %{exchange_id: id, at: at}} when is_binary(id) ->
          [%{kind: :last, exchange_id: id, at: at, call?: private?(state)}]

        _none ->
          []
      end

    source ++ opened ++ selected ++ last
  end

  # The option the preview takes when none is chosen, first offered first.
  @default_choice [:opened, :source, :selected, :last]

  # The Preview's exchange, as the editor chooses it: the option picked
  # (`preview_choice`) while it is offered, else the first offered by
  # `@default_choice`; and
  # every execution recorded for it. The last match is read the first time.
  # `memberships`: the mount's (`build/3`), for the request's masking.
  defp load_preview(state, user, memberships \\ nil) do
    state =
      if state.last_match == nil,
        do: %{
          state
          | last_match: fetch_last_match(state, user)
        },
        else: state

    offered = Enum.reject(preview_options(state), &Map.get(&1, :disabled, false))

    chosen =
      Enum.find(offered, &(&1.kind == state.preview_choice)) ||
        Enum.find_value(@default_choice, fn kind -> Enum.find(offered, &(&1.kind == kind)) end)

    preview = if(chosen, do: read_exchange(chosen, state, user, memberships), else: :none)
    %{state | preview: preview, preview_choice: chosen && chosen.kind}
  end

  defp with_client(%HttpExchange{client_id: id} = exchange, user, tenant_id)
       when is_binary(id) do
    case Ash.load(exchange, :client, actor: user, tenant: tenant_id) do
      {:ok, loaded} ->
        loaded

      {:error, error} ->
        Logger.warning(
          "Pipeline flow: the client of exchange #{exchange.id} not read: #{inspect(error)}"
        )

        exchange
    end
  end

  defp with_client(exchange, _user, _tenant_id), do: exchange

  defp read_exchange(%{kind: kind, exchange_id: id, at: at}, state, user, memberships) do
    tenant_id = state.tenant_id

    {read, read?} =
      case ExchangeExecutions.load(id, user, tenant_id) do
        {:ok, read} ->
          {read, true}

        {:error, error} ->
          Logger.error(
            "Pipeline flow: the executions of exchange #{id} not read: #{inspect(error)}"
          )

          {%{exchange: :error, executions: []}, false}
      end

    # The exchange as read, for the preview (`PreviewSetup.load/5`), which
    # then does not read it again; it reads it when this read failed.
    as_read = if read?, do: [exchange: read.exchange], else: []

    # Who made it, for the Request end (`FlowTimings`).
    read = %{read | exchange: with_client(read.exchange, user, tenant_id)}

    # The step entries the exchange recorded for the pipeline, read once
    # for the preview's recorded outputs and its runs' recorded calls,
    # which both start from them. The linked exchange (`:source`) may be
    # previewed on its copy, where neither reads them: it is left to them.
    recorded_steps = recorded_steps(kind, state, id, user)

    # The linked exchange, once no longer stored, is previewed on the
    # pipeline's copy of it, as the editor previews it.
    setup =
      PreviewSetup.load(
        id,
        preview_pipeline(state),
        user,
        tenant_id,
        [
          copy?: kind == :source and not new?(state),
          executions: read.executions,
          recorded_steps: recorded_steps
        ] ++ as_read
      )

    # Executions no longer stored are the copy's, as the exchange is. An
    # Async step's own steps ran in an exchange of their own: they are
    # read from it onto the step (`AsyncRunSteps`).
    read =
      if setup.copied_executions == [],
        do: read,
        else: %{read | executions: setup.copied_executions}

    read = %{read | executions: AsyncRunSteps.attach(read.executions, user, tenant_id)}

    dry_run(
      %{
        kind: kind,
        exchange_id: id,
        at: at,
        exchange: read.exchange,
        executions: read.executions,
        setup: setup,
        # The preview's calls (`FlowRuns`): what runs, the outputs kept on
        # the pipeline and the calls the exchange recorded.
        runs:
          FlowRuns.load(
            state.pipeline,
            id,
            not is_nil(setup.copy_at),
            user,
            tenant_id,
            recorded_steps
          ),
        dry: nil,
        # As recorded: the dry run of the recorded request made for the
        # step editors' template values alone, and whether one is running
        # (`take_dry_run/2`).
        hover_dry: nil,
        hover_running?: false,
        # The recorded request and what the viewer may see of it, for the
        # Request end's form (`FlowRequest`).
        request_base: FlowRequest.base(setup.exchange, tenant_id, user, memberships),
        # What the Inputs and the sampling changed (`FlowInputs`), kept
        # while the exchange stays, the sampling kept from the one before,
        # and whether the result shown ran on the whole body.
        edit: FlowInputs.for_exchange(state, id),
        full_ran?: false,
        # A dry run due again, the generation of the one running, and
        # whether one runs (`take_dry_run/2`, `dry_ran/2`).
        dry_due?: false,
        dry_gen: 0,
        updating?: false
      },
      state,
      user
    )
  end

  defp recorded_steps(:source, _state, _exchange_id, _user), do: nil

  defp recorded_steps(_kind, state, exchange_id, user) do
    if new?(state) do
      nil
    else
      ApiActions.recorded_steps(to_string(state.pipeline.id), exchange_id, user, state.tenant_id)
    end
  end

  # Executions' As recorded draws nothing of a dry run: the preview holds
  # the exchange and its executions, and a dry run for the step editors'
  # template values alone is due, off the host's process (`hover_dry`).
  defp dry_run(preview, %{} = state, user) do
    if recorded_view?(state),
      do: without_dry(preview),
      else: run_dry(preview, state, user)
  end

  # What a dry run takes of the pipeline as the flow draws it: the draft
  # when the user has it open, else the saved one (`PreviewSetup.pipeline/2`).
  @doc """
  The pipeline as drawn, as a dry run takes it (`PreviewSetup.pipeline/2`),
  with the step outputs kept on the pipeline as the preview last read them
  (`FlowRuns`).
  """
  @spec preview_pipeline(t()) :: map()
  def preview_pipeline(state) do
    saved =
      case FlowRuns.outputs(state) do
        %{} = outputs -> Map.put(state.pipeline, :step_outputs, outputs)
        nil -> state.pipeline
      end

    PreviewSetup.pipeline(state.drawn_from, saved)
  end

  # The pipeline as drawn run against the Preview's exchange, as the
  # editor's preview runs it (`PreviewSetup.run/4`): again on every change
  # to the draft; the exchange and its inputs are read once.
  defp run_dry(preview, state, user) do
    pipeline = preview_pipeline(state)
    {values, _sample} = FlowInputs.run_values(%{state | preview: preview}, pipeline, user)
    {sample, preview} = FlowInputs.take_sample(preview)

    put_dry(
      preview,
      PreviewSetup.run_with(pipeline, preview.setup, user, state.tenant_id, values, sample,
        ignore_cache: ignore_cache?(state),
        called_drafts: called_drafts(state)
      )
    )
  end

  # The dry run's result, and what the canvas draws in each step's box of
  # it (`canvas`, path => `FlowStepChanges.compact/1`'s rows), worked out
  # once here rather than on every render.
  defp put_dry(preview, dry) do
    canvas =
      case dry do
        {:ok, result} ->
          result
          |> PreviewSetup.outcomes()
          |> Enum.group_by(&to_string(Map.get(&1, :path)))
          |> Map.new(fn {path, steps} -> {path, FlowStepChanges.compact(steps)} end)
          |> Map.reject(fn {_path, rows} -> rows == [] end)

        _none ->
          %{}
      end

    preview
    |> Map.put(:dry, dry)
    |> Map.put(:canvas, canvas)
    |> Map.put(:json_paths, body_paths(dry, preview))
  end

  @no_json_paths %{request: [], response: []}

  @doc """
  The JSON paths the step editors offer as completions, as the editor's
  (`PreviewRuntime`): the key names and array positions of the preview's
  two bodies, never values; none without a preview.
  """
  @spec json_paths(t()) :: %{request: [String.t()], response: [String.t()]}
  def json_paths(%{preview: %{json_paths: %{} = paths}}), do: paths
  def json_paths(_state), do: @no_json_paths

  # Each side's body as the dry run gave it to the body steps, else the
  # exchange's body stored as text, else the body that went through (which
  # can be an answer the dry run gave instead, when it failed). Worked out
  # once per dry run.
  defp body_paths(dry, preview) do
    Map.new([:request, :response], fn side ->
      {side, JsonPaths.paths(side_body(dry, preview, side))}
    end)
  end

  defp side_body(dry, preview, side) do
    result =
      case dry do
        {:ok, result} -> result
        _none -> %{}
      end

    Enum.find_value(
      [
        dig(result, [:bodies, side, :before]),
        stored_body(preview, side),
        dig(result, [:passed, side, :body])
      ],
      &(is_binary(&1) and &1 != "" and &1)
    )
  end

  # `get_in/2` over maps only: a side's entry need not be one (none, or a
  # body the dry run could not show).
  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: map |> Map.get(key) |> dig(rest)
  defp dig(_other, _keys), do: nil

  defp stored_body(%{exchange: %{} = exchange}, :request),
    do: Map.get(exchange, :request_text_body)

  defp stored_body(%{exchange: %{} = exchange}, :response),
    do: Map.get(exchange, :response_text_body)

  defp stored_body(_preview, _side), do: nil

  @doc """
  What the canvas draws in each step's box (`put_dry/2`), path => rows,
  in Configuration and Executions while the dry run has a result.
  """
  @spec canvas_changes(t()) :: %{String.t() => [map()]}
  def canvas_changes(%{details_tab: :executions, preview: %{}} = state) do
    if recorded_view?(state), do: recorded_canvas(state), else: state.preview[:canvas] || %{}
  end

  def canvas_changes(%{details_tab: tab, preview: %{canvas: canvas}}) when tab in @preview_tabs,
    do: canvas

  def canvas_changes(_state), do: %{}

  # The draft changed: the dry run is due again, off the host's process
  # (`take_dry_run/2`); the last result shows meanwhile.
  defp redo_dry_run(%{preview: %{setup: _} = preview} = state, _user) do
    if recorded_view?(state), do: state, else: %{state | preview: %{preview | dry_due?: true}}
  end

  defp redo_dry_run(state, _user), do: state

  @doc "The dry run due again (a step's kept output changed, `FlowRuns`)."
  @spec dry_run_again(t()) :: t()
  def dry_run_again(state), do: redo_dry_run(state, nil)

  # ── response caches in the Preview ──────────────────────────────────

  @doc "Whether the Preview ignores cached responses (`Preview`'s `:ignore_cache`)."
  @spec ignore_cache?(t()) :: boolean()
  def ignore_cache?(state), do: Map.get(state, :ignore_cache?, false) == true

  @doc """
  The Preview's "Ignore cached entries" switched: every response cache
  lookup of the dry run misses and reads nothing, or reads again; the
  dry run is due again.
  """
  @spec toggle_ignore_cache(t()) :: t()
  def toggle_ignore_cache(state),
    do: state |> Map.put(:ignore_cache?, not ignore_cache?(state)) |> dry_run_again()

  @doc """
  Whether the pipeline as drawn has a response cache: a Response cache
  step (`Plugins.ResponseCache`) or a cache around the Upstream step
  (`Pipelines.Flow.pivot_cache?/1`).
  """
  @spec response_caches?(t()) :: boolean()
  def response_caches?(state), do: has_response_cache?(state.drawn_from)

  @doc "Whether the saved pipeline has a response cache whose entries Clear empties."
  @spec saved_response_caches?(t()) :: boolean()
  def saved_response_caches?(state),
    do: not new?(state.pipeline) and has_response_cache?(state.pipeline)

  defp has_response_cache?(pipeline) do
    pipeline
    |> Flow.sections()
    |> Enum.flat_map(fn {name, nodes} -> Node.flatten(nodes, name) end)
    |> Enum.any?(fn {node, _path} ->
      is_map(node) and
        (Flow.pivot_cache?(node) or StepAnalysis.response_cache_settings(node) != nil)
    end)
  end

  @doc """
  What a node's details show of the exchange's own response, the one
  before the pipelines (`FlowExchangeDetails`' `own_response`), As
  recorded: `:upstream` for the Upstream step of the pipeline drawn that
  the run shown recorded as applied (the body it sent; a skipped one never
  reached the upstream), `:cache` for a response cache that run recorded
  as a hit (the answer it gave), else nil.
  """
  @spec own_response(t(), map()) :: :upstream | :cache | nil
  def own_response(%{pipeline: %{id: id}, preview: %{exchange_id: exchange_id}} = state, node)
      when is_binary(exchange_id) do
    with true <- to_string(Map.get(node, :pipeline_id)) == to_string(id),
         true <- recorded_view?(state),
         %{} = step <- recorded_step(state, node) do
      cond do
        Map.get(node, :plugin) == "upstream" and
            to_string(step_field(step, :outcome)) == "applied" ->
          :upstream

        cache_node?(node) and cache_status(step) == "hit" ->
          :cache

        true ->
          nil
      end
    else
      _none -> nil
    end
  end

  def own_response(_state, _node), do: nil

  defp cache_status(step) do
    case step_cache(step) do
      %{} = cache -> to_string(step_field(cache, :status))
      _none -> nil
    end
  end

  # What a response cache recorded of its lookup: a Response cache step in
  # its summary, the cache around Upstream beside it (`cache_container?/1`).
  defp step_cache(step), do: get_in_field(step, :summary, :cache) || step_field(step, :cache)

  # The run shown's entry of the node itself.
  defp recorded_step(state, node) do
    {_scope, local} = split_scope(node.path)

    case recorded_steps(state, node) do
      {:ran, _execution, steps} ->
        Enum.find(steps, &(to_string(step_field(&1, :path)) == local))

      _no_run ->
        nil
    end
  end

  @doc """
  What a response cache node's In the cache now reads
  (`FlowCacheEntry`): `%{pipeline_id, sections, step_id, key}`, the drawn
  pipeline's saved sections and the key the run shown looked up (its
  entry's `cache.key`), or nil for any other node, a node of another
  pipeline, or a run that recorded no key. The store itself is worked out
  by the component (`cache_ref/4`), once per pipeline and step, not on
  each render.
  """
  @spec cache_entry_target(t(), map()) :: map() | nil
  def cache_entry_target(%{pipeline: %{id: id}} = state, %{step_id: step_id} = node)
      when is_binary(step_id) do
    with true <- cache_node?(node),
         true <- to_string(Map.get(node, :pipeline_id)) == to_string(id),
         key when is_binary(key) <- recorded_cache_key(state, node) do
      %{
        pipeline_id: to_string(id),
        sections: Flow.sections(state.pipeline),
        step_id: step_id,
        key: key
      }
    else
      _none -> nil
    end
  end

  def cache_entry_target(_state, _node), do: nil

  @doc "The store a pipeline's response cache `step_id` reads (`ResponseCacheStores`), or nil."
  @spec cache_ref(String.t() | nil, String.t(), map(), String.t()) :: term() | nil
  def cache_ref(tenant_id, pipeline_id, sections, step_id) do
    tenant_id
    |> ResponseCacheStores.caches(pipeline_id, sections)
    |> Enum.find_value(&(&1.id == step_id && &1.ref))
  end

  # A Response cache step, or the cache around Upstream (in Implementation,
  # where it stands alone): a cache container elsewhere wraps other steps
  # and answers with no response.
  defp cache_node?(%{plugin: "response_cache"}), do: true
  defp cache_node?(%{kind: :cache, path: "implementation/" <> _rest}), do: true
  defp cache_node?(_node), do: false

  defp recorded_cache_key(state, node) do
    case recorded_step(state, node) do
      %{} = step -> step |> step_cache() |> cache_key()
      nil -> nil
    end
  end

  defp cache_key(%{} = cache), do: step_field(cache, :key)
  defp cache_key(_none), do: nil

  @doc """
  Clears the entries of the saved pipeline's response caches on this
  instance (`Pipelines.ResponseCacheStores`), for a user who may write
  the pipeline, and runs the Preview again; the notice says how many were
  removed, or why none were.
  """
  @spec clear_response_caches(t()) :: t()
  def clear_response_caches(%{can_write?: true} = state) do
    caches =
      ResponseCacheStores.caches(
        state.tenant_id,
        to_string(state.pipeline.id),
        Flow.sections(state.pipeline)
      )

    case ResponseCacheStores.clear(state.tenant_id, caches) do
      {:ok, removed} ->
        Logger.info(
          "Pipeline flow: cleared #{removed} cached responses of pipeline #{state.pipeline.id}"
        )

        %{state | edit_notice: {:info, cleared_message(removed)}} |> dry_run_again()

      {:error, reason} ->
        Logger.error(
          "Pipeline flow: the cached responses of pipeline #{state.pipeline.id} were not cleared: " <>
            inspect(reason)
        )

        %{state | edit_notice: {:error, "The cached responses could not be cleared."}}
    end
  end

  def clear_response_caches(state) do
    Logger.warning(
      "Pipeline flow: refused to clear the cached responses of pipeline #{state.pipeline.id}: " <>
        "the user may not write it"
    )

    %{state | edit_notice: {:error, "You may not change this pipeline."}}
  end

  defp cleared_message(0), do: "No cached responses to clear on this instance."
  defp cleared_message(1), do: "Cleared 1 cached response on this instance."
  defp cleared_message(n), do: "Cleared #{n} cached responses on this instance."

  @doc """
  A dry run to start, when one is due (the drawn pipeline changed since
  the last): `{state, fun}` with the Preview marked updating, for the
  host's `start_async(:flow_dry_run, fun)`, or `{state, nil}`. Its
  result goes to `dry_ran/2`; one a newer run replaced is dropped.
  """
  @spec take_dry_run(t(), term()) :: {t(), (-> {integer(), term()}) | nil}
  def take_dry_run(%{preview: %{dry_due?: true} = preview} = state, user) do
    cond do
      not recorded_view?(state) -> start_dry_run(state, preview, user)
      hover_wanted?(state) -> start_hover_run(state, preview, user)
      # Due until a step whose editor reads the values is selected.
      true -> {state, nil}
    end
  end

  def take_dry_run(state, _user), do: {state, nil}

  # As recorded runs a dry run for the step editors' template values
  # alone, and only once a step is selected: its editor is what reads them.
  defp hover_wanted?(%{selected: %{kind: :step}}), do: true
  defp hover_wanted?(_state), do: false

  # The hover run of As recorded: the recorded request and inputs, none of
  # what Preview's Inputs, Request end or whole-body run hold (a fresh
  # `FlowInputs.new/1` in their place, the sampling kept), and the Preview
  # not marked updating: nothing it draws changes.
  defp start_hover_run(state, preview, user) do
    generation = preview.dry_gen + 1
    pipeline = preview_pipeline(state)
    setup = preview.setup
    tenant_id = state.tenant_id
    recorded = %{preview | edit: FlowInputs.new(FlowInputs.sampling(state))}
    {values, sample} = FlowInputs.run_values(%{state | preview: recorded}, pipeline, user)
    opts = [ignore_cache: ignore_cache?(state), called_drafts: called_drafts(state)]

    fun = fn ->
      {generation, PreviewSetup.run_with(pipeline, setup, user, tenant_id, values, sample, opts)}
    end

    preview =
      Map.merge(preview, %{dry_due?: false, dry_gen: generation, hover_running?: true})

    {%{state | preview: preview}, fun}
  end

  defp start_dry_run(state, preview, user) do
    generation = preview.dry_gen + 1
    pipeline = preview_pipeline(state)
    setup = preview.setup
    tenant_id = state.tenant_id
    {values, _sample} = FlowInputs.run_values(state, pipeline, user)
    {sample, preview} = FlowInputs.take_sample(preview)
    opts = [ignore_cache: ignore_cache?(state), called_drafts: called_drafts(state)]

    fun = fn ->
      {generation, PreviewSetup.run_with(pipeline, setup, user, tenant_id, values, sample, opts)}
    end

    preview = %{preview | dry_due?: false, dry_gen: generation, updating?: true}
    {%{state | preview: preview}, fun}
  end

  @doc "A dry run left running by a host that went away (a Workbench tab switched from): due again."
  @spec resume_dry_run(t()) :: t()
  def resume_dry_run(%{preview: %{updating?: true} = preview} = state),
    do: %{state | preview: %{preview | updating?: false, dry_due?: true}}

  def resume_dry_run(%{preview: %{hover_running?: true} = preview} = state),
    do: %{state | preview: %{preview | hover_running?: false, dry_due?: true}}

  def resume_dry_run(state), do: state

  @doc "The `:flow_dry_run` result, from the host's `handle_async/3`."
  @spec dry_ran(t(), {:ok, {integer(), term()}} | {:exit, term()}) :: t()
  def dry_ran(%{preview: %{dry_gen: generation} = preview} = state, {:ok, {generation, dry}}) do
    if recorded_view?(state),
      do: %{state | preview: Map.merge(preview, %{hover_dry: dry, hover_running?: false})},
      else: %{state | preview: %{put_dry(preview, dry) | updating?: false}}
  end

  def dry_ran(%{preview: %{}} = state, {:ok, {_older, _dry}}), do: state

  def dry_ran(%{preview: %{} = preview} = state, {:exit, reason}) do
    Logger.error("Pipeline flow: the dry run of #{state.pipeline.id} failed: #{inspect(reason)}")
    %{state | preview: Map.merge(preview, %{updating?: false, hover_running?: false})}
  end

  def dry_ran(state, _result), do: state

  @doc "The Preview's exchange read, when it is not (a flow switched to another exchange)."
  @spec ensure_preview(t(), term()) :: t()
  def ensure_preview(%{preview: nil} = state, user), do: load_preview(state, user)
  def ensure_preview(state, _user), do: state

  @doc "Previews against another option: `opened`, `source` or `last`, as sent."
  @spec set_preview_source(t(), String.t(), term()) :: t()
  def set_preview_source(state, source, user) do
    kind =
      case source do
        "opened" -> :opened
        "selected" -> :selected
        "source" -> :source
        "last" -> :last
        _other -> state.preview_choice
      end

    load_preview(%{state | preview_choice: kind}, user)
  end

  @doc """
  The exchange the pipeline as drawn links (the draft's, while one is
  drawn), or nil.
  """
  @spec linked_exchange_id(t()) :: String.t() | nil
  # Executions drawing another revision: the flow's own link, as opened
  # (`FlowExecutionMode`); a revision's version need not hold it.
  def linked_exchange_id(%{executions: %{home: %{linked: linked}}}), do: linked

  def linked_exchange_id(%{drawn_from: drawn}),
    do: Map.get(drawn, :source_exchange_id) || Map.get(drawn, "source_exchange_id")

  @doc """
  The Preview after the linked exchange changed: read again now when it
  shows the linked one (or nothing), else when it is next shown.
  """
  @spec relink_preview(t(), term()) :: t()
  def relink_preview(%{preview_choice: choice} = state, user) when choice in [:source, nil] do
    if state.details_tab in @preview_tabs,
      do: set_preview_source(state, "source", user),
      else: %{state | preview: nil, preview_choice: nil}
  end

  def relink_preview(state, _user), do: state

  @doc """
  Reads the last match again (the ↻ after it). A Preview on the last
  match, or with nothing to preview, follows it; any other stays.
  """
  @spec refresh_last_match(t(), term()) :: t()
  def refresh_last_match(state, user) do
    state = %{
      state
      | last_match: fetch_last_match(state, user)
    }

    if state.preview_choice in [:last, nil], do: load_preview(state, user), else: state
  end

  defp exchange_time(id) do
    case UUIDv7.to_datetime(id) do
      {:ok, at} -> at
      _not_v7 -> nil
    end
  end

  @doc """
  What the Preview's exchange recorded of `node` (`select/2`'s): `:no_run`
  when it recorded no run of the node's pipeline, else `{:ran, execution,
  steps}` with the recorded entries of the node and of the nodes inside it
  (an empty list: the step did not run on that exchange).
  """
  @spec recorded_steps(t(), map()) :: :no_run | {:ran, struct(), [map()]}
  def recorded_steps(%{preview: %{}} = state, node) do
    {scope, local} = split_scope(node.path)
    prefix = if scope, do: scope <> ":", else: ""

    case Map.get(scope_runs(state), prefix) do
      nil ->
        :no_run

      {execution, recorded} ->
        # A step inside an inline For each or Async is recorded under it.
        recorded =
          if EditorTree.in_scope?(local), do: with_inline_steps(recorded), else: recorded

        steps =
          Enum.filter(recorded, fn step ->
            path = to_string(step_field(step, :path))
            path == local or String.starts_with?(path, local <> "/")
          end)

        {:ran, execution, steps}
    end
  end

  def recorded_steps(_state, _node), do: :no_run

  @doc """
  The exchange a link from this flow to another pipeline's flow carries
  (a Call step's callee, a wrapper): the one the Preview shows, else the
  one the flow was opened with.
  """
  @spec link_exchange(t()) :: String.t() | nil
  def link_exchange(%{preview: %{exchange_id: id}}), do: id
  def link_exchange(state), do: state.opened_exchange_id

  # The run behind every drawn scope, by its path prefix (`""`, `"w0:"`,
  # `"c0:"`): `{execution | :dry, steps}`. The pipeline's own is the dry
  # run of it as drawn (`:dry`, the editor's preview); each wrapper's is
  # its recorded run (`run_of/2`); a callee drawn in a Call step
  # (`calls`) is what that Call step recorded of it, in its caller's run,
  # so a caller comes before its callees (`call_frame()`'s `index`).
  defp scope_runs(%{preview: %{executions: executions}} = state) do
    own =
      case state.preview do
        %{dry: {:ok, result}} ->
          if recorded_view?(state),
            do: recorded_root("", state.pipeline, executions),
            else: [{"", {:dry, PreviewSetup.outcomes(result)}}]

        _no_dry_run ->
          recorded_root("", state.pipeline, executions)
      end

    roots =
      state.wrappers
      |> Enum.flat_map(&recorded_root(&1.scope <> ":", &1.pipeline, executions))
      |> Kernel.++(own)
      |> Map.new()

    state.calls
    |> Enum.sort_by(fn {_path, frame} -> frame.index end)
    |> Enum.reduce(roots, fn {call_key, frame}, runs ->
      {client_scope, local_key} = split_scope(call_key)
      local = FlowGraph.callee_owner(local_key)
      caller = if client_scope, do: client_scope <> ":", else: ""

      with {execution, steps} <- Map.get(runs, caller),
           %{} = call <- Enum.find(steps, &(to_string(step_field(&1, :path)) == local)),
           [_ | _] = calls <- callee_steps(call, call_key, frame) do
        Map.put(runs, frame.scope <> ":", {execution, calls})
      else
        _not_recorded -> runs
      end
    end)
  end

  defp scope_runs(_state), do: %{}

  # What a step recorded of the callee drawn in `frame`: a Call step's
  # `calls` are the callee's steps; a Script's are one entry per call,
  # the last call to the frame's pipeline holding its steps.
  defp callee_steps(step, call_key, frame) do
    entries = step |> step_field(:calls) |> List.wrap() |> Enum.filter(&is_map/1)
    local = FlowGraph.callee_owner(call_key)

    if local == call_key do
      entries
    else
      %{call_key => frame}
      |> FlowGraph.script_callee_runs(local, entries)
      |> Enum.flat_map(fn {_scope, steps} -> steps end)
    end
  end

  @doc """
  The steps the preview's exchange recorded for this pipeline (its own
  execution, else a Call step's that called it), or `[]`.
  """
  @spec recorded_steps(t()) :: [map()]
  def recorded_steps(%{preview: %{executions: executions}, pipeline: pipeline})
      when is_list(executions) do
    case run_of(executions, pipeline.id) do
      {_execution, steps} -> steps
      nil -> []
    end
  end

  def recorded_steps(_state), do: []

  defp recorded_root(prefix, pipeline, executions) do
    case run_of(executions, pipeline.id) do
      nil -> []
      run -> [{prefix, run}]
    end
  end

  # The recorded run of `pipeline_id` on the exchange and its steps: its
  # own execution, else a Call step's that called it (a called pipeline is
  # recorded under the Call step, `calls`, at any depth of calls).
  defp run_of(executions, pipeline_id) do
    pipeline_id = to_string(pipeline_id)

    case Enum.find(executions, &(to_string(&1.pipeline_id) == pipeline_id)) do
      nil ->
        Enum.find_value(executions, fn execution ->
          case called_steps(execution_steps(execution), pipeline_id) do
            nil -> nil
            steps -> {execution, pivot_skipped(steps)}
          end
        end)

      execution ->
        {execution, pivot_skipped(execution_steps(execution))}
    end
  end

  @doc """
  `steps` (one pipeline's recorded run) with its pivot (Upstream,
  Continue) shown skipped when a step of its Before answered and its After
  ran from below that step's Close (`skipped_to`, a Response cache hit, a
  Throttle or Circuit breaker skipping to After). The runner records it so
  (`Runner`'s `record_pivot`); a recording made before it did says
  `applied`, with the answer as the pivot's outputs.
  """
  @spec pivot_skipped([map()]) :: [map()]
  def pivot_skipped(steps) do
    case answered_on_request(steps) do
      nil -> steps
      reason -> Enum.map(steps, &skip_pivot(&1, reason))
    end
  end

  @doc """
  Why the run's pivot never ran, as the runner says it (`Runner`'s
  `record_pivot`), or nil: a step of Before answered, its After running
  from below that step's Close ("the cache answered" for a Response
  cache step's hit, "Before answered" for a Throttle or Circuit breaker),
  or the cache around Upstream hit.
  """
  @spec answered_on_request([map()]) :: String.t() | nil
  def answered_on_request(steps) do
    case Enum.find(steps, &before_answered?/1) do
      %{} = step ->
        if cache_status(step) == "hit", do: "the cache answered", else: "Before answered"

      nil ->
        if Enum.any?(steps, &pivot_hit?/1), do: "the cache answered"
    end
  end

  defp pivot_hit?(step), do: pivot_cache?(step) and cache_status(step) == "hit"

  defp before_answered?(step) do
    to_string(step_field(step, :outcome)) == "responded" and
      String.starts_with?(to_string(step_field(step, :path)), "before/") and
      is_binary(get_in_field(step, :summary, :skipped_to))
  end

  # The cache around Upstream records its lookup as an entry of its own
  # (`type: cache`, its `cache` beside the summary), in Implementation,
  # where it stands alone; a cache container elsewhere wraps other steps
  # and its hit answers nothing.
  defp pivot_cache?(step) do
    to_string(step_field(step, :type)) == "cache" and
      String.starts_with?(to_string(step_field(step, :path)), "implementation/")
  end

  defp skip_pivot(step, reason) do
    pivot? =
      to_string(step_field(step, :plugin)) in ["upstream", "continue"] and
        String.starts_with?(to_string(step_field(step, :path)), "implementation/") and
        to_string(step_field(step, :outcome)) == "applied"

    cond do
      not pivot? ->
        step

      Map.has_key?(step, "outcome") ->
        %{step | "outcome" => "skipped", "summary" => %{"reason" => reason}}

      true ->
        %{step | outcome: :skipped, summary: %{reason: reason}}
    end
  end

  defp get_in_field(step, key, inner) do
    case step_field(step, key) do
      %{} = map -> step_field(map, inner)
      _none -> nil
    end
  end

  # A Call or For each step's entry, or one call a Script's
  # `pipeline.call` made (`RecordedCalls`); a step that made calls holds
  # those entries under its `calls`.
  @doc """
  The revision of `pipeline_id` a call recorded on `executions` (a Call
  step's `summary.pipeline_revision`, at any depth of calls), or nil: what
  a called pipeline ran at, whose own row the exchange's executions leave
  out (`ExchangeExecutions`).
  """
  @spec called_revision([map()], String.t() | Ecto.UUID.t()) :: pos_integer() | nil
  def called_revision(executions, pipeline_id) when is_list(executions) do
    pipeline_id = to_string(pipeline_id)

    Enum.find_value(executions, fn execution ->
      execution |> execution_steps() |> call_revision(pipeline_id)
    end)
  end

  def called_revision(_executions, _pipeline_id), do: nil

  defp call_revision(steps, pipeline_id) do
    Enum.find_value(steps, fn step ->
      called =
        RecordedCalls.call?(step) and
          to_string(RecordedCalls.callee_id(step) || "") == pipeline_id

      case if(called, do: step |> step_field(:summary) |> summary_revision()) do
        nil -> call_revision(RecordedCalls.nested(step), pipeline_id)
        revision -> revision
      end
    end)
  end

  defp summary_revision(%{} = summary) do
    case Map.get(summary, "pipeline_revision", Map.get(summary, :pipeline_revision)) do
      revision when is_integer(revision) and revision > 0 -> revision
      _none -> nil
    end
  end

  defp summary_revision(_summary), do: nil

  defp called_steps(steps, pipeline_id) do
    Enum.find_value(steps, fn step ->
      # A callee's body-phase steps are recorded under the Call step's
      # phase keys (`RecordedCalls.fold_phases/1`).
      calls = step |> RecordedCalls.fold_phases() |> RecordedCalls.nested()

      called =
        RecordedCalls.call?(step) and
          to_string(RecordedCalls.callee_id(step) || "") == pipeline_id

      cond do
        called and calls != [] -> calls
        calls != [] -> called_steps(calls, pipeline_id)
        true -> nil
      end
    end)
  end

  @doc """
  The outcome every drawn node recorded on the Preview's exchange, by the
  node's flow path (`%{outcome, label}`: the label says which branch a
  choice took), and the scopes (`""` for the pipeline, `"w0:"`, …)
  whose pipeline has a recorded run there: a node of such a scope that is
  missing from the map did not run. Empty outside Configuration, Executions
  and Tests.
  """
  @spec outcomes(t()) :: {%{String.t() => %{outcome: String.t(), label: String.t()}}, MapSet.t()}
  # Configuration and Executions: the live preview of the pipeline as drawn,
  # run again as it changes.
  def outcomes(%{details_tab: tab, preview: %{}} = state) when tab in @preview_tabs,
    do: state |> scope_runs() |> outcome_map()

  # Tests: the picked test's run (`FlowTests.scope_runs/1`).
  def outcomes(%{details_tab: :tests} = state),
    do:
      state
      |> FlowTests.scope_runs()
      |> Map.new(fn {prefix, steps} -> {prefix, {:test, steps}} end)
      |> outcome_map()

  def outcomes(_state), do: {%{}, MapSet.new()}

  @doc """
  The dry run's match in Configuration and Executions (`Preview`'s `match`:
  whether the request matched, the host and each condition, and `us`, the
  time matching took), nil outside them or before the dry run is in.
  """
  @spec dry_match(t()) :: map() | nil
  # As recorded: the execution says the request matched, not each
  # condition, and how long the cascade took to find this pipeline
  # (`recorded?`, `recorded_match/1`).
  def dry_match(%{details_tab: :executions, preview: %{}} = state) do
    cond do
      recorded_view?(state) -> recorded_match(state)
      match?(%{dry: {:ok, %{match: %{}}}}, state.preview) -> elem(state.preview.dry, 1).match
      true -> nil
    end
  end

  def dry_match(%{details_tab: tab, preview: %{dry: {:ok, %{match: %{} = match}}}})
      when tab in @preview_tabs,
      do: match

  def dry_match(_state), do: nil

  @doc """
  The context values of the dry run in Configuration and Executions
  (`FlowContextValues`), `%{}` outside them or before the dry run is in.
  """
  @spec context_values(t()) :: FlowContextValues.t()
  def context_values(%{details_tab: tab, preview: %{dry: {:ok, result}}, calls: calls} = state)
      when tab in @preview_tabs do
    if recorded_view?(state), do: %{}, else: FlowContextValues.build(result, calls)
  end

  def context_values(_state), do: %{}

  @doc """
  The inputs the dry run's Call, For each and Script steps passed, in
  Configuration and Executions (`FlowCallInputs`), `%{}` outside them or
  before the dry run is in.
  """
  @spec call_inputs(t()) :: FlowCallInputs.t()
  def call_inputs(%{details_tab: tab, preview: %{dry: {:ok, result}}, calls: calls} = state)
      when tab in @preview_tabs do
    if recorded_view?(state), do: %{}, else: FlowCallInputs.build(result, calls)
  end

  def call_inputs(_state), do: %{}

  @doc """
  The preview without its dry run's result, as Executions' As recorded
  holds it: the exchange and its executions alone (`FlowExecutionMode`),
  with a dry run due for the step editors' template values (`hover_dry`).
  A run still out is dropped when it returns (`dry_gen` moves on): a
  Preview run holds Preview's edits, which the hover leaves out.
  """
  @spec without_dry(preview() | term()) :: preview() | term()
  def without_dry(%{setup: _} = preview),
    do:
      preview
      |> put_dry(nil)
      |> Map.update(:dry_gen, 1, &(&1 + 1))
      |> Map.merge(%{hover_dry: nil, hover_running?: false, dry_due?: true, updating?: false})

  def without_dry(preview), do: preview

  # The match As recorded: the execution says the request matched
  # (`conditions_matched`), not how each condition held, and how long the
  # cascade took to find this pipeline (`match_ns`, the pipelines passed
  # over on the way included; none on a row recorded before it was kept).
  defp recorded_match(%{preview: %{executions: executions}, pipeline: pipeline})
       when is_list(executions) do
    case Enum.find(executions, &(to_string(&1.pipeline_id) == to_string(pipeline.id))) do
      nil ->
        nil

      execution ->
        %{
          matched?: Map.get(execution, :conditions_matched) != false,
          us: recorded_match_us(execution),
          us_label: "Time to find this pipeline: matching it and the pipelines tried before it",
          recorded?: true,
          host?: nil,
          conditions: []
        }
    end
  end

  defp recorded_match(_state), do: nil

  defp recorded_match_us(execution) do
    summary = Map.get(execution, :summary) || %{}

    case Map.get(summary, "match_ns", Map.get(summary, :match_ns)) do
      ns when is_integer(ns) -> ns / 1000
      _none -> nil
    end
  end

  # What each step's box draws As recorded: the writes its recorded Changes
  # record names (`written`, every phase's), masked under the tenant as the
  # executions views and the step's details here mask them
  # (`PipelineExecutionComponents.step_changes/2`), by the step's path in
  # its scope; a failure's message first. Only recorded runs reach it
  # (`scope_runs/1` As recorded), each masked under the flow's tenant.
  defp recorded_canvas(state) do
    state
    |> scope_runs()
    |> Enum.flat_map(fn {prefix, {_execution, steps}} ->
      scope = state.tenant_id

      steps
      |> with_inline_steps()
      |> Enum.map(&{prefix <> to_string(step_field(&1, :path)), &1})
      |> Enum.map(fn {path, step} -> {path, FlowStepChanges.recorded_rows(step, scope)} end)
    end)
    |> Enum.reduce(%{}, fn {path, rows}, acc -> Map.update(acc, path, rows, &(&1 ++ rows)) end)
    |> Map.reject(fn {_path, rows} -> rows == [] end)
  end

  @doc """
  `steps` with what each inline For each among them recorded of the steps
  it holds, at any depth, after it: a run keeps those under the loop's
  iterations (`calls`), at their stored paths. A called pipeline's steps
  are not among them, their paths being that pipeline's own.
  """
  @spec with_inline_steps([map()]) :: [map()]
  def with_inline_steps(steps), do: Enum.flat_map(steps, &[&1 | inline_steps(&1)])

  # A For each keeps them under its iterations; an Async run in place (a
  # dry run) keeps them as its calls. A live Async's run is an exchange of
  # its own, so it keeps none.
  defp inline_steps(step) do
    case to_string(step_field(step, :plugin)) do
      "for_each" ->
        step
        |> recorded_calls()
        |> Enum.flat_map(&recorded_calls/1)
        |> held_under(step, "/each/")

      "async" ->
        step |> recorded_calls() |> held_under(step, "/async/")

      _other ->
        []
    end
  end

  defp held_under(calls, step, segment) do
    inside = to_string(step_field(step, :path)) <> segment

    calls
    |> Enum.filter(&String.starts_with?(to_string(step_field(&1, :path)), inside))
    |> with_inline_steps()
  end

  defp recorded_calls(step),
    do: step |> step_field(:calls) |> List.wrap() |> Enum.filter(&is_map/1)

  defp outcome_map(runs) do
    runs
    |> Enum.reduce({%{}, MapSet.new()}, fn {prefix, {_execution, steps}}, {map, scopes} ->
      map =
        steps
        |> with_inline_steps()
        |> Enum.reduce(map, fn step, map ->
          Map.update(map, prefix <> to_string(step_field(step, :path)), shown_outcome(step), fn
            %{outcome: "skipped"} = shown ->
              step |> shown_outcome() |> add_time(shown.time_us)

            shown ->
              failed_over(shown, step)
          end)
        end)

      {map, MapSet.put(scopes, prefix)}
    end)
  end

  # A step seen again (another phase, another iteration of a loop): the
  # failure of any of them is what its box says.
  defp failed_over(shown, step) do
    if phase_outcome(step) == "failed" and shown.outcome != "failed",
      do: step |> shown_outcome() |> add_time(shown.time_us),
      else: add_time(shown, step_time_us(step))
  end

  # A step records an outcome per phase: the head's, and the response
  # head's and each body's beside it. The one the diagram shows is the
  # first that did something: a Respond skipped on the head that answered
  # in the body phase is "responded". A dry run lists the step once per
  # phase instead (`PreviewSetup.outcomes/1`): `outcomes/1` keeps the first
  # of those that was not skipped the same way.
  # A Response cache step says its lookup (hit, miss, bypass) and its
  # Close whether it kept the response, as a cache container does
  # (`CacheOutcome.step/3`).
  defp shown_outcome(step) do
    outcome = phase_outcome(step)

    case CacheOutcome.step(step_field(step, :plugin), outcome, step_field(step, :summary)) do
      %{outcome: cached, label: label} ->
        %{outcome: cached, label: label, time_us: step_time_us(step)}

      nil ->
        %{outcome: outcome, label: outcome_label(outcome, step), time_us: step_time_us(step)}
    end
  end

  # The time beside the outcome is the step's, every phase it ran in
  # summed: a recorded entry keeps the later phases' outcomes inside it
  # (`response`, the bodies', as `phase_outcome/1` reads them, and
  # `StepOutcomes.costs/1` sums them), a dry run lists the step once per
  # phase instead. nil when no entry recorded one, as a container's does
  # not.
  defp step_time_us(step) do
    [
      step,
      step_field(step, :request),
      step_field(step, :response),
      body_outcome(step, :request),
      body_outcome(step, :response)
    ]
    |> Enum.flat_map(fn
      %{} = entry ->
        case step_field(entry, :time_us) do
          us when is_integer(us) -> [us]
          _none -> []
        end

      _none ->
        []
    end)
    |> case do
      [] -> nil
      times -> Enum.sum(times)
    end
  end

  defp add_time(%{time_us: nil} = shown, us), do: %{shown | time_us: us}
  defp add_time(shown, nil), do: shown
  defp add_time(shown, us), do: %{shown | time_us: shown.time_us + us}

  # A choice says which branch it took, as the executions do: none held
  # is why everything in it is faded.
  defp outcome_label("branched", step) do
    case step_field(step, :branch) do
      index when is_integer(index) -> named_branch(index, step_field(step, :branch_name))
      "otherwise" -> "otherwise"
      nil -> "no branch held"
      other -> to_string(other)
    end
  end

  defp outcome_label(outcome, _step), do: outcome

  defp phase_outcome(step) do
    phases =
      [step_field(step, :response) | Enum.map([:request, :response], &body_outcome(step, &1))]
      |> Enum.filter(&is_map/1)
      |> Enum.map(&step_field(&1, :outcome))

    [step_field(step, :outcome) | phases]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.find(&(&1 != "skipped"))
    |> Kernel.||(to_string(step_field(step, :outcome) || "unknown"))
  end

  defp body_outcome(step, side),
    do: ExchangeChanges.step_body_outcome(step, side)

  defp execution_steps(execution) do
    summary = Map.get(execution, :summary) || %{}

    summary
    |> Map.get("steps", Map.get(summary, :steps))
    |> List.wrap()
    |> Enum.filter(&is_map/1)
  end

  defp step_field(step, key), do: Map.get(step, Atom.to_string(key), Map.get(step, key))

  @doc """
  A flow path's scope (a wrapper's `w<n>`, a callee's `c<n>`) and its
  path in that pipeline: `"w0:before/1"` is `{"w0", "before/1"}`,
  `"before/0/branch:1/0"` is `{nil, "before/0/branch:1/0"}`. Only such a
  prefix is a scope: a branch's or a catch's segment has a colon of its
  own.
  """
  @spec split_scope(String.t()) :: {String.t() | nil, String.t()}
  def split_scope(path) do
    case Regex.run(~r/\A([wc]\d+):(.*)\z/s, path) do
      [_all, scope, local] -> {scope, local}
      nil -> {nil, path}
    end
  end

  @doc """
  The key of the pipeline's editing session (`Editing.Sessions.key/3`):
  what an `{:editing_observed, key}` names; a request's draft has its own
  (`FlowRequestDraft.key/1`). Takes the state or the pipeline itself.
  """
  @spec draft_key(t() | map()) :: Sessions.key()
  def draft_key(%{pipeline: pipeline}), do: draft_key(pipeline)
  def draft_key(pipeline), do: FlowRequestDraft.key(pipeline)

  @doc """
  Has `pid` (default the caller) told when the pipeline's draft changes
  (`Editing.Session.observe/2`), when an editing session runs for it.
  `:none` when none does: a draft opened later is seen when the flow is
  read again (a save, a Workbench tab shown again).
  """
  @spec observe_draft(t() | map(), pid()) :: :ok | :none
  def observe_draft(state, pid \\ self()) do
    # A flow at an earlier revision, or drawn read only, draws no draft.
    if historical?(state) or view_only?(state), do: :none, else: observe_session(state, pid)
  end

  defp observe_session(state, pid) do
    case Sessions.lookup(draft_key(state)) do
      nil -> :none
      session -> observe(state, session, pid)
    end
  end

  @doc """
  Has `pid` (default the caller) told when `session`, the pipeline's
  editing session, changes the draft (`Editing.Session.observe/2`), and
  when it goes down (`Editing.SessionWatch`, as
  `{:editing_observed_down, key, {:session_down, session, reason}}`).
  """
  @spec observe(t() | map(), pid(), pid()) :: :ok
  def observe(state, session, pid \\ self()) do
    Session.observe(session, pid)
    SessionWatch.watch(session, {:editing_observed_down, draft_key(state)}, pid)
  end

  @doc "Stops `observe_draft/2`."
  @spec unobserve_draft(t(), pid()) :: :ok
  def unobserve_draft(state, pid \\ self()) do
    case Sessions.lookup(draft_key(state)) do
      nil -> :ok
      session -> Session.unobserve(session, pid)
    end
  end

  @doc """
  The flow drawn again from `user`'s draft as it is now (or from the
  saved pipeline when they no longer have it open), keeping the rest and
  the step picked: what an `{:editing_observed, key}` asks for. No read
  of the database, but for the first of a version it is compared with; a save is followed by `refresh/2`, on the tenant's
  topic or when a Workbench tab is shown.
  """
  @spec follow_draft(t(), term()) :: t()
  def follow_draft(state, user) do
    if historical?(state) or view_only?(state),
      do: state,
      else:
        state
        |> draw_draft(user)
        |> FlowHistory.follow_draft()
        |> observe_new_session(state.draft)
        |> FlowExecutionMode.draft_followed(user)
  end

  # The draft drawn now is in another session than before (the one before
  # went down and a participant joined again, `Editing.SessionWatch`): the flow
  # observes the new one, or it would stop following the draft.
  defp observe_new_session(%{draft: %{session: session}} = state, before)
       when is_pid(session) do
    if match?(%{session: ^session}, before), do: state, else: tap(state, &observe(&1, session))
  end

  defp observe_new_session(state, _before), do: state

  @doc """
  Whether the flow draws the saved pipeline read only though it is the
  current revision (`build/3`'s `read_only:`, Executions' As recorded):
  its draft, if any, is neither drawn nor followed.
  """
  @spec view_only?(t() | map()) :: boolean()
  def view_only?(state), do: Map.get(state, :view_only?, false) == true

  @doc """
  Whether the diagram shows the picked execution as it was recorded
  (Executions' As recorded, `FlowExecutionMode`): the outcomes, times, the
  match, the Response end and the step's details come from the recording,
  and nothing runs.
  """
  @spec recorded_view?(t() | map()) :: boolean()
  def recorded_view?(%{details_tab: :executions, executions: %{} = executions}),
    do: Map.get(executions, :mode, :recorded) == :recorded

  def recorded_view?(_state), do: false

  defp draw_draft(state, user) do
    read = open_draft(state.pipeline, user)

    draw_read_draft(state, read, user)
  end

  @doc """
  The flow read again after pipeline `id`, one it draws, was saved
  (`{:pipeline_changed, tenant_id, id, meta}`), observing the editing
  session opened since. A save of this pipeline that another page made
  (`meta.origin`), an agent's or another user's, is told on the edit
  bar when the flow drawn is now the saved version: no unsaved changes
  of the user's stand in front of it, which the edit bar asks about
  instead (`diverged`).
  """
  @spec follow_saved(t(), term(), Meta.t(), term()) :: t()
  def follow_saved(state, id, meta, user) do
    observe_draft(state)
    fresh = state |> refresh(user) |> FlowHistory.follow(user)

    if saved_elsewhere?(state, fresh, id, meta),
      do: %{fresh | edit_notice: {:info, saved_notice(meta, user)}},
      else: fresh
  end

  @doc """
  The flow after a request's draft of the tenant changed or was discarded
  (`Pipelines.RequestDraft.topic/1`): `{:ok, state}`, or `:gone` when it was
  the one shown. The switcher follows a draft of the flow's pipeline; the
  draft shown is read again. Put into its pipeline while a test with unsaved
  changes is open here, it is `{:pipeline, state}`: the pipeline's own flow,
  with that test still open, since it is one of the pipeline's now.
  """
  @spec follow_request_draft(t(), tuple(), term()) :: {:ok, t()} | {:pipeline, t()} | :gone
  def follow_request_draft(state, {event, _tenant_id, id, meta}, user) do
    %{pipeline_id: pipeline_id} = meta

    shown? =
      case FlowRequestDraft.row(state) do
        nil -> false
        draft -> to_string(draft.id) == to_string(id)
      end

    cond do
      shown? and event == :request_draft_deleted ->
        shown_draft_gone(state, meta, user)

      shown? ->
        {:ok, state |> refresh(user) |> follow_openness(state, user) |> FlowHistory.follow(user)}

      to_string(pipeline_id) != to_string(state.pipeline.id) ->
        {:ok, follow_other_draft(state, meta, user)}

      # Its tests are the pipeline's own now.
      meta[:into_pipeline?] && Map.get(state, :tests) ->
        {:ok, state |> read_versions(user) |> FlowTests.reload(user)}

      true ->
        {:ok, state |> read_versions(user) |> FlowTests.refresh_requests(user)}
    end
  end

  # Another draft of the request this one is of: what the preview calls, and
  # the way up to the main flows.
  defp follow_other_draft(state, %{intake_id: request_id}, user) do
    if FlowRequestDraft.drawn?(state) and FlowRequestDraft.request_id(state) == request_id,
      do: refresh(state, user),
      else: state
  end

  defp shown_draft_gone(state, meta, user) do
    if meta[:into_pipeline?] && FlowTestEditing.dirty?(state),
      do: pipeline_with_test(state, user),
      else: :gone
  end

  defp pipeline_with_test(state, user) do
    case read(to_string(state.pipeline.id), user, state.tenant_id) do
      {:ok, own} ->
        own = Map.merge(own, Map.take(state, [:url_orientation, :executions_window]))

        {:pipeline,
         %{own | tests: FlowTestEditing.of_pipeline(state, user)}
         |> show_details_tab("tests", user)}

      {:error, error} ->
        Logger.warning(
          "Pipeline flow: pipeline #{state.pipeline.id} was not read when its draft went in, so " <>
            "the unsaved changes of a test were not kept: #{inspect(error)}"
        )

        :gone
    end
  end

  # The draft's request was closed, or opened again: its flow and its tests
  # are read only, or can be changed again.
  defp follow_openness(fresh, state, user) do
    open? = FlowRequestDraft.open?(fresh)

    cond do
      open? == FlowRequestDraft.open?(state) ->
        fresh

      fresh.tests ->
        FlowTests.reload(%{fresh | editing?: fresh.editing? and open?}, user)

      true ->
        %{fresh | editing?: fresh.editing? and open?}
    end
  end

  defp read_versions(state, user),
    do: %{
      state
      | versions: FlowVersions.load(to_string(state.pipeline.id), user, state.tenant_id)
    }

  # The user's own save on another page (another tab, the Workbench) says
  # so rather than naming them.
  defp saved_notice(%Meta{via: :user, actor_id: id}, %{id: id}) when is_binary(id),
    do: "You saved this pipeline on another page: this is the saved version."

  defp saved_notice(meta, _user),
    do: "#{saver(meta)} saved this pipeline: this is the saved version."

  defp saved_elsewhere?(state, fresh, id, meta) do
    to_string(id) == to_string(state.pipeline.id) and meta.origin != self() and
      later?(fresh.pipeline, state.pipeline) and not unsaved_draft?(fresh.draft)
  end

  # No draft (nil), one that did not answer (`:busy`) and one with nothing
  # unsaved all let the flow say a save was made elsewhere.
  defp unsaved_draft?(%{dirty?: true}), do: true
  defp unsaved_draft?(_draft), do: false

  defp later?(%{updated_at: %DateTime{} = fresh}, %{updated_at: %DateTime{} = drawn}),
    do: DateTime.compare(fresh, drawn) == :gt

  defp later?(_fresh, _drawn), do: false

  defp saver(%Meta{via: :assistant}), do: "The assistant"

  defp saver(%Meta{actor_name: name}) when is_binary(name) and name != "",
    do: EditingFeedback.sentence_name(name)

  defp saver(_meta), do: "Someone"

  defp draw_read_draft(state, read, user) do
    draft = draft_of(read)

    drawn_from = if draft, do: draft.document, else: state.pipeline
    flow = FlowGraph.build(drawn_from)

    state =
      %{
        state
        | flow: flow,
          drawn_from: drawn_from,
          draft: draft && Map.delete(draft, :document),
          unseen_draft?: unseen_draft?(read, state.pipeline)
      }
      |> forget_resolve_question(draft)
      |> follow_calls(FlowGraph.callee_nodes(state.flow), user)
      |> follow_script_calls(FlowGraph.script_targets(state.flow), user)
      |> redo_dry_run(user)

    if state.selected, do: select_again(state, state.selected.path, user), else: state
  end

  # The divergence row's question (`FlowEditing.confirm_resolve/2`) lasts
  # only while the draft is diverged: resolved anywhere else (the editor,
  # another tab), the next divergence starts at the two choices again, as
  # the editor's `editing_confirm` does.
  defp forget_resolve_question(state, %{diverged: diverged}) when not is_nil(diverged),
    do: state

  defp forget_resolve_question(state, _draft), do: Map.put(state, :resolve_confirm, nil)

  # The callees are drawn by the path of the Call step that runs them: a
  # draft that moved, added or changed a Call step draws them again (the
  # tenant's pipelines read for it); any other change keeps them.
  defp follow_calls(state, calls_before, user) do
    if FlowGraph.callee_nodes(state.flow) == calls_before do
      state
    else
      others = tenant_pipelines(state.pipeline, user)
      {calls, called} = calls_and_called(state.pipeline, state.flow, state.wrappers, others, user)
      owners = Enum.map(Map.keys(calls), &FlowGraph.callee_owner/1)

      %{
        state
        | calls: calls,
          called: called,
          script_called:
            script_called(state.flow, state.wrappers, calls, state.pipeline.tenant_id, user),
          call_overrides: Map.take(state.call_overrides, owners)
      }
    end
  end

  defp follow_script_calls(state, targets_before, user) do
    if FlowGraph.script_targets(state.flow) == targets_before do
      state
    else
      script_called =
        script_called(state.flow, state.wrappers, state.calls, state.pipeline.tenant_id, user)

      %{state | script_called: script_called}
    end
  end

  @doc """
  Who is in the draft and what it changed read again, for the chips and
  marks on the canvas: what an `{:editing_observed_presence, key}` asks for.
  The draft itself is not drawn again.
  """
  @spec follow_presence(t()) :: t()
  def follow_presence(%{draft: %{session: session} = draft} = state) do
    snapshot = Session.snapshot(session, draft_read_ms())

    draft =
      draft
      |> Map.merge(%{
        participants: snapshot.participants || [],
        change_items: snapshot.changes || []
      })
      |> Map.put(:own, own_clients(session))

    %{state | draft: draft}
  catch
    :exit, reason ->
      Logger.warning(
        "Pipeline flow: who is in the draft of #{state.pipeline.id} could not be read: #{inspect(reason)}"
      )

      state
  end

  def follow_presence(state), do: state

  @doc """
  What the canvas's chips and marks read (`EditingFeedback.collab/7`), nil
  without a draft. The node picked is the one whose marks the details open.
  """
  @spec collab(t(), term(), String.t()) :: map() | nil
  def collab(%{draft: %{participants: participants} = draft} = state, target, id_prefix) do
    node = mark_node(state.selected)

    EditingFeedback.collab(
      %{participant_id: draft.participant_id},
      participants,
      draft.change_items,
      %{seen: state.marks_seen},
      target,
      node && "node:" <> node,
      id_prefix
    )
  end

  def collab(_state, _target, _id_prefix), do: nil

  @doc "The document's node a selection is, for its marks."
  @spec mark_node(map() | nil) :: String.t() | nil
  def mark_node(%{kind: :match}), do: "match"
  def mark_node(%{kind: :pipeline}), do: "meta"
  def mark_node(%{step_id: id}) when is_binary(id), do: id
  def mark_node(_selected), do: nil

  @doc "The page's user has seen these marks (`editing_mark_seen`)."
  @spec marks_seen(t(), [String.t()]) :: t()
  def marks_seen(state, keys),
    do: %{state | marks_seen: MapSet.union(state.marks_seen, MapSet.new(keys))}

  @follow_draft_ms Application.compile_env(:alternera, :flow_follow_draft_ms, 300)

  @doc """
  Has the caller sent `{:flow_follow_draft, key}` a moment from now,
  unless one is already on its way: a draft changes once per keystroke,
  and the flow (a dry run with it) is drawn again once they stop
  (`follow_scheduled/2`). Answers an `{:editing_observed, key}`.
  """
  @spec schedule_follow(t()) :: t()
  def schedule_follow(%{follow_timer: ref} = state) when is_reference(ref), do: state

  def schedule_follow(state) do
    # Through `ScopedEnv`: an async test holds the follow back in its own
    # process tree only.
    wait = Alternera.ScopedEnv.get(:flow_follow_draft_ms, @follow_draft_ms)
    ref = Process.send_after(self(), {:flow_follow_draft, draft_key(state)}, wait)
    %{state | follow_timer: ref}
  end

  @doc "The `schedule_follow/1` message taken: the flow drawn from the draft as it is now."
  @spec follow_scheduled(t(), term()) :: t()
  def follow_scheduled(state, user), do: follow_draft(%{state | follow_timer: nil}, user)

  @doc "The ids of the pipelines drawn: this one, its wrappers and its callees."
  @spec pipeline_ids(t()) :: [String.t()]
  def pipeline_ids(state),
    do:
      Enum.map([state.pipeline | Enum.map(drawn_frames(state), & &1.pipeline)], &to_string(&1.id))

  @doc """
  Opens the details of the node at `path` (this pipeline's or a
  wrapper's). The node carries, beside `FlowGraph`'s keys, the
  `pipeline_id` and `pipeline_name` it belongs to, its `section` (a
  `FlowGraph` section key) and its `side` (the one a step editor takes:
  `"request"`, `"answer"`, `"response"` or `"on_error"`).
  """
  @spec select(t(), String.t(), term()) :: t()
  # In Alerts a step clicked is a call to watch, not a selection.
  def select(state, path, user \\ nil)
  def select(%{details_tab: :alerts} = state, path, _user), do: FlowAlerts.pick(state, path)

  def select(state, path, user),
    do:
      state
      |> select_again(path, user)
      |> FlowExecutions.show_selection()
      |> FlowTests.show_selection()
      |> Map.put(:pipeline_panel, :selection)

  # The selection kept through a redraw: unlike a click, it leaves the
  # Executions tab shown (Connect's own redraw must not hide its result).
  defp select_again(state, path, user),
    do: state |> pick(path, user) |> FlowHistory.show_selection() |> keep_starter_due(path)

  @doc """
  Configuration with something other than the pipeline picked: the details
  column's two tabs, **Pipeline** (`FlowPipelinePanel`, its settings and
  last match) and the pick's details, so the pipeline's are a click away
  from any step.
  """
  @spec pipeline_tabs?(t()) :: boolean()
  def pipeline_tabs?(%{details_tab: :configuration, selected: %{kind: kind}} = state)
      when kind != :pipeline,
      do: not FlowParallel.parallel?(state)

  def pipeline_tabs?(_state), do: false

  @doc "Whether the Pipeline tab is the one shown (`pipeline_tabs?/1`)."
  @spec pipeline_tab?(t()) :: boolean()
  def pipeline_tab?(state),
    do: pipeline_tabs?(state) and Map.get(state, :pipeline_panel) == :pipeline

  @doc ~s{Shows the `"pipeline"` or `"selection"` tab (`pipeline_tabs?/1`).}
  @spec show_pipeline_panel(t(), String.t(), term()) :: t()
  def show_pipeline_panel(state, "pipeline", user) do
    # What the pipeline's pick reads (its last match), the pick kept.
    %{last_match: last_match} = pick(state, "pipeline", user)
    %{state | last_match: last_match, pipeline_panel: :pipeline}
  end

  def show_pipeline_panel(state, "selection", _user), do: %{state | pipeline_panel: :selection}
  def show_pipeline_panel(state, _panel, _user), do: state

  # The pipeline's own settings (`FlowPipelinePanel`), the editor's Details.
  # Its Linked exchange's Link to last match needs the last match: read
  # once, when the settings first open.
  defp pick(state, "pipeline", user) do
    state =
      if state.last_match == nil and user and not new?(state),
        do: %{
          state
          | last_match: fetch_last_match(state, user)
        },
        else: state

    %{state | selected: %{kind: :pipeline, path: "pipeline"}}
  end

  # The pipeline's match (`FlowMatchPanel`): its host and conditions.
  defp pick(state, "match", _user), do: %{state | selected: %{kind: :match, path: "match"}}

  # The step picker for a place in edit mode (`FlowEditing.pick_place/3`):
  # `"add@<index>@<list>"`, so a redraw keeps it open as any selection.
  # The pivots it offers are worked out here, once per pick or redraw, not
  # on each render: they read the tenant's sites (`FlowAddPanel`).
  defp pick(state, "add@" <> place = path, _user) do
    with [index, list] <- String.split(place, "@", parts: 2),
         {index, ""} <- Integer.parse(index) do
      %{
        state
        | selected: %{
            kind: :add,
            path: path,
            list: list,
            index: index,
            pivots: FlowEditing.offered_pivots(state, list)
          }
      }
    else
      _odd -> %{state | selected: nil}
    end
  end

  # In Tests the Request and Response ends belong to the test picked:
  # their click shows the tests (`FlowTestsPanel`), not the preview's
  # exchange. With a test shown, they are its request and its whole-test
  # expectations (`FlowTestEditing.section/1`).
  defp pick(%{details_tab: :tests} = state, path, _user) when path in ["request", "response"] do
    if FlowTestEditing.shown(state),
      do: %{state | selected: %{kind: :test_end, path: path, side: String.to_existing_atom(path)}},
      else: %{state | selected: nil}
  end

  # The flow's Request or Response end: what the preview exchange
  # received and sent (`FlowExchangeDetails`), so the exchange is read now.
  defp pick(state, path, user) when path in ["request", "response"] do
    state = if state.preview == nil and user, do: load_preview(state, user), else: state
    side = if path == "request", do: :request, else: :response
    %{state | selected: %{kind: :terminal, path: path, side: side}}
  end

  defp pick(state, path, user) do
    # Read now, so the details know whether the Preview has anything.
    state =
      if state.preview == nil and user, do: load_preview(state, user), else: state

    {scope, local} =
      split_scope(path)

    pipeline =
      case Enum.find(drawn_frames(state), &(&1.scope == scope)) do
        nil -> state.pipeline
        frame -> frame.pipeline
      end

    node = Enum.find_value(drawn_flows(state), &FlowGraph.find(&1, path))

    %{state | selected: node && Map.merge(node, node_place(pipeline, local))}
  end

  # The side a step editor works on (`EditorTree.section_side/2`'s
  # vocabulary): Implementation's own steps make the answer; beside a
  # Continue or Upstream they run on the response.
  defp side(:before, _pipeline), do: "request"
  defp side(:after, _pipeline), do: "response"
  defp side(:on_error, _pipeline), do: "on_error"

  defp side(:implementation, pipeline),
    do: if(Flow.pivot_kind(pipeline), do: "response", else: "answer")

  defp node_place(pipeline, local_path) do
    section =
      case local_path |> String.split("/", parts: 2) |> hd() do
        "before" -> :before
        "implementation" -> :implementation
        "after" -> :after
        _on_error -> :on_error
      end

    side = side(section, pipeline)

    %{
      pipeline_id: to_string(pipeline.id),
      pipeline_name: pipeline.name,
      section: section,
      side: EditorTree.path_side(local_path, side)
    }
  end

  @doc "Closes the details."
  @spec deselect(t()) :: t()
  def deselect(state), do: %{state | selected: nil, starter_due: nil}

  # A Script step just added waits for its starter while it stays picked
  # (`FlowStepEditor`); another pick drops the wait.
  defp keep_starter_due(%{starter_due: path} = state, path), do: state
  defp keep_starter_due(state, _path), do: %{state | starter_due: nil}

  @doc """
  Draws every wrapper around the pipeline, or, when any is drawn, none.
  Hiding them closes the details of a wrapper's step.
  """
  @spec toggle_wrappers(t()) :: t()
  def toggle_wrappers(%{show_wrappers?: true} = state) do
    selected =
      case state.selected && split_scope(state.selected.path) do
        {"w" <> _index, _local} -> nil
        _other -> state.selected
      end

    %{state | show_wrappers?: false, hidden_wrappers: MapSet.new(), selected: selected}
  end

  def toggle_wrappers(state),
    do: %{state | show_wrappers?: true, hidden_wrappers: MapSet.new()}

  @doc """
  Draws one wrapper (`id`, its pipeline's) around the pipeline, beside those
  already drawn; with none drawn yet, only it.
  """
  @spec show_wrapper(t(), String.t()) :: t()
  def show_wrapper(%{show_wrappers?: true} = state, id),
    do: %{state | hidden_wrappers: MapSet.delete(hidden_wrappers(state), id)}

  def show_wrapper(state, id) do
    others =
      for w <- state.wrappers,
          wid = to_string(w.pipeline.id),
          wid != id,
          into: MapSet.new(),
          do: wid

    %{state | show_wrappers?: true, hidden_wrappers: others}
  end

  @doc """
  Stops drawing one wrapper (`id`); the last one hidden turns them all off.
  A step of it shown in the details closes.
  """
  @spec hide_wrapper(t(), String.t()) :: t()
  def hide_wrapper(state, id) do
    case wrapper_scope(state, id) do
      nil ->
        Logger.warning(
          "Pipeline flow: hide_wrapper for #{inspect(id)}, not a wrapper of this flow"
        )

        state

      scope ->
        hide_known_wrapper(state, id, scope)
    end
  end

  defp hide_known_wrapper(state, id, scope) do
    hidden = MapSet.put(hidden_wrappers(state), id)

    selected =
      case state.selected && split_scope(state.selected.path) do
        {^scope, _local} -> nil
        _other -> state.selected
      end

    if Enum.all?(state.wrappers, &MapSet.member?(hidden, to_string(&1.pipeline.id))),
      do: %{state | show_wrappers?: false, hidden_wrappers: MapSet.new(), selected: selected},
      else: %{state | hidden_wrappers: hidden, selected: selected}
  end

  @doc "Whether the wrapper `id` is drawn around the pipeline."
  @spec wrapper_shown?(t(), String.t()) :: boolean()
  def wrapper_shown?(state, id),
    do: state.show_wrappers? and not MapSet.member?(hidden_wrappers(state), to_string(id))

  defp hidden_wrappers(state), do: Map.get(state, :hidden_wrappers) || MapSet.new()

  defp wrapper_scope(state, id) do
    Enum.find_value(state.wrappers, fn w -> to_string(w.pipeline.id) == id && w.scope end)
  end

  @doc """
  Draws every called pipeline inside its Call step, or, when all of them
  already are, none; either way a Call step opened or closed on its own
  (`toggle_call/2`) follows the switch again. Hiding them closes the
  details of a callee's step.
  """
  @spec toggle_calls(t()) :: t()
  def toggle_calls(state) do
    if all_calls_open?(state) do
      selected =
        case state.selected && split_scope(state.selected.path) do
          {"c" <> _index, _local} -> nil
          _other -> state.selected
        end

      %{state | show_calls?: false, call_overrides: %{}, selected: selected}
    else
      %{state | show_calls?: true, call_overrides: %{}}
    end
  end

  @doc """
  Draws the callee of the Call step at `path` inside it, or not (a
  Script's callees, all of them), whatever the Called pipelines switch
  says for the others. Closing it closes the details of a step of that
  callee, or of a pipeline it calls in turn.
  """
  @spec toggle_call(t(), String.t()) :: t()
  def toggle_call(%{calls: calls} = state, path) do
    case owned_calls(calls, path) do
      [] ->
        state

      [key | _] = keys ->
        if call_open?(state, key) do
          scopes = Enum.map(keys, &calls[&1].scope)
          hidden = callee_scopes(calls, scopes, MapSet.new())

          selected =
            if state.selected && elem(split_scope(state.selected.path), 0) in hidden,
              do: nil,
              else: state.selected

          %{
            state
            | call_overrides: Map.put(state.call_overrides, path, false),
              selected: selected
          }
        else
          %{state | call_overrides: Map.put(state.call_overrides, path, true)}
        end
    end
  end

  # The keys of the callees the step at `path` draws: a Call step's one,
  # a Script's one per pipeline it calls.
  defp owned_calls(calls, path),
    do: calls |> Map.keys() |> Enum.filter(&(FlowGraph.callee_owner(&1) == path)) |> Enum.sort()

  @doc """
  Whether the callee under `key` (`FlowGraph.callee_nodes/1`) is drawn
  inside its step: as the step was opened or closed on its own, else as
  the switch says.
  """
  @spec call_open?(t(), String.t()) :: boolean()
  def call_open?(state, key),
    do:
      is_map_key(state.calls, key) and
        Map.get(state.call_overrides, FlowGraph.callee_owner(key), state.show_calls?)

  @doc "Whether every Call step draws its callee (the switch is on)."
  @spec all_calls_open?(t()) :: boolean()
  def all_calls_open?(state),
    do: state.calls != %{} and Enum.all?(Map.keys(state.calls), &call_open?(state, &1))

  @doc "The callees drawn inside their Call steps, by the Call step's path."
  @spec open_calls(t()) :: %{String.t() => call_frame()}
  def open_calls(state),
    do: Map.filter(state.calls, fn {path, _frame} -> call_open?(state, path) end)

  # The scopes of the callees under `scopes`: theirs, and those of the
  # pipelines their Call steps call, at any depth.
  defp callee_scopes(_calls, [], seen), do: seen

  defp callee_scopes(calls, [scope | rest], seen) do
    inner =
      for {path, frame} <- calls,
          elem(split_scope(path), 0) == scope,
          not MapSet.member?(seen, frame.scope),
          do: frame.scope

    callee_scopes(calls, rest ++ inner, MapSet.put(seen, scope))
  end

  @doc """
  Shows the selected step's result on the preview's exchange in a card
  under its box on the canvas (`FlowComponents`), or not. On by default.
  """
  @spec toggle_result(t()) :: t()
  def toggle_result(state), do: %{state | show_result?: not state.show_result?}

  # The tenant's other pipelines, with what `Nesting.wrappers/2` reads and
  # the sections a wrapper's flow is drawn from.
  defp tenant_pipelines(pipeline, user) do
    Pipeline
    |> other_than(pipeline)
    |> Ash.Query.select(
      [
        :id,
        :name,
        :tenant_id,
        :revision,
        :host_pattern,
        :priority,
        :enabled,
        :private,
        :conditions,
        :context,
        :parameters,
        :deadline_ms,
        :over_limit,
        :access_groups,
        :access_clients,
        :access_scopes
      ] ++
        Flow.keys()
    )
    |> Ash.read(actor: user, tenant: pipeline.tenant_id)
    |> case do
      {:ok, pipelines} ->
        pipelines

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the pipelines of tenant #{pipeline.tenant_id} " <>
            "for the wrappers of #{pipeline.id}: #{inspect(error)}"
        )

        []
    end
  end

  # A new pipeline's id is its draft's: no row has it, and it is no UUID.
  defp other_than(query, %{id: "new:" <> _uuid}), do: query
  defp other_than(query, pipeline), do: Ash.Query.filter(query, id != ^pipeline.id)

  # The pipelines the Call steps run that the user can read, id => name: a
  # Call step links to the callee's flow only while it exists.
  defp called_names([], _tenant_id, _user), do: %{}

  defp called_names(ids, tenant_id, user) do
    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, &{to_string(&1.id), &1.name})

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the called pipelines #{inspect(ids)}: #{inspect(error)}"
        )

        %{}
    end
  end

  defp not_found?(error) do
    case Ash.Error.to_error_class(error) do
      %{errors: errors} -> Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))
      _other -> false
    end
  end

  # A taken branch by its place and, when it has one, its name (its
  # description, else its id; the first line, cut at 60 characters).
  defp named_branch(index, name) when is_binary(name) and name != "" do
    line = name |> String.split("\n", parts: 2) |> hd() |> String.trim()

    line =
      if String.length(line) > 60, do: String.slice(line, 0, 59) <> "…", else: line

    "branch #{index + 1} · #{line}"
  end

  defp named_branch(index, _name), do: "branch #{index + 1}"
end
