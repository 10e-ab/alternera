defmodule AlterneraProxy.Plugin.Input do
  @moduledoc """
  An input of the call a pipeline runs in, as a step reads it: the rule for
  its name and its value at a path. `Plugin.Provisional.Inputs` parses and
  resolves the inputs a step passes.
  """

  alias AlterneraProxy.Plugin.JsonPath

  @name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/

  @doc "Whether `name` is a valid input name (as a variable name is)."
  @spec name?(term()) :: boolean()
  def name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc """
  An input's value at `segments` inside it, as a variable is read:
  `{:ok, value}` or `:error` when it was not passed or the path leads
  nowhere.
  """
  @spec fetch(map() | nil, String.t(), JsonPath.segments()) :: {:ok, term()} | :error
  def fetch(inputs, name, segments) when is_map(inputs) do
    with {:ok, value} <- Map.fetch(inputs, name) do
      JsonPath.dig(value, segments)
    end
  end

  def fetch(_inputs, _name, _segments), do: :error
end
