defmodule AlterneraProxy.Plugin.Error do
  @moduledoc """
  What a plugin needs to know about a step's failure before it raises one:
  the rule for an error type and the cap on a failed call's response body.
  The error itself, with the pipeline's own types and what the runner
  records, is `Pipelines.Runner.Error`, which takes both from here.
  """

  # The most of a failed call's response body an error keeps.
  @max_body_bytes 1_048_576

  @type_pattern ~r/^[a-z0-9][a-z0-9_-]{0,63}$/

  @doc """
  Whether `type` is a valid error type: a slug of lowercase letters,
  digits, `-` and `_`, starting with a letter or digit, at most 64
  characters.
  """
  @spec valid_type?(term()) :: boolean()
  def valid_type?(type) when is_binary(type), do: Regex.match?(@type_pattern, type)
  def valid_type?(_type), do: false

  @doc """
  The most of a failed call's response body an error keeps (`response`'s
  `"body"`): the tenant's `body_inspect_max_bytes`, at most 1 MiB.
  """
  @spec max_body_bytes(pos_integer() | nil) :: pos_integer()
  def max_body_bytes(inspect_max) when is_integer(inspect_max) and inspect_max > 0,
    do: min(inspect_max, @max_body_bytes)

  def max_body_bytes(_none), do: @max_body_bytes
end
