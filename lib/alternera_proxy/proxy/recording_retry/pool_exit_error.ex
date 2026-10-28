defmodule AlterneraProxy.Proxy.RecordingRetry.PoolExitError do
  @moduledoc """
  Raised (as a value, never thrown) when a recording insert EXITED instead of
  returning — a `DBConnection` pool checkout that timed out or a pool that was
  not running.

  It exists so the failure keeps its identity: the exit is a
  connection-availability problem, not something about the row's bytes, and
  `RecordingRetry.known_transient?/1` must be able to say so. Wrapping it in a
  bare `RuntimeError` (as this code used to) made it indistinguishable from an
  unknown exception, and unknown exceptions are exactly what consumes a row's
  retry budget — so every pool timeout during an outage pushed rows toward
  quarantine.
  """
  defexception [:reason]

  @impl true
  def message(%__MODULE__{reason: reason}), do: "insert exited: #{inspect(reason)}"
end
