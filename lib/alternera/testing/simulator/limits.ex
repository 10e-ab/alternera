defmodule Alternera.Testing.Simulator.Limits do
  @moduledoc """
  How much one run may ask of the node that sends it (`config :alternera,
  :simulator`).
  """

  @defaults [
    max_per_second: 1_000,
    max_connections: 500,
    request_timeout_ms: 30_000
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

  @doc "How long a sent request waits for its answer, in ms."
  @spec request_timeout_ms() :: pos_integer()
  def request_timeout_ms, do: get(:request_timeout_ms)

  defp get(key),
    do: :alternera |> Application.get_env(:simulator, []) |> Keyword.get(key, @defaults[key])
end
