defmodule AlterneraProxy.HostPattern.ConformanceTest do
  @moduledoc """
  Runs every match row of `contracts/host-pattern-cases.md` (rows 1–26,
  `AlterneraProxy.HostPatternCases.match_rows/0`) through every adopter's
  public entry point.

  ## Adding an adopter

  One tuple in `@adopters`:

      {label, &Module.fun/3}
      {label, &Module.fun/3, opts}

  The function takes `(pattern_text, host, port)` (`port` is `nil` when the
  row has none) and returns a boolean. When the adopter's own entry point
  has another shape, write a public wrapper at the bottom of this module
  and capture that (`&__MODULE__.pipelines_adopter/3`): a module attribute
  holds only remote captures.

  Options:

    * `tiers:` — the tiers the adopter accepts (default every tier). A row
      whose pattern is of another tier is never put to the adopter's
      function; instead the adopter's validation is asserted to refuse it.
    * `validate:` — that validation, `fun(pattern) :: :ok | {:error, term}`
      (default `HostPattern.validate(pattern, tiers: tiers)`).
    * `skip:` — `[{row, reason}]`, rows the adopter does not answer, each
      with the reason. A skipped row is listed in the test name so it stays
      visible.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.HostPattern.Index
  alias AlterneraProxy.HostPatternCases
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Proxy.ProxyHelpers
  alias AlterneraProxy.SSL.HostnameMatcher
  alias AlterneraProxy.SSL.UpstreamClientCertificateValidation

  # Adopters that select by host alone: a port-qualified entry either
  # matches nothing (TLS skip list) or is refused on write (client
  # certificates, auth profiles), so the port rows do not apply to them.
  @host_only_skips [
    {19, "selection is by host only"},
    {20, "selection is by host only"},
    {21, "selection is by host only"},
    {22, "selection is by host only"}
  ]

  # A pipeline's Host field refuses a `:port` on write
  # (`HostPattern.validate_match_host/1`) and `Matcher.parse_host_pattern/1`
  # matches nothing for one; the port is a Port condition. The test below
  # asserts both for these rows.
  @port_skips [
    {19, "a port is a Port condition"},
    {20, "a port is a Port condition"},
    {21, "a port is a Port condition"},
    {22, "a port is a Port condition"}
  ]

  # Reverse sites are not listed: `SiteCache.match/1` reads the named
  # `:reverse_proxy_vhosts` table, which an async test must not seed. Their
  # rows go through `SiteCache.vhost_rows/1`, built on `HostPattern.Index`,
  # and test/alternera_proxy/reverse_proxy/site_cache_test.exs covers them.
  @adopters [
    {"HostPattern", &HostPattern.match?/3},
    {"HostPattern, host-list tiers", &HostPattern.match?/3, tiers: [:exact, :suffix]},
    {"Pipeline host pattern", &__MODULE__.pipelines_adopter/3,
     tiers: [:any, :exact, :suffix],
     validate: &HostPattern.validate_match_host/1,
     skip: @port_skips},
    {"Ignored, recorded and large-payload host lists", &ProxyHelpers.host_list_entry_match?/3,
     tiers: [:exact, :suffix]},
    {"TLS skip-verification list", &__MODULE__.tls_skip_adopter/3,
     tiers: [:exact, :suffix], skip: @host_only_skips},
    {"Upstream client-certificate host patterns", &__MODULE__.client_cert_adopter/3,
     tiers: [:exact, :suffix], skip: @host_only_skips},
    {"Auth profile host pattern", &__MODULE__.auth_profile_adopter/3,
     tiers: [:exact, :suffix], skip: @host_only_skips}
  ]

  @rows HostPatternCases.match_rows()

  for adopter <- @adopters do
    {label, _fun, opts} =
      case adopter do
        {label, fun} -> {label, fun, []}
        {label, fun, opts} -> {label, fun, opts}
      end

    skips = Keyword.get(opts, :skip, [])

    skip_note =
      if skips == [],
        do: "",
        else: " (skips #{Enum.map_join(skips, ", ", fn {row, why} -> "#{row}: #{why}" end)})"

    test "#{label} answers every row#{skip_note}" do
      {_label, fun, opts} = adopter(unquote(label))
      tiers = Keyword.get(opts, :tiers, [:any, :exact, :suffix, :pattern])
      validate = Keyword.get(opts, :validate, &HostPattern.validate(&1, tiers: tiers))
      skipped = opts |> Keyword.get(:skip, []) |> Enum.map(&elem(&1, 0))

      failures =
        for %{row: row} = row_case <- @rows,
            row not in skipped,
            failure = check(row_case, fun, tiers, validate),
            failure != nil,
            do: failure

      assert failures == [],
             "#{unquote(label)} disagrees with the table:\n" <> Enum.join(failures, "\n")
    end
  end

  test "a pipeline's Host field refuses a port, and a stored one matches nothing" do
    for %{row: row} = row_case <- @rows, row in Enum.map(@port_skips, &elem(&1, 0)) do
      assert HostPattern.validate_match_host(row_case.pattern) == {:error, :port},
             "row #{row}: #{inspect(row_case.pattern)}"

      refute pipelines_adopter(row_case.pattern, row_case.host, row_case.port),
             "row #{row}: #{inspect(row_case.pattern)} matched #{inspect(row_case.host)}"
    end
  end

  test "every adopter label is unique" do
    labels = Enum.map(@adopters, &elem(&1, 0))
    assert labels == Enum.uniq(labels)
  end

  defp adopter(label) do
    case Enum.find(@adopters, &(elem(&1, 0) == label)) do
      {label, fun} -> {label, fun, []}
      {_label, _fun, _opts} = adopter -> adopter
    end
  end

  # nil when the adopter agrees, else a line naming the row.
  defp check(%{tier: tier} = row_case, fun, tiers, validate) do
    if tier in tiers do
      actual = fun.(row_case.pattern, row_case.host, row_case.port)

      if actual != row_case.expected,
        do:
          "row #{row_case.row}: #{inspect(row_case.pattern)} vs #{inspect(row_case.host)} " <>
            "port #{inspect(row_case.port)}: expected #{row_case.expected}, got #{inspect(actual)}"
    else
      case validate.(row_case.pattern) do
        {:error, _} ->
          nil

        other ->
          "row #{row_case.row}: #{inspect(row_case.pattern)} is #{tier}, outside #{inspect(tiers)}, " <>
            "and validation answered #{inspect(other)} instead of refusing it"
      end
    end
  end

  # -- adopter wrappers (entry points whose shape is not (pattern, host, port))

  @doc false
  def pipelines_adopter(pattern, host, port) do
    Matcher.host_matches?(%{host_pattern: pattern}, %{
      host: host,
      port: port
    })
  end

  @doc false
  def tls_skip_adopter(pattern, host, _port),
    do: HostnameMatcher.matches_pattern?(host, pattern)

  # The store itself needs the database; selection is HostnameMatcher over
  # patterns that passed the write-time validation.
  @doc false
  def client_cert_adopter(pattern, host, _port) do
    UpstreamClientCertificateValidation.validate_host_patterns([pattern]) ==
      :ok and HostnameMatcher.matches_pattern?(host, pattern)
  end

  # `AuthHostMatcher.match_url/2` needs the database and a licence; its
  # cache is an `Index` of the profiles, looked up by host.
  @doc false
  def auth_profile_adopter(pattern, host, _port) do
    HostPattern.validate(pattern, tiers: [:exact, :suffix]) == :ok and
      Index.lookup(Index.build([{pattern, :profile}]), host) == [:profile]
  end
end
