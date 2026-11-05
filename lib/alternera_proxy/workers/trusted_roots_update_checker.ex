defmodule AlterneraProxy.Workers.TrustedRootsUpdateChecker do
  @moduledoc """
  Oban worker that keeps the trust store's copy of Mozilla's list of
  removed roots (`AlterneraProxy.SSL.TrustStore`) current, on the schedule
  the operator picked.

  The cron runs it daily; a run does the check only when the
  `:scheduled_trust_updates` licensing gate is on, the interval
  (`trusted_roots_check_interval` on `InstallationSettings`: `:daily`,
  `:weekly`, `:monthly`, default `:off`) is not off, and that interval has
  passed since the last check, less a margin so a run a little early in
  the day is not skipped.

  A list that names a root not marked yet, or no longer names one, is
  applied (`TrustStore.apply_removed_list/2`). That adds nothing to what a
  dial trusts: it marks the roots Mozilla removed, and the removed-root
  policies flag them (an `:error` notification while one is still trusted)
  or turn them off (a `:warning` notification saying which), for the
  installation and for each tenant that turns them off itself. The result
  is recorded in a sentence beside the setting.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 3600, states: :incomplete]

  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SSL.TrustStore

  @margin_hours 4
  @interval_hours %{daily: 24, weekly: 7 * 24, monthly: 30 * 24}

  @impl Oban.Worker
  def perform(_job) do
    run(DateTime.utc_now())
    :ok
  end

  @doc """
  The body of `perform/1`, with the time injected for tests. Returns what
  it did: `:not_licensed`, `:off`, `:not_due`, `:failed`, `:current` or
  `:applied`.
  """
  @spec run(DateTime.t(), (-> {:ok, map()} | {:error, term()})) ::
          :not_licensed | :off | :not_due | :failed | :current | :applied
  def run(now, fetch \\ &TrustStore.check_for_update/0) do
    with {:licensed, true} <- {:licensed, Licensing.feature_enabled?(:scheduled_trust_updates)},
         {:ok, settings} <- TrustStore.settings(),
         interval when interval != :off <- settings.trusted_roots_check_interval || :off,
         true <- due?(interval, settings.trusted_roots_last_checked_at, now) do
      check(now, fetch)
    else
      {:licensed, false} -> :not_licensed
      :off -> :off
      false -> :not_due
      :error -> :failed
    end
  end

  @doc "Whether `interval` has passed since `last`, less a margin of #{@margin_hours} hours."
  @spec due?(:daily | :weekly | :monthly, DateTime.t() | nil, DateTime.t()) :: boolean()
  def due?(_interval, nil, _now), do: true

  def due?(interval, last, now) do
    DateTime.diff(now, last, :hour) >= Map.fetch!(@interval_hours, interval) - @margin_hours
  end

  @doc """
  Checks now, whatever the schedule, applies a list that names news and
  records the result. `fetch` stands in for the download in tests.
  """
  @spec check(DateTime.t(), (-> {:ok, map()} | {:error, term()})) ::
          :failed | :current | :applied
  def check(now \\ DateTime.utc_now(), fetch \\ &TrustStore.check_for_update/0) do
    case fetch.() do
      {:ok, %{list: list, diff: %{removed: [], restored: []}}} ->
        TrustStore.record_check(
          now,
          "Mozilla's list of #{length(list.roots)} removed roots names nothing new."
        )

        :current

      {:ok, %{list: list}} ->
        apply_list(now, list)

      {:error, reason} ->
        Logger.error(
          "[TrustedRootsUpdateChecker] checking Mozilla's list of removed roots failed: #{inspect(reason)}"
        )

        TrustStore.record_check(now, "The check failed: #{TrustStore.describe_error(reason)}.")
        :failed
    end
  end

  defp apply_list(now, list) do
    case TrustStore.apply_removed_list(list, changed_by: "the scheduled check") do
      {:ok, summary} ->
        TrustStore.record_check(now, TrustStore.describe_applied(summary))
        :applied

      {:error, reason} ->
        TrustStore.record_check(
          now,
          "Mozilla's list of removed roots could not be applied: " <>
            "#{TrustStore.describe_error(reason)}."
        )

        :failed
    end
  end
end
