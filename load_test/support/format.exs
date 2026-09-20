# Number formatting shared by the load test's report writers.
# This file is loaded via Code.require_file from the main load_test.exs, and
# must be required BEFORE replicates.exs and proxy_sampler.exs, which use it.

defmodule LoadTest.Format do
  @moduledoc """
  The two number formats every load-test table prints.

  Both lived verbatim in `replicates.exs` (as `num/1`) and `proxy_sampler.exs`
  (as `fmt/1`), which meant a change to the decimal precision had to be made
  twice and kept in step. They are here so it only has to be made once.
  """

  @doc """
  A number for a report cell.

  Floats get one decimal explicitly: interpolating one prints 1000.0 as
  "1.0e3", which is unreadable in a column of request rates.
  """
  @spec num(term()) :: String.t()
  def num(value) when is_float(value), do: :erlang.float_to_binary(value, decimals: 1)
  def num(value), do: to_string(value)

  @doc "A delta, always carrying its sign so a column of them lines up."
  @spec signed(number()) :: String.t()
  def signed(value) when value >= 0, do: "+#{value}"
  def signed(value), do: "#{value}"
end
