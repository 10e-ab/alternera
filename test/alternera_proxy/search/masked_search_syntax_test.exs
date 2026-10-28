defmodule AlterneraProxy.Search.MaskedSearchSyntaxTest do
  @moduledoc """
  Mask body patterns are written for Elixir's `Regex` and run in Postgres for
  search. `MaskedSearch.check_pattern_syntax/1` admits only syntax on which
  Postgres matches at least what the screen masks; anything Postgres could
  match LESS of would leave the difference searchable.

  The differential property runs every admitted pattern through both
  engines over generated bodies and asserts that each span Elixir masks is
  inside a span Postgres removes. It uses `regexp_instr/5` and
  `regexp_count/2` (Postgres 15+) to get Postgres's match positions.
  """

  use AlterneraProxy.DataCase, async: true
  use ExUnitProperties

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Search.MaskedSearch
  alias AlterneraProxy.Settings.Defaults

  describe "check_pattern_syntax/1" do
    test "admits every installation default pattern" do
      for pattern <- Defaults.mask_body_patterns() do
        assert MaskedSearch.check_pattern_syntax(pattern) == :ok, pattern
      end
    end

    test "admits the constructs the patterns are written with" do
      for pattern <- [
            ~S<(?i)"password"\s*:\s*"[^"]*">,
            ~S<(?i)client_secret=[^&\s]+>,
            ~S<^Bearer [A-Za-z0-9._-]+>,
            ~S<(?:token|key)=\w{8,}>,
            ~S<card=\d{4}(-\d{4}){3}>,
            ~S<a.b\.c\t[\]x]>,
            ~S<[]a]+>
          ] do
        assert MaskedSearch.check_pattern_syntax(pattern) == :ok, pattern
      end
    end

    test "refuses what Postgres reads differently, naming it" do
      for {pattern, reason} <- [
            {~S<\btoken=\w+>, "backspace"},
            {~S<token=\S+>, "matches less"},
            {~S<[^\W]>, "not allowed inside"},
            {~S<"a":".*?">, "lazy"},
            {~S<a++>, "possessive"},
            {~S<token$>, "$ is not supported"},
            {~S<(?=x)y>, "only (?: ) groups"},
            {~S<(a)\1>, "not supported"},
            {~S<a(?i)b>, "only (?: ) groups"},
            {~S<x^y>, "only at the start"},
            {~S<[[:alpha:]]>, "POSIX"},
            {~S<a{2}{3}>, "nothing to repeat"},
            {~S<(ab>, "unbalanced"},
            {~S<ab)>, "unbalanced"},
            {~S<*a>, "nothing to repeat"},
            {~S<[abc>, "unterminated"}
          ] do
        assert {:error, message} = MaskedSearch.check_pattern_syntax(pattern)
        assert message =~ reason, "#{pattern}: #{message}"
      end
    end
  end

  describe "Postgres removes at least what Elixir masks" do
    # Building blocks biased toward the shapes the patterns look for, so
    # most generated bodies contain matches, near-matches and edge cases:
    # mixed case keys, all whitespace kinds, newlines, empty values and
    # adjacent pairs.
    @fragments [
      ~s("password"),
      ~s("PassWord"),
      ~s("token"),
      ~s("access_token"),
      "password=",
      "Access_Token=",
      "client_secret=",
      ~s(:),
      ~s( : ),
      ~s("),
      ~s(""),
      "&",
      "=",
      " ",
      "\t",
      "\n",
      "\r\n",
      "\v",
      "\f",
      "abc",
      "X9_z",
      "{",
      "}",
      ",",
      "Bearer ",
      "card=1234-5678-9012-3456"
    ]

    @extra_patterns [
      ~S<^Bearer [A-Za-z0-9._-]+>,
      ~S<(?:token|key)=\w{2,}>,
      ~S<card=\d{4}(-\d{4}){3}>,
      ~S<(?i)"(?:password|token)"\s*:\s*"[^"]*">
    ]

    property "for every admitted pattern" do
      patterns = Defaults.mask_body_patterns() ++ @extra_patterns
      Enum.each(patterns, &(:ok = MaskedSearch.check_pattern_syntax(&1)))

      check all(
              parts <- list_of(member_of(@fragments), min_length: 1, max_length: 24),
              max_runs: 150
            ) do
        body = Enum.join(parts)

        for pattern <- patterns do
          elixir = elixir_spans(pattern, body)
          postgres = postgres_spans(pattern, body)

          for {from, to} <- elixir do
            assert Enum.any?(postgres, fn {pf, pt} -> pf <= from and to <= pt end),
                   """
                   Postgres does not remove all of what Elixir masks.
                   pattern:  #{pattern}
                   body:     #{inspect(body)}
                   elixir:   #{inspect(elixir)}
                   postgres: #{inspect(postgres)}
                   """
          end
        end
      end
    end
  end

  # {from, to} byte ranges, end exclusive, empty matches dropped. Bodies are
  # ASCII, so bytes and characters agree with Postgres's 1-based positions.
  defp elixir_spans(pattern, body) do
    pattern
    |> Regex.compile!()
    |> Regex.scan(body, return: :index)
    |> Enum.map(fn [{start, len} | _] -> {start, start + len} end)
    |> Enum.reject(fn {from, to} -> from == to end)
  end

  defp postgres_spans(pattern, body) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT regexp_instr($1, $2, 1, n, 0) - 1, regexp_instr($1, $2, 1, n, 1) - 1
        FROM generate_series(1, regexp_count($1, $2)) AS n
        """,
        [body, pattern]
      )

    rows
    |> Enum.map(fn [from, to] -> {from, to} end)
    |> Enum.reject(fn {from, to} -> from == to end)
  end
end
