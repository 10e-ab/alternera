defmodule Alternera.Intakes.Drafts do
  @moduledoc """
  The drafts a request holds of the pipelines it will change
  (`Pipelines.RequestDraft`): taking one, dropping one, and reading them for
  the request's Draft tab and for the switcher in a pipeline's editor.

  A request takes a draft of a pipeline it links to or names on one of its
  flows (`candidates/2`), one per pipeline, while it is still on its way (`Flow.open/0`). It copies the pipeline as it
  is saved now, whether or not a release serves that revision, and pins
  the revision (`Pipelines.Revisions.pin/2`), so what the draft started from
  can still be read when the pipeline has moved on.

  A declined request keeps its drafts but offers them nowhere, and has them
  again when it is submitted anew. One that holds a draft cannot be marked
  as built (`Changes.RefuseBuiltWithDraft`): what the draft says would be
  left out without anyone noticing.
  """

  require Ash.Query
  require Logger

  alias Alternera.Editing.Document
  alias Alternera.Editing.DraftDiff
  alias Alternera.Editing.Kinds
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.Links
  alias Alternera.Pipelines.Changes.AnnounceRequestDraft
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Revisions

  @typedoc """
  A draft as the screens show it: the draft, its pipeline's name and
  revision, the request's title and status, and how many revisions
  `behind` the pipeline it is.
  """
  @type entry :: %{
          draft: RequestDraft.t(),
          pipeline: %{id: String.t(), name: String.t(), revision: pos_integer()},
          request: %{id: String.t(), title: String.t(), status: atom()},
          behind: non_neg_integer()
        }

  @type refusal :: :closed | :not_linked | :already_taken | :gone

  @doc """
  Takes a draft of `pipeline_id` for `request`, as `actor`. Refused with
  `:closed` (built or declined), `:not_linked`, `:already_taken` or `:gone`
  (the pipeline), each logged; `refusal/1` says it in words.
  """
  @spec take(Intake.t(), String.t(), term()) ::
          {:ok, RequestDraft.t()} | {:error, refusal() | term()}
  def take(%Intake{} = request, pipeline_id, actor) do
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
            definition: pipeline |> Document.from_stored() |> Kinds.RequestDraft.definition()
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

  @doc """
  The pipelines a request may take a draft of, `{id, name}` by name: those
  among its links (`links`, `Submissions.resolve_links/1`) and those its flows
  name, that still exist.
  """
  @spec candidates(Intake.t(), [map()]) :: [{String.t(), String.t()}]
  def candidates(%Intake{} = request, links) do
    linked =
      for %{link: %{kind: :pipeline, target_id: id}, exists?: true, name: name} <- links,
          into: %{},
          do: {to_string(id), name}

    on_flows =
      case Links.names(request.tenant_id, :pipeline, flow_pipelines(request)) do
        {:ok, names} -> names
        # Logged by `names/3`.
        {:error, _error} -> %{}
      end

    on_flows |> Map.merge(linked) |> Enum.sort_by(fn {_id, name} -> String.downcase(name) end)
  end

  defp flow_pipelines(request),
    do: for(%{"pipeline_id" => id} <- List.wrap(request.flows), is_binary(id), do: id)

  @doc "A refusal of `take/3` as the page says it; nil for any other error."
  @spec refusal(term()) :: String.t() | nil
  def refusal(:closed), do: "Only a request that is neither built nor declined takes a draft."

  def refusal(:not_linked),
    do: "The pipeline is neither linked to the request nor named on one of its flows."

  def refusal(:already_taken), do: "The request already has a draft of this pipeline."
  def refusal(:gone), do: "The pipeline no longer exists."
  def refusal(_error), do: nil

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
        # A relationship the actor may not read loads as nil.
        {:ok, for(%{pipeline: %{}, intake: %{}} = draft <- drafts, do: entry(draft))}

      {:error, error} ->
        Logger.error("Requests: drafts were not read in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp entry(draft) do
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
      behind: RequestDraft.behind(draft, draft.pipeline)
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
      {:ok, false} -> named_on_a_flow(request, pipeline_id)
      {:error, error} -> {:error, error}
    end
  end

  defp named_on_a_flow(request, pipeline_id),
    do: if(pipeline_id in flow_pipelines(request), do: :ok, else: {:error, :not_linked})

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
