defmodule Alternera.Proxy.DatabaseHealth.Verdict do
  @moduledoc """
  The counting behind `Alternera.Proxy.DatabaseHealth`: what the answers of
  the checks and the writes' failures make of the database's state. Functions
  of a struct, with the times passed in.
  """

  @in_a_row 3
  @just_saved_ms 2_000
  @trial_rows 200
  @least_trial_rows 10
  @trial_wait_ms 10_000
  @longest_trial_wait_ms 300_000

  @type state :: :online | :cannot_save | :offline

  @type t :: %__MODULE__{
          state: state(),
          since: DateTime.t() | nil,
          reason: String.t() | nil,
          failures: non_neg_integer(),
          answered?: boolean(),
          answers: non_neg_integer(),
          failed_writes: non_neg_integer(),
          last_failed_write: integer() | nil,
          writes: non_neg_integer(),
          trial_rows: pos_integer(),
          trial_wait: pos_integer(),
          next_trial: integer() | nil
        }

  @typedoc """
  One round of the check: the probe's answer, the heartbeat's, the trial
  batch's, when a recording was last saved and when the round was (monotonic
  ms).
  """
  @type result :: %{
          probe: :writable | :standby | {:error, String.t()},
          write: :ok | :not_asked | {:error, String.t()},
          trial: :ok | :not_asked | {:error, term()},
          last_ok: integer(),
          at: integer()
        }

  defstruct state: :online,
            since: nil,
            reason: nil,
            failures: 0,
            answered?: true,
            answers: 0,
            failed_writes: 0,
            last_failed_write: nil,
            writes: 0,
            trial_rows: @trial_rows,
            trial_wait: @trial_wait_ms,
            next_trial: nil

  @doc "The state to begin with; `down?` when the buffers have already noticed an outage."
  @spec new(boolean(), String.t()) :: t()
  def new(down?, reason \\ "the recordings could not be written")
  def new(false, _reason), do: %__MODULE__{}
  def new(true, reason), do: go(%__MODULE__{}, :offline, reason)

  @doc """
  Whether a failed write says only that the database is slow: every
  connection of the pool was busy for too long. A pool whose connections are
  gone fails the same way, which the probe tells.
  """
  @spec slow?(Exception.t()) :: boolean()
  def slow?(%DBConnection.ConnectionError{reason: :queue_timeout}), do: true
  def slow?(_exception), do: false

  @doc "Whether the last check was answered: a read is worth trying."
  @spec readable?(t()) :: boolean()
  def readable?(verdict), do: verdict.state != :offline and verdict.answered?

  @doc """
  Whether the pool is asked as well when the probe fails: when this failure
  makes, or keeps, it offline, and when something was saved a moment ago
  (`last_ok`), so that it may be the probe alone that has no connection.
  """
  @spec ask_pool?(t(), integer(), integer()) :: boolean()
  def ask_pool?(verdict, last_ok, at),
    do: verdict.state == :offline or verdict.failures + 1 >= @in_a_row or just_saved?(last_ok, at)

  defp just_saved?(last_ok, at), do: at - last_ok < @just_saved_ms

  @doc "Whether this round completes the answers and writes that a trial batch waits for."
  @spec trial_due?(t(), map()) :: boolean()
  def trial_due?(%{state: :online}, _result), do: false

  def trial_due?(verdict, result) do
    result.probe == :writable and result.write == :ok and
      verdict.answers + 1 >= @in_a_row and verdict.writes + 1 >= @in_a_row and
      (verdict.next_trial == nil or result.at >= verdict.next_trial)
  end

  @doc "A round of the check."
  @spec checked(t(), result()) :: t()
  def checked(verdict, result), do: verdict |> probe(result) |> write(result) |> trial(result)

  defp probe(verdict, %{probe: {:error, reason}} = result) do
    verdict = %{
      verdict
      | answered?: false,
        answers: 0,
        writes: 0,
        failures: verdict.failures + 1
    }

    cond do
      # Something was saved since the failures began.
      just_saved?(result.last_ok, result.at) and verdict.state == :online ->
        %{verdict | failures: 0}

      verdict.failures >= @in_a_row ->
        go(verdict, :offline, reason)

      true ->
        verdict
    end
  end

  defp probe(verdict, %{probe: :standby} = result) do
    verdict
    |> answered()
    |> failed_write("the server is a standby that only reads", result.at)
  end

  defp probe(verdict, %{probe: :writable}), do: answered(verdict)

  defp answered(verdict) do
    verdict = %{verdict | failures: 0, answered?: true, answers: verdict.answers + 1}

    if verdict.state == :offline and verdict.answers >= @in_a_row,
      do: go(verdict, :cannot_save, "it answers again, and has not saved yet"),
      else: verdict
  end

  defp write(verdict, %{write: :ok}),
    do: %{verdict | failed_writes: 0, writes: verdict.writes + 1}

  defp write(verdict, %{write: {:error, reason}} = result),
    do: failed_write(verdict, reason, result.at)

  defp write(verdict, %{write: :not_asked}), do: verdict

  defp trial(verdict, %{trial: :not_asked}), do: verdict

  defp trial(verdict, %{trial: :ok}), do: %__MODULE__{state: :online, answers: verdict.answers}

  defp trial(verdict, %{trial: {:error, error}} = result) do
    reason = if is_exception(error), do: Exception.message(error), else: inspect(error, limit: 5)

    %{
      go(verdict, :cannot_save, "it did not save a batch of recordings: " <> reason)
      | next_trial: result.at + verdict.trial_wait,
        trial_wait: min(verdict.trial_wait * 2, @longest_trial_wait_ms),
        trial_rows: max(div(verdict.trial_rows, 2), @least_trial_rows)
    }
  end

  @doc """
  A write of recordings failed for a reason of the server's. `last_ok`, when
  one was last saved: a success between two failures begins the count again.
  """
  @spec write_failed(t(), String.t(), integer(), integer()) :: t()
  def write_failed(verdict, reason, last_ok, now \\ System.monotonic_time(:millisecond)) do
    between? = verdict.last_failed_write != nil and last_ok > verdict.last_failed_write
    verdict = if between?, do: %{verdict | failed_writes: 0}, else: verdict
    failed_write(verdict, reason, now)
  end

  defp failed_write(verdict, reason, now) do
    verdict = %{
      verdict
      | writes: 0,
        failed_writes: verdict.failed_writes + 1,
        last_failed_write: now
    }

    cond do
      verdict.state != :online or verdict.failed_writes < @in_a_row -> verdict
      # The probe has begun to fail as well: it is going, not full.
      verdict.failures > 0 -> go(verdict, :offline, reason)
      true -> go(verdict, :cannot_save, reason)
    end
  end

  # `since` is when it stopped being online, kept from offline to cannot save.
  defp go(%{state: state} = verdict, state, _reason), do: verdict

  defp go(verdict, state, reason) do
    since = verdict.since || DateTime.utc_now()
    %{verdict | state: state, since: since, reason: reason, answers: verdict.answers}
  end
end
