defmodule AlterneraProxy.Pipelines.Validations.ConventionRule do
  @moduledoc """
  Checks that a `Pipelines.Convention` says something a check can apply,
  as it will stand after the write:

    * a `:pattern` rule's pattern compiles, holds no backreference and is
      at most #{AlterneraProxy.Pipelines.Conventions.max_pattern_bytes()} bytes
      (`Conventions.compile_pattern/1`), and its example matches it (an
      example the rule would refuse teaches the wrong thing);
    * a `:one_of` rule has a non-empty list, and its example is in it;
    * a `:required` rule has no pattern and no list;
    * a `:pipeline_label` rule names its `label_key`;
    * every rule but `:pipeline_needs_test` has an example (it is what the
      refusal and the hint show);
    * a `:pipeline_needs_test` rule is `:required` (it asks for tests, not
      a value).
  """
  use Ash.Resource.Validation

  alias AlterneraProxy.Pipelines.Conventions
  alias AlterneraProxy.RegexCache

  @impl true
  def validate(changeset, _opts, _context) do
    get = &Ash.Changeset.get_attribute(changeset, &1)

    rule = %{
      applies_to: get.(:applies_to),
      rule_kind: get.(:rule_kind),
      rule: get.(:rule),
      values: get.(:values) || [],
      label_key: get.(:label_key),
      example: get.(:example)
    }

    case problem(rule) do
      nil -> :ok
      {field, message} -> {:error, field: field, message: message}
    end
  end

  defp problem(%{applies_to: :pipeline_needs_test, rule_kind: kind}) when kind != :required,
    do: {:rule_kind, "a rule that a new pipeline needs a test takes no pattern or list"}

  defp problem(%{applies_to: :pipeline_needs_test}), do: nil

  defp problem(%{applies_to: :pipeline_label, label_key: key}) when key in [nil, ""],
    do: {:label_key, "name the label the rule is about"}

  defp problem(%{example: example}) when example in [nil, ""],
    do: {:example, "give an example of a value that keeps the rule"}

  defp problem(%{rule_kind: :pattern} = rule) do
    case Conventions.compile_pattern(rule.rule) do
      {:ok, regex} ->
        unless RegexCache.match_compiled?(regex, rule.example),
          do: {:example, "the example #{inspect(rule.example)} does not match the pattern"}

      {:error, reason} ->
        {:rule, "the pattern #{reason}"}
    end
  end

  defp problem(%{rule_kind: :one_of, values: []}),
    do: {:values, "list at least one value"}

  defp problem(%{rule_kind: :one_of} = rule) do
    unless rule.example in rule.values,
      do: {:example, "the example #{inspect(rule.example)} is not one of the values"}
  end

  defp problem(%{rule_kind: :required, rule: rule}) when rule not in [nil, ""],
    do: {:rule, "a rule that asks for a value takes no pattern"}

  defp problem(%{rule_kind: :required, values: [_ | _]}),
    do: {:values, "a rule that asks for a value takes no list"}

  defp problem(_rule), do: nil
end
