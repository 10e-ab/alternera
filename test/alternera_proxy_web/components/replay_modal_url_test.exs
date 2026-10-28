defmodule AlterneraProxyWeb.Components.ReplayModalUrlTest do
  @moduledoc """
  Query-string fidelity in the Replay modal (`derive_params/3` +
  `outgoing_url/1`).

  The original bug: every replay round-tripped the query through
  `URI.decode → URI.encode_query` (www-form), turning `%20` into `+` and bare
  `()` into `%28%29` — OData upstreams answered 400 "The URI is malformed".
  Untouched pairs must re-emit their raw wire substring verbatim; only
  edited/new pairs are (re)encoded, RFC 3986-style.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.DataMasker
  alias AlterneraProxyWeb.Components.ReplayModal

  @assigns %{masking_enabled: false, mask_query_params: []}

  @odata_url "https://api.example.com/v1/OperationBlocks(OpId=1)" <>
               "?%24apply=aggregate(Remaining%20with%20sum%20as%20R_aggr_)" <>
               "&use-timezone-filter=false"

  test "an untouched recorded URL is sent byte-identically" do
    params = ReplayModal.derive_params(@odata_url, @assigns, [])

    assert ReplayModal.outgoing_url(%{url: @odata_url, params: params}) == @odata_url
  end

  test "decoding still yields editable display values" do
    [apply_row, tz_row] = ReplayModal.derive_params(@odata_url, @assigns, [])

    assert apply_row.key == "$apply"
    assert apply_row.value == "aggregate(Remaining with sum as R_aggr_)"
    assert tz_row.value == "false"
  end

  test "a path-only URL edit does not launder the query through display encoding" do
    prev = ReplayModal.derive_params(@odata_url, @assigns, [])

    # The URL field displays www-form re-encoded values; editing the path
    # re-derives every param from that display string.
    display_url =
      "https://api.example.com/v1/Other(OpId=2)" <>
        "?%24apply=aggregate%28Remaining+with+sum+as+R_aggr_%29" <>
        "&use-timezone-filter=false"

    params = ReplayModal.derive_params(display_url, @assigns, prev)
    sent = ReplayModal.outgoing_url(%{url: display_url, params: params})

    assert sent ==
             "https://api.example.com/v1/Other(OpId=2)" <>
               "?%24apply=aggregate(Remaining%20with%20sum%20as%20R_aggr_)" <>
               "&use-timezone-filter=false"
  end

  test "an edited pair is re-encoded RFC 3986-style (%20, never +)" do
    params = ReplayModal.derive_params(@odata_url, @assigns, [])

    edited =
      Enum.map(params, fn
        %{key: "use-timezone-filter"} = row -> %{row | value: "true", raw: nil}
        row -> row
      end)

    sent = ReplayModal.outgoing_url(%{url: @odata_url, params: edited})

    assert sent =~ "%24apply=aggregate(Remaining%20with%20sum%20as%20R_aggr_)"
    assert sent =~ "use-timezone-filter=true"
    refute sent =~ "+"
  end

  test "a new pair without a raw form is RFC 3986-encoded" do
    params =
      ReplayModal.derive_params(@odata_url, @assigns, []) ++
        [%{key: "$filter", value: "Name eq 'a b'", enabled: true, masked: false, raw: nil}]

    sent = ReplayModal.outgoing_url(%{url: @odata_url, params: params})

    assert sent =~ "%24filter=Name%20eq%20%27a%20b%27"
    refute sent =~ "+"
  end

  test "disabled pairs are dropped; an all-disabled query sends no query string" do
    params =
      @odata_url
      |> ReplayModal.derive_params(@assigns, [])
      |> Enum.map(&%{&1 | enabled: false})

    assert ReplayModal.outgoing_url(%{url: @odata_url, params: params}) ==
             "https://api.example.com/v1/OperationBlocks(OpId=1)"
  end

  test "valueless and plus-encoded pairs round-trip verbatim" do
    url = "https://h.example/x?flag&q=a+b&empty="

    params = ReplayModal.derive_params(url, @assigns, [])
    assert Enum.map(params, & &1.value) == ["", "a b", ""]

    assert ReplayModal.outgoing_url(%{url: url, params: params}) == url
  end

  test "duplicate masked keys keep their distinct values across a re-derivation" do
    masking = %{masking_enabled: true, mask_query_params: ["token"]}
    url = "https://h.example/y?token=A&token=B"

    # Initial load: both rows carry their real recorded values.
    initial = ReplayModal.derive_params(url, masking, [])
    assert Enum.map(initial, & &1.value) == ["A", "B"]

    # A later URL edit re-derives from the DISPLAY string, where both masked
    # values render as the mask token; the real values must be restored
    # positionally (first→A, second→B), not both collapsed onto the first.
    mask = DataMasker.mask_value()
    display_url = "https://h.example/z?token=#{mask}&token=#{mask}"

    re_derived = ReplayModal.derive_params(display_url, masking, initial)
    assert Enum.map(re_derived, & &1.value) == ["A", "B"]

    assert ReplayModal.outgoing_url(%{url: display_url, params: re_derived}) ==
             "https://h.example/z?token=A&token=B"
  end

  describe "the Host header follows the URL's host (follow_host/3)" do
    defp host_row(value, opts \\ []),
      do: %{
        key: Keyword.get(opts, :key, "Host"),
        value: value,
        enabled: true,
        masked: Keyword.get(opts, :masked, false),
        override: false,
        override_value: ""
      }

    defp accept, do: %{key: "Accept", value: "*/*", enabled: true, masked: false}

    test "a Host naming the old host takes the new one; other rows stay" do
      {rows, authority} =
        ReplayModal.follow_host(
          [accept(), host_row("api-a.example")],
          "api-a.example",
          "https://api-b.example/x"
        )

      assert rows == [accept(), host_row("api-b.example")]
      assert authority == "api-b.example"
    end

    test "a port that is not the scheme's default goes into Host" do
      {[row], authority} =
        ReplayModal.follow_host(
          [host_row("API-A.example", key: "host")],
          "api-a.example",
          "http://api-b.example:8080/x"
        )

      assert row.value == "api-b.example:8080"
      assert authority == "api-b.example:8080"

      {[row], _authority} =
        ReplayModal.follow_host([row], authority, "https://api-b.example:443/x")

      assert row.value == "api-b.example"
    end

    test "a Host edited to another host, or masked, stays as it is" do
      edited = host_row("elsewhere.example")
      masked = host_row("api-a.example", masked: true)

      {rows, authority} =
        ReplayModal.follow_host([edited, masked], "api-a.example", "https://api-b.example/")

      assert rows == [edited, masked]
      assert authority == "api-b.example"
    end

    test "a URL with no host leaves Host alone and keeps the host followed" do
      {rows, authority} =
        ReplayModal.follow_host([host_row("api-a.example")], "api-a.example", "https:///x")

      assert rows == [host_row("api-a.example")]
      assert authority == "api-a.example"

      {[row], authority} = ReplayModal.follow_host(rows, authority, "https://b.example/x")
      assert row.value == "b.example"
      assert authority == "b.example"
    end

    test "a path or query edit changes no header" do
      rows = [host_row("api-a.example")]

      assert ReplayModal.follow_host(rows, "api-a.example", "https://api-a.example/y?q=1") ==
               {rows, "api-a.example"}
    end
  end
end
