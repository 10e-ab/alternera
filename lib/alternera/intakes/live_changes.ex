defmodule Alternera.Intakes.LiveChanges do
  @moduledoc """
  Tells the open pages of a request, on every node, that something on it
  changed: the request itself, its links and history, its tasks, its
  conversation and documents. It is said by the change (an Ash notifier on
  each resource), so it holds for the assistant, an MCP client, another
  person and a worker alike, and only once the write is committed.

  A page subscribes with `subscribe/1` and gets

      {:request_changed, intake_id, %{parts: parts, record_id: id, meta: meta}}

  `parts` says what changed (`t:part/0`), `record_id` is the changed
  record's own id (a task's, a message's), and `meta` is a `Changes.Meta`:
  who, through what, and in `origin` the process that wrote it, so that a
  page can tell its own change from the others'.

  A request's drafts and its pipelines' tests have topics of their own
  (`Pipelines.RequestDraft.topic/1`, `"pipeline_tests:<tenant_id>"`).

  A notification waits for the end of a transaction Ash knows of. Several
  writes in one go through `Changes.Transaction.run/2` for that, not
  `Repo.transaction/1`, which loses them.
  """

  require Logger

  alias Alternera.Changes.Meta

  @type part ::
          :analysis
          | :plan
          | :checks
          | :estimate
          | :handover
          | :status
          | :title
          | :people
          | :scenarios
          | :systems
          | :flows
          | :data_rows
          | :links
          | :history
          | :tasks
          | :messages
          | :documents
          | {:answer, String.t()}

  @fields %{
    analysis: :analysis,
    decisions: :plan,
    section_checks: :checks,
    yeses: :checks,
    yes_waived: :checks,
    estimate: :estimate,
    estimate_wanted: :estimate,
    estimate_accepted: :estimate,
    handover_draft: :handover,
    status: :status,
    confirmed: :status,
    title: :title,
    description: :title,
    requester_id: :people,
    assignee_id: :people,
    scenario_changes: :scenarios,
    scenario_agreements: :scenarios,
    systems: :systems,
    flows: :flows,
    data_rows: :data_rows
  }

  @doc "The topic of one request's changes."
  @spec topic(String.t()) :: String.t()
  def topic(intake_id), do: "request_changes:#{intake_id}"

  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(intake_id), do: Phoenix.PubSub.subscribe(Alternera.PubSub, topic(intake_id))

  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(intake_id), do: Phoenix.PubSub.unsubscribe(Alternera.PubSub, topic(intake_id))

  @doc "Says that `parts` of the request changed by `notification`; nothing without a request."
  @spec announce(String.t() | nil, [part()], Ash.Notifier.Notification.t()) :: :ok
  def announce(nil, _parts, _notification), do: :ok

  def announce(intake_id, parts, %{changeset: changeset, data: record} = notification) do
    meta = Meta.from_changeset(changeset, record, actor: notification.actor)
    meta = %{meta | origin: meta.origin || notification.from}
    message = {:request_changed, intake_id, %{parts: parts, record_id: record.id, meta: meta}}

    case Phoenix.PubSub.broadcast(Alternera.PubSub, topic(intake_id), message) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Request #{intake_id}: a change was not broadcast: #{inspect(error)}")
    end
  end

  @doc "What of the request a write changed, from the request before and after it."
  @spec parts(map(), map()) :: [part()]
  def parts(before, now) do
    fields = for {field, part} <- @fields, Map.get(before, field) != Map.get(now, field), do: part
    Enum.uniq(fields) ++ answers(before.answers || %{}, now.answers || %{})
  end

  defp answers(before, now) do
    for key <- Enum.uniq(Map.keys(before) ++ Map.keys(now)),
        Map.get(before, key) != Map.get(now, key),
        do: {:answer, to_string(key)}
  end
end
