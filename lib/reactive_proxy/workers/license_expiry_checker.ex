defmodule ReactiveProxy.Workers.LicenseExpiryChecker do
  @moduledoc """
  Oban worker that keeps one installation-wide notification about the
  licence key's standing.

  `Licensing.Loader` logs the key's state once at boot and nobody reads boot
  logs, so this worker turns the same facts into a system notification. It follows
  `ApiKeyExpiryChecker`'s shape: warn at #{ReactiveProxy.Licensing.License.expiring_days()}
  days, escalate to `:error` at 7, keep the notification up through the
  #{ReactiveProxy.Licensing.License.grace_days()}-day grace period and beyond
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

  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Licensing.License
  alias ReactiveProxy.Monitoring.SystemNotifications
  alias ReactiveProxy.SystemActor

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

  Scope follows who can see it. Installation-scoped rows (`tenant_id: nil`)
  reach only super admins on an installation where `super_admin_bypass` is
  on, and that is the licensed case. In Free mode — no key, a rejected key,
  or one past its grace period — the person who must act is the tenant
  admin, so the same notification is raised on every tenant, linking to that
  tenant's Configuration tab where the key is entered. Each run resolves the
  scope it did not raise, so a renewal or a lapse leaves no stale row behind.
  """
  @spec check(Date.t()) :: :resolved | :raised
  def check(today) do
    status = Licensing.status(today)
    tenant_ids = tenant_ids()

    case notification_for(status) do
      nil ->
        resolve_all(tenant_ids)
        :resolved

      {severity, title, message, metadata} ->
        if Licensing.feature_enabled?(:super_admin_bypass) do
          Enum.each(tenant_ids, &resolve/1)
          raise_notification(nil, severity, title, message, metadata)
        else
          resolve(nil)
          Enum.each(tenant_ids, &raise_notification(&1, severity, title, message, metadata))
        end

        :raised
    end
  end

  defp notification_for(%{state: state}) when state in [:none, :valid], do: nil

  defp notification_for(%{state: :invalid, reason: reason}) do
    {:error, "License key rejected",
     "The stored license key #{Licensing.describe_error(reason)}. " <>
       "Licensed features are off until a valid key is entered.", %{"state" => "invalid"}}
  end

  defp notification_for(%{state: state, license: license, days_left: days_left}) do
    {severity, title, message} = expiry_text(state, license, days_left)

    {severity, title, message,
     %{
       "state" => Atom.to_string(state),
       "license_id" => license.id,
       "licensee" => license.name,
       "expires" => Date.to_iso8601(license.expires),
       "days_left" => days_left
     }}
  end

  defp expiry_text(:expiring, license, days_left) do
    severity = if days_left <= @error_threshold_days, do: :error, else: :warning

    {severity, "License expiring",
     "License #{license.id} for #{license.name} expires #{in_days(days_left)} " <>
       "(#{license.expires}). Renew it before then to keep licensed features on."}
  end

  defp expiry_text(:grace, license, days_left) do
    remaining = License.grace_days() + days_left

    {:error, "License expired",
     "License #{license.id} for #{license.name} expired on #{license.expires}. " <>
       "Licensed features stay on for #{remaining} more day(s) of grace, then the installation drops to Free mode."}
  end

  defp expiry_text(:expired, license, _days_left) do
    {:error, "License expired",
     "License #{license.id} for #{license.name} expired on #{license.expires} and its " <>
       "#{License.grace_days()}-day grace period has passed. The installation is running in Free mode."}
  end

  defp in_days(0), do: "today"
  defp in_days(1), do: "tomorrow"
  defp in_days(n), do: "in #{n} days"

  defp raise_notification(tenant_id, severity, title, message, metadata) do
    case SystemNotifications.upsert(@reference_id, severity, title, message,
           tenant_id: tenant_id,
           category: :system,
           broadcast: false,
           link: link(tenant_id),
           link_text: "View license",
           metadata: metadata
         ) do
      :error ->
        Logger.error(
          "LicenseExpiryChecker could not raise the license notification for tenant #{inspect(tenant_id)}"
        )

      _ ->
        :ok
    end
  end

  defp link(nil), do: @admin_path
  defp link(tenant_id), do: "/tenants/#{tenant_id}?tenants_tab=settings"

  defp resolve_all(tenant_ids) do
    resolve(nil)
    Enum.each(tenant_ids, &resolve/1)
  end

  defp resolve(tenant_id) do
    SystemNotifications.resolve(@reference_id, tenant_id: tenant_id, broadcast: false)
  end

  # Every tenant, licensed or not: a lapsed licence is exactly when the list
  # may hold more tenants than Free mode would allow to be created.
  defp tenant_ids do
    Tenant
    |> Ash.Query.select([:id])
    |> Ash.read!(actor: SystemActor.new())
    |> Enum.map(& &1.id)
  end
end
