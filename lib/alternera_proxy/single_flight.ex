defmodule AlterneraProxy.SingleFlight do
  @moduledoc """
  A claim on one row of an ETS table, so that of many processes that miss
  the same cache entry at once only one reads the database while the others
  wait for its result (`Pipelines.Engine`'s list builder, `Pipelines.Evaluator`'s
  evaluation-mode refresh, `Testing.TestMatcher`'s test-list loader).

  A claim is the row `{key, owner, claimed_at, token}`:

    * `owner` is the pid the claim belongs to, or `nil` when the work runs
      in a process started after the claim was taken (the Evaluator's
      refresh task), whose liveness says nothing;
    * `claimed_at` is `System.monotonic_time(:millisecond)` at the claim;
    * `token` is a fresh reference, so `release/2` and `held?/2` recognise
      this claim and never a later one on the same key.

  A holder that is killed leaves its row behind: an `after` does not run on
  a kill (a step timeout kills the task a request runs in). `claim/3` takes
  such a row over: at once when its owner is a pid that is no longer alive,
  after `:max_age_ms` otherwise, and at once for a row of another shape
  (written by code from before a hot reload). The takeover is one
  `:ets.select_replace/2` on the exact row seen, so of several processes
  that find the same dead claim one takes it and logs it, and the others
  find it held.

  The row is read before `insert_new`: a failing `insert_new` still takes the
  table's write lock, and on a held claim every waiter would take it on
  every try.

  A missing table raises `ArgumentError`, as ETS does; the caller decides
  what working without the table means.
  """

  require Logger

  @type claim :: {term(), pid() | nil, integer(), reference()}

  @doc """
  Claims `key` in `table`: `{:ok, claim}`, or `:held` while another live
  claim holds it.

  Options:

    * `:owner` — the pid whose death frees the claim (default `self()`), or
      `nil` for none;
    * `:max_age_ms` — after how long a claim is taken over whatever its
      owner (default `:infinity`);
    * `:label` — what is being loaded, for the takeover warning.
  """
  @spec claim(:ets.table(), term(), keyword()) :: {:ok, claim()} | :held
  def claim(table, key, opts \\ []) do
    now = System.monotonic_time(:millisecond)
    claim = {key, Keyword.get(opts, :owner, self()), now, make_ref()}

    case :ets.lookup(table, key) do
      [] ->
        if :ets.insert_new(table, claim), do: {:ok, claim}, else: :held

      [held] ->
        case abandoned(held, now, Keyword.get(opts, :max_age_ms, :infinity)) do
          nil -> :held
          reason -> take_over(table, held, claim, reason, opts)
        end
    end
  end

  @doc "Frees `claim`, unless it has been taken over or dropped since."
  @spec release(:ets.table(), claim()) :: :ok
  def release(table, claim) do
    :ets.delete_object(table, claim)
    :ok
  end

  @doc "Whether `claim` still holds its key: no one dropped it or took it over."
  @spec held?(:ets.table(), claim()) :: boolean()
  def held?(table, {key, _owner, _at, _token} = claim), do: :ets.lookup(table, key) == [claim]

  @doc "Whether a claim on `key` is held, by anyone, that `claim/3` would not take over."
  @spec claimed?(:ets.table(), term(), keyword()) :: boolean()
  def claimed?(table, key, opts \\ []) do
    case :ets.lookup(table, key) do
      [] ->
        false

      [held] ->
        abandoned(
          held,
          System.monotonic_time(:millisecond),
          Keyword.get(opts, :max_age_ms, :infinity)
        ) == nil
    end
  end

  defp abandoned({_key, owner, claimed_at, token}, now, max_age_ms)
       when (is_pid(owner) or is_nil(owner)) and is_integer(claimed_at) and is_reference(token) do
    cond do
      is_pid(owner) and node(owner) == node() and not Process.alive?(owner) -> :owner_died
      max_age_ms != :infinity and now - claimed_at > max_age_ms -> :expired
      true -> nil
    end
  end

  defp abandoned(_other_shape, _now, _max_age_ms), do: :unknown_shape

  defp take_over(table, held, claim, reason, opts) do
    case :ets.select_replace(table, [{held, [], [{:const, claim}]}]) do
      1 ->
        log_takeover(elem(claim, 0), reason, Keyword.get(opts, :label, "a cache entry"))
        {:ok, claim}

      0 ->
        :held
    end
  end

  # A row from older code is a hot reload's leftover, not a failure.
  defp log_takeover(_key, :unknown_shape, _label), do: :ok

  defp log_takeover(key, :owner_died, label) do
    Logger.warning(
      "[SingleFlight] the process loading #{label} (#{inspect(key)}) died before it " <>
        "finished; its claim is taken over"
    )
  end

  defp log_takeover(key, :expired, label) do
    Logger.warning(
      "[SingleFlight] the claim on loading #{label} (#{inspect(key)}) outlived its " <>
        "time limit; it is taken over"
    )
  end
end
