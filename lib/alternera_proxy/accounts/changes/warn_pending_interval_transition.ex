defmodule AlterneraProxy.Accounts.Changes.WarnPendingIntervalTransition do
  @moduledoc """
  Ash change that logs a warning when an update changes `partition_interval`
  while future partitions at the previous interval still exist — i.e. the new
  interval will not take effect until those partitions run out (see
  `AlterneraProxy.Partition.Manager.pending_interval_transition/2`).

  The storage-tab banner surfaces the same information in the UI; this change
  makes the delay visible on every write path (console, API, future admin
  surfaces) so callers don't have to re-derive it.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Partition.Manager

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, tenant ->
      old_interval = Ash.Changeset.get_data(changeset, :partition_interval)

      if tenant.partition_interval != old_interval do
        log_pending_transition(tenant, old_interval)
      end

      {:ok, tenant}
    end)
  end

  defp log_pending_transition(tenant, old_interval) do
    case Manager.pending_interval_transition(tenant.id, tenant.partition_interval || :week) do
      nil ->
        :ok

      %{old_intervals: old_intervals, effective_date: effective_date} ->
        Logger.warning(
          "Tenant #{tenant.id} partition_interval changed " <>
            "#{inspect(old_interval)} -> #{inspect(tenant.partition_interval)}, but existing " <>
            "#{inspect(old_intervals)} partitions delay the change until #{effective_date}"
        )
    end
  end
end
