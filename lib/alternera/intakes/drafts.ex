defmodule Alternera.Intakes.Drafts do
  @moduledoc """
  The drafts a request holds of the pipelines it will change
  (`Pipelines.RequestDraft`): taking one, dropping one, and reading them for
  the request's Draft tab and for the switcher in a pipeline's editor.

  A request takes a draft of a pipeline it links to, names on one of its
  flows or gives as an answer (`candidates/2`), one per pipeline, while it is still on its way (`Flow.open/0`), before it is
  submitted too: the Draft tab is there from the start for a tenant admin
  and a developer, who take them. It copies the pipeline as it
  is saved now, whether or not a release serves that revision, and pins
  the revision (`Pipelines.Revisions.pin/2`), so what the draft started from
  can still be read when the pipeline has moved on.

  One whose pipeline was saved since is brought up to date with it:
  `up_to_date/2` shows what that does, `bring_up_to_date/2` does it
  (`Intakes.DraftUpToDate`).

  `put_into_pipeline/2` ends one: the pipeline is saved with what the draft
  says, takes over its tests, and the draft goes
  (`Intakes.DraftIntoPipeline`).

  A declined request keeps its drafts but offers them nowhere, and has them
  again when it is submitted anew. One that holds a draft cannot be marked
  as built (`Changes.RefuseBuiltWithDraft`): what the draft says would be
  left out without anyone noticing.
  """

  require Ash.Query
  require Logger

  alias Alternera.Alerts.DraftRules
  alias Alternera.Editing.Document
  alias Alternera.Editing.DraftDiff
  alias Alternera.Editing.Kinds
  alias Alternera.Intakes.DraftIntoPipeline
  alias Alternera.Intakes.DraftUpToDate
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.Links
  alias Alternera.Pipelines.Changes.AnnounceRequestDraft
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Revisions
  alias Alternera.Testing.PipelineTest

  @typedoc """
  A draft as the screens show it: the draft, its pipeline's name and
  revision, the request's title and status, how many revisions `behind` the
  pipeline it is, and the alert rules it changes (`Alerts.DraftRules`).
  """
  @type entry :: %{
          draft: RequestDraft.t(),
          pipeline: %{id: String.t(), name: String.t(), revision: pos_integer()},
          request: %{id: String.t(), title: String.t(), status: atom()},
          behind: non_neg_integer(),
          alert_rules: [DraftRules.summary()]
        }

  @type refusal :: :closed | :not_linked | :already_taken | :gone

  @doc """
  Takes a draft of `pipeline_id` for `request`, as `actor`. Refused with
  `:closed` (built or declined), `:not_linked`, `:already_taken` or `:gone`
  (the pipeline), each logged; `refusal/1` says it in words. `turned_on: true`
  turns the pipeline on in the draft, for one created turned off
  (`Intakes.StartPipeline`).
  """
  @spec take(Intake.t(), String.t(), term(), keyword()) ::
          {:ok, RequestDraft.t()} | {:error, refusal() | term()}
  def take(%Intake{} = request, pipeline_id, actor, how \\ []) do
    tenant_id = request.tenant_id
    opts = [actor: actor, tenant: tenant_id]

    result =
      with :ok <- open(request),
           :ok <- linked(request, pipeline_id, opts),
           :ok <- not_taken(request, pipeline_id, opts),
           {:ok, pipeline} <- pipeline(pipeline_id, opts),
           :ok <- Revisions.pin(tenant_id, %{to_string(pipeline.id) => pipeline.revision}) do
        Ash.create(
          RequestDraft,
          %{
            intake_id: request.id,
            pipeline_id: pipeline.id,
            base_revision: pipeline.revision,
            definition: definition(pipeline, how[:turned_on] == true)
          },
          opts
        )
      end

    with {:error, reason} <- result do
      Logger.warning(
        "Requests: no draft of pipeline #{inspect(pipeline_id)} for #{request.id}: #{inspect(reason)}"
      )

      result
    end
  end

  defp definition(pipeline, turned_on?) do
    document = Document.from_stored(pipeline)

    Kinds.RequestDraft.definition(
      if(turned_on?, do: Map.put(document, "enabled", true), else: document)
    )
  end

  @doc """
  The pipelines a request may take a draft of, `{id, name}` by name: those
  among its links (`links`, `Submissions.resolve_links/1`) and those its flows
  and answers name (`named/1`), that still exist.
  """
  @spec candidates(Intake.t(), [map()]) :: [{String.t(), String.t()}]
  def candidates(%Intake{} = request, links) do
    linked =
      for %{link: %{kind: :pipeline, target_id: id}, exists?: true, name: name} <- links,
          into: %{},
          do: {to_string(id), name}

    named =
      case Links.names(request.tenant_id, :pipeline, named(request)) do
        {:ok, names} -> names
        # Logged by `names/3`.
        {:error, _error} -> %{}
      end

    named |> Map.merge(linked) |> Enum.sort_by(fn {_id, name} -> String.downcase(name) end)
  end

  @doc "The ids of the pipelines a request names, on its flows and in its answers (a \"Flow to change\")."
  @spec named(Intake.t()) :: [String.t()]
  def named(%Intake{} = request) do
    on_flows = for %{"pipeline_id" => id} <- List.wrap(request.flows), is_binary(id), do: id
    Enum.uniq(on_flows ++ answered(request))
  end

  # The pipelines given as the answer to a question that asks for one.
  defp answered(%Intake{intake_type_version: %{fields: fields}, answers: answers})
       when is_list(fields) do
    for %{"type" => "pipeline", "key" => key} <- fields,
        %{"id" => id} <- [Map.get(answers || %{}, key)],
        is_binary(id),
        uniq: true,
        do: id
  end

  # Read without its type.
  defp answered(_request), do: []

  @doc """
  Whether a request being built still has to begin with a draft:
  `{:start, pipelines}`, `{id, name}` by name, its `wanted/2`; `{:more,
  pipelines}`, those left, once some of them were saved since the building
  started (the change is under way without a draft, or a draft was put into it
  already); `:changed` once all of them were, or one of those only its flows
  name, which need not all change; `:none` without a pipeline.
  """
  @spec start(Intake.t(), [map()]) ::
          {:start | :more, [{String.t(), String.t()}]} | :changed | :none
  def start(%Intake{} = request, links) do
    {how, pipelines} = about(request, links)
    saved = saved_since(request, pipelines)
    left = Enum.reject(pipelines, fn {id, _name} -> id in saved end)

    cond do
      pipelines == [] -> :none
      saved == [] -> {:start, pipelines}
      left == [] or how == :flows -> :changed
      true -> {:more, left}
    end
  end

  @doc """
  The `candidates/2` the request is about: those its answers name and those
  linked to it, else every one on its flows, which may name the pipelines
  around the change too.
  """
  @spec wanted(Intake.t(), [map()]) :: [{String.t(), String.t()}]
  def wanted(%Intake{} = request, links), do: request |> about(links) |> elem(1)

  @doc "The ids of the pipelines a request itself is about: in its answers, or linked to it."
  @spec said(Intake.t(), [map()]) :: [String.t()]
  def said(%Intake{} = request, links) do
    linked = for %{link: %{kind: :pipeline, target_id: id}} <- links, do: to_string(id)
    Enum.uniq(answered(request) ++ linked)
  end

  defp about(request, links) do
    said = said(request, links)
    candidates = candidates(request, links)

    case Enum.filter(candidates, fn {id, _name} -> id in said end) do
      [] -> {:flows, candidates}
      pipelines -> {:said, pipelines}
    end
  end

  # An approved request has not started: nothing was saved for it yet.
  defp saved_since(%{status: :approved}, _pipelines), do: []

  defp saved_since(request, pipelines) do
    started =
      for(
        %{kind: :status, to_status: :in_progress, inserted_at: at} <- List.wrap(request.events),
        do: at
      )
      |> Enum.max(DateTime, fn -> nil end)

    for {{id, _revision}, at} <-
          Revisions.saved_at(request.tenant_id, Enum.map(pipelines, &elem(&1, 0))),
        started != nil and DateTime.after?(at, started),
        uniq: true,
        do: id
  end

  @doc "A refusal of `take/3` or `put_into_pipeline/2` as the page says it; nil for any other error."
  @spec refusal(term()) :: String.t() | nil
  def refusal(:closed), do: "Only a request that is neither built nor declined takes a draft."

  def refusal(:not_linked),
    do:
      "The pipeline is neither linked to the request nor named on one of its flows or in an answer."

  def refusal(:already_taken), do: "The request already has a draft of this pipeline."
  def refusal(:gone), do: "The pipeline no longer exists."

  # `put_into_pipeline/2`'s.
  def refusal(:pipeline_gone), do: refusal(:gone)

  def refusal(:request_closed),
    do: "The request is built or declined, so its drafts stay as they are."

  def refusal(:draft_gone), do: "That draft is not there any more."

  def refusal(:draft_changed),
    do: "The draft was saved after this page read it. Look at it again, then try once more."

  def refusal(:unsaved_changes),
    do: "Someone has unsaved changes in the draft. Save or discard them in the draft first."

  # `up_to_date/2`'s and `bring_up_to_date/2`'s.
  def refusal(:up_to_date), do: "The draft is up to date with the pipeline already."

  def refusal(:pipeline_changed),
    do:
      "The pipeline was saved again while you looked at this. " <>
        "Here is what it says now; make your choices once more."

  def refusal(:choices_open), do: "Something changed in both places still needs a choice."

  def refusal(:start_unreadable),
    do:
      "The version of the pipeline the draft was copied from can no longer be read, " <>
        "so the two cannot be put together. Take a new draft and make the changes there."

  def refusal({:duplicate_ids, side, ids}) do
    where =
      case side do
        :base -> "the version the draft was copied from"
        :theirs -> "the pipeline"
        :mine -> "the draft"
      end

    "Two steps are named #{sentence(ids)} in #{where}. Rename one of them first."
  end

  def refusal(:others_unread),
    do: "Whether other pipelines use what the draft renamed could not be read. Try again."

  def refusal({:others_use, names}) do
    {use, they, them} =
      if match?([_], names), do: {"uses", "it fails", "it"}, else: {"use", "they fail", "them"}

    "The draft renames an input, a context name or a store that #{sentence(names)} still #{use}. " <>
      "Once the draft is live, #{they} until you change #{them} too. " <>
      "Press the button again to go on anyway."
  end

  def refusal({:behind, behind}) do
    times = if behind == 1, do: "once", else: "#{behind} times"

    "The pipeline was saved #{times} since the draft was copied from it. " <>
      "Bring the draft up to date first, or those changes would be lost."
  end

  # The alert rules it changes (`Alerts.DraftRules`), which say why.
  def refusal({:goes_live, text}), do: "The draft cannot go live: #{text}."

  def refusal(%Ash.Error.Forbidden{}), do: "You may not save this pipeline."
  def refusal(_error), do: nil

  defp sentence([name]), do: name
  defp sentence(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  @doc """
  Saves the pipeline with what `draft` says, as `actor`, moves the draft's
  tests to the pipeline and drops the draft, all or nothing
  (`Intakes.DraftIntoPipeline`). `draft` is the one the caller read: one
  saved since is refused. Refused too, once, while other pipelines use a name
  it renamed: `told:` takes the names of `{:others_use, names}`. `refusal/1`
  says a refusal in words.
  """
  @spec put_into_pipeline(RequestDraft.t(), term(), keyword()) ::
          {:ok, DraftIntoPipeline.result()} | {:error, DraftIntoPipeline.refusal() | term()}
  defdelegate put_into_pipeline(draft, actor, opts \\ []), to: DraftIntoPipeline, as: :run

  @doc """
  What bringing `draft` up to date with its pipeline would do, with `picks`
  for what both changed (`Intakes.DraftUpToDate.preview/2`); writes nothing.
  """
  @spec up_to_date(RequestDraft.t(), DraftUpToDate.picks()) ::
          {:ok, DraftUpToDate.preview()} | {:error, DraftUpToDate.refusal() | term()}
  defdelegate up_to_date(draft, picks \\ %{}), to: DraftUpToDate, as: :preview

  @doc """
  Brings a draft up to date with its pipeline, as `actor`, the way `preview`
  (`up_to_date/2`) showed it. `refusal/1` says a refusal in words.
  """
  @spec bring_up_to_date(DraftUpToDate.preview(), term()) ::
          {:ok, RequestDraft.t()} | {:error, DraftUpToDate.refusal() | term()}
  defdelegate bring_up_to_date(preview, actor), to: DraftUpToDate, as: :run

  @doc "Drops a draft, with the tests written for it."
  @spec discard(RequestDraft.t(), term()) :: :ok | {:error, term()}
  def discard(%RequestDraft{} = draft, actor) do
    case Ash.destroy(draft, actor: actor, tenant: draft.tenant_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Requests: draft #{draft.id} was not discarded: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "The drafts of a request, by pipeline name; an error is logged."
  @spec for_request(Intake.t(), term()) :: {:ok, [entry()]} | {:error, term()}
  def for_request(%Intake{id: id, tenant_id: tenant_id}, actor) do
    with {:ok, entries} <-
           RequestDraft |> Ash.Query.filter(intake_id == ^id) |> entries(actor, tenant_id),
         do: {:ok, Enum.sort_by(entries, &String.downcase(&1.pipeline.name))}
  end

  @doc """
  The drafts of a pipeline that open requests hold, by the request's title:
  the editor's switcher. An error is logged.
  """
  @spec for_pipeline(String.t(), term(), String.t()) :: {:ok, [entry()]} | {:error, term()}
  def for_pipeline(pipeline_id, actor, tenant_id) do
    with {:ok, entries} <-
           RequestDraft
           |> Ash.Query.filter(pipeline_id == ^pipeline_id and intake.status in ^Flow.open())
           |> entries(actor, tenant_id),
         do: {:ok, Enum.sort_by(entries, &String.downcase(&1.request.title))}
  end

  @doc "Every draft the tenant's open requests hold, by the request's title. An error is logged."
  @spec in_open_requests(term(), String.t()) :: {:ok, [entry()]} | {:error, term()}
  def in_open_requests(actor, tenant_id) do
    with {:ok, entries} <-
           RequestDraft
           |> Ash.Query.filter(intake.status in ^Flow.open())
           |> entries(actor, tenant_id),
         do: {:ok, Enum.sort_by(entries, &{String.downcase(&1.request.title), &1.request.id})}
  end

  @doc """
  The draft `request_id` holds of `pipeline_id`, `{:error, :not_found}` when
  it holds none (or an id is none); a failed read is logged.
  """
  @spec fetch(String.t(), String.t(), term(), String.t()) ::
          {:ok, entry()} | {:error, :not_found | term()}
  def fetch(request_id, pipeline_id, actor, tenant_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(request_id),
         {:ok, _uuid} <- Ecto.UUID.cast(pipeline_id),
         {:ok, entries} <-
           RequestDraft
           |> Ash.Query.filter(intake_id == ^request_id and pipeline_id == ^pipeline_id)
           |> entries(actor, tenant_id) do
      case entries do
        [entry] -> {:ok, entry}
        [] -> {:error, :not_found}
      end
    else
      :error -> {:error, :not_found}
      {:error, _logged} = failed -> failed
    end
  end

  @doc """
  Whose test `test_id` is: its pipeline, and the request's draft it belongs
  to (nil for one of the pipeline's own). `{:ok, nil}` when there is none;
  a failed read is logged.
  """
  @spec of_test(String.t(), String.t()) ::
          {:ok, %{pipeline_id: String.t(), request_draft_id: String.t() | nil} | nil}
          | {:error, term()}
  def of_test(test_id, tenant_id) do
    with {:ok, id} <- Ecto.UUID.cast(test_id),
         {:ok, %PipelineTest{} = test} <-
           Ash.get(PipelineTest, id,
             action: :any,
             tenant: tenant_id,
             authorize?: false,
             not_found_error?: false
           ) do
      {:ok,
       %{
         pipeline_id: to_string(test.pipeline_id),
         request_draft_id: test.request_draft_id && to_string(test.request_draft_id)
       }}
    else
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error("Requests: whose test #{test_id} is was not read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  How many steps and settings of the pipeline the draft changes, against the
  revision it was taken from; nil when that revision cannot be read
  (logged).
  """
  @spec changes(RequestDraft.t()) ::
          %{steps: non_neg_integer(), settings: non_neg_integer()} | nil
  def changes(%RequestDraft{} = draft) do
    case Revisions.fetch_whole(
           draft.tenant_id,
           to_string(draft.pipeline_id),
           draft.base_revision
         ) do
      {:ok, base, _saved_at} ->
        items =
          DraftDiff.diff(
            Document.from_stored(base),
            Document.from_stored(draft.definition),
            []
          )

        {steps, settings} = Enum.split_with(items, & &1.section)
        %{steps: steps |> Enum.uniq_by(& &1.node) |> length(), settings: length(settings)}

      {:error, reason} ->
        Logger.warning(
          "Requests: revision #{draft.base_revision} of pipeline #{draft.pipeline_id}, which " <>
            "draft #{draft.id} was taken from, was not read: #{inspect(reason)}"
        )

        nil
    end
  end

  @doc "The names of the pipelines a request holds drafts of, read as the system."
  @spec held(String.t(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def held(request_id, tenant_id) do
    RequestDraft
    |> Ash.Query.filter(intake_id == ^request_id)
    |> Ash.Query.select([:id])
    |> Ash.Query.load(pipeline: Ash.Query.select(Pipeline, [:id, :name]))
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, drafts} ->
        {:ok, drafts |> Enum.map(& &1.pipeline.name) |> Enum.sort()}

      {:error, error} ->
        Logger.error("Requests: the drafts of #{request_id} were not read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "Whether the draft's request is still open, read now; false (logged) when it cannot be."
  @spec open?(RequestDraft.t()) :: boolean()
  def open?(%{intake_id: id, tenant_id: tenant_id}) do
    case Ash.get(Intake, id, tenant: tenant_id, authorize?: false) do
      {:ok, request} ->
        request.status in Flow.open()

      {:error, error} ->
        Logger.error("Requests: request #{id} of a draft was not read: #{inspect(error)}")
        false
    end
  end

  @doc "Announces the drafts of a request that was closed or opened again."
  @spec announce(Intake.t()) :: :ok
  def announce(%Intake{id: id, tenant_id: tenant_id}) do
    RequestDraft
    |> Ash.Query.filter(intake_id == ^id)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, drafts} ->
        Enum.each(drafts, &AnnounceRequestDraft.changed/1)

      {:error, error} ->
        Logger.error("Requests: the drafts of #{id} were not announced: #{inspect(error)}")
    end
  end

  # ── reading ─────────────────────────────────────────────────────────────

  defp entries(query, actor, tenant_id) do
    query
    |> Ash.Query.load(
      pipeline: Ash.Query.select(Pipeline, [:id, :name, :revision]),
      intake: Ash.Query.select(Intake, [:id, :title, :status])
    )
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, drafts} ->
        with {:ok, rules} <- DraftRules.by_draft(Enum.map(drafts, & &1.id), tenant_id, actor) do
          # A relationship the actor may not read loads as nil.
          {:ok,
           for(
             %{pipeline: %{}, intake: %{}} = draft <- drafts,
             do: entry(draft, Map.get(rules, draft.id, []))
           )}
        end

      {:error, error} ->
        Logger.error("Requests: drafts were not read in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp entry(draft, alert_rules) do
    %{
      draft: draft,
      pipeline: %{
        id: to_string(draft.pipeline.id),
        name: draft.pipeline.name,
        revision: draft.pipeline.revision
      },
      request: %{
        id: to_string(draft.intake.id),
        title: draft.intake.title,
        status: draft.intake.status
      },
      behind: RequestDraft.behind(draft, draft.pipeline),
      alert_rules: alert_rules
    }
  end

  # ── taking ──────────────────────────────────────────────────────────────

  defp open(%Intake{status: status}),
    do: if(status in Flow.open(), do: :ok, else: {:error, :closed})

  defp linked(request, pipeline_id, opts) do
    IntakeLink
    |> Ash.Query.filter(
      intake_id == ^request.id and kind == :pipeline and target_id == ^pipeline_id
    )
    |> Ash.exists(opts)
    |> case do
      {:ok, true} -> :ok
      {:ok, false} -> if pipeline_id in named(request), do: :ok, else: {:error, :not_linked}
      {:error, error} -> {:error, error}
    end
  end

  defp not_taken(request, pipeline_id, opts) do
    RequestDraft
    |> Ash.Query.filter(intake_id == ^request.id and pipeline_id == ^pipeline_id)
    |> Ash.exists(opts)
    |> case do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, :already_taken}
      {:error, error} -> {:error, error}
    end
  end

  defp pipeline(id, opts) do
    case Ash.get(Pipeline, id, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, nil} -> {:error, :gone}
      other -> other
    end
  end
end
