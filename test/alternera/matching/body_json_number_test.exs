defmodule Alternera.Matching.BodyJsonNumberTest do
  @moduledoc """
  A body condition's JSON decode refuses a number literal over 400 bytes:
  stdlib's decoder turns a literal of any length into a bignum, 136 ms of
  CPU per MiB of digits, and raises system_limit past about 1.26 million.
  """
  use ExUnit.Case, async: true

  alias Alternera.Matching.Body

  test "a million-digit number is not JSON, refused at once" do
    body = String.duplicate("9", 1_048_576)

    # The fastest of a few: a busy machine slows one run, and decoding the
    # literal would slow them all.
    us =
      1..5
      |> Enum.map(fn _run ->
        {us, result} = :timer.tc(fn -> Body.parse_json_body(body) end)
        assert {:error, "JSON parse error: " <> _} = result
        us
      end)
      |> Enum.min()

    assert us < 50_000, "took #{div(us, 1000)} ms"

    assert {:error, _} = Body.parse_json_body(~s({"a": 1.) <> String.duplicate("5", 500) <> "}")
  end

  test "ordinary numbers and documents still decode" do
    assert {:ok, %{"a" => 12_345_678_901_234_567_890, "b" => 1.5e10, "c" => [nil, true]}} =
             Body.parse_json_body(~s({"a": 12345678901234567890, "b": 1.5e10, "c": [null, true]}))

    assert {:error, _} = Body.parse_json_body(~s({"a": 1} trailing))
  end
end
