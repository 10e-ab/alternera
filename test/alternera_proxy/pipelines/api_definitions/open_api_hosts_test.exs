defmodule AlterneraProxy.Pipelines.ApiDefinitions.OpenApiHostsTest do
  @moduledoc """
  `OpenApi.with_hosts/2`: the Docs tab's Servers list names the
  definition's hosts in place of a server written as a path.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi

  @document %{
    "openapi" => "3.1.0",
    "servers" => [%{"url" => "/v1"}, %{"url" => "https://other.test/v1"}],
    "paths" => %{
      "/orders" => %{
        "servers" => [%{"url" => "/v2", "description" => "two"}],
        "get" => %{"servers" => [%{"url" => "//cdn.test/x"}], "responses" => %{}},
        "post" => %{"servers" => [%{"url" => "/v3"}], "responses" => %{}}
      }
    }
  }

  test "a path server becomes one https server per host, at every level" do
    hosted = OpenApi.with_hosts(@document, ["a.test", "b.test"])

    assert hosted["servers"] == [
             %{"url" => "https://a.test/v1"},
             %{"url" => "https://b.test/v1"},
             %{"url" => "https://other.test/v1"}
           ]

    path = hosted["paths"]["/orders"]

    assert path["servers"] == [
             %{"url" => "https://a.test/v2", "description" => "two"},
             %{"url" => "https://b.test/v2", "description" => "two"}
           ]

    # A protocol-relative URL names its own host.
    assert path["get"]["servers"] == [%{"url" => "//cdn.test/x"}]

    assert path["post"]["servers"] == [
             %{"url" => "https://a.test/v3"},
             %{"url" => "https://b.test/v3"}
           ]
  end

  test "wildcard hosts are left out; with none left the document stays as written" do
    assert OpenApi.with_hosts(@document, ["*.example.test"]) == @document
    assert OpenApi.with_hosts(@document, []) == @document

    assert OpenApi.with_hosts(@document, ["*.example.test", "a.test"])["servers"] |> hd() ==
             %{"url" => "https://a.test/v1"}
  end

  test "a document without servers or paths is unchanged" do
    assert OpenApi.with_hosts(%{"openapi" => "3.1.0"}, ["a.test"]) == %{"openapi" => "3.1.0"}
  end
end
