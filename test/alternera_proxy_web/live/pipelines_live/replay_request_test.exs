defmodule AlterneraProxyWeb.PipelinesLive.ReplayRequestTest do
  @moduledoc """
  The request a pipeline's New request starts from.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.ReplayRequest

  defp pipeline(host, conditions \\ []),
    do: %{host_pattern: host, conditions: conditions}

  defp path(operator, value, extra \\ %{}),
    do: Map.merge(%{"type" => "path", "operator" => operator, "value" => value}, extra)

  defp method(value, extra \\ %{}),
    do: Map.merge(%{"type" => "method", "operator" => "equals", "value" => value}, extra)

  describe "method/1" do
    test "the first method the conditions allow" do
      assert ReplayRequest.method(pipeline("a.test", [method(["post", "PUT"])])) == "POST"
      assert ReplayRequest.method(pipeline("a.test", [method("delete")])) == "DELETE"
    end

    test "else GET" do
      assert ReplayRequest.method(pipeline("a.test")) == "GET"

      assert ReplayRequest.method(pipeline("a.test", [method("GET", %{"negate" => true})])) ==
               "GET"

      assert ReplayRequest.method(pipeline("a.test", [method("POST", %{"enabled" => false})])) ==
               "GET"

      assert ReplayRequest.method(pipeline("a.test", [method("{{VERB}}")])) == "GET"
    end
  end

  describe "url/1" do
    test "a literal host with its path condition, https" do
      assert ReplayRequest.url(pipeline("api.test", [path("equals", "/orders")])) ==
               "https://api.test/orders"
    end

    test "a template keeps its parameters to fill in" do
      assert ReplayRequest.url(pipeline("api.test", [path("template", "/orders/{id}")])) ==
               "https://api.test/orders/{id}"
    end

    test "no path condition is the root" do
      assert ReplayRequest.url(pipeline("api.test", [path("regex", "^/x")])) ==
               "https://api.test/"
    end

    test "a wildcard host leaves a placeholder" do
      assert ReplayRequest.url(pipeline("*.api.test", [path("equals", "/a")])) ==
               "https://<host>/a"

      assert ReplayRequest.url(pipeline("*")) == "https://<host>/"
    end
  end

  describe "unfinished_url?/1" do
    test "what still needs filling" do
      assert ReplayRequest.unfinished_url?("https://<host>/a")
      assert ReplayRequest.unfinished_url?("https://a.test/orders/{id}")
      assert ReplayRequest.unfinished_url?("https://*.a.test/")
      assert ReplayRequest.unfinished_url?("a.test/orders")
      assert ReplayRequest.unfinished_url?("ftp://a.test/")
      assert ReplayRequest.unfinished_url?("")
    end

    test "a real URL" do
      refute ReplayRequest.unfinished_url?("https://a.test/orders/7?x=1")
      refute ReplayRequest.unfinished_url?("http://192.0.2.1:8080/")
    end
  end
end
