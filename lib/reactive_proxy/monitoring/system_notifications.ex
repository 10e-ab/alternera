defmodule ReactiveProxy.Monitoring.SystemNotifications do
  @moduledoc """
  Producer for installation-scoped system notifications — the operator-visible
  half of the node's self-monitoring.

  Resource monitors and the health self-check log what they find, but a log
  line only helps someone already reading logs. `upsert/5` turns a condition
  into a persistent notification an operator sees in the UI, and `resolve/1`
  takes it away again when the condition clears.

  ## What "installation-scoped" means here

  Every row this module writes has `tenant_id: nil` and `category: :system`.
  These conditions are properties of the node, not of any tenant's traffic, so
  they surface to super admins (layout banner and
  `/admin?admin_tab=notifications`) and never to tenant users.

  ## Why callers get a facade instead of calling Ash directly

  Three producers already existed, and each hand-rolled the same upsert, sweep
  and broadcast logic — with subtly different bugs. The semantics worth having
  in exactly one place:

  * **Dedup** is the resource's upsert on `{tenant_id, reference_id}`, so a
    condition that persists refreshes one row instead of accumulating rows.
  * **Acknowledgement wins.** The resource refuses an upsert against an
    acknowledged row (`upsert_condition acknowledged == false`), which
    surfaces as `StaleRecord`. That is a user silencing a known condition, so
    it returns `:acknowledged` — not an error, and above all not an
    error-log line on every tick forever.
  * **Recovery keeps the row as history.** `resolve/1` stamps `resolved_at`
    rather than deleting, so an operator who was away can still see that
    something broke and then came back. A resolved row leaves the banner but
    stays in the admin list.
  * **A recurrence revives.** Because the row survives recovery, the next
    raise must explicitly undo both the resolution and any earlier
    acknowledgement — otherwise the resurrected condition would inherit the
    silence of the old one, which is the exact failure this feature exists to
    prevent.
  * **Broadcasts only on visible change.** `metadata` moves on every tick by
    construction (counts, timestamps); only `{severity, title, message}`
    decides whether a reader would see something different.

  Nothing here raises. Callers are monitors, and monitoring must never be the
  reason the monitored system falls over — every failure is logged and
  returned as `:error`.
  """

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.Notification

  @category :system
  @topic "notifications:installation"
  @default_link "/admin?admin_tab=notifications"
  @default_link_text "View system notifications"

  @type upsert_result :: :created | :updated | :unchanged | :acknowledged | :error
  @type resolve_result :: :resolved | :not_found | :error

  @doc """
  The PubSub topic installation-scoped notification changes are announced on.

  Subscribers receive `{:notifications_updated, :installation}`. The scope
  token is an atom precisely so it cannot collide with the per-tenant topics,
  which carry a tenant UUID.
  """
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  Raise (or refresh) the notification for `reference_id`.

  Returns `:created` / `:updated` when an operator would see something new,
  `:unchanged` when only metadata moved, `:acknowledged` when a user has
  silenced this condition, and `:error` when the write failed (already
  logged).

  Options: `:metadata` (map, default `%{}`), `:link`, `:link_text`.
  """
  @spec upsert(String.t(), :warning | :error, String.t(), String.t(), keyword()) ::
          upsert_result()
  def upsert(reference_id, severity, title, message, opts \\ []) do
    existing = fetch(reference_id)

    attrs = %{
      tenant_id: nil,
      category: @category,
      severity: severity,
      title: title,
      message: message,
      reference_id: reference_id,
      link: Keyword.get(opts, :link, @default_link),
      link_text: Keyword.get(opts, :link_text, @default_link_text),
      metadata: Keyword.get(opts, :metadata, %{})
    }

    if resolved?(existing) do
      revive(existing, attrs, reference_id)
    else
      create_or_refresh(existing, attrs, {severity, title, message}, reference_id)
    end
  end

  # The condition is back after having recovered. This cannot go through the
  # upsert: its `upsert_fields` deliberately leave acknowledgement alone, and
  # a resolved row that was also acknowledged would be refused outright.
  defp revive(existing, attrs, reference_id) do
    revive_attrs = Map.take(attrs, [:severity, :title, :message, :link, :link_text, :metadata])

    case Ash.update(existing, revive_attrs, action: :revive, actor: actor(), authorize?: false) do
      {:ok, _revived} ->
        broadcast()
        :created

      {:error, _} = error ->
        log_failure("revive", reference_id, error)
    end
  end

  defp create_or_refresh(existing, attrs, rendered, reference_id) do
    case Ash.create(Notification, attrs, actor: actor(), authorize?: false) do
      {:ok, _notification} ->
        result = classify(existing, rendered)
        if result in [:created, :updated], do: broadcast()
        result

      {:error, %Ash.Error.Invalid{errors: errors}} = error ->
        if Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1)) do
          Logger.debug(
            "[SystemNotifications] #{reference_id} is acknowledged — leaving it silenced"
          )

          :acknowledged
        else
          log_failure("upsert", reference_id, error)
        end

      {:error, _} = error ->
        log_failure("upsert", reference_id, error)
    end
  end

  @doc """
  Mark the notification for `reference_id` resolved — the condition recovered.

  The row is kept as history and drops out of the banner; the admin list
  still shows it. Applies whether or not it was acknowledged, so the slot is
  free for a recurrence to revive. Returns `:not_found` (quietly) when
  nothing is currently raised.
  """
  @spec resolve(String.t()) :: resolve_result()
  def resolve(reference_id) do
    case fetch_active(reference_id) do
      nil ->
        :not_found

      notification ->
        case Ash.update(notification, %{}, action: :resolve, actor: actor(), authorize?: false) do
          {:ok, _resolved} ->
            broadcast()
            :resolved

          {:error, _} = error ->
            log_failure("resolve", reference_id, error)
        end
    end
  end

  # A new row is always visible. An existing one only counts when a reader
  # would see something different — see the moduledoc on metadata.
  defp classify(nil, _rendered), do: :created

  defp classify(existing, rendered) do
    if {existing.severity, existing.title, existing.message} == rendered,
      do: :unchanged,
      else: :updated
  end

  @doc """
  The current notification for `reference_id`, or `nil`.

  Untenanted read: the resource is `global? true`, so this reaches the
  `tenant_id: nil` rows that a tenant-scoped read can never see. Exposed so a
  producer can ask whether it has anything to clear before paying for a
  write.
  """
  @spec fetch(String.t()) :: Notification.t() | nil
  def fetch(reference_id) do
    query =
      Notification
      |> Ash.Query.filter(is_nil(tenant_id) and reference_id == ^reference_id)
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: actor(), authorize?: false) do
      {:ok, [notification | _]} ->
        notification

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error(
          "[SystemNotifications] failed to read notification #{reference_id}: #{inspect(error)}"
        )

        nil
    end
  end

  @doc """
  The notification for `reference_id` only while its condition is live.

  A resolved row is history, not a current problem, so producers asking "is
  this already raised?" want this rather than `fetch/1`.
  """
  @spec fetch_active(String.t()) :: Notification.t() | nil
  def fetch_active(reference_id) do
    case fetch(reference_id) do
      nil -> nil
      notification -> if resolved?(notification), do: nil, else: notification
    end
  end

  defp resolved?(nil), do: false
  defp resolved?(notification), do: notification.resolved_at != nil

  defp broadcast do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      @topic,
      {:notifications_updated, :installation}
    )
  end

  defp log_failure(operation, reference_id, error) do
    Logger.error(
      "[SystemNotifications] failed to #{operation} notification #{reference_id}: #{inspect(error)}"
    )

    :error
  end

  defp actor, do: ReactiveProxy.SystemActor.new()
end
