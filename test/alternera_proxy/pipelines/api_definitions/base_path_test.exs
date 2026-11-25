defmodule AlterneraProxy.Pipelines.ApiDefinitions.BasePathTest do
  @moduledoc """
  An API definition's base path: what a save stores, what it refuses, how
  it joins and strips a document path, which pipelines count as under it
  (from their path conditions) and what an imported file's `servers` give.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath

  defp path(operator, pattern),
    do: %{conditions: [%{"type" => "path", "operator" => operator, "pattern" => pattern}]}

  test "normalize/1 stores a leading / and no trailing one; blank and / are none" do
    assert BasePath.normalize(" erp-sapi/v1/ ") == "/erp-sapi/v1"
    assert BasePath.normalize("/v1") == "/v1"
    assert BasePath.normalize("/") == nil
    assert BasePath.normalize("  ") == nil
    assert BasePath.normalize(nil) == nil
  end

  test "valid?/1 takes literal segments only" do
    assert BasePath.valid?(nil)
    assert BasePath.valid?("/shop/v1")
    refute BasePath.valid?("/v1/{version}")
    refute BasePath.valid?("/v1?x=1")
    refute BasePath.valid?("/a//b")
    refute BasePath.valid?("v1")
  end

  test "join/2 and strip/2 put the base path on and take it off" do
    assert BasePath.join(nil, "/orders") == "/orders"
    assert BasePath.join("/v1", "/orders") == "/v1/orders"
    assert BasePath.join("/v1", "/") == "/v1/"

    assert BasePath.strip(nil, "/orders") == {:ok, "/orders"}
    assert BasePath.strip("/v1", "/v1/orders/{id}") == {:ok, "/orders/{id}"}
    assert BasePath.strip("/v1", "/v1") == {:ok, "/"}
    assert BasePath.strip("/v1", "/v1/") == {:ok, "/"}
    assert BasePath.strip("/v1", "/v10/orders") == :outside
    assert BasePath.strip("/v1", "/orders") == :outside
  end

  test "under?/2 reads the pipeline's path conditions" do
    base = "/erp-sapi/v1"

    assert BasePath.under?(path("equals", "/anything"), nil)
    assert BasePath.under?(%{conditions: []}, base)

    # An exact path: the base path itself or below it.
    assert BasePath.under?(path("equals", "/erp-sapi/v1"), base)
    assert BasePath.under?(path("equals", "/erp-sapi/v1/items"), base)
    refute BasePath.under?(path("equals", "/translate-sapi/v1/translate"), base)
    refute BasePath.under?(path("equals", "/erp-sapi/v10"), base)

    # A prefix the base path is under, or one under the base path.
    assert BasePath.under?(path("starts_with", "/"), base)
    assert BasePath.under?(path("starts_with", "/erp"), base)
    assert BasePath.under?(path("starts_with", "/erp-sapi/v1"), base)
    assert BasePath.under?(path("starts_with", "/erp-sapi/v1/items"), base)
    refute BasePath.under?(path("starts_with", "/translate-sapi"), base)

    # A template is read by its literal start.
    assert BasePath.under?(path("template", "/erp-sapi/v1/items/{id}"), base)
    refute BasePath.under?(path("template", "/translate-sapi/v1/{id}"), base)
  end

  test "suggest/1 guesses through the last namespace segment before a parameter" do
    assert BasePath.suggest("/erp-sapi/v1/items/{id}") == "/erp-sapi/v1"
    assert BasePath.suggest("/api/orders") == "/api"
    assert BasePath.suggest("/api/v2.1/orders") == "/api/v2.1"
    assert BasePath.suggest("/rest/{tenant}/v1/orders") == "/rest"

    # Nothing follows the namespace, or there is none.
    assert BasePath.suggest("/api/v1") == nil
    assert BasePath.suggest("/orders/{orderId}") == nil
    assert BasePath.suggest("/{api}/v1/orders") == nil
    assert BasePath.suggest(nil) == nil
  end

  test "from_servers/1 takes the path every server agrees on" do
    servers = &%{"servers" => Enum.map(&1, fn url -> %{"url" => url} end)}

    assert BasePath.from_servers(servers.(["https://api.example.com/shop/v1/", "/shop/v1"])) ==
             "/shop/v1"

    # A variable in the host does not matter; one in the path does.
    assert BasePath.from_servers(servers.(["https://{region}.api.example.com/v1"])) == "/v1"
    assert BasePath.from_servers(servers.(["https://api.example.com/{version}"])) == nil

    assert BasePath.from_servers(servers.(["https://a.example.com/v1", "/v2"])) == nil
    assert BasePath.from_servers(servers.(["https://api.example.com"])) == nil
    assert BasePath.from_servers(servers.(["https://api.example.com/v1?x=1"])) == "/v1"
    assert BasePath.from_servers(%{"servers" => []}) == nil
    assert BasePath.from_servers(%{}) == nil
  end
end
