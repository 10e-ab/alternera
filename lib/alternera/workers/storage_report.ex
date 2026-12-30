defmodule Alternera.Workers.StorageReport do
  @moduledoc """
  What a tenant stores against its limits (`Alternera.StorageLimits`): the
  Storage page's figures and the notifications of
  `StorageLimitChecker`.
  """

  alias Alternera.Conversations.Changes.WithinDocumentLimits
  alias Alternera.StorageLimits
  alias Alternera.StorageUsage
  alias Alternera.Testing.Simulator.Kept

  @near_percent 80
  # The next body rarely fills a limit to the byte, so a limit is reached
  # from a little below it.
  @full_percent 99

  @type entry :: %{
          kind: StorageLimits.kind(),
          used: non_neg_integer(),
          limit: non_neg_integer(),
          percent: non_neg_integer() | nil,
          level: :ok | :near | :full
        }

  @doc "One entry per kind; `limit` 0 is no limit, and `percent` is then nil."
  @spec usage(String.t()) :: [entry()]
  def usage(tenant_id) do
    for kind <- StorageLimits.kinds() do
      used = used(kind, tenant_id)
      limit = StorageLimits.max_bytes(tenant_id, kind)
      percent = if limit > 0, do: div(used * 100, limit)
      %{kind: kind, used: used, limit: limit, percent: percent, level: level(percent)}
    end
  end

  @doc "The share of a limit from which the tenant is told, in percent."
  @spec near_percent() :: pos_integer()
  def near_percent, do: @near_percent

  defp used(:recorded_files, tenant_id), do: StorageUsage.used(tenant_id)
  defp used(:documents, tenant_id), do: WithinDocumentLimits.used(tenant_id)
  defp used(:simulation_copies, tenant_id), do: Kept.tenant_bytes(tenant_id)

  defp level(percent) when is_integer(percent) and percent >= @full_percent, do: :full
  defp level(percent) when is_integer(percent) and percent >= @near_percent, do: :near
  defp level(_percent), do: :ok
end
