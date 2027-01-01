defmodule Alternera.JsonSchema.TimeLimit.Validation do
  @moduledoc """
  `JSV`'s `validation` vocabulary, which draft 7 and 2020-12 share, with the
  clock read first (`JsonSchema.TimeLimit`) and no `pattern` tried on a text
  that is over the `maxLength` beside it.
  """

  use JSV.Vocabulary, priority: 300

  alias Alternera.JsonSchema.TimeLimit
  alias JSV.Vocabulary.V202012.Validation

  @impl true
  defdelegate init_validators(opts), to: Validation

  @impl true
  defdelegate handle_keyword(pair, acc, builder, raw_schema), to: Validation

  @impl true
  defdelegate format_error(kind, args, data), to: Validation

  # `without_pattern`: the keywords for a text over `maxLength`, with that
  # length, where both keywords stand.
  @impl true
  def finalize_validators(acc) do
    case Validation.finalize_validators(acc) do
      :ignore -> :ignore
      keywords -> %{keywords: keywords, without_pattern: without_pattern(keywords)}
    end
  end

  defp without_pattern(keywords) do
    if keywords[:pattern] && keywords[:maxLength],
      do: {keywords[:maxLength], Keyword.delete(keywords, :pattern)}
  end

  @impl true
  def validate(data, %{keywords: keywords, without_pattern: nil}, context) do
    TimeLimit.check!()
    Validation.validate(data, keywords, context)
  end

  def validate(data, %{keywords: keywords, without_pattern: {max, rest}}, context) do
    TimeLimit.check!()
    over? = is_binary(data) and over?(data, max)
    Validation.validate(data, if(over?, do: rest, else: keywords), context)
  end

  # Counted in code points, as `JSV` does, and no further than it takes.
  defp over?(text, max) when byte_size(text) <= max, do: false
  defp over?(text, max) when byte_size(text) > 4 * max, do: true
  defp over?(text, max), do: longer?(text, max)

  defp longer?(<<_char::utf8, _rest::binary>>, 0), do: true
  defp longer?(<<_char::utf8, rest::binary>>, left), do: longer?(rest, left - 1)
  defp longer?(_end, _left), do: false
end
