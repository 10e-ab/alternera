defmodule AlterneraProxy.VariablePlaceholders do
  @moduledoc """
  The `{{VARIABLE_NAME}}` syntax of test, probe and condition fields, and the
  substitution of a map of values into it. Pure text: where the values come
  from is `Testing.VariableSubstitutor`.

  Variable names must be uppercase with underscores and numbers only (e.g., API_KEY, BASE_URL_V2).
  """

  # Pattern for {{VARIABLE_NAME}} - only uppercase letters, numbers, and underscores
  @variable_pattern ~r/\{\{([A-Z0-9_]+)\}\}/

  @doc """
  Extracts all variable names from a string.

  Returns a unique list of variable names found in the string.

  ## Examples

      iex> extract_variables("{{BASE_URL}}/{{VERSION}}")
      ["BASE_URL", "VERSION"]

      iex> extract_variables("no variables")
      []
  """
  @spec extract_variables(String.t() | nil) :: [String.t()]
  def extract_variables(nil), do: []

  def extract_variables(string) when is_binary(string) do
    @variable_pattern
    |> Regex.scan(string)
    |> Enum.map(fn [_full, name] -> name end)
    |> Enum.uniq()
  end

  @doc """
  Substitutes variables in a string with their values.

  Unmatched variables are left unchanged (e.g., `{{MISSING}}` stays as `{{MISSING}}`).

  ## Examples

      iex> substitute("{{BASE_URL}}/api", %{"BASE_URL" => "https://example.com"})
      "https://example.com/api"
  """
  @spec substitute(String.t() | nil, map()) :: String.t() | nil
  def substitute(nil, _variables), do: nil
  def substitute("", _variables), do: ""

  def substitute(string, variables) when is_binary(string) and is_map(variables) do
    Regex.replace(@variable_pattern, string, fn _full_match, var_name ->
      Map.get(variables, var_name, "{{#{var_name}}}")
    end)
  end

  @doc """
  Recursively substitutes variables in a map.

  Handles nested maps and lists. Non-string values are preserved.

  ## Examples

      iex> substitute_map(%{"url" => "{{BASE_URL}}"}, %{"BASE_URL" => "https://example.com"})
      %{"url" => "https://example.com"}
  """
  @spec substitute_map(map() | nil, map()) :: map() | nil
  def substitute_map(nil, _variables), do: nil
  def substitute_map(map, _variables) when map == %{}, do: %{}

  def substitute_map(map, variables) when is_map(map) and is_map(variables) do
    Map.new(map, fn {key, value} ->
      {key, substitute_value(value, variables)}
    end)
  end

  defp substitute_value(value, variables) when is_binary(value) do
    substitute(value, variables)
  end

  defp substitute_value(value, variables) when is_map(value) do
    substitute_map(value, variables)
  end

  defp substitute_value(value, variables) when is_list(value) do
    Enum.map(value, &substitute_value(&1, variables))
  end

  defp substitute_value(value, _variables), do: value
end
