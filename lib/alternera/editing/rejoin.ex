defmodule Alternera.Editing.Rejoin do
  @moduledoc """
  Opens a session and joins it, opening it again when it stopped in
  between.

  An editing session (`Editing.Session`) and a review session
  (`Review.Session`) stop on their idle timer once no participant is left in
  them. A caller that opened one (or looked it up) and then joins it can
  reach it a moment after that timer fired: the join's `GenServer.call`
  exits with `:normal`, `:noproc` or a shutdown. `run/4` takes that exit
  as "the session stopped", opens again (a new process under the same
  key) and joins again, up to `attempts` times, 10 ms apart. Once joined,
  the session has a participant and does not idle out, so only the join is
  retried, never what follows it.

  Any other exit (a timeout, a crash inside the session) goes up to the
  caller as before. Giving up is logged and returns `{:error, :stopped}`.
  """

  require Logger

  @attempts 5
  @pause_ms 10

  @doc """
  `open` returns `{:ok, pid}` or an error, which is returned as it is.
  `join` gets the pid and returns the caller's result; it must be safe to
  run again on a fresh session (a join, or a join followed by reads).
  `what` names the session in the log.
  """
  @spec run((-> {:ok, pid()} | term()), (pid() -> result), String.t(), pos_integer()) ::
          result | {:error, :stopped} | term()
        when result: term()
  def run(open, join, what, attempts \\ @attempts) do
    case open.() do
      {:ok, pid} ->
        case join_once(pid, join) do
          {:stopped, reason} when attempts > 1 ->
            Logger.warning(
              "#{what}: the session stopped as it was joined (#{inspect(reason)}), opening it again"
            )

            Process.sleep(@pause_ms)
            run(open, join, what, attempts - 1)

          {:stopped, reason} ->
            Logger.error(
              "#{what}: the session kept stopping as it was joined (#{inspect(reason)})"
            )

            {:error, :stopped}

          {:joined, result} ->
            result
        end

      other ->
        other
    end
  end

  defp join_once(pid, join) do
    {:joined, join.(pid)}
  catch
    :exit, {reason, {GenServer, :call, [^pid | _]}} = exit ->
      if stopped?(reason),
        do: {:stopped, reason},
        else: :erlang.raise(:exit, exit, __STACKTRACE__)
  end

  @doc "Whether a `GenServer.call` exit reason means the process had stopped."
  @spec stopped?(term()) :: boolean()
  def stopped?(:normal), do: true
  def stopped?(:noproc), do: true
  def stopped?(:shutdown), do: true
  def stopped?({:shutdown, _}), do: true
  def stopped?(_reason), do: false
end
