defmodule Alternera.Workers.StorageLimitChecker do
  @moduledoc """
  Oban worker that tells a tenant when what it stores comes near a limit
  (`Alternera.StorageLimits`): a warning from 80 %, an error once the limit is
  reached, resolved when it is below 80 % again. One notification per tenant
  and kind. Those who run the installation get one of their own while the
  disk has less free space than is to be kept.

  Runs every 15 minutes, on one node, which measures each tenant's body files
  first (`Alternera.StorageUsage.measure/1`).
  """

  # `states: :incomplete` so a completed run never dedupes a later cron
  # insert (the trap `ApiKeyExpiryChecker` documents). `period` is seconds.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 900, states: :incomplete]

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.StorageLimits
  alias Alternera.StorageUsage
  alias Alternera.SystemActor
  alias Alternera.Workers.StorageReport

  @disk_reference "storage_disk_low"

  @impl Oban.Worker
  def perform(_job) do
    check_disk()

    case Ash.read(Tenant, actor: SystemActor.new()) do
      {:ok, tenants} ->
        Enum.each(tenants, fn %{id: id} ->
          # A node that just started has not counted them yet.
          StorageUsage.measure(id)
          check(id)
        end)

      {:error, error} ->
        Logger.error("[StorageLimitChecker] tenants not read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "Raises, refreshes or resolves the tenant's notifications."
  @spec check(String.t()) :: :ok
  def check(tenant_id) do
    Enum.each(StorageReport.usage(tenant_id), fn
      %{level: :ok, kind: kind} ->
        SystemNotifications.resolve(reference(kind), tenant_id: tenant_id)

      entry ->
        {severity, title, message} = notice(entry)

        SystemNotifications.upsert(reference(entry.kind), severity, title, message,
          tenant_id: tenant_id,
          category: :system,
          link: "/tenants/#{tenant_id}?tenants_tab=storage",
          link_text: "Open Storage",
          metadata: %{"used_bytes" => entry.used, "limit_bytes" => entry.limit}
        )
    end)
  end

  @doc "The reference id of the notification about `kind`."
  @spec reference(StorageLimits.kind()) :: String.t()
  def reference(kind), do: "storage_limit_#{kind}"

  defp check_disk do
    if StorageUsage.disk_low?() do
      SystemNotifications.upsert(
        @disk_reference,
        :error,
        "The disk for recorded bodies is almost full",
        "Less than #{StorageLimits.said(StorageLimits.min_free_disk_bytes())} is free, so large " <>
          "bodies are cut short in every tenant. Free or add disk space.",
        tenant_id: nil
      )
    else
      SystemNotifications.resolve(@disk_reference, tenant_id: nil)
    end
  end

  # The share is left out of the text: it moves at every run, and a changed
  # text is announced again.
  defp notice(%{kind: kind, level: :near, limit: limit}) do
    {:warning, "#{title(kind)} are near their limit",
     "#{title(kind)} have passed #{StorageReport.near_percent()} % of the " <>
       "#{StorageLimits.said(limit)} this tenant may store. When it is full, #{when_full(kind)}"}
  end

  defp notice(%{kind: kind, level: :full, limit: limit}) do
    {:error, "#{title(kind)} have reached their limit",
     "This tenant stores all of the #{StorageLimits.said(limit)} it may: #{when_full(kind)}"}
  end

  defp title(:recorded_files), do: "Recorded body files"
  defp title(:documents), do: "Uploaded documents"
  defp title(:simulation_copies), do: "Simulations' recorded windows"

  defp when_full(:recorded_files) do
    "traffic is still recorded, with large bodies cut short. A shorter retention " <>
      "or fewer hosts with large bodies in files makes room."
  end

  defp when_full(:documents), do: "new uploads are refused. Deleting documents makes room."

  defp when_full(:simulation_copies),
    do: "no new window is copied. Removing a simulation's window makes room."
end
