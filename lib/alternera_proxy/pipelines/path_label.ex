defmodule AlterneraProxy.Pipelines.PathLabel do
  @moduledoc """
  The `path` label the pipeline editor offers a new pipeline, taken from
  its match conditions.

  Users group the pipeline list by labels (Organize by), and a `path` label
  usually repeats the endpoint the pipeline's path condition names. While a
  pipeline is being created and has no `path` label, the editor
  (`PipelinesLive.Editor`) offers this value as a one-click suggestion.
  Nothing writes it on its own: not a save, an import, the MCP tools or the
  JSON:API.

  The value is the condition's pattern as written (the full path). An
  `equals` or `template` condition names one endpoint and wins over a
  `starts_with` prefix; among conditions of the same rank the first one
  counts. A negated condition matches the paths it does not name and a
  disabled one is not read, so neither offers anything, and no other
  operator does (a regex or a wildcard is not a path a reader groups by).
  """

  alias AlterneraProxy.Pipelines.Matcher

  @key "path"
  @exact ~w(equals template)
  @prefix ~w(starts_with)

  @doc "The label key the suggestion fills: `\"path\"`."
  @spec key() :: String.t()
  def key, do: @key

  @doc """
  The `path` label to suggest for a pipeline with `conditions` (a list of
  condition maps, in order) and `labels`, or nil: nil when `labels` already
  has a `path` key or no path condition qualifies.
  """
  @spec suggest(term(), map() | nil) :: String.t() | nil
  def suggest(conditions, labels) do
    if Map.has_key?(labels || %{}, @key), do: nil, else: condition_path(conditions)
  end

  @doc """
  The path of the first qualifying path condition in `conditions`, or nil,
  whatever the labels hold (`suggest/2` also checks them).
  """
  @spec condition_path(term()) :: String.t() | nil
  def condition_path(conditions) when is_list(conditions) do
    first_pattern(conditions, @exact) || first_pattern(conditions, @prefix)
  end

  def condition_path(_conditions), do: nil

  defp first_pattern(conditions, operators) do
    Enum.find_value(conditions, fn
      %{"type" => "path"} = condition ->
        if operator(condition) in operators and enabled?(condition) and
             not Matcher.negated?(condition) do
          pattern(condition)
        end

      _other ->
        nil
    end)
  end

  # A path condition without an operator is read as equality
  # (`Matching.Conditions`).
  defp operator(condition) do
    Map.get(condition, "operator") || "equals"
  end

  defp pattern(condition) do
    case Map.get(condition, "pattern") || Map.get(condition, "value") do
      pattern when is_binary(pattern) ->
        case String.trim(pattern) do
          "" -> nil
          trimmed -> trimmed
        end

      _other ->
        nil
    end
  end

  defp enabled?(condition), do: Map.get(condition, "enabled", true) not in [false, nil]
end
