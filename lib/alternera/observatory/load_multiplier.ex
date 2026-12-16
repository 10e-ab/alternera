defmodule Alternera.Observatory.LoadMultiplier do
  @moduledoc """
  The request multiplier of a load run, checked before it becomes the
  `-m` argument of `load_test/run_load_test.sh`. The script expands its
  arguments unquoted, so a value with a space would turn into further
  options of `load_test.exs` (a `--label` names the report's path); only a
  plain decimal number from 0.1 to 100 is let through, the range
  the Observatory page offers (whole numbers 1 to 100) plus the fractions
  the MCP tool documents. `run_load_test` refuses anything else, and
  `TestWorker` checks a job's value again, since a schedule or a job
  inserted by hand did not pass the tool.
  """

  @min 0.1
  @max 100.0

  @doc """
  `{:ok, multiplier}` for a decimal number in range, as given (trimmed), or
  `:error`.
  """
  @spec parse(term()) :: {:ok, String.t()} | :error
  def parse(value) when is_integer(value), do: parse(Integer.to_string(value))
  def parse(value) when is_float(value), do: parse(Float.to_string(value))

  def parse(value) when is_binary(value) do
    text = String.trim(value)

    with true <- Regex.match?(~r/\A[0-9]{1,3}(\.[0-9]{1,3})?\z/, text),
         {number, ""} <- Float.parse(text),
         true <- number >= @min and number <= @max do
      {:ok, text}
    else
      _ -> :error
    end
  end

  def parse(_value), do: :error

  @doc "The range a multiplier must lie in, for an error message."
  @spec range() :: String.t()
  def range, do: "#{@min} to #{trunc(@max)}"
end
