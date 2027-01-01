defmodule Alternera.JsonSchema.RefOnce.Draft7 do
  @moduledoc """
  `JsonSchema.RefOnce` for draft 7, whose `$ref` is read by rules of its
  own (the keywords beside it do not count) and evaluated the same way.
  """

  use JSV.Vocabulary, priority: 100

  alias Alternera.JsonSchema.RefOnce
  alias JSV.Vocabulary.V7.Core

  @impl true
  defdelegate init_validators(opts), to: Core

  @impl true
  defdelegate handle_keyword(pair, acc, builder, raw_schema), to: Core

  @impl true
  defdelegate finalize_validators(acc), to: Core

  @impl true
  defdelegate format_error(kind, args, data), to: RefOnce

  @impl true
  defdelegate validate(data, validators, context), to: RefOnce
end
