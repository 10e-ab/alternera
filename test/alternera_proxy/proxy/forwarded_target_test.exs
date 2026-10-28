defmodule AlterneraProxy.Proxy.ForwardedTargetTest do
  @moduledoc """
  `Proxy.ForwardedTarget`: whether the pipelines moved a request, and which
  of the forwarded URL and Host are worth recording next to the client's.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.ForwardedTarget

  doctest ForwardedTarget

  defp request(attrs) do
    Map.merge(
      %{
        scheme: "https",
        host: "api.example.com",
        port: 443,
        path: "/orders",
        query_string: "a=1",
        headers: %{"Host" => "api.example.com"}
      },
      attrs
    )
  end

  describe "moved?/2" do
    test "an unchanged target and Host is not moved" do
      added = %{"Host" => "api.example.com", "x-added" => "1"}
      refute ForwardedTarget.moved?(request(%{}), request(%{headers: added}))
    end

    test "another host, port, scheme, path or query is moved" do
      for change <- [
            %{host: "localhost"},
            %{port: 8443},
            %{scheme: "http"},
            %{path: "/v2/orders"},
            %{query_string: "a=2"}
          ] do
        assert ForwardedTarget.moved?(request(%{}), request(change)), inspect(change)
      end
    end

    test "another Host header alone is moved, whatever the name's case" do
      assert ForwardedTarget.moved?(request(%{}), request(%{headers: %{"host" => "other"}}))

      refute ForwardedTarget.moved?(
               request(%{}),
               request(%{headers: %{"host" => "api.example.com"}})
             )
    end
  end

  describe "for_recording/4" do
    test "keeps a URL that names another target" do
      assert {"http://localhost:8080/orders", nil} =
               ForwardedTarget.for_recording(
                 "http://localhost:8080/orders",
                 "api.example.com",
                 "https://api.example.com:443/orders",
                 "api.example.com"
               )
    end

    test "drops a URL naming the same target, default port or not" do
      assert {nil, nil} =
               ForwardedTarget.for_recording(
                 "https://api.example.com:443/orders?a=1",
                 nil,
                 "https://api.example.com/orders?a=1",
                 "api.example.com"
               )
    end

    test "another query is another target" do
      assert {"https://api.example.com:443/orders?a=2", nil} =
               ForwardedTarget.for_recording(
                 "https://api.example.com:443/orders?a=2",
                 nil,
                 "https://api.example.com:443/orders?a=1",
                 nil
               )
    end

    test "keeps a Host that is not the client's" do
      assert {nil, "internal.example"} =
               ForwardedTarget.for_recording(
                 "https://api.example.com/orders",
                 "internal.example",
                 "https://api.example.com/orders",
                 "api.example.com"
               )
    end

    test "nothing forwarded records nothing" do
      assert {nil, nil} = ForwardedTarget.for_recording(nil, nil, "https://a/x", "a")
    end
  end
end
