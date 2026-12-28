defmodule AlterneraWeb.PipelinesLive.FlowRequestDraft do
  @moduledoc """
  The flow of a request's draft of a pipeline (`Pipelines.RequestDraft`), in
  place of the pipeline's own: `?request_draft=<request id>` on the flow page
  and in the Workbench's key.

  The flow keeps one shape for both. `lay_over/3` puts the draft's definition
  over the pipeline read and marks it (`of/1`); everything that draws,
  edits or tests the flow works from that pipeline, and what differs asks
  for the mark:

    * the editing session is the draft's (`key/1`), so Save writes the
      draft row and never the pipeline;
    * Tests adds the tests the request's draft holds, and runs on the
      request's drafts (`FlowTests`);
    * History compares it with the pipeline's versions (`FlowHistory`), and
      restores or links none of them;
    * Alerts changes the rules in the draft (`AlertsHere`,
      `Alerts.DraftRules`), and they go live with it;
    * what is the live pipeline's alone is not offered: its triggers
      and API section, and anything that writes to a pipeline outside the
      editing session (a step's kept output, Make it a pipeline, another
      pipeline's step).

  A draft of a request no longer open (declined) is shown read only.
  """

  require Logger

  alias Alternera.Alerts.DraftRules
  alias Alternera.Editing.Sessions
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.AlertRuleChanges

  @typedoc "`Intakes.Drafts`'s entry: the draft, its request, its pipeline as saved."
  @type entry :: Drafts.entry()

  @doc "The request's draft a flow (its state) or a pipeline is of; nil for the pipeline itself."
  @spec of(term()) :: entry() | nil
  def of(%{pipeline: %{} = pipeline}), do: of(pipeline)
  def of(%{__metadata__: %{request_draft: %{} = entry}}), do: entry
  def of(_other), do: nil

  @doc "Whether a flow or a pipeline is a request's draft (`of/1`)."
  @spec draft?(term()) :: boolean()
  def draft?(state), do: of(state) != nil

  @doc "Whether the flow draws the request's draft itself, not a revision of the live pipeline."
  @spec drawn?(term()) :: boolean()
  def drawn?(%{executions: %{home: %{}}}), do: false
  # History draws one of the pipeline's versions.
  def drawn?(%{revision: %{}}), do: false
  def drawn?(state), do: draft?(state)

  @doc "What `FlowState.read/4` and `read_revision/5` take to read `state` again as it is drawn."
  @spec read_opts(term()) :: keyword()
  def read_opts(state) do
    id = request_id(state)
    if drawn?(state), do: [request_draft: id], else: [beside_draft: id]
  end

  @doc "The draft row a test run or a new test is given (`PipelineTests`), or nil."
  @spec row(term()) :: RequestDraft.t() | nil
  def row(state) do
    case of(state) do
      %{draft: draft} -> draft
      nil -> nil
    end
  end

  @doc "The id of the request whose draft it is, or nil."
  @spec request_id(term()) :: String.t() | nil
  def request_id(state) do
    case of(state) do
      %{request: %{id: id}} -> id
      nil -> nil
    end
  end

  @doc """
  `pipeline`, read as `user`, as the draft request `request_id` holds of it;
  as it is for nil. `{:error, :no_draft}` when the request holds none.
  """
  @spec lay_over(map(), String.t() | nil, term()) ::
          {:ok, map()} | {:error, :no_draft | term()}
  def lay_over(pipeline, nil, _user), do: {:ok, pipeline}

  def lay_over(pipeline, request_id, user) do
    with {:ok, entry} <- entry(pipeline, request_id, user),
         do: {:ok, entry.draft |> RequestDraft.pipeline(pipeline) |> put_entry(entry)}
  end

  @doc "`pipeline` as it is, marked as drawn from the request's draft of it (`of/1`)."
  @spec mark(map(), String.t() | nil, term()) :: {:ok, map()} | {:error, :no_draft | term()}
  def mark(pipeline, nil, _user), do: {:ok, pipeline}

  def mark(pipeline, request_id, user) do
    with {:ok, entry} <- entry(pipeline, request_id, user), do: {:ok, put_entry(pipeline, entry)}
  end

  defp put_entry(pipeline, entry),
    do: %{pipeline | __metadata__: Map.put(pipeline.__metadata__ || %{}, :request_draft, entry)}

  defp entry(pipeline, request_id, user) do
    case Drafts.fetch(request_id, to_string(pipeline.id), user, pipeline.tenant_id) do
      {:ok, entry} ->
        {:ok, entry}

      {:error, :not_found} ->
        {:error, :no_draft}

      # Logged by `Drafts.fetch/4`.
      {:error, error} ->
        {:error, error}
    end
  end

  @doc "The request whose drafts a send runs, `%{id:, title:}`, or nil for the pipeline itself."
  @spec replay_summary(term()) :: %{id: String.t(), title: String.t()} | nil
  def replay_summary(state) do
    case of(state) do
      %{request: %{id: id, title: title}} -> %{id: id, title: title}
      nil -> nil
    end
  end

  @doc "The alert rules the draft changes, in short; none for the pipeline itself."
  @spec alert_rules(term()) :: [DraftRules.summary()]
  def alert_rules(state) do
    case of(state) do
      %{alert_rules: rules} -> rules
      nil -> []
    end
  end

  @doc "The editing session's key of a pipeline: the draft's for a request's draft."
  @spec key(map()) :: Sessions.key()
  def key(%{tenant_id: tenant_id, id: id} = pipeline) do
    case row(pipeline) do
      nil -> Sessions.key(tenant_id, :pipeline, to_string(id))
      draft -> Sessions.key(tenant_id, :request_draft, to_string(draft.id))
    end
  end

  @doc "Whether the draft may be changed: its request is still open. True for a pipeline."
  @spec open?(term()) :: boolean()
  def open?(state) do
    case of(state) do
      nil -> true
      %{request: %{status: status}} -> status in Flow.open()
    end
  end

  @doc "What a save of the draft says; nil for a pipeline."
  @spec saved_message(term()) :: String.t() | nil
  def saved_message(state) do
    case of(state) do
      nil -> nil
      %{request: request} -> "Saved to the draft of #{request.title}. Nothing is live."
    end
  end

  @doc """
  What is said when the draft went while it was open: discarded, or put into
  its pipeline (`meta` of `Changes.AnnounceRequestDraft`'s message). A page
  goes on to the pipeline and says so (`closed_message/2` does not).
  """
  @spec gone_message(term(), map()) :: String.t()
  def gone_message(state, %{into_pipeline?: true} = meta),
    do: String.trim_trailing(closed_message(state, meta), ".") <> ": this is the pipeline itself."

  def gone_message(state, meta), do: closed_message(state, meta)

  @doc "`gone_message/2` where the draft's tab closes and nothing takes its place."
  @spec closed_message(term(), map()) :: String.t()
  def closed_message(state, meta) do
    draft =
      case of(state) do
        nil -> "The draft"
        %{request: request} -> "The draft of #{request.title}"
      end

    if meta[:into_pipeline?],
      do: "#{draft} is in the pipeline now.",
      else: "#{draft} was discarded."
  end

  @doc "What is said when it went into its pipeline and an unsaved test stayed open."
  @spec kept_test_message(term(), map()) :: String.t()
  def kept_test_message(state, meta),
    do: gone_message(state, meta) <> " Your unsaved changes to the test are still here."

  @doc "The button that puts a draft into its pipeline: what it does depends on release control."
  @spec into_label(boolean()) :: String.t()
  def into_label(false), do: "Make it live"
  def into_label(true), do: "Save into the pipeline"

  @doc "What that button asks first: what happens to traffic, to the tests and to the draft."
  @spec into_confirm(String.t(), RequestDraft.t(), boolean(), [DraftRules.summary()]) ::
          String.t()
  def into_confirm(name, draft, release_control, alert_rules \\ []) do
    question =
      if release_control,
        do: "Save the draft into #{name}?",
        else: "Make the draft of #{name} live?"

    off? = RequestDraft.attrs(draft.definition)[:enabled] == false

    traffic =
      cond do
        release_control and off? ->
          "Traffic keeps running the released version until the next release, which switches the pipeline off."

        release_control ->
          "Traffic keeps running the released version until the next release."

        off? ->
          "The draft has the pipeline switched off, so no traffic runs it from then on."

        true ->
          "Traffic runs the draft's changes at once."
      end

    tests = "The tests written in the draft move to the pipeline, and the draft is gone."

    [question, traffic, AlertRuleChanges.goes_live(alert_rules, release_control), tests]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @doc "Whether the draft shown can be put into its pipeline: nothing unsaved, not behind."
  @spec ready?(term()) :: boolean()
  def ready?(state), do: match?(%{behind: 0}, of(state)) and saved?(state)

  @doc "Whether the draft shown can be brought up to date: behind, and nothing unsaved."
  @spec behind?(term()) :: boolean()
  def behind?(state), do: match?(%{behind: n} when n > 0, of(state)) and saved?(state)

  defp saved?(state),
    do: drawn?(state) and open?(state) and not match?(%{dirty?: true}, state.draft)

  @doc """
  Puts the draft shown into its pipeline (`Drafts.put_into_pipeline/2`) and
  runs the pipeline's tests on it. The hosts leave the draft when they are
  told it is gone; a refusal is the state's notice. `read` is the draft's
  `read_mark/2` as the button showed it: one saved, or given another alert
  rule, while the question was up is not what was said yes to.
  """
  @spec put_into_pipeline(map(), String.t() | nil, term()) :: map()
  def put_into_pipeline(state, read, user) do
    with %RequestDraft{} = draft <- row(state),
         rules = alert_rules(state),
         :ok <- as_shown(draft, rules, read),
         {:ok, %{pipeline: pipeline}} <-
           Drafts.put_into_pipeline(draft, user,
             told: told(state, draft),
             rules: DraftRules.stamp(rules)
           ) do
      PipelineTests.after_save(pipeline.id, pipeline.tenant_id, actor: user)
      state
    else
      nil ->
        Logger.warning("Pipeline flow: no request's draft to put into #{state.pipeline.id}")
        state

      {:error, error} ->
        Logger.error("Pipeline flow: draft not put into #{state.pipeline.id}: #{inspect(error)}")

        why = Drafts.refusal(error) || ErrorMessage.human(error)

        state
        |> Map.put(:edit_notice, {:error, "The draft was not put into the pipeline: " <> why})
        |> Map.put(:into_told, told_now(error, row(state)))
    end
  end

  @doc "The draft and its alert rule changes as a page read them, for the button that puts it in."
  @spec read_mark(RequestDraft.t(), [DraftRules.summary()]) :: String.t()
  def read_mark(%{updated_at: at}, alert_rules),
    do: DateTime.to_iso8601(at) <> " " <> DraftRules.stamp(alert_rules)

  @doc "`:ok` when `read` is the `read_mark/2` of `draft`, as the button that was pressed showed it."
  @spec as_shown(RequestDraft.t(), [DraftRules.summary()], String.t() | nil) ::
          :ok | {:error, :draft_changed}
  def as_shown(draft, alert_rules, read),
    do: if(read_mark(draft, alert_rules) == read, do: :ok, else: {:error, :draft_changed})

  @doc """
  What a page keeps of a refusal `{:others_use, names}`, for the next press
  (`told/2`); nil for any other.
  """
  @spec told_now(term(), RequestDraft.t() | nil) :: {String.t(), DateTime.t(), [String.t()]} | nil
  def told_now({:others_use, names}, %{id: id, updated_at: at}), do: {id, at, names}
  def told_now(_error, _draft), do: nil

  @doc "The pipelines the page (`into_told`) has said `draft`, as it is now, would break."
  @spec told(map(), RequestDraft.t()) :: [String.t()]
  def told(%{into_told: {id, at, names}}, %{id: id, updated_at: at}), do: names
  def told(_page, _draft), do: []

  @doc "Why the draft does not take `what`, which writes to the live pipelines at once."
  @spec refusal(String.t()) :: String.t()
  def refusal(what),
    do: "#{what} changes live pipelines at once, so it is not offered in a request's draft."
end
