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

  test "a 1.3-million-digit number is not JSON, refused at once" do
    body = ~s({"n": ) <> String.duplicate("9", 1_300_000) <> "}"

    {us, result} = :timer.tc(fn -> errors(body) end)

    assert [%{"message" => "the request body is not JSON"}] = result
    assert us < 100_000, "took #{div(us, 1000)} ms"
  end

  test "ordinary numbers pass" do
    assert [] == errors(~s({"n": 12345678901234567890, "f": 2.5e3}))
  end
end
