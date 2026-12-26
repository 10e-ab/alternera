defmodule Alternera.Testing.CallPairingTest do
  use ExUnit.Case, async: true

  alias Alternera.Testing.CallPairing
  alias Alternera.Testing.RequestDiffer

  defp get(url, seq \\ nil), do: call("GET", url, nil, seq)
  defp post(url, json, seq \\ nil), do: call("POST", url, Jason.encode!(json), seq)

  defp call(method, url, body, seq) do
    %{
      method: method,
      url: url,
      request_headers: if(seq, do: %{"ALTERNERA-MIGRATION-SEQ" => seq}, else: %{}),
      request_text_body: body,
      request_content_type: if(body, do: "application/json")
    }
  end

  defp pair(old, new) do
    old
    |> Enum.map(&RequestDiffer.read/1)
    |> CallPairing.pair(Enum.map(new, &RequestDiffer.read/1))
    |> Enum.map(&{&1.old, &1.new, &1.match})
  end

  test "a call left out does not shift the pairs after it, whatever the numbers say" do
    old = [get("http://a.test/1", "1"), get("http://a.test/2", "2"), get("http://a.test/3", "3")]
    new = [get("http://a.test/1", "1"), get("http://a.test/3", "2")]

    assert pair(old, new) == [{0, 0, :same_content}, {1, nil, :missing}, {2, 1, :same_content}]
  end

  test "query order and JSON key order do not matter" do
    old = [%{post("http://a.test/x?a=1&b=2", %{}) | request_text_body: ~s({"p":1,"q":2})}]
    new = [%{post("http://a.test/x?b=2&a=1", %{}) | request_text_body: ~s({"q":2,"p":1})}]
    assert pair(old, new) == [{0, 0, :same_content}]
  end

  test "repeated calls are paired in order, the last left over" do
    call = get("http://a.test/token")

    assert pair([call, call, call], [call, call]) ==
             [{0, 0, :same_content}, {1, 1, :same_content}, {2, nil, :missing}]

    assert pair([call], [call, call]) == [{0, 0, :same_content}, {nil, 1, :extra}]
  end

  test "the number tells repeated calls apart" do
    calls = &Enum.map(&1, fn seq -> get("http://a.test/token", seq) end)

    assert pair(calls.(["1", "2", "3"]), calls.(["1", "3"])) ==
             [{0, 0, :same_content}, {1, nil, :missing}, {2, 1, :same_content}]
  end

  test "numbers shifted by a call left out do not cross repeated calls" do
    tok = &get("http://a.test/tok", &1)
    old = [get("http://a.test/x", "1"), tok.("2"), tok.("3")]
    new = [tok.("1"), tok.("2")]
    assert pair(old, new) == [{0, nil, :missing}, {1, 0, :same_content}, {2, 1, :same_content}]
  end

  test "the number tells which repeat is extra" do
    calls = &Enum.map(&1, fn seq -> get("http://a.test/token", seq) end)

    assert pair(calls.(["1", "3"]), calls.(["1", "2", "3"])) ==
             [{0, 0, :same_content}, {1, 2, :same_content}, {nil, 1, :extra}]
  end

  test "10.0 and 10 are the same content" do
    amount = &%{post("http://a.test/x", %{}) | request_text_body: ~s({"amount":#{&1}})}

    assert pair([amount.("10.0"), amount.("20.0")], [amount.("20"), amount.("10")]) ==
             [{0, 1, :same_content}, {1, 0, :same_content}]
  end

  test "parallel calls that share a number are still all paired" do
    calls = List.duplicate(get("http://a.test/token", "2"), 2)
    assert pair(calls, calls) == [{0, 0, :same_content}, {1, 1, :same_content}]
  end

  test "a changed parameter pairs with the closest call to the same path" do
    old = [get("http://a.test/items?sku=1&lang=sv"), get("http://a.test/items?sku=2&lang=sv")]
    new = [get("http://a.test/items?sku=2&lang=en"), get("http://a.test/items?sku=1&lang=en")]
    assert pair(old, new) == [{0, 1, :closest}, {1, 0, :closest}]
  end

  test "a changed body pairs with the closest body" do
    old = [
      post("http://a.test/o", %{id: 1, lines: [%{sku: "a", n: 1}], cur: "EUR"}),
      post("http://a.test/o", %{id: 2, lines: [%{sku: "b", n: 1}], cur: "EUR"})
    ]

    new = [
      post("http://a.test/o", %{id: 2, lines: [%{sku: "b", n: 1}]}),
      post("http://a.test/o", %{id: 1, lines: [%{sku: "a", n: 1}]})
    ]

    assert pair(old, new) == [{0, 1, :closest}, {1, 0, :closest}]
  end

  test "the number, then the order, decides between equally close calls" do
    old = [get("http://a.test/i?at=1", "1"), get("http://a.test/i?at=2", "2")]
    new = [get("http://a.test/i?at=8", "2"), get("http://a.test/i?at=9", "1")]
    assert pair(old, new) == [{0, 1, :closest}, {1, 0, :closest}]

    unnumbered = Enum.map(new, &%{&1 | request_headers: %{}})
    assert pair(old, unnumbered) == [{0, 0, :closest}, {1, 1, :closest}]
  end

  test "another method, host or path is another call" do
    old = [get("http://a.test/x")]

    for new <- [post("http://a.test/x", %{}), get("http://b.test/x"), get("http://a.test/y")] do
      assert pair(old, [new]) == [{0, nil, :missing}, {nil, 0, :extra}]
    end
  end

  test "a cut body is never the same content, but its call is paired" do
    cut = Map.merge(post("http://a.test/x", %{a: 1}), %{request_is_truncated: true})
    assert pair([cut], [cut]) == [{0, 0, :closest}]
  end

  test "headers take no part" do
    old = get("http://a.test/x")

    assert pair([old], [%{old | request_headers: %{"Accept" => "text/xml"}}]) ==
             [{0, 0, :same_content}]
  end

  test "no calls" do
    assert pair([], []) == []
  end
end
