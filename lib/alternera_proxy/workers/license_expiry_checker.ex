defmodule AlterneraProxy.Workers.LicenseExpiryChecker do
  @moduledoc """
  Oban worker that keeps one installation-wide notification about the
  licence key's standing.

  `Licensing.Loader` logs the key's state once at boot and nobody reads boot
  logs, so this worker turns the same facts into a system notification. It follows
  `ApiKeyExpiryChecker`'s shape: warn at #{AlterneraProxy.Licensing.License.expiring_days()}
  days, escalate to `:error` at 7, keep the notification up through the
  #{AlterneraProxy.Licensing.License.grace_days()}-day grace period and beyond
  it, and resolve it once the key is fine again.

  A key that failed verification is reported here too, with the parse reason,
  because "why are my licensed features gone" is the question an operator
  asks later, not while pasting the key. `check/1` explains the scoping.
  """

  # `period` is SECONDS; `states: :incomplete` so a completed run never dedupes
  # a later cron insert (the trap `ApiKeyExpiryChecker` documents).
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 3600, states: :incomplete]

  alias AlterneraProxy.Admin
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.License
  alias AlterneraProxy.Monitoring.SystemNotifications

  @reference_id "license_expiry"
  @error_threshold_days 7
  @admin_path "/admin?admin_tab=license"

  @impl Oban.Worker
  def perform(_job) do
    check(Date.utc_today())
    :ok
  end

  @doc """
  The body of `perform/1`, with the date injected for tests.

  One installation-scoped row (`tenant_id: nil`, category `:license`). Rows
  in that scope are otherwise only readable by super admins on a licensed
  installation, which would hide this one exactly when it matters, so the
  `:license` category is the one installation row the seeded admin can also
  read and acknowledge in Free mode (`LiveUserAuth`). The link follows the
  same rule: the admin panel's License tab when the panel is reachable,
  otherwise that admin's tenant page, where the key is entered. The facade
  broadcasts the change, so an open banner refreshes.
  """
  @spec check(Date.t()) :: :resolved | :raised
  def check(today) do
    case notification_for(Licensing.status(today)) do
      nil ->
        SystemNotifications.resolve(@reference_id, tenant_id: nil)
        :resolved

      {severity, title, message, metadata} ->
        raise_notification(severity, title, message, metadata)
        :raised
    end
  end

  defp notification_for(%{state: state}) when state in [:none, :configured, :valid], do: nil

  defp notification_for(%{state: :invalid, reason: reason}) do
    {:error, "License key rejected",
     "The stored license key #{Licensing.describe_error(reason)}. " <>
       "Licensed features are off until a valid key is entered.", %{"state" => "invalid"}}
  end

  defp notification_for(%{
         state: state,
         license: license,
         days_left: days_left,
         grace_days_left: grace_days_left
       }) do
    {severity, title, message} = expiry_text(state, license, days_left, grace_days_left)

    {severity, title, message,
     %{
       "state" => Atom.to_string(state),
       "license_id" => license.id,
       "licensee" => license.name,
       "expires" => Date.to_iso8601(license.expires),
       "days_left" => days_left
     }}
  end

  defp expiry_text(:expiring, license, days_left, _grace_days_left) do
    severity = if days_left <= @error_threshold_days, do: :error, else: :warning

    {severity, "License expiring",
     "License #{license.id} for #{license.name} expires #{in_days(days_left)} " <>
       "(#{license.expires}). Renew it before then to keep licensed features on."}
  end

  defp expiry_text(:grace, license, _days_left, grace_days_left) do
    {:error, "License expired",
     "License #{license.id} for #{license.name} expired on #{license.expires}. " <>
       "Licensed features stay on for #{grace_days_left} more day(s) of grace, then the installation drops to Free mode."}
  end

  defp expiry_text(:expired, license, _days_left, _grace_days_left) do
    {:error, "License expired",
     "License #{license.id} for #{license.name} expired on #{license.expires} and its " <>
       "#{License.grace_days()}-day grace period has passed. The installation is running in Free mode."}
  end

  defp in_days(0), do: "today"
  defp in_days(1), do: "tomorrow"
  defp in_days(n), do: "in #{n} days"

  defp raise_notification(severity, title, message, metadata) do
    case SystemNotifications.upsert(@reference_id, severity, title, message,
           tenant_id: nil,
           category: :license,
           link: link(),
           link_text: "View license",
           metadata: metadata
         ) do
      # The facade has logged the failure; the next run retries.
      :error -> :error
      _ -> :ok
    end
  end

  # Where the reader can act. The admin panel needs `super_admin_bypass`;
  # without it the seeded admin's own tenant page carries the licence card.
  defp link do
    if Licensing.feature_enabled?(:super_admin_bypass) do
      @admin_path
    else
      case Admin.super_admin() do
        {:ok, %{current_tenant_id: tenant_id}} when is_binary(tenant_id) ->
          "/tenants/#{tenant_id}?tenants_tab=overview"

        _ ->
          "/"
      end
    end
  end
end
