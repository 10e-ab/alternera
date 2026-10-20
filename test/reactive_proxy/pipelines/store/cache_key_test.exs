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

  test "two placeholders need text between them" do
    assert CacheKey.error("${header.a}${header.b}") =~ "text between them"
    assert CacheKey.error("${header.a}${header.b}:${path}") =~ "text between them"
    assert CacheKey.error("${header.a}:${header.b}") == nil
    assert CacheKey.error(CacheKey.default()) == nil
  end
end
