defmodule ReactiveProxy.Pipelines.Store.CacheKeyTest do
  @moduledoc """
  A cache key names one request shape (`Store.CacheKey`): a value cannot
  pass for the template's own text, so two different requests never make
  the same key.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Store.CacheKey

  defp key(template, headers, extra \\ %{}) do
    data = Map.merge(%{request: %{method: "GET", path: "/r", headers: headers}}, extra)
    CacheKey.resolve(template, data)
  end

  test "values holding the template's separator do not collide" do
    template = "${header.a}:${header.b}"

    {:ok, one} = key(template, %{"a" => "x:y", "b" => "z"})
    {:ok, two} = key(template, %{"a" => "x", "b" => "y:z"})

    assert one != two
    assert one == "x%3Ay:z"
    assert two == "x:y%3Az"
  end

  test "the escape itself is escaped" do
    {:ok, one} = key("${header.a}:${header.b}", %{"a" => "%3A", "b" => "z"})
    {:ok, two} = key("${header.a}:${header.b}", %{"a" => ":", "b" => "z"})
    assert one != two
  end

  test "a key whose values hold no separator reads as it is" do
    data = %{request: %{method: "GET", path: "/rates", url: "http://h/rates?c=SEK"}}
    assert CacheKey.resolve(CacheKey.default(), data) == {:ok, "GET /rates?c=SEK"}
  end

  test "a tenant variable's value is literal text, never read as a placeholder" do
    scope = %{
      tenant_id: "t",
      environment: nil,
      values: %{"PREFIX" => "${method}"},
      secret_keys: MapSet.new()
    }

    assert key("{{PREFIX}}:${path}", %{}, %{tenant_vars: scope}) == {:ok, "${method}:/r"}
  end

  test "a tenant variable that expands to nothing between two parts leaves the key unresolved" do
    scope = %{
      tenant_id: "t",
      environment: nil,
      values: %{"EMPTY" => ""},
      secret_keys: MapSet.new()
    }

    assert key("${header.a}{{EMPTY}}${header.b}", %{"a" => "x", "b" => "y"}, %{tenant_vars: scope}) ==
             :unresolved
  end

  test "a value JSON cannot hold leaves the key unresolved" do
    assert CacheKey.resolve("k:${var.v}", %{request: %{}, vars: %{"v" => {:a, :tuple}}}) ==
             :unresolved
  end

  test "two placeholders need text between them" do
    assert CacheKey.error("${header.a}${header.b}") =~ "text between them"
    assert CacheKey.error("${header.a}${header.b}:${path}") =~ "text between them"
    assert CacheKey.error("${header.a}:${header.b}") == nil
    assert CacheKey.error(CacheKey.default()) == nil
    assert CacheKey.error(CacheKey.response_default()) == nil
  end

  describe "the origin: ${scheme} and ${port}" do
    defp origin(request), do: CacheKey.resolve("${scheme} ${host} ${port}", %{request: request})

    test "read the request's own scheme and port" do
      assert origin(%{scheme: "https", host: "h", port: 8443}) == {:ok, "https h 8443"}
      assert origin(%{scheme: :http, host: "h", port: 10_007}) == {:ok, "http h 10007"}
    end

    test "a request without them reads its URL, then the scheme's default port" do
      assert origin(%{host: "h", url: "https://h:9443/a"}) == {:ok, "https h 9443"}
      assert origin(%{host: "h", url: "https://h/a"}) == {:ok, "https h 443"}
      assert origin(%{host: "h", url: "/a"}) == {:ok, "http h 80"}
      assert origin(%{scheme: "https", host: "h"}) == {:ok, "https h 443"}
    end

    test "the response default holds both: origins that differ in either make two keys" do
      at = fn scheme, port ->
        CacheKey.resolve(CacheKey.response_default(), %{
          request: %{method: "GET", scheme: scheme, host: "localhost", port: port, path: "/fast"}
        })
      end

      assert at.("http", 10_007) == {:ok, "GET http localhost 10007 /fast?"}
      assert at.("http", 9999) != at.("http", 10_007)
      assert at.("https", 10_007) != at.("http", 10_007)
    end

    test "are part of the grammar" do
      assert CacheKey.error("${scheme}://${host}:${port}${path}") =~ "text between them"
      assert CacheKey.error("${scheme}://${host}:${port}/${path}") == nil
    end
  end
end
