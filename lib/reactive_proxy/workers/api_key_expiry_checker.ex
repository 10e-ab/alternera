defmodule ReactiveProxy.Workers.ApiKeyExpiryChecker do
  @moduledoc """
  Oban worker that warns before an API key expires.

  An API key stops working the instant `expires_at` passes — the auth plug's
  validity check is `expires_at > now() and not disabled`, with no grace
  period. Until this worker existed the only signal was the 401 itself, which
  surfaces as whatever the caller happens to report: an Observatory load run,
  for instance, fails its pre-run health probe with "Target authentication
  failed: the configured API key was rejected", naming neither the key nor the
  expiry as the cause.

  Runs alongside `CertificateExpiryChecker` and follows its shape: warn at 30
  days, escalate to `:error` at 7, keep warning after expiry (an expired key is
  the state an operator most needs to see), and resolve the notification once
  the key is disabled or deleted.

  Note that `expires_at` is not in `ApiKey`'s `:update` accept list, so a key
  cannot be renewed in place: replacing one means minting a new key and
  deleting or disabling the old one. The old key's notification clears on that
  delete/disable, not on the mint.

  Scope follows the key. A key with a `tenant_id` notifies that tenant; a key
  without one belongs to the installation, so it notifies at `tenant_id: nil`
  where only super admins can read it — the same split
  `CertificateExpiryChecker` uses for the endpoint certificate.
  """

  # `period` is SECONDS. Passing `:timer.hours(3)` (milliseconds) would read as
  # ~125 days, and because the default unique states include `:completed`, every
  # later cron insert would dedupe against the first completed run until the
  # Pruner aged it out — the failure mode that had CertificateExpiryChecker
  # running once in a month. `states: :incomplete` says what is actually meant:
  # never pile a second run on top of one still pending.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 3600, states: :incomplete]

  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.{ApiKey, Notification}
  alias ReactiveProxy.Monitoring.SystemNotifications

  @error_threshold_days 7
  @warning_threshold_days 30

  # Notifications are categorised :security rather than :certificate_expiry —
  # an API key is not a certificate, and CertificateExpiryChecker's per-tenant
  # sweep deletes every unacknowledged :certificate_expiry row it does not
  # recognise, which would retire these on its next run.
  @category :security

  # The sweep below is narrowed to this prefix so it cannot delete the other
  # :security notifications (SSL.CaNotifications writes "no_active_ca").
  @ref_prefix "api_key_expiry:"

  @user_api_keys_path "/settings?settings_tab=api"

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    actor = ReactiveProxy.SystemActor.new()
    now = DateTime.utc_now()

    case expiring_keys(now, actor) do
      {:ok, keys} ->
        # One read serves both halves: deciding which upserts actually change
        # anything, and finding rows whose key is gone. Taken before the writes,
        # which is fine — this run's own upserts are all in `active_refs`.
        existing = existing_notifications(actor)

        {changed, skipped} = upsert_notifications(keys, now, existing, actor)
        {resolved, resolved_tenants} = resolve_stale_notifications(keys, existing, actor)

        # Only tenants whose notifications actually changed. A tenant with a
        # key 20 days out would otherwise get a broadcast every run — six
        # LiveView reloads a day carrying identical text.
        changed
        |> MapSet.union(resolved_tenants)
        |> Enum.each(&broadcast/1)

        Logger.info(
          "[ApiKeyExpiryChecker] #{length(keys)} expiring key(s), " <>
            "#{MapSet.size(changed)} tenant(s) notified, #{skipped} acknowledged, " <>
            "#{resolved} resolved"
        )

        :ok

      {:error, error} ->
        # Deliberately an error return, not :ok — a read failure means the
        # sweep below never ran, and silently reporting success would let a
        # broken query masquerade as "no keys are expiring".
        Logger.error("[ApiKeyExpiryChecker] Failed to read API keys: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Keys within the warning window, including already-expired ones.

  Disabled keys are excluded: they are already dead, so their expiry is not
  actionable — matching how the certificate checks skip inactive certificates.
  """
  def expiring_keys(now, actor) do
    threshold = DateTime.add(now, @warning_threshold_days, :day)

    ApiKey
    |> Ash.Query.filter(expr(disabled == false and expires_at <= ^threshold))
    |> Ash.read(actor: actor, authorize?: false)
  end

  # Returns {tenants_whose_notification_changed, acknowledged_skip_count}.
  defp upsert_notifications(keys, now, existing, actor) do
    Enum.reduce(keys, {MapSet.new(), 0}, fn key, {tenants, skipped} ->
      case upsert_notification(key, now, actor) do
        {:ok, rendered} ->
          if visible_change?(key, rendered, existing) do
            {MapSet.put(tenants, key.tenant_id), skipped}
          else
            {tenants, skipped}
          end

        :acknowledged ->
          {tenants, skipped + 1}

        :error ->
          {tenants, skipped}
      end
    end)
  end

  # A new row is a change; an existing one only counts if what a reader sees
  # differs. `metadata` and `updated_at` move on every run by construction
  # (days_until_expiry, timestamps), so comparing the whole row would make this
  # always true and defeat the point.
  defp visible_change?(key, rendered, existing) do
    case Map.fetch(existing, @ref_prefix <> key.id) do
      :error -> true
      {:ok, prev} -> {prev.severity, prev.title, prev.message} != rendered
    end
  end

  # Rows this worker owns, keyed by reference. Unacknowledged only: an
  # acknowledged row is invisible to both the change check (its upsert is
  # refused) and the sweep.
  defp existing_notifications(actor) do
    case Ash.read(stale_candidates_query(), actor: actor, authorize?: false) do
      {:ok, notifications} ->
        Map.new(notifications, &{&1.reference_id, &1})

      {:error, error} ->
        Logger.error("[ApiKeyExpiryChecker] Failed to read notifications: #{inspect(error)}")
        %{}
    end
  end

  defp upsert_notification(key, now, actor) do
    # DateTime.diff/3 truncates toward zero, so a key that lapsed 1-23 hours ago
    # still counts as 0 days. Deciding expired-vs-expiring on the count would
    # title it "expiring ... expires today" while its requests are already
    # 401ing — the exact window this worker exists to cover. Compare instants
    # for that decision; the day count is only ever a human-readable figure.
    expired? = DateTime.compare(key.expires_at, now) == :lt
    days_until = DateTime.diff(key.expires_at, now, :day)
    name = key.name || "unnamed key"

    severity = if expired? or days_until <= @error_threshold_days, do: :error, else: :warning
    title = if expired?, do: "API key expired", else: "API key expiring"
    message = message(name, key.role, expired?, days_until)

    attrs = %{
      tenant_id: key.tenant_id,
      category: @category,
      severity: severity,
      title: title,
      message: message,
      reference_id: @ref_prefix <> key.id,
      link: link(key.tenant_id),
      link_text: "View API keys",
      metadata: %{
        "api_key_id" => key.id,
        "api_key_name" => name,
        "role" => to_string(key.role),
        "expires_at" => DateTime.to_iso8601(key.expires_at),
        "days_until_expiry" => days_until
      }
    }

    case Ash.create(Notification, attrs, actor: actor, tenant: key.tenant_id) do
      {:ok, _notification} ->
        {:ok, {severity, title, message}}

      # The :create upsert carries `upsert_condition acknowledged == false`, so
      # a row a user has acknowledged matches zero rows and ash_postgres raises
      # StaleRecord. That is the acknowledgement working as designed — logging
      # it as a failure would put an error in logs/error.log every run, forever,
      # indistinguishable from a real database problem.
      {:error, %Ash.Error.Invalid{errors: errors}} = error ->
        if Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1)) do
          :acknowledged
        else
          log_upsert_failure(key, error)
        end

      {:error, _} = error ->
        log_upsert_failure(key, error)
    end
  end

  defp log_upsert_failure(key, error) do
    Logger.error(
      "[ApiKeyExpiryChecker] Failed to upsert notification for key #{key.id}: #{inspect(error)}"
    )

    :error
  end

  defp message(name, role, true, days_until) do
    ago =
      case abs(days_until) do
        0 -> "today"
        days -> "#{days} day(s) ago"
      end

    "API key \"#{name}\" (#{role}) expired #{ago} — " <>
      "requests using it are being rejected with 401."
  end

  defp message(name, role, false, 0),
    do: "API key \"#{name}\" (#{role}) expires today — replace it to avoid 401s."

  defp message(name, role, false, days_until),
    do: "API key \"#{name}\" (#{role}) expires in #{days_until} day(s)."

  # Retire notifications for keys that were disabled, deleted, or replaced.
  # Read across every tenant in one pass (Notification is `global? true`, so a
  # tenantless read spans them) — a tenant whose last expiring key just went
  # away has nothing in `keys` to drive a per-tenant sweep.
  #
  # Returns {count, tenants_changed}.
  defp resolve_stale_notifications(keys, existing, _actor) do
    active_refs = MapSet.new(keys, &(@ref_prefix <> &1.id))

    existing
    |> Map.values()
    |> Enum.reject(&MapSet.member?(active_refs, &1.reference_id))
    |> Enum.reduce({0, MapSet.new()}, fn notification, {count, tenants} ->
      if retire(notification) do
        {count + 1, MapSet.put(tenants, notification.tenant_id)}
      else
        {count, tenants}
      end
    end)
  end

  # Narrowed to this worker's own references in SQL rather than in Elixir: the
  # category is shared with SSL.CaNotifications, whose `no_active_ca` rows would
  # otherwise be read into memory on every run only to be discarded (and, if the
  # prefix filter were ever dropped, swept).
  defp stale_candidates_query do
    like = @ref_prefix <> "%"

    Ash.Query.filter(
      Notification,
      expr(category == ^@category and is_nil(resolved_at) and like(reference_id, ^like))
    )
  end

  # Recovery keeps the row as history rather than deleting it, matching every
  # other producer in this feature: the key was renewed or removed, and an
  # operator should still be able to see that it had been about to lapse.
  # `broadcast: false` because this worker announces once per tenant per run.
  defp retire(notification) do
    SystemNotifications.resolve(notification.reference_id,
      tenant_id: notification.tenant_id,
      broadcast: false
    ) == :resolved
  end

  # A key with no tenant is a super-admin key, managed on its owner's own API
  # keys page — the one surface that lists tenantless keys. It used to point
  # at the installation notifications tab, which is where the notification is
  # already being read: a link back to the page you are standing on.
  defp link(nil), do: @user_api_keys_path
  defp link(tenant_id), do: "/tenants/#{tenant_id}?tenants_tab=api"

  # Installation-scoped rows publish on the installation topic, which the
  # layout banner subscribes super admins to. This used to be a no-op, so a
  # tenantless key's warning only appeared on the next page load.
  defp broadcast(nil) do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      SystemNotifications.topic(),
      {:notifications_updated, :installation}
    )
  end

  defp broadcast(tenant_id) do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      "notifications:#{tenant_id}",
      {:notifications_updated, tenant_id}
    )

    :ok
  end
end
