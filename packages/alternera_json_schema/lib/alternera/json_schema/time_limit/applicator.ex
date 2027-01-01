defmodule Alternera.JsonSchema.TimeLimit.Applicator do
  @moduledoc """
  `JSV`'s `applicator` vocabulary for 2020-12, with the clock read
  first (`JsonSchema.TimeLimit`).
  """

  use JSV.Vocabulary, priority: 200

  alias Alternera.JsonSchema.TimeLimit
  alias JSV.Vocabulary.V202012.Applicator

  @impl true
  defdelegate init_validators(opts), to: Applicator

  @impl true
  defdelegate handle_keyword(pair, acc, builder, raw_schema), to: Applicator

  @impl true
  defdelegate finalize_validators(acc), to: Applicator

  @impl true
  defdelegate format_error(kind, args, data), to: Applicator

  @impl true
  def validate(data, validators, context) do
    TimeLimit.check!()
    Applicator.validate(data, validators, context)
  end
end
