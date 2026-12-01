# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ResourcesPipelineTest do
  @moduledoc """
  Resource lookups through the live proxy (spec 069, T053; quickstart steps
  10–12), at each door and evaluation mode over HTTP/1.1:

    1. A Resource lookup step finds a VAT code by its key; a later step
       reads its rate (`${var.vat.rate}`).
    2. A key with no record fails with `resource_not_found`, which a try
       catches by name.
    3. Lua `resources.get` returns the record as a table.
    4. An edit over REST is what the next request sees: the cache drops
       the key on the write.

  Prerequisites: a proxy with the finance package registered and migrated,
  a licence with `resources`, the System Test tenant and its key. Each row
  seeds a VAT code of its own over REST and deletes it after. Against a
  proxy without the finance package the file is skipped
  (`ProxyProbe.finance_skip/0`).

  Run with: ./system_test/run_system_test.sh system_test/resources_pipeline_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix
  alias AlterneraProxy.SystemTest.SystemTestHelper

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe

  @moduletag :system_test

  if reason = ProxyProbe.finance_skip(), do: @moduletag(skip: reason)

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url System.get_env("API_BASE_URL", "http://localhost:#{@phoenix_port}")

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST069 Resources")
    api_key = SystemTestHelper.get_system_test_api_key()
    code = "ST" <> for(_ <- 1..4, into: "", do: <<Enum.random(?A..?Z)>>)

    created =
      rest(:post, collection(ctx), api_key, %{
        "data" => %{
          "type" => "finance.vat_code",
          "attributes" => %{"code" => code, "rate" => "25", "country_code" => "SE"}
        }
      })

    assert created.status == 201, inspect(created.body)
    id = created.body["data"]["id"]
    on_exit(fn -> rest(:delete, collection(ctx) <> "/#{id}", api_key) end)

    H.create_pipeline!(ctx, "hit", "/res-hit", %{
      on_receive: [lookup(code), H.set_header("X-Rate", "${var.vat.rate}")]
    })

    H.create_pipeline!(ctx, "miss", "/res-miss", %{
      on_receive: [
        H.try_catch([lookup("NO-SUCH-CODE")], [
          %{
            "errors" => ["resource_not_found"],
            "then" => "continue",
            "steps" => [H.set_header("X-Caught", "${error.type}")]
          }
        ])
      ]
    })

    H.create_pipeline!(ctx, "lua", "/res-lua", %{
      on_receive: [
        H.script(
          """
          local vat = resources.get("finance.vat_code", "#{code}")
          return vat.code .. ":" .. vat.rate
          """,
          %{"targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "lua"}}]}
        ),
        H.set_header("X-Lua", "${var.lua}")
      ]
    })

    Map.merge(ctx, %{api_key: api_key, code: code, vat_id: id})
  end

  defp lookup(key),
    do: %{
      "plugin" => "resource_lookup",
      "settings" => %{
        "resource" => "finance.vat_code",
        "key" => key,
        "target" => %{"in" => "vars", "name" => "vat"}
      }
    }

  defp collection(ctx),
    do: "#{@base_url}/api/json/tenants/#{ctx.tenant.id}/resources/finance/vat_code"

  defp rest(method, url, api_key, body \\ nil) do
    opts = [
      method: method,
      url: url,
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/vnd.api+json"},
        {"content-type", "application/vnd.api+json"}
      ],
      retry: false
    ]

    opts = if body, do: Keyword.put(opts, :body, Jason.encode!(body)), else: opts
    resp = Req.request!(opts)

    body =
      if is_binary(resp.body) and resp.body != "", do: Jason.decode!(resp.body), else: resp.body

    %{resp | body: body}
  end

  defp unique(prefix), do: "#{prefix}/echo/#{System.unique_integer([:positive])}"

  defp upstream_saw(ctx, response, header) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    Jason.decode!(response.body)["headers"][header]
  end

  test "1. a lookup step finds the record and a later step reads it", ctx do
    response = PipelineMatrix.send!(ctx, path: unique("/res-hit"))
    assert upstream_saw(ctx, response, "x-rate") == ["25"]
  end

  test "2. a key with no record is caught by name", ctx do
    response = PipelineMatrix.send!(ctx, path: unique("/res-miss"))
    assert upstream_saw(ctx, response, "x-caught") == ["resource_not_found"]
  end

  test "3. Lua resources.get returns the record", ctx do
    response = PipelineMatrix.send!(ctx, path: unique("/res-lua"))
    assert upstream_saw(ctx, response, "x-lua") == ["#{ctx.code}:25"]
  end

  test "4. an edit is what the next request sees", ctx do
    assert upstream_saw(ctx, PipelineMatrix.send!(ctx, path: unique("/res-hit")), "x-rate") == [
             "25"
           ]

    patched =
      rest(:patch, collection(ctx) <> "/#{ctx.vat_id}", ctx.api_key, %{
        "data" => %{
          "type" => "finance.vat_code",
          "id" => ctx.vat_id,
          "attributes" => %{"rate" => "12"}
        }
      })

    assert patched.status == 200, inspect(patched.body)

    try do
      assert upstream_saw(ctx, PipelineMatrix.send!(ctx, path: unique("/res-hit")), "x-rate") == [
               "12"
             ]
    after
      rest(:patch, collection(ctx) <> "/#{ctx.vat_id}", ctx.api_key, %{
        "data" => %{
          "type" => "finance.vat_code",
          "id" => ctx.vat_id,
          "attributes" => %{"rate" => "25"}
        }
      })
    end
  end
end

ExUnit.run()
