defmodule Alternera.Plugins.ValidateApi.CheckJsonNumberTest do
  @moduledoc """
  Validate API's body check refuses a number literal over 400 bytes as not
  JSON: stdlib's decoder turns a literal of any length into a bignum and
  raises system_limit past about 1.26 million digits, which surfaced as a
  step error instead of the client's "not JSON".
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugins.ValidateApi.Check

  @definition %{
    "name" => "Shop",
    "revision" => 1,
    "base_path" => "",
    "operations" => [
      %{
        "method" => "POST",
        "path" => "/orders",
        "parameters" => [],
        "request_body" => %{
          "required" => true,
          "content" => %{"application/json" => %{"type" => "object"}}
        },
        "responses" => %{}
      }
    ]
  }

  defp errors(body) do
    {:ok, definition} = Check.prepare(@definition)
    [operation] = definition.operations

    Check.request_errors(operation, MapSet.new(["body"]), %{
      query: "",
      headers: %{"content-type" => "application/json"},
      body: body
    })
  end

  test "a 1.3-million-digit number is not JSON, not a step error" do
    body = ~s({"n": ) <> String.duplicate("9", 1_300_000) <> "}"

    assert [%{"message" => "the request body is not JSON"}] = errors(body)
  end

  # Under the system_limit, stdlib decodes this literal into a bignum, slowly,
  # and the body passes as an object: only the length bound refuses it. No
  # wall clock: a shared CI runner made a 100 ms bound fail at 528 ms.
  test "a million-digit number is refused before it is turned into an integer" do
    body = ~s({"n": ) <> String.duplicate("9", 1_000_000) <> "}"

    assert [%{"message" => "the request body is not JSON"}] = errors(body)
  end

  test "ordinary numbers pass" do
    assert [] == errors(~s({"n": 12345678901234567890, "f": 2.5e3}))
  end
end
