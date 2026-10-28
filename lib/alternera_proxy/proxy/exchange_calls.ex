defmodule AlterneraProxy.Proxy.ExchangeCalls do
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

  alias AlterneraProxy.Proxy.HttpExchange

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
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)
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

  @doc """
  The exchange that made call `call_exchange_id` (its `parent_exchange_id`),
  as `%{method: method, path: path}` for the call's "Called by pipeline"
  link: the URL's path without scheme, host or query string.

  The parent is older than its call, so the call's id is the upper id bound
  that lets the read prune partitions. Nil, logged, when the parent cannot
  be read: retention deleted it, or the read failed.
  """
  @spec parent_call(binary(), binary(), binary()) :: %{method: String.t(), path: String.t()} | nil
  def parent_call(tenant_id, call_exchange_id, parent_exchange_id)
      when is_binary(tenant_id) and is_binary(call_exchange_id) and
             is_binary(parent_exchange_id) do
    HttpExchange
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and id == ^parent_exchange_id and id <= ^call_exchange_id
    )
    |> Ash.Query.select([:id, :method, :url])
    |> Ash.read_one(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, %{method: method, url: url}} ->
        %{method: to_string(method), path: url_path(url)}

      {:ok, nil} ->
        Logger.warning(
          "The exchange #{parent_exchange_id} that made call #{call_exchange_id} of tenant " <>
            "#{tenant_id} is not recorded (retention may have deleted it)"
        )

        nil

      {:error, error} ->
        Logger.warning(
          "Could not read the exchange #{parent_exchange_id} that made call " <>
            "#{call_exchange_id} of tenant #{tenant_id}: #{inspect(error)}"
        )

        nil
    end
  end

  # A URL's path, without scheme, host or query string; "/" when it has none.
  defp url_path(url) when is_binary(url) do
    case URI.parse(url).path do
      path when is_binary(path) and path != "" -> path
      _none -> "/"
    end
  end

  defp url_path(_url), do: "/"

  @doc "`count_calls/2` for one exchange: the number of calls it made."
  @spec count_calls_of(binary(), binary()) :: non_neg_integer()
  def count_calls_of(tenant_id, parent_exchange_id) do
    tenant_id |> count_calls([parent_exchange_id]) |> Map.get(parent_exchange_id, 0)
  end
end
