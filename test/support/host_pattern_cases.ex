defmodule AlterneraProxy.HostPatternCases do
  @moduledoc """
  The rows of `specs/044-unified-matching-master/contracts/host-pattern-cases.md`
  as data, so `HostPattern`'s own tests and the adopter conformance test
  read one table.

  Match rows (1–26) carry `pattern`, `host`, `port` (`nil` = unknown),
  `expected` (`true`/`false`) and `tier`, the tier the pattern parses to
  (an adopter restricted to some tiers is asserted to refuse the others
  instead of being asked). Rows 13 and 14 ("anything") expand to several
  hosts. Validate rows (27–30) carry `pattern`, `tiers` and `expected`.
  """

  @anything ["anything.example", "x", "10.0.0.1", "::1", "a.b.c.d.example"]

  @match_rows [
    {1, "api.ms.com", "api.ms.com", nil, true, :exact},
    {2, "api.ms.com", "API.MS.COM", nil, true, :exact},
    {3, "api.ms.com", "api.ms.com.", nil, true, :exact},
    {4, "api.ms.com", "www.api.ms.com", nil, false, :exact},
    {5, "ms.com", "www.ms.com", nil, false, :exact},
    {6, "*.ms.com", "api.ms.com", nil, true, :suffix},
    {7, "*.ms.com", "a.b.ms.com", nil, true, :suffix},
    {8, "*.ms.com", "ms.com", nil, false, :suffix},
    {9, "*.ms.com", "forms.com", nil, false, :suffix},
    {10, "*.ms.com", "API.MS.COM", nil, true, :suffix},
    {11, "*.ai", "openai.ai", nil, true, :suffix},
    {12, "*.ai", "ai", nil, false, :suffix},
    {15, "api-*.ms.com", "api-1.ms.com", nil, true, :pattern},
    {16, "api-*.ms.com", "api.ms.com", nil, false, :pattern},
    {17, "^api\\d+\\.ms\\.com$", "api12.ms.com", nil, true, :pattern},
    {18, "^api\\d+\\.ms\\.com$", "API12.MS.COM", nil, true, :pattern},
    {19, "api.ms.com:8443", "api.ms.com", 8443, true, :exact},
    {20, "api.ms.com:8443", "api.ms.com", 443, false, :exact},
    {21, "api.ms.com:8443", "api.ms.com", nil, false, :exact},
    {22, "*.ms.com:8443", "a.ms.com", 8443, true, :suffix},
    {23, "10.0.0.1", "10.0.0.1", nil, true, :exact},
    {24, "[::1]", "::1", nil, true, :exact},
    {25, "*.0.0.1", "10.0.0.1", nil, true, :pattern},
    {26, "ms.com", "ms.com:443", nil, true, :exact}
  ]

  @any_rows for {row, pattern} <- [{13, "*"}, {14, ""}],
                host <- @anything,
                do: {row, pattern, host, nil, true, :any}

  @doc "Match rows 1–26 as maps, ordered by row number."
  @spec match_rows() :: [map()]
  def match_rows do
    (@match_rows ++ @any_rows)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {row, pattern, host, port, expected, tier} ->
      %{row: row, pattern: pattern, host: host, port: port, expected: expected, tier: tier}
    end)
  end

  @doc "Rows 25 and 27–30: `validate/2` verdicts."
  @spec validate_rows() :: [map()]
  def validate_rows do
    [
      %{row: 25, pattern: "*.0.0.1", tiers: [:exact, :suffix], expected: {:error, :syntax}},
      %{row: 25, pattern: "*.0.0.1", tiers: nil, expected: :ok},
      %{row: 27, pattern: "*.ms.com", tiers: [:exact], expected: {:error, :tier}},
      %{row: 28, pattern: "**.ms.com", tiers: nil, expected: {:error, :syntax}},
      %{row: 29, pattern: ".ms.com", tiers: nil, expected: {:error, :syntax}},
      %{row: 30, pattern: "ms..com", tiers: nil, expected: {:error, :syntax}}
    ]
  end
end
