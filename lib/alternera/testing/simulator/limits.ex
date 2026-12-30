defmodule Alternera.Testing.Simulator.Limits do
  @moduledoc """
  How much one run may ask of the node that sends it, and how many runs may
  go at once (`config :alternera, :simulator`).
  """

  @defaults [
    max_per_second: 1_000,
    max_connections: 500,
    max_runs: 10,
    max_runs_per_tenant: 3,
    check_starter_s: 60,
    request_timeout_ms: 30_000,
    max_kept_exchanges: 2_000_000,
    max_kept_body_bytes: 4_194_304,
    lookahead_ms: 60_000,
    lookahead_requests: 1_000,
    lookahead_bytes: 268_435_456
  ]

  @doc "The most requests a run may be set up to send in a second."
  @spec max_per_second() :: pos_integer()
  def max_per_second, do: get(:max_per_second)

  @doc """
  The most connections a run holds open, and so the most requests it waits for
  at once. With all of them busy the next request goes out late, and the run
  says how late.
  """
  @spec max_connections() :: pos_integer()
  def max_connections, do: get(:max_connections)

  @doc """
  The most runs that go at once: on one node, whose doors take every request
  of them, and for one tenant, in the whole cluster.
  """
  @spec max_runs() :: %{node: pos_integer(), tenant: pos_integer()}
  def max_runs, do: %{node: get(:max_runs), tenant: get(:max_runs_per_tenant)}

  @doc "How often a run looks whether who started it may still run it, in seconds."
  @spec check_starter_s() :: pos_integer()
  def check_starter_s, do: get(:check_starter_s)

  @doc "How long a sent request waits for its answer, in ms."
  @spec request_timeout_ms() :: pos_integer()
  def request_timeout_ms, do: get(:request_timeout_ms)

  @doc "The most exchanges a simulation's kept copy of a recorded window may hold."
  @spec max_kept_exchanges() :: pos_integer()
  def max_kept_exchanges, do: get(:max_kept_exchanges)

  @doc "The largest body the kept copy holds. A larger one counts as cut."
  @spec max_kept_body_bytes() :: pos_integer()
  def max_kept_body_bytes, do: get(:max_kept_body_bytes)

  @doc """
  How far ahead of the clock a run's loader reads the kept copy: the requests
  of this much of the run's time, at most this many of them, each copy a
  Volume makes counted, and at most this many bytes of requests, whichever is
  less.
  """
  @spec lookahead() :: %{ms: pos_integer(), requests: pos_integer(), bytes: pos_integer()}
  def lookahead,
    do: %{
      ms: get(:lookahead_ms),
      requests: get(:lookahead_requests),
      bytes: get(:lookahead_bytes)
    }

  defp get(key),
    do: :alternera |> Application.get_env(:simulator, []) |> Keyword.get(key, @defaults[key])
end
