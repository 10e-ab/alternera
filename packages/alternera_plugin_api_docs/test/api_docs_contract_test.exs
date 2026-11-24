defmodule AlterneraProxy.Plugins.ApiDocsContractTest do
  @moduledoc """
  The Serve API docs step keeps the plugin contract, checked with the
  SDK's own kit and no proxy around
  (`cd packages/alternera_plugin_api_docs && mix test`). The proxy's suite
  runs the step through the runner, with the documents the host reads.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.ApiDocs
  alias AlterneraProxy.Plugins.ApiDocs.Page

  defp document(title, description) do
    %{
      "openapi" => "3.1.0",
      "info" => %{"title" => title, "version" => "1"},
      "paths" => %{
        "/orders" => %{"get" => %{"responses" => %{"200" => %{"description" => description}}}}
      }
    }
  end

  @orders %{
    "name" => "Orders",
    "revision" => 3,
    "version" => "1.2.0",
    "base_path" => "/v1",
    "hosts" => ["Api.Test"],
    "document" => %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Orders", "version" => "1"},
      "paths" => %{}
    }
  }

  @payments %{
    "name" => "Payments",
    "revision" => 1,
    "version" => nil,
    "base_path" => "/v1/payments",
    "hosts" => ["api.test"],
    "document" => %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Payments", "version" => "1"},
      "paths" => %{}
    }
  }

  @read %{"definitions" => [@orders, @payments]}

  plugin_contract(ApiDocs,
    settings: [
      %{"api_definitions" => @read},
      %{"api_definitions" => @read, "try_it_out" => false, "title" => "Shop"},
      %{"api_definitions" => ["Orders"]},
      %{}
    ]
  )

  defp run(settings, host, path, query \\ %{}) do
    opts = PluginTest.prepare!(ApiDocs, settings)
    query_string = URI.encode_query(query)
    url = "http://#{host}#{path}" <> if(query_string == "", do: "", else: "?" <> query_string)

    request = %{
      method: "GET",
      path: path,
      host: host,
      url: url,
      query_string: query_string,
      query_params: query
    }

    view = Map.put(Location.empty_view(), :request, request)
    context = PluginTest.context(%{view: view, phase: :request, side: :request})
    PluginTest.run(ApiDocs, :request, request, opts, context)
  end

  defp config(html) do
    [_, json] = Regex.run(~r{id="alternera-api-docs-config">(.*?)</script>}s, html)
    Jason.decode!(json)
  end

  test "it is shown as Serve API docs, with its own id" do
    meta = ApiDocs.__plugin__()
    assert meta.id == "api_docs"
    assert meta.name == "Serve API docs"
    assert ApiDocs.sides() == [:request]
  end

  test "a path outside every base path shows them all, with a picker" do
    assert {:respond, answer, %{summary: summary}} =
             run(%{"api_definitions" => @read}, "api.test", "/docs")

    assert answer.status == 200
    assert answer.content_type == "text/html; charset=utf-8"
    assert summary.shown == ["Orders", "Payments"]
    assert answer.body =~ ~s(<select id="alternera-api-docs-picker">)
    assert answer.body =~ "Payments (draft)"
    assert answer.body =~ "Orders 1.2.0"
    assert answer.body =~ ~s(<button type="button" id="alternera-api-docs-theme")

    config = config(answer.body)
    assert Enum.map(config["definitions"], & &1["name"]) == ["Orders", "Payments"]
    assert config["try_it_out"] == true
    assert hd(config["definitions"])["document"] == @orders["document"]

    assert {"content-security-policy", csp} = List.keyfind(answer.headers, "content-security-policy", 0)
    assert csp =~ "script-src 'self'"
  end

  test "a path under a definition's base path on its host shows that one, the longest" do
    assert {:respond, _answer, %{summary: %{shown: ["Orders"]}}} =
             run(%{"api_definitions" => @read}, "api.test:8443", "/v1/docs")

    assert {:respond, answer, %{summary: %{shown: ["Payments"], by_path: true}}} =
             run(%{"api_definitions" => @read}, "API.test", "/v1/payments/docs")

    refute answer.body =~ "alternera-api-docs-picker"

    # Another host: all of them.
    assert {:respond, _answer, %{summary: %{shown: ["Orders", "Payments"]}}} =
             run(%{"api_definitions" => @read}, "docs.test", "/v1/docs")
  end

  test "a wildcard host covers the hosts under it, not the bare name" do
    wild = %{@payments | "hosts" => ["*.shop.test"], "base_path" => "/v2"}
    read = %{"definitions" => [@orders, wild]}

    assert {:respond, _answer, %{summary: %{shown: ["Payments"]}}} =
             run(%{"api_definitions" => read}, "eu.shop.test", "/v2/docs")

    assert {:respond, _answer, %{summary: %{shown: ["Orders", "Payments"]}}} =
             run(%{"api_definitions" => read}, "shop.test", "/v2/docs")
  end

  test "an IPv6 Host with a port is matched without the port" do
    v6 = %{@orders | "hosts" => ["[::1]"]}
    read = %{"definitions" => [v6, @payments]}

    assert {:respond, _answer, %{summary: %{shown: ["Orders"]}}} =
             run(%{"api_definitions" => read}, "[::1]:8080", "/v1/docs")

    assert {:respond, _answer, %{summary: %{shown: ["Orders"]}}} =
             run(%{"api_definitions" => read}, "[::1]", "/v1/docs")
  end

  test "?api= picks the one shown first" do
    assert {:respond, answer, _result} =
             run(%{"api_definitions" => @read}, "docs.test", "/docs", %{"api" => "Payments"})

    assert config(answer.body)["first"] == 1
    assert answer.body =~ ~s(<option value="1" selected>)
  end

  test "the page's files come from its own path" do
    assert {:respond, answer, _result} = run(%{"api_definitions" => @read}, "a.test", "/docs")
    for {name, type} <- [
          {"swagger-ui-bundle.js", "text/javascript"},
          {"swagger-ui.css", "text/css"},
          {"init.js", "text/javascript"}
        ] do
      version = Page.asset_version(name)
      assert version =~ ~r/\A[A-Za-z0-9_-]{12}\z/
      assert answer.body =~ ~s(="?alternera-api-docs=#{name}&amp;v=#{version}")

      assert {:respond, asset, %{summary: %{asset: ^name}}} =
               run(%{"api_definitions" => @read}, "a.test", "/docs", %{
                 "alternera-api-docs" => name,
                 "v" => version
               })

      assert asset.content_type =~ type
      assert byte_size(asset.body) > 100
      assert {"cache-control", "public, max-age=31536000, immutable"} in asset.headers
      assert {"x-content-type-options", "nosniff"} in asset.headers
    end
  end

  test "a document cannot end the data element, and the title is escaped" do
    sneaky =
      Map.put(@orders, "document", document("Orders", "</script><script>alert(1)</script>"))

    assert {:respond, answer, _result} =
             run(
               %{"api_definitions" => %{"definitions" => [sneaky]}, "title" => "<b>Shop</b>"},
               "a.test",
               "/docs"
             )

    refute answer.body =~ "<script>alert(1)"
    assert answer.body =~ "<title>&lt;b&gt;Shop&lt;/b&gt;</title>"

    assert get_in(config(answer.body), ["definitions", Access.at(0), "document", "paths"]) ==
             sneaky["document"]["paths"]
  end

  test "no definitions says so; try_it_out false goes to the page" do
    assert {:respond, answer, _result} =
             run(%{"api_definitions" => %{"definitions" => []}, "try_it_out" => false}, "a.test", "/docs")

    assert answer.body =~ "There are no API definitions to show."
    assert config(answer.body)["try_it_out"] == false
  end

  test "names the host did not read fail with 502" do
    assert {:error, "api_definitions_unread", message, %{status: 502}} =
             run(%{"api_definitions" => ["Orders"]}, "a.test", "/docs")

    assert message =~ "(Orders) were not read"
  end

  test "the settings are checked" do
    assert {:error, [message]} = ApiDocs.init(%{"try_it_out" => "yes"})
    assert message =~ "try_it_out"

    assert {:error, [message]} = ApiDocs.init(%{"extra" => 1})
    assert message =~ "unknown Serve API docs setting(s): extra"

    assert {:error, [message]} = ApiDocs.init(%{"api_definitions" => "Orders"})
    assert message =~ "must list the names"

    assert {:ok, %{title: "API docs", try_it_out: true}} = ApiDocs.init(%{})
  end
end
