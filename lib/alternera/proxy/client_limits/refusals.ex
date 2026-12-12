defmodule Alternera.Proxy.ClientLimits.Refusals do
  @moduledoc """
  How many requests `ClientLimits` refused, per client, kept on each node
  for the usage view: refusals today on a client's or trusted issuer's
  page, the clients refused most in the last hour on a reverse site's.

  Each refusal adds one to two rows of a public ETS table this process
  owns: `{{:hour, tenant_id, bucket, client_ref, hour}, count}` and
  `{{:minute, tenant_id, bucket, client_ref, minute}, count}`, where `hour`
  and `minute` are wall-clock UTC Unix seconds at the start of the hour or
  minute, so that nodes' rows line up. A sweep every minute drops minute
  rows older than an hour and hour rows older than two days. The table
  holds at most 200,000 rows: past that (a flood of refused addresses,
  each a caller of its own) refusals are still answered but not counted
  until a sweep makes room, which the sweep logs.

  The process joins the `:pg` group `:refusals` of the scope
  `:alternera_client_limits` (`pg_child_spec/0`, started before it), and
  the readers (`today/3`, `most_refused/4`) ask that group's nodes with
  `:erpc.multicall/5` and add the answers up: a connected node that runs
  no proxy (a remote shell) is not asked. The numbers are counts, not
  history: a node that restarts starts its own at zero, and a node that
  does not answer is left out and logged.
  """

  use GenServer

  require Logger

  @table :client_limit_refusals
  @scope :alternera_client_limits
  @group :refusals
  @sweep_ms 60_000
  @max_rows 200_000
  @call_timeout_ms 2_000

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The `:pg` scope the counting nodes join. It starts before this process."
  def pg_child_spec, do: %{id: @scope, start: {:pg, :start_link, [@scope]}}

  @doc "The table the node's refusal counts are in."
  @spec table() :: atom()
  def table, do: @table

  @doc """
  Counts a refusal of `key` (`{tenant_id, bucket, client_ref}`) when
  `result` is one; anything else is left alone.
  """
  @spec record(term(), {String.t(), String.t(), String.t()}, integer()) :: :ok
  def record(result, key, now_s \\ System.os_time(:second))

  def record({:refuse, _reason, _retry_ms, _fields}, {tenant_id, bucket, client_ref}, now_s) do
    if :ets.info(@table, :size) < @max_rows,
      do: count(tenant_id, bucket, client_ref, now_s),
      else: :ok
  end

  def record(_result, _key, _now_s), do: :ok

  defp count(tenant_id, bucket, client_ref, now_s) do
    hour = {:hour, tenant_id, bucket, client_ref, now_s - rem(now_s, 3600)}
    minute = {:minute, tenant_id, bucket, client_ref, now_s - rem(now_s, 60)}
    :ets.update_counter(@table, hour, {2, 1}, {hour, 0})
    :ets.update_counter(@table, minute, {2, 1}, {minute, 0})
    :ok
  rescue
    # Before the table's owner started (or after it stopped) the refusal
    # is still answered; only its count for the usage view is lost.
    ArgumentError -> :ok
  end

  @doc """
  Refusals since the start of today (UTC) in `tenant_id`, per client reference,
  every bucket added up, over every node. `match` picks the clients: a
  list of keys, or `{:prefix, text}` for every key starting with it.
  """
  @spec today(String.t(), [String.t()] | {:prefix, String.t()}, DateTime.t()) ::
          %{String.t() => non_neg_integer()}
  def today(tenant_id, match, now \\ DateTime.utc_now()) do
    day_start = DateTime.to_unix(%{now | hour: 0, minute: 0, second: 0, microsecond: {0, 0}})

    gather(:local_counts, [tenant_id, :hour, :all, match, day_start])
    |> Enum.reduce(%{}, fn {{_bucket, client_ref}, n}, acc ->
      Map.update(acc, client_ref, n, &(&1 + n))
    end)
  end

  @doc """
  The `limit` clients refused most in `bucket` of `tenant_id` over the
  last hour, over every node, most first: `[{client_ref, count}]`.
  """
  @spec most_refused(String.t(), String.t(), pos_integer(), integer()) ::
          [{String.t(), pos_integer()}]
  def most_refused(tenant_id, bucket, limit, now_s \\ System.os_time(:second)) do
    since = now_s - rem(now_s, 60) - 3600

    gather(:local_counts, [tenant_id, :minute, bucket, :any, since])
    |> Enum.reduce(%{}, fn {{_bucket, client_ref}, n}, acc ->
      Map.update(acc, client_ref, n, &(&1 + n))
    end)
    |> Enum.sort_by(fn {client_ref, n} -> {-n, client_ref} end)
    |> Enum.take(limit)
  end

  @doc false
  # One node's side of the readers: `{{bucket, client_ref}, count}` of the
  # rows of `kind` in `tenant_id` from `since` on, in `bucket` (or `:all`),
  # whose client reference `match` picks (`:any`, a list, or `{:prefix, text}`).
  def local_counts(tenant_id, kind, bucket, match, since) do
    bucket_pattern = if bucket == :all, do: :"$1", else: bucket

    @table
    |> :ets.select([
      {{{kind, tenant_id, bucket_pattern, :"$2", :"$3"}, :"$4"}, [{:>=, :"$3", since}],
       [{{{{bucket_pattern_value(bucket), :"$2"}}, :"$4"}}]}
    ])
    |> Enum.filter(fn {{_bucket, client_ref}, _n} -> matches?(client_ref, match) end)
    |> Enum.reduce(%{}, fn {group, n}, acc -> Map.update(acc, group, n, &(&1 + n)) end)
    |> Map.to_list()
  rescue
    ArgumentError -> []
  end

  defp bucket_pattern_value(:all), do: :"$1"
  defp bucket_pattern_value(bucket), do: {:const, bucket}

  defp matches?(_client_ref, :any), do: true
  defp matches?(client_ref, {:prefix, prefix}), do: String.starts_with?(client_ref, prefix)
  defp matches?(client_ref, keys) when is_list(keys), do: client_ref in keys

  # The answer of every node that counts refusals, this one's included. A
  # node that fails or does not answer in time is left out of the sum, and
  # logged.
  defp gather(fun, args) do
    nodes = counting_nodes()

    nodes
    |> :erpc.multicall(__MODULE__, fun, args, @call_timeout_ms)
    |> Enum.zip(nodes)
    |> Enum.flat_map(fn
      {{:ok, rows}, _node} ->
        rows

      {failure, from} ->
        Logger.warning(
          "[ClientLimits.Refusals] #{from} did not give its refusal counts: " <>
            inspect(failure, limit: 5)
        )

        []
    end)
  end

  @doc false
  # The nodes whose `Refusals` process joined the group, and this one.
  @spec counting_nodes() :: [node()]
  def counting_nodes do
    members =
      if Process.whereis(@scope),
        do: @scope |> :pg.get_members(@group) |> Enum.map(&node/1),
        else: []

    Enum.uniq([node() | members])
  end

  @doc "Drops minute rows older than an hour and hour rows older than two days."
  @spec sweep(integer()) :: non_neg_integer()
  def sweep(now_s \\ System.os_time(:second)) do
    :ets.select_delete(@table, [
      {{{:minute, :_, :_, :_, :"$1"}, :_}, [{:<, :"$1", now_s - 3660}], [true]},
      {{{:hour, :_, :_, :_, :"$1"}, :_}, [{:<, :"$1", now_s - 2 * 86_400}], [true]}
    ])
  end

  @doc """
  Drops this node's refusal counts of `client_ref` in `tenant_id`: a reset
  client starts the day with none.
  """
  @spec forget(String.t(), String.t()) :: non_neg_integer()
  def forget(tenant_id, client_ref) do
    :ets.select_delete(@table, [
      {{{:_, tenant_id, :_, client_ref, :_}, :_}, [], [true]}
    ])
  rescue
    ArgumentError -> 0
  end

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :ok = :pg.join(@scope, @group, self())
    schedule_sweep()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    if :ets.info(@table, :size) >= @max_rows do
      Logger.warning(
        "[ClientLimits.Refusals] the refusal counts are full (#{@max_rows} rows); " <>
          "refusals were not counted for the usage view until this sweep"
      )
    end

    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end
