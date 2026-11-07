defmodule AlterneraProxy.TextSearchTest do
  @moduledoc """
  The scoring the user guide's search and the recipe index share: a
  field's weight once per token that prefixes one of its words, a
  `:count` field one per such word up to five.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.TextSearch

  test "tokens are lowercased words of two characters or more, each once" do
    assert TextSearch.tokenize("Remove a Server header, remove it") == ~w(remove server header it)
  end

  test "a title hit outranks a description hit, which outranks text alone" do
    fields = fn title, description, text -> [{title, 12}, {description, 6}, {text, :count}] end
    tokens = TextSearch.tokenize("header")

    title = TextSearch.score(fields.("Remove a header", "", ""), tokens)
    description = TextSearch.score(fields.("", "Takes a header out", ""), tokens)
    text = TextSearch.score(fields.("", "", String.duplicate("headers ", 9)), tokens)

    assert {title, description, text} == {12, 6, 5}
    assert TextSearch.score(fields.("Mocks", nil, nil), TextSearch.tokenize("mock")) == 12
    assert TextSearch.score(fields.("Mocks", nil, nil), TextSearch.tokenize("zebra")) == 0
  end
end
