defmodule AlterneraProxyWeb.MicroSignTest do
  @moduledoc """
  Holds the source to one microseconds sign.

  The UI wrote microseconds with both the MICRO SIGN (U+00B5) and the GREEK
  SMALL LETTER MU (U+03BC), so the Search page showed "0µs" beside "426μs"
  and a text search for one missed the other. Everything writes U+00B5.
  """
  use ExUnit.Case, async: true

  @greek_mu_s "μs"

  test "no source in lib/ or assets/js writes microseconds with the Greek mu" do
    offenders =
      for path <- Path.wildcard("lib/**/*.{ex,exs,heex}") ++ Path.wildcard("assets/js/**/*.js"),
          {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          String.contains?(line, @greek_mu_s),
          do: "#{path}:#{number}: #{String.trim(line)}"

    assert offenders == [], """
    Write microseconds as "µs" (U+00B5 MICRO SIGN), not "μs" (U+03BC):

    #{Enum.join(offenders, "\n")}
    """
  end
end
