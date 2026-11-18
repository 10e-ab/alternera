defmodule AlterneraProxy.Proxy.HeldDiskBudget do
  @moduledoc """
  The instance's limits on bodies held on disk: one body's ceiling, and the
  bytes of every spool file summed.

  `body_max_bytes/0` is the most one held body may take, the
  `:held_body_max_bytes` proxy setting (`ALTERNERA_PROXY_HELD_BODY_MAX_BYTES`,
  1 GiB by default). It bounds every hold (`Streaming.BodyRewrite.hold_cap/3`):
  a pipeline's `body_max_bytes` of 0, or one above it, holds up to it, and
  a body over it is refused by the codec, whatever the pipeline's
  `over_limit` (`BodyRewrite.refused/5`), with what was spooled of it
  dropped, never sent on.

  The budget is the `:held_disk_budget_bytes` proxy setting
  (`ALTERNERA_PROXY_HELD_DISK_BUDGET_BYTES`), by default half the free
  space of the body storage directory when the instance starts
  (`default_limit_bytes/1`). 0 turns it off. Every spool file
  (`Proxy.BodySpool`) claims the bytes it writes as it grows (`grow/2`):
  the body's declared length at once when the spool knows it, else 4 MiB
  at a time (`step_bytes/0`).
  A claim that does not fit fails the spool: a held body is then not held
  (`Unheld.disk_budget/0`: a request refused for it is answered 503 with
  `Retry-After`, a response 502), and a spool that keeps a body for the
  recording alone stops writing and keeps the start it has.

  A file's claim is keyed by its path and given back when the spool is
  discarded or its body released (`release/2`, `BodySpool.release_body/2`,
  which the codecs call for the files an exchange held when it ends). A
  held body's file is also removed elsewhere (a step, the recorder, which
  renames what it keeps); this process looks every 2 seconds for claims
  whose file is gone and gives them back. Claims are counted as the memory budget's are
  (`Proxy.HeldBytesBudget`): an `:atomics` sum and an ETS ledger, from the
  claiming process, no call.

  A restart of this process starts the sum at 0: files claimed before it
  are no longer counted (their release finds no row), and until it is back
  every claim succeeds uncounted. The budget undercounts for as long as
  those files live, never overcounts.
  """

  use GenServer
  require Logger

  alias AlterneraProxy.BodyStorage

  @default_body_max_bytes 1_073_741_824
  @step_bytes 4 * 1024 * 1024
  @sweep_ms 2_000
  @exhausted_event [:alternera_proxy, :held_disk_budget, :exhausted]

  # ── ceiling ─────────────────────────────────────────────────────────────

  @doc "The most bytes one held body may take: `:held_body_max_bytes`."
  @spec body_max_bytes() :: pos_integer()
  def body_max_bytes do
    case setting(:held_body_max_bytes) do
      bytes when is_integer(bytes) and bytes > 0 -> bytes
      _unset -> @default_body_max_bytes
    end
  end

  # ── budget API ──────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "How much a growing spool claims at a time when it does not know its length."
  @spec step_bytes() :: pos_integer()
  def step_bytes, do: @step_bytes

  @doc """
  Adds `bytes` to the claim of the file at `path`. `{:error,
  :budget_exhausted}` when the sum would pass the limit; nothing is then
  added. When the budget is off or not running, every claim succeeds
  uncounted.
  """
  @spec grow(String.t(), pos_integer(), atom()) :: :ok | {:error, :budget_exhausted}
  def grow(path, bytes, budget \\ __MODULE__)
      when is_binary(path) and is_integer(bytes) and bytes > 0 do
    case tables(budget) do
      nil -> :ok
      %{limit: 0} -> :ok
      tables -> grow_in(tables, path, bytes)
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Counts `bytes` already on disk in the file at `path`, past the limit if
  need be: a recording spool refused at its spill keeps the start it wrote
  before it could claim (`BodySpool`), and those bytes are on disk whether
  they fit or not. A claim after it is refused until the sum is back under
  the limit.
  """
  @spec count(String.t(), pos_integer(), atom()) :: :ok
  def count(path, bytes, budget \\ __MODULE__)
      when is_binary(path) and is_integer(bytes) and bytes > 0 do
    case tables(budget) do
      nil ->
        :ok

      %{limit: 0} ->
        :ok

      tables ->
        :atomics.add(tables.held, 1, bytes)
        :ets.update_counter(tables.ledger, path, {2, bytes}, {path, 0})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Gives back the claim of the file at `path`, if it has one."
  @spec release(String.t() | nil, atom()) :: :ok
  def release(path, budget \\ __MODULE__)
  def release(nil, _budget), do: :ok

  def release(path, budget) when is_binary(path) do
    with %{} = tables <- tables(budget),
         [{^path, bytes}] <- :ets.take(tables.ledger, path) do
      :atomics.sub(tables.held, 1, bytes)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Replaces the limit of a running budget; the bytes claimed stay counted.
  Returns the limit before. For tests and an operator's remote shell;
  raises when the budget is not running. The budget's process makes the
  change, so two at once cannot lose one, as in `HeldBytesBudget`.
  """
  @spec set_limit(non_neg_integer(), atom()) :: non_neg_integer()
  def set_limit(bytes, budget \\ __MODULE__) when is_integer(bytes) and bytes >= 0 do
    GenServer.call(budget, {:set_limit, bytes})
  catch
    :exit, {:noproc, _call} ->
      raise ArgumentError, "the held-disk budget #{inspect(budget)} is not running"
  end

  @doc "The limit, the bytes claimed and the number of files claiming."
  @spec stats(atom()) :: %{
          limit_bytes: non_neg_integer(),
          held_bytes: non_neg_integer(),
          files: non_neg_integer()
        }
  def stats(budget \\ __MODULE__) do
    case tables(budget) do
      nil ->
        %{limit_bytes: 0, held_bytes: 0, files: 0}

      tables ->
        %{
          limit_bytes: tables.limit,
          held_bytes: :atomics.get(tables.held, 1),
          files: :ets.info(tables.ledger, :size)
        }
    end
  rescue
    ArgumentError -> %{limit_bytes: 0, held_bytes: 0, files: 0}
  end

  @doc """
  The limit when none is given at start: `configured` (the
  `:held_disk_budget_bytes` setting) when set, else half of `free` (the
  body storage directory's free bytes), else 0, off, when the free space
  is unknown.
  """
  @spec default_limit_bytes(keyword()) :: non_neg_integer()
  def default_limit_bytes(opts) do
    case {Keyword.get(opts, :configured), Keyword.get(opts, :free)} do
      {configured, _} when is_integer(configured) and configured >= 0 -> configured
      {_, free} when is_integer(free) and free > 0 -> div(free, 2)
      _ -> 0
    end
  end

  # ── claim path ──────────────────────────────────────────────────────────

  # The sum first, the ledger row only for a claim that fits: a refused
  # claim never touches the ledger, so a release or sweep taking the row
  # at the same moment cannot leave it half undone. A release between the
  # add and the row takes the older row; the new one is given back later.
  # With the process gone the row's insert raises and the claim succeeds
  # uncounted (`grow/3`).
  defp grow_in(tables, path, bytes) do
    held = :atomics.add_get(tables.held, 1, bytes)

    if held > tables.limit do
      :atomics.sub(tables.held, 1, bytes)
      warn_exhausted(tables, bytes, held - bytes)

      :telemetry.execute(
        @exhausted_event,
        %{requested_bytes: bytes, held_bytes: held - bytes, limit_bytes: tables.limit},
        %{}
      )

      {:error, :budget_exhausted}
    else
      :ets.update_counter(tables.ledger, path, {2, bytes}, {path, 0})
      :ok
    end
  end

  # One line a second, as `HeldBytesBudget` logs; the telemetry event
  # fires for each refusal.
  defp warn_exhausted(tables, bytes, held) do
    bucket = div(System.monotonic_time(:millisecond), 1_000)

    if :ets.insert_new(tables.counts, {{:warned, bucket}, true}) do
      :ets.delete(tables.counts, {:warned, bucket - 1})

      Logger.warning(
        "[HeldDiskBudget] body not spooled: #{bytes} bytes asked with #{held} on disk " <>
          "of #{tables.limit}; further refusals this second are not logged"
      )
    end
  end

  defp tables(budget), do: :persistent_term.get({__MODULE__, budget}, nil)

  # ── server ──────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    limit = Keyword.get_lazy(opts, :limit_bytes, &configured_limit/0)

    counts = :ets.new(:held_disk_budget_counts, [:set, :public, write_concurrency: true])
    ledger = :ets.new(:held_disk_budget_ledger, [:set, :public, write_concurrency: true])
    held = :atomics.new(1, signed: true)

    :persistent_term.put(
      {__MODULE__, name},
      %{counts: counts, ledger: ledger, held: held, limit: limit}
    )

    Logger.info("[HeldDiskBudget] limit #{limit} bytes#{if limit == 0, do: " (off)", else: ""}")

    sweep_ms = Keyword.get(opts, :sweep_ms, @sweep_ms)
    Process.send_after(self(), :sweep, sweep_ms)
    {:ok, %{name: name, sweep_ms: sweep_ms}}
  end

  @impl true
  def handle_call({:set_limit, bytes}, _from, state) do
    %{limit: before} = tables = :persistent_term.get({__MODULE__, state.name})
    :persistent_term.put({__MODULE__, state.name}, %{tables | limit: bytes})
    {:reply, before, state}
  end

  # Claims whose file is gone: removed by whoever released the body. The
  # list is read before the files are checked, so a claim made in between
  # could be released with it; none is, because a spool claims only once
  # its file exists (`BodySpool`) and no two spools share a path. Were a
  # path ever reused, the cost would be an undercount, as for a restart.
  @impl true
  def handle_info(:sweep, state) do
    with %{} = tables <- tables(state.name) do
      for {path, _bytes} <- :ets.tab2list(tables.ledger), not File.exists?(path) do
        release(path, state.name)
      end
    end

    Process.send_after(self(), :sweep, state.sweep_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :persistent_term.erase({__MODULE__, state.name})
    :ok
  end

  defp configured_limit,
    do: default_limit_bytes(configured: setting(:held_disk_budget_bytes), free: free_bytes())

  defp setting(key) do
    proxy = Application.get_env(:alternera_proxy, :proxy, [])
    defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])
    Keyword.get(proxy, key, Keyword.get(defaults, key))
  end

  # `:disksup` reports kibibytes for the file system holding the path.
  defp free_bytes do
    root = BodyStorage.storage_root()

    with {:error, reason} <- File.mkdir_p(root) do
      Logger.warning("[HeldDiskBudget] cannot create #{root}: #{inspect(reason)}")
    end

    case :disksup.get_disk_info(String.to_charlist(root)) do
      [{_id, _total_kib, available_kib, _capacity} | _] when is_integer(available_kib) ->
        available_kib * 1024

      other ->
        Logger.warning(
          "[HeldDiskBudget] free space of #{root} unknown (#{inspect(other)}); the budget is off"
        )

        nil
    end
  catch
    kind, reason ->
      Logger.warning(
        "[HeldDiskBudget] free space unknown (#{inspect(kind)} #{inspect(reason)}); " <>
          "the budget is off"
      )

      nil
  end
end
