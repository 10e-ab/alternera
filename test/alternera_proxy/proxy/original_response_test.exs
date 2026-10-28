defmodule AlterneraProxy.Proxy.OriginalResponseTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.OriginalResponse

  test "kept only when the steps changed the headers" do
    headers = [{"content-type", "text/plain"}]
    assert OriginalResponse.changed(headers, headers) == nil

    assert %{headers: ^headers} =
             OriginalResponse.changed(headers, [{"content-type", "text/html"}])
  end

  test "stored with string keys, the headers through the redactor" do
    assert OriginalResponse.for_storage(nil, & &1) == nil

    assert %{"headers" => %{"x-a" => "1"}} =
             OriginalResponse.for_storage(%{headers: [{"x-a", "1"}]}, &Map.new/1)
  end

  test "read back off a recorded exchange" do
    assert OriginalResponse.headers_of_exchange(%{original_response: nil}) == nil
    assert OriginalResponse.headers_of_exchange(%{original_response: %{}}) == nil

    assert %{"x-a" => "1"} =
             OriginalResponse.headers_of_exchange(%{
               original_response: %{"headers" => %{"x-a" => "1"}}
             })
  end
end
