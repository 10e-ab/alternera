defmodule AlterneraProxy.Monitoring.SystemNotifications do
  @moduledoc """
  Producer for installation-scoped system notifications — the operator-visible
  half of the node's self-monitoring.

  Resource monitors and the health self-check log what they find, but a log
  line only helps someone already reading logs. `upsert/5` turns a condition
  into a persistent notification an operator sees in the UI, and `resolve/1`
  takes it away again when the condition clears.

  ## Scope

  By default a row is installation-scoped: `tenant_id: nil`, `category:
  :system`. Those conditions are properties of the node, not of any tenant's
  traffic, so they surface to super admins (layout banner and
  `/admin?admin_tab=notifications`) and never to tenant users.

  Producers whose conditions DO belong to a tenant pass `:tenant_id` and
  `:category` — `CertificateExpiryChecker` does, so the same lifecycle serves
  both rather than being copied. `broadcast: false` suppresses the per-call
  announcement for a caller that batches its own (that checker sends one per
  tenant per run, not one per certificate).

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

  ## If you cache, cache the outcome

  `upsert/5` deduplicates against the stored row, so a caller never has to.
  Two producers cache anyway — `SocketMonitor` in its GenServer state,
  `HealthCheckWorker` in `:persistent_term` — because the dedup here still
  costs a read and a write per tick, and both tick on a schedule for as long
  as an incident lasts.

  Such a cache must be keyed on the *returned result*, never on the intent to
  write. `:error` means the operator was NOT told, so the caller must keep
  whatever it knew before and let the next tick try again; caching the attempt
  turns one transient failure into permanent silence, since the cache then
  suppresses every retry. `:acknowledged` is the opposite case and does count
  as written — the row exists and a user silenced it deliberately.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.Notification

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
    scope = scope(opts)
    existing = fetch(reference_id, opts)

    attrs = %{
      tenant_id: scope.tenant_id,
      category: scope.category,
      severity: severity,
      title: title,
      message: message,
      reference_id: reference_id,
      link: Keyword.get(opts, :link, @default_link),
      link_text: Keyword.get(opts, :link_text, @default_link_text),
      metadata: Keyword.get(opts, :metadata, %{})
    }

    if resolved?(existing) do
      revive(existing, attrs, reference_id, scope)
    else
      create_or_refresh(existing, attrs, {severity, title, message}, reference_id, scope)
    end
  end

  # The condition is back after having recovered. This cannot go through the
  # upsert: its `upsert_fields` deliberately leave acknowledgement alone, and
  # a resolved row that was also acknowledged would be refused outright.
  defp revive(existing, attrs, reference_id, scope) do
    revive_attrs = Map.take(attrs, [:severity, :title, :message, :link, :link_text, :metadata])

    case Ash.update(existing, revive_attrs, ash_opts(scope, action: :revive)) do
      {:ok, _revived} ->
        broadcast(scope)
        :created

      {:error, _} = error ->
        log_failure("revive", reference_id, error)
    end
  end

  defp create_or_refresh(existing, attrs, rendered, reference_id, scope) do
    case Ash.create(Notification, attrs, ash_opts(scope)) do
      {:ok, _notification} ->
        result = classify(existing, rendered)
        if result in [:created, :updated], do: broadcast(scope)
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
  nothing is currently raised. A notification already fetched
  (`fetch_active/2`) may stand for its reference id, which saves reading
  it again.
  """
  @spec resolve(String.t() | Notification.t(), keyword()) :: resolve_result()
  def resolve(reference_or_notification, opts \\ [])

  def resolve(%Notification{} = notification, opts) do
    scope = scope(opts)

    case Ash.update(notification, %{}, ash_opts(scope, action: :resolve)) do
      {:ok, _resolved} ->
        broadcast(scope)
        :resolved

      {:error, _} = error ->
        log_failure("resolve", notification.reference_id, error)
    end
  end

  def resolve(reference_id, opts) do
    case fetch_active(reference_id, opts) do
      nil -> :not_found
      notification -> resolve(notification, opts)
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
  @spec fetch(String.t(), keyword()) :: Notification.t() | nil
  def fetch(reference_id, opts \\ []) do
    scope = scope(opts)

    query =
      Notification
      |> Ash.Query.filter(reference_id == ^reference_id)
      |> scope_filter(scope)
      |> Ash.Query.limit(1)

    case Ash.read(query, ash_opts(scope)) do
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
  @spec fetch_active(String.t(), keyword()) :: Notification.t() | nil
  def fetch_active(reference_id, opts \\ []) do
    case fetch(reference_id, opts) do
      nil -> nil
      notification -> if resolved?(notification), do: nil, else: notification
    end
  end

  defp resolved?(nil), do: false
  defp resolved?(notification), do: notification.resolved_at != nil

  @doc """
  Announce that notifications changed in a scope: `nil` for installation-wide,
  a tenant id otherwise.

  The one place that knows the topic names and the payload shape. Producers
  and UI paths that batch their own announcements call this directly rather
  than restating `Phoenix.PubSub.broadcast/3` — the topic naming has to be
  changeable in one edit.
  """
  @spec broadcast_change(String.t() | nil) :: :ok
  def broadcast_change(nil) do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      @topic,
      {:notifications_updated, :installation}
    )
  end

  def broadcast_change(tenant_id) do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      "notifications:#{tenant_id}",
      {:notifications_updated, tenant_id}
    )
  end

  # A scope may opt out (`broadcast: false`) when the caller batches its own
  # announcement — CertificateExpiryChecker sends one per tenant per run
  # rather than one per certificate.
  defp broadcast(%{broadcast?: false}), do: :ok
  defp broadcast(%{tenant_id: tenant_id}), do: broadcast_change(tenant_id)

  # Installation rows are addressed by the ABSENCE of a tenant; a tenant-scoped
  # read has its tenant injected by Ash multitenancy from `ash_opts/2`.
  defp scope_filter(query, %{tenant_id: nil}),
    do: Ash.Query.filter(query, is_nil(tenant_id))

  defp scope_filter(query, _scope), do: query

  defp scope(opts) do
    %{
      tenant_id: Keyword.get(opts, :tenant_id),
      category: Keyword.get(opts, :category, @category),
      broadcast?: Keyword.get(opts, :broadcast, true)
    }
  end

  defp ash_opts(scope, extra \\ []) do
    Keyword.merge([actor: actor(), authorize?: false, tenant: scope.tenant_id], extra)
  end

  defp log_failure(operation, reference_id, error) do
    Logger.error(
      "[SystemNotifications] failed to #{operation} notification #{reference_id}: #{inspect(error)}"
    )

    :error
  end

  defp actor, do: AlterneraProxy.SystemActor.new()
end
