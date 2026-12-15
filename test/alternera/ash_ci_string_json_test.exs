defmodule Alternera.AshCiStringJsonTest do
  # Phoenix and the jsonb columns encode with Elixir's JSON (config.exs), and a
  # user's email is an Ash.CiString: Ash's own JSON.Encoder (since 3.42)
  # encodes it as the string it holds.
  use ExUnit.Case, async: true

  test "an Ash.CiString encodes as the string it holds" do
    assert JSON.encode!(%{"email" => Ash.CiString.new("Ada@Example.com")}) ==
             ~s({"email":"Ada@Example.com"})
  end
end
