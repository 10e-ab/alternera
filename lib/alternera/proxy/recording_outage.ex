defmodule Alternera.Proxy.RecordingOutage do
  @moduledoc """
  Whether the recording database is reachable, as the recording buffers
  last saw it, and what was shed while it was not.

  The flag is set by `RecordingRetry.insert_classified/3`: a bulk insert
  that fails with a known-transient error (`RecordingRetry.known_transient?/1`:
  the connection is gone, the pool timed out, the server is restarting)
  marks the database down, and the next insert that lands marks it up.
  Every buffer's flush goes through that insert, so the flag follows the
  first buffer to hit the outage and the first to recover from it. A
  database that is merely slow flips it too, for as long as a checkout
  times out; the policies below apply only above a buffer's high mark,
  which a slow database reaches as an absent one does. With the offline mode
  on, `DatabaseHealth` decides instead, and single inserts only tell it how
  they went.

  While the flag is set, a producer that `Proxy.RecordingWatermark` would
  hold is treated by its tenant's `database_outage_policy`:

    * `:hold` — held, as under any other load (`docs/design/WS_RECORDER_DROP_RETHINK.md`:
      a dead database is handled as a slow one, nothing is dropped);
    * `:pass` — not held: the row is shed, counted here per tenant, and the
      traffic goes on unrecorded;
    * `:refuse` — not held either, the row shed the same way, and the
      request is refused at its door with a 503 before any upstream is
      dialled (`ExchangeBuffer.refusing?/1`), a passthrough `CONNECT` too, so
      the tenant's clients see a quick refusal rather than a stall.

  `:spool` is none of these: the rows go to disk and the producer finds room.
  `RecordingSpool.outage_policy/1` turns it into one of them while it cannot.

  Shed rows are counted in `:recording_outage_shed` (owned by
  `RecordingBufferTables`, so a buffer restart keeps the counts), keyed by
  tenant and kind: `:exchanges`, `:connections` and `:messages` shed at a
  watermark,
  `:refused` for the requests a refusing tenant's doors turned away. The
  first of a tenant in an outage is logged; when the database returns
  the totals are logged, raised as a system notification for the
  installation and one for each tenant that shed, and reset.

  While it lasts, `announce_shed/1` broadcasts each shedding tenant's counts
  on that tenant's own topic (`subscribe/1`), which the monitor's HTTP tab
  shows as a warning. It is called once a second by
  `Telemetry.RecordingBufferDepth`, never per row, and goes over PubSub
  because a viewer may be on another node than the one that sheds.
  """

  require Logger

  alias Alternera.Monitoring.SystemNotifications

  @flag_key {__MODULE__, :flag}
  @shed_table :recording_outage_shed
  @down_event [:alternera, :recording_outage, :down]
  @up_event [:alternera, :recording_outage, :up]
  @notification_reference "recording_outage"

  @typedoc "What a tenant sheds: rows of a kind, or the requests it refused."
  @type kind :: :exchanges | :messages | :connections | :refused

  @typedoc "What was shed during an outage, by tenant and kind."
  @type shed :: %{optional({term(), kind()}) => pos_integer()}

  @typedoc "What one tenant shed, by kind."
  @type counts :: %{optional(kind()) => pos_integer()}

  @doc "The ETS table the shed counts live in, for `RecordingBufferTables`."
  @spec ets_table_specs() :: [{atom(), list()}]
  def ets_table_specs do
    [{@shed_table, [:named_table, :public, :set, {:write_concurrency, true}]}]
  end

  @doc """
  Creates the flag. Called from `Application.start/2`, before any buffer
  flushes; a standalone start without it makes the flag on first use.
  """
  @spec init() :: :ok
  def init do
    if :persistent_term.get(@flag_key, nil) == nil,
      do: :persistent_term.put(@flag_key, :atomics.new(1, signed: true))

    :ok
  end

  @doc "Whether the recording database is away, as the buffers last saw it."
  @spec down?() :: boolean()
  def down?, do: :atomics.get(flag(), 1) != 0

  @doc "When the outage began, in `System.monotonic_time(:millisecond)`, or nil."
  @spec since() :: integer() | nil
  def since do
    case :atomics.get(flag(), 1) do
      0 -> nil
      since -> since
    end
  end

  @doc """
  A buffer's insert failed with a known-transient error: marks the
  database down. Logged once per outage.
  """
  @spec database_down(Exception.t()) :: :down | :already_down
  def database_down(exception) do
    # The flag is the time the outage began: one word, so a reader that sees
    # the outage sees its start, and the exchange sets it only when the
    # database was up, so the retries that fail through the outage leave
    # the time it began.
    # The monotonic clock is any integer, negative on a fresh node; only an
    # exact 0 would read as up, and it moves by a millisecond.
    now =
      case System.monotonic_time(:millisecond) do
        0 -> 1
        now -> now
      end

    case :atomics.compare_exchange(flag(), 1, 0, now) do
      :ok ->
        Logger.error(
          "[RecordingOutage] the recording database is unreachable " <>
            "(#{Exception.message(exception)}); the buffers hold their rows for " <>
            "retry, and above high water each tenant's database_outage_policy applies"
        )

        :telemetry.execute(@down_event, %{}, %{})
        :down

      _down_already ->
        :already_down
    end
  end

  @doc """
  A buffer's insert landed: marks the database up. On the transition the
  outage's shed counts are logged, notified and reset.
  """
  @spec database_up() :: :up | :already_up
  def database_up do
    # A read first: every insert that lands comes through here, and the
    # common case writes nothing. The flag, the outage's start, is then
    # taken and cleared in one step, and only the flusher that took it
    # takes the counts: two recovering at once would otherwise each take,
    # and the one that lost the exchange would drop what it took. A row shed
    # by a new outage that begins between the exchange and the take goes
    # into this report, a small loss beside a report dropped whole.
    if :atomics.get(flag(), 1) == 0 do
      :already_up
    else
      case :atomics.exchange(flag(), 1, 0) do
        0 -> :already_up
        since -> recover(since, take_shed())
      end
    end
  end

  defp recover(since, shed) do
    duration_ms = System.monotonic_time(:millisecond) - since
    Logger.info("[RecordingOutage] the recording database is back after #{duration_ms}ms")
    :telemetry.execute(@up_event, %{duration_ms: duration_ms, shed: total(shed)}, %{})
    report_shed(shed, duration_ms)
    :up
  end

  @doc """
  Counts a row of `kind` shed for `tenant` under its policy, or a request
  refused (`:refused`). Logged on the tenant's first of the outage.
  Answers the tenant's count of that kind.
  """
  @spec count_shed(term(), kind()) :: non_neg_integer()
  def count_shed(tenant, kind) do
    count = :ets.update_counter(@shed_table, {tenant, kind}, 1, {{tenant, kind}, 0})

    if count == 1 do
      Logger.warning(
        "[RecordingOutage] tenant #{tenant} does not hold traffic while the database " <>
          "is away (database_outage_policy): #{first_of(kind)} above high water"
      )
    end

    count
  rescue
    # The table is created by RecordingBufferTables before any producer
    # runs; a standalone start without it only loses the count.
    ArgumentError -> 0
  end

  @doc "The shed counts of the current outage, by tenant and kind."
  @spec shed_counts() :: shed()
  def shed_counts do
    @shed_table |> :ets.tab2list() |> Map.new()
  rescue
    ArgumentError -> %{}
  end

  @doc """
  What `tenant` has shed on this node in the current outage; empty while the
  database is up, which costs one atomics read.
  """
  @spec shed_counts(term()) :: counts()
  def shed_counts(tenant), do: Map.get(shed_by_tenant(), tenant, %{})

  @doc """
  Subscribes the caller to `tenant`'s counts, each node's own, as
  `{:recording_shed, tenant, node, counts}`. Empty counts mean that the node
  sheds no more.
  """
  @spec subscribe(term()) :: :ok | {:error, term()}
  def subscribe(tenant), do: Phoenix.PubSub.subscribe(Alternera.PubSub, topic(tenant))

  @doc "Ends `subscribe/1`."
  @spec unsubscribe(term()) :: :ok
  def unsubscribe(tenant), do: Phoenix.PubSub.unsubscribe(Alternera.PubSub, topic(tenant))

  @doc """
  Broadcasts this node's counts to each shedding tenant's subscribers, and
  empty ones to the tenants in `announced` that shed no more. Answers the
  tenants to pass as `announced` next time. One process does both, so a
  count cannot arrive after the message that clears it.

  The counts are sent again when they have not changed: a subscriber drops a
  node it no longer hears from. With the database up and nothing announced
  this is one atomics read.
  """
  @spec announce_shed([term()]) :: [term()]
  def announce_shed(announced) do
    shed = shed_by_tenant()
    Enum.each(shed, fn {tenant, counts} -> announce(tenant, counts) end)
    shedding = Map.keys(shed)
    Enum.each(announced -- shedding, &announce(&1, %{}))
    shedding
  end

  defp announce(tenant, counts) do
    message = {:recording_shed, tenant, node(), counts}

    case Phoenix.PubSub.broadcast(Alternera.PubSub, topic(tenant), message) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[RecordingOutage] could not broadcast tenant #{tenant}'s shed counts: " <>
            inspect(reason)
        )
    end
  end

  defp topic(tenant), do: "recording_outage:#{tenant}"

  defp shed_by_tenant do
    if down?() do
      Enum.reduce(shed_counts(), %{}, fn {{tenant, kind}, count}, acc ->
        Map.update(acc, tenant, %{kind => count}, &Map.put(&1, kind, count))
      end)
    else
      %{}
    end
  end

  @doc """
  A tenant's counts as a sentence for its viewers: "1,204 exchanges and 312
  connections have gone unrecorded so far". Nil when there are none.
  """
  @spec shed_summary(counts()) :: String.t() | nil
  def shed_summary(counts) when counts == %{}, do: nil

  def shed_summary(counts) do
    clauses =
      for {kinds, outcome} <- [
            {[:exchanges, :connections, :messages], "gone unrecorded"},
            {[:refused], "been refused"}
          ],
          shed = for(kind <- kinds, n = counts[kind], do: {kind, n}),
          shed != [],
          do: "#{listed(shed)} #{have(shed)} #{outcome}"

    Enum.join(clauses, ", and ") <> " so far"
  end

  defp have([{_kind, 1}]), do: "has"
  defp have(_kinds), do: "have"

  defp listed(kinds) do
    case Enum.map(kinds, &counted/1) do
      [one] -> one
      several -> Enum.join(Enum.drop(several, -1), ", ") <> " and " <> List.last(several)
    end
  end

  # The counts, and the table empty again for the next outage. Each row is
  # taken in one step (`:ets.take/2`), so a count a producer bumps between
  # the listing and the take is taken with it, not deleted unreported.
  defp take_shed do
    @shed_table
    |> :ets.tab2list()
    |> Enum.flat_map(fn {key, _count} -> :ets.take(@shed_table, key) end)
    |> Map.new()
  rescue
    ArgumentError -> %{}
  end

  defp total(shed), do: shed |> Map.values() |> Enum.sum()

  defp report_shed(shed, _duration_ms) when map_size(shed) == 0, do: :ok

  defp report_shed(shed, duration_ms) do
    by_tenant =
      Enum.group_by(shed, fn {{tenant, _kind}, _count} -> tenant end, fn {{_t, kind}, count} ->
        {kind, count}
      end)

    lines =
      Enum.map(by_tenant, fn {tenant, kinds} -> "tenant #{tenant}: #{describe(kinds)}" end)

    Logger.warning(
      "[RecordingOutage] shed while the database was away for #{duration_ms}ms " <>
        "(database_outage_policy pass or refuse): " <> Enum.join(lines, "; ")
    )

    # Two database writes in the flusher that saw the database return,
    # which is just back; a failure is logged by SystemNotifications, and
    # one that raises costs the flusher nothing but the notification.
    notify(by_tenant, lines, duration_ms)
    :ok
  rescue
    error ->
      Logger.error(
        "[RecordingOutage] could not notify the shed counts: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :ok
  end

  defp notify(by_tenant, lines, duration_ms) do
    seconds = div(duration_ms, 1_000)

    SystemNotifications.upsert(
      @notification_reference,
      :warning,
      "Traffic went unrecorded while the database was away",
      "The recording database was unreachable for #{seconds} s. Tenants whose " <>
        "database outage policy passes or refuses traffic shed these recordings " <>
        "above the buffers' high water: " <> Enum.join(lines, "; ") <> ".",
      category: :system
    )

    Enum.each(by_tenant, fn {tenant, kinds} ->
      SystemNotifications.upsert(
        "#{@notification_reference}:#{tenant}",
        :warning,
        "Traffic went unrecorded while the database was away",
        "The recording database was unreachable for #{seconds} s and this tenant's " <>
          "database outage policy passes or refuses traffic rather than holding it: " <>
          "#{describe(kinds)} were not recorded. " <>
          "The policy is under Resilience on the tenant's Settings page.",
        tenant_id: tenant,
        category: :system,
        link: "/tenants/#{tenant}?tenants_tab=settings",
        link_text: "Settings"
      )
    end)
  end

  defp first_of(:exchanges), do: "an exchange went unrecorded"
  defp first_of(:messages), do: "a WebSocket message went unrecorded"
  defp first_of(:connections), do: "a connection went unrecorded"
  defp first_of(:refused), do: "a request was refused with a 503"

  defp describe(kinds) do
    kinds
    |> Enum.sort()
    |> Enum.map_join(", ", fn
      {:refused, _n} = refused -> "#{counted(refused)} refused"
      unrecorded -> "#{counted(unrecorded)} unrecorded"
    end)
  end

  defp counted({:exchanges, n}), do: "#{delimit(n)} exchange#{plural(n)}"
  defp counted({:messages, n}), do: "#{delimit(n)} WebSocket message#{plural(n)}"
  defp counted({:connections, n}), do: "#{delimit(n)} connection#{plural(n)}"
  defp counted({:refused, n}), do: "#{delimit(n)} request#{plural(n)}"

  defp delimit(n), do: n |> to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")

  defp plural(1), do: ""
  defp plural(_n), do: "s"

  # One word: 0 while the database is up, else the monotonic millisecond
  # the outage began. Made at application start (`init/0`); made here only
  # by a standalone start without one.
  defp flag do
    case :persistent_term.get(@flag_key, nil) do
      nil ->
        init()
        :persistent_term.get(@flag_key)

      ref ->
        ref
    end
  end
end
