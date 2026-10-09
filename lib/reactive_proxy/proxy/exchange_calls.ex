defmodule ReactiveProxy.Proxy.ExchangeCalls do
  @moduledoc """
  The calls an exchange's pipeline made: the exchanges a Request step sent
  through the forward side, each recorded with `parent_exchange_id` set to the
  exchange whose pipeline made it.

  Exchange ids are UUIDv7, so a call is always newer than its parent. Both
  functions use that as the lower id bound that lets a read of the
  partitioned table prune partitions, and neither reads a window of days.
  """

  require Logger
  require Ash.Query

  alias ReactiveProxy.Proxy.HttpExchange

  @doc """
  The query for the calls made by exchange `parent_exchange_id` of
  `tenant_id`, newest first. Read it with the tenant (`tenant: tenant_id`)
  and an actor; it carries the id bound the traffic table requires.
  """
  @spec calls_query(binary(), binary()) :: Ash.Query.t()
  def calls_query(tenant_id, parent_exchange_id)
      when is_binary(tenant_id) and is_binary(parent_exchange_id) do
    HttpExchange
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and parent_exchange_id == ^parent_exchange_id and
        id >= ^parent_exchange_id
    )
    |> Ash.Query.sort(id: :desc)
  end

  @doc """
  How many calls each of `parent_exchange_ids` made, as
  `%{parent_exchange_id => count}`; a parent with no calls is absent.

  One indexed read for the whole list (a page of the monitor's table). A
  failed read is logged and answers `%{}`: the "N calls" link is then
  missing, which is better than a broken table.
  """
  @spec count_calls(binary(), [binary()]) :: %{optional(binary()) => pos_integer()}
  def count_calls(_tenant_id, []), do: %{}

  def count_calls(tenant_id, parent_exchange_ids)
      when is_binary(tenant_id) and is_list(parent_exchange_ids) do
    ids = Enum.uniq(parent_exchange_ids)
    lower_bound = Enum.min(ids)

    HttpExchange
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and parent_exchange_id in ^ids and id >= ^lower_bound
    )
    |> Ash.Query.select([:id, :parent_exchange_id])
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        Enum.frequencies_by(rows, & &1.parent_exchange_id)

      {:error, error} ->
        Logger.error(
          "Could not count the calls of #{length(ids)} exchange(s) of tenant #{tenant_id}: " <>
            inspect(error)
        )

        %{}
    end
  end

  @doc "`count_calls/2` for one exchange: the number of calls it made."
  @spec count_calls_of(binary(), binary()) :: non_neg_integer()
  def count_calls_of(tenant_id, parent_exchange_id) do
    tenant_id |> count_calls([parent_exchange_id]) |> Map.get(parent_exchange_id, 0)
  end
end
