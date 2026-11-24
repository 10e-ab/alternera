defmodule AlterneraProxyWeb.Components.ApiDocsTryTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Components.ApiDocsTry

  # No site in this tenant: every host is the forward door's.
  @tenant_id "00000000-0000-0000-0000-000000000000"
  @hosts ["api.example.test", "*.shop.test"]

  defp try_params(overrides \\ %{}) do
    Map.merge(
      %{
        "method" => "post",
        "url" => "https://api.example.test/orders?status=open",
        "headers" => %{"content-type" => "application/json"},
        "body" => ~s({"id":1})
      },
      overrides
    )
  end

  describe "request/3" do
    test "a request to a host of the definition goes through the proxy, recorded" do
      assert {:ok, attrs} = ApiDocsTry.request(try_params(), @hosts, @tenant_id)

      assert attrs.method == "POST"
      assert attrs.url == "https://api.example.test/orders?status=open"
      assert attrs.headers == [{"content-type", "application/json"}]
      assert attrs.body == ~s({"id":1})
      assert attrs.mode == :proxy
      assert attrs.direction == :forward
      assert attrs.tenant_id == @tenant_id
      assert attrs.record_exchange
      assert is_binary(attrs.trace_id)
    end

    test "a host under a wildcard of the definition is one of its hosts" do
      params = try_params(%{"url" => "http://eu.shop.test/cart"})

      assert {:ok, %{url: "http://eu.shop.test/cart"}} =
               ApiDocsTry.request(params, @hosts, @tenant_id)
    end

    test "no headers and no body is a request too" do
      params = try_params(%{"method" => "GET", "headers" => nil, "body" => nil})
      assert {:ok, %{headers: [], body: nil}} = ApiDocsTry.request(params, @hosts, @tenant_id)
    end

    test "a host that is not the definition's is refused" do
      params = try_params(%{"url" => "https://elsewhere.test/orders"})

      assert {:error, "elsewhere.test is not one of the definition's hosts"} =
               ApiDocsTry.request(params, @hosts, @tenant_id)
    end

    test "a URL without an http or https host is refused" do
      for url <- ["ftp://api.example.test/x", "/orders", nil] do
        assert {:error, _message} =
                 ApiDocsTry.request(try_params(%{"url" => url}), @hosts, @tenant_id)
      end
    end

    test "an unknown method, a header that is not text and a body that is not are refused" do
      assert {:error, "CONNECT is not a method sent from here"} =
               ApiDocsTry.request(try_params(%{"method" => "connect"}), @hosts, @tenant_id)

      assert {:error, "the headers are not all text"} =
               ApiDocsTry.request(try_params(%{"headers" => %{"x" => 1}}), @hosts, @tenant_id)

      assert {:error, "only a text body is sent from here"} =
               ApiDocsTry.request(try_params(%{"body" => %{"a" => 1}}), @hosts, @tenant_id)
    end
  end

  describe "reply/2" do
    test "a response carries its status, headers and text body" do
      response = %{status: 201, headers: [{"content-type", "text/plain"}], body: "made"}

      assert ApiDocsTry.reply("r1", {:ok, response}) == %{
               ref: "r1",
               status: 201,
               headers: [["content-type", "text/plain"]],
               body: "made",
               encoding: "text"
             }
    end

    test "a body that is not UTF-8 goes as base64, an empty one as empty text" do
      bytes = <<0xFF, 0x00, 0x10>>

      assert %{body: body, encoding: "base64"} =
               ApiDocsTry.reply("r2", {:ok, %{status: 200, headers: [], body: bytes}})

      assert Base.decode64!(body) == bytes

      assert %{body: "", encoding: "text"} =
               ApiDocsTry.reply("r3", {:ok, %{status: 204, headers: [], body: nil}})
    end

    test "a failure carries its message" do
      assert ApiDocsTry.reply("r4", {:error, "timeout"}) == %{ref: "r4", error: "timeout"}
    end
  end
end
