# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineValidateApiTest do
  @moduledoc """
  The Validate API definition plugin through the live proxy, in every
  door × evaluation mode × HTTP/1.1 and HTTP/2. The step checks its
  side's head (the operation, the path, query and header parameters on a
  request; the status and declared headers on a response) in the head
  phase at its place, and the body in the body phase (`checks_head:
  true`, PR #775), and a Configuration step's `request_check` /
  `response_check` (`run`, `skip`, `skip_head`, `skip_body`) turns either
  run off.

    1. A head the check refuses is answered 400 before the
       Implementation's head-only lookup runs (Alternera Store F45: the
       lookup's 404 used to come first); a valid request for a missing id
       still gets the lookup's 404.
    2. The body is checked in the body phase: a valid head with a body
       that breaks the schema is 400, a valid body passes.
    3. `request_check: skip_body`: a bad header or Content-Type is still
       400 before the lookup, a bad body passes, and the step has no
       body-phase entry.
    4. `request_check: skip_head`: a bad header goes on, a bad body is
       400. `skip`: nothing is checked.
    5. The response side: `response_check: skip_body` still refuses a
       wrong status, declared header or Content-Type with 502 and lets a
       schema-breaking body through; `run` refuses all four.

  Under a skip the step's record says which part it checked, which it
  skipped and the setting that skipped it (F50).

  The definition is imported over MCP (`import_api_definition`) and
  deleted with the row; the pipelines are swept by name prefix.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_validate_api_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @definition "ST Validate API"
  @base_path "/vapi"
  @ref_header "X-Shop-Ref"
  @good_ref "ref-42"
  @good_body ~s({"name":"lamp"})
  @bad_body ~s({"name":5})

  # POST /items/{mode}/{id}: a required header and a required JSON body.
  # GET /orders/{mode}/{status}/{ctype}/{ref}/{body}: answers 200 with a
  # JSON object that holds `order` and an `X-Shop-Ref` header. The path
  # parameters let one pipeline per mode answer what the request asks for.
  defp document do
    path_param = fn name ->
      %{"in" => "path", "name" => name, "required" => true, "schema" => %{"type" => "string"}}
    end

    %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "System test shop", "version" => "1.0.0"},
      "paths" => %{
        "/items/{mode}/{id}" => %{
          "post" => %{
            "operationId" => "putItem",
            "parameters" => [
              path_param.("mode"),
              path_param.("id"),
              %{
                "in" => "header",
                "name" => @ref_header,
                "required" => true,
                "schema" => %{"type" => "string", "pattern" => "^ref-[0-9]+$"}
              }
            ],
            "requestBody" => %{
              "required" => true,
              "content" => %{
                "application/json" => %{
                  "schema" => %{
                    "type" => "object",
                    "required" => ["name"],
                    "properties" => %{"name" => %{"type" => "string"}}
                  }
                }
              }
            },
            "responses" => %{"200" => %{"description" => "Found"}}
          }
        },
        "/orders/{mode}/{status}/{ctype}/{ref}/{body}" => %{
          "get" => %{
            "operationId" => "getOrder",
            "parameters" => Enum.map(~w(mode status ctype ref body), path_param),
            "responses" => %{
              "200" => %{
                "description" => "The order",
                "headers" => %{
                  @ref_header => %{
                    "required" => true,
                    "schema" => %{"type" => "string", "pattern" => "^ref-[0-9]+$"}
                  }
                },
                "content" => %{
                  "application/json" => %{
                    "schema" => %{"type" => "object", "required" => ["order"]}
                  }
                }
              }
            }
          }
        }
      }
    }
  end

  setup_all ctx do
    api_key = SystemTestHelper.get_system_test_api_key()

    # Registered before the pipelines' sweep, so it runs after it: a
    # definition a step names cannot be deleted.
    on_exit(fn -> delete_definition(api_key) end)

    import_definition!(api_key)

    ctx = PipelineMatrix.setup!(ctx, "ST Validate API")

    # A step that reads the body runs in the body phase, which the tenant
    # holds only with body transformations on.
    previous = SystemTestHelper.get_system_test_tenant().body_transformations_enabled

    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})

    on_exit(fn ->
      SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{
        body_transformations_enabled: previous
      })
    end)

    caller = H.caller!(ctx)

    for {mode, config} <- [
          {"run", nil},
          {"skip_body", "skip_body"},
          {"skip_head", "skip_head"},
          {"skip", "skip"}
        ] do
      item_pipeline!(ctx, caller, mode, config)
    end

    for mode <- ["run", "skip_body"], do: order_pipeline!(ctx, mode)

    {:ok, ctx}
  end

  # The request side: Validate API first in Before, then an Implementation
  # whose first step is a head-only lookup of `${path.id}` (the upstream's
  # `/status/<id>` answers that status, so id 404 is a missing item).
  defp item_pipeline!(ctx, caller, mode, config) do
    before =
      configuration_steps("request_check", config) ++
        [
          %{
            "id" => "check",
            "plugin" => "validate_api",
            "settings" => %{"api_definition" => @definition}
          }
        ]

    lookup =
      Map.put(
        H.request_as(caller, %{
          "method" => "GET",
          "url" => "http://localhost:#{ctx.upstreams.plain.port}/status/${path.id}",
          "target" => %{"in" => "vars", "name" => "item"}
        }),
        "id",
        "lookup"
      )

    H.create_pipeline!(ctx, "items #{mode}", nil, %{
      conditions: [template("#{@base_path}/items/#{mode}/{id}")],
      before: before,
      implementation: [lookup, Map.put(H.respond(200, "found"), "id", "answer")],
      on_error: [H.respond("${error.status}", "${error.type}")]
    })
  end

  # The response side: the Implementation answers the status, content type,
  # `X-Shop-Ref` and body the path asks for, and Validate API checks it in
  # After.
  defp order_pipeline!(ctx, mode) do
    H.create_pipeline!(ctx, "orders #{mode}", nil, %{
      conditions: [template("#{@base_path}/orders/#{mode}/{status}/{ctype}/{ref}/{body}")],
      before: configuration_steps("response_check", mode),
      implementation: [
        H.respond("${path.status}", "${path.body}", %{
          "content_type" => "${path.ctype}",
          "headers" => [%{"name" => @ref_header, "value" => "${path.ref}"}]
        })
      ],
      after: [
        %{
          "id" => "check-response",
          "plugin" => "validate_api",
          "settings" => %{"api_definition" => @definition}
        }
      ]
    })
  end

  defp configuration_steps(_key, nil), do: []

  defp configuration_steps(key, value),
    do: [
      Map.put(
        H.configuration(%{"plugins" => %{"validate_api" => %{key => value}}}),
        "id",
        "settings"
      )
    ]

  defp template(pattern), do: %{"type" => "path", "operator" => "template", "pattern" => pattern}

  defp put_item(ctx, mode, id, opts) do
    headers =
      [{"content-type", Keyword.get(opts, :content_type, "application/json")}] ++
        if ref = Keyword.get(opts, :ref, @good_ref), do: [{@ref_header, ref}], else: []

    PipelineMatrix.send!(ctx,
      method: "POST",
      path: "#{@base_path}/items/#{mode}/#{id}",
      headers: headers,
      body: Keyword.get(opts, :body, @good_body)
    )
  end

  defp get_order(ctx, mode, status, ctype, body, ref \\ @good_ref) do
    path =
      Enum.map_join([status, ctype, ref, body], "/", &URI.encode_www_form/1)

    PipelineMatrix.send!(ctx, path: "#{@base_path}/orders/#{mode}/#{path}")
  end

  # The step's run entries: the summary also lists each step's descriptor
  # under the same id, without an outcome.
  defp runs(ctx, response, id) do
    execution = H.execution!(ctx, response.test_id)
    steps = get_in(execution, ["summary", "steps"]) || []
    {execution, steps |> find_steps(id) |> Enum.filter(&Map.has_key?(&1, "outcome"))}
  end

  defp find_steps(list, id) when is_list(list), do: Enum.flat_map(list, &find_steps(&1, id))

  defp find_steps(%{} = map, id) do
    own = if map["id"] == id, do: [map], else: []
    own ++ (map |> Map.values() |> find_steps(id))
  end

  defp find_steps(_other, _id), do: []

  defp refute_ran(ctx, response, id) do
    {execution, runs} = runs(ctx, response, id)

    assert Enum.all?(runs, &(&1["outcome"] not in ["applied", "failed"])),
           "#{ctx.label}: step #{id} ran: #{inspect(execution["summary"], pretty: true)}"
  end

  defp assert_ran(ctx, response, id) do
    {execution, runs} = runs(ctx, response, id)
    ran = Enum.find(runs, &(&1["outcome"] in ["applied", "failed"]))

    assert ran != nil,
           "#{ctx.label}: step #{id} did not run: #{inspect(execution["summary"], pretty: true)}"

    ran
  end

  defp show(ctx, response),
    do: "#{ctx.label}: #{response.status} #{inspect(response.error)} #{response.body}"

  describe "1. the head check runs at its place" do
    test "a missing header is 400 from the check, before the lookup runs", ctx do
      response = put_item(ctx, "run", "404", ref: nil)

      assert response.status == 400, show(ctx, response)
      assert response.body == "validation"
      refute_ran(ctx, response, "lookup")
    end

    test "a header that breaks its schema is 400 too", ctx do
      response = put_item(ctx, "run", "404", ref: "nope")

      assert response.status == 400, show(ctx, response)
      assert response.body == "validation"
      refute_ran(ctx, response, "lookup")
    end

    test "a valid request for a missing id gets the lookup's 404", ctx do
      response = put_item(ctx, "run", "404", [])

      assert response.status == 404, show(ctx, response)
      assert response.body == "http_status"
      assert_ran(ctx, response, "lookup")
    end

    test "a valid request for an id that is there passes", ctx do
      response = put_item(ctx, "run", "200", [])

      assert response.status == 200, show(ctx, response)
      assert response.body == "found"

      check = assert_ran(ctx, response, "check")
      assert %{"outcome" => "applied"} = check["request_body"], "#{ctx.label}: #{inspect(check)}"
    end
  end

  describe "2. the body is checked in the body phase" do
    test "a valid head with a body that breaks the schema is 400", ctx do
      response = put_item(ctx, "run", "200", body: @bad_body)

      assert response.status == 400, show(ctx, response)
      assert response.body == "validation"

      # The head passed, so the head-only lookup ran before the body came,
      # and the check failed in its body run.
      assert_ran(ctx, response, "lookup")
      check = assert_ran(ctx, response, "check")
      assert %{"outcome" => "failed", "error_type" => "validation"} = check["request_body"]
    end

    test "a body without a required property is 400", ctx do
      response = put_item(ctx, "run", "200", body: ~s({"other":"x"}))
      assert response.status == 400, show(ctx, response)
    end
  end

  describe "3. request_check: skip_body" do
    test "a bad header is still 400 before the lookup", ctx do
      response = put_item(ctx, "skip_body", "404", ref: nil)

      assert response.status == 400, show(ctx, response)
      assert response.body == "validation"
      refute_ran(ctx, response, "lookup")
    end

    test "a bad body passes, and the check has no body-phase run", ctx do
      response = put_item(ctx, "skip_body", "200", body: @bad_body)

      assert response.status == 200, show(ctx, response)
      assert response.body == "found"

      # The record says the head alone was checked, and why (F50).
      check = assert_ran(ctx, response, "check")
      assert check["outcome"] == "applied", "#{ctx.label}: #{inspect(check)}"
      assert check["request_body"] == nil, "#{ctx.label}: body run present: #{inspect(check)}"
      assert check["outputs"]["valid"] == true

      assert %{
               "checked" => "head",
               "left_out" => "body",
               "left_out_by" => "request_check: skip_body"
             } = check["summary"],
             "#{ctx.label}: #{inspect(check)}"
    end

    test "a Content-Type the operation does not list is still 400 before the lookup", ctx do
      response = put_item(ctx, "skip_body", "404", content_type: "text/plain")

      assert response.status == 400, show(ctx, response)
      assert response.body == "validation"
      refute_ran(ctx, response, "lookup")
    end
  end

  describe "4. request_check: skip_head and skip" do
    test "skip_head: a bad header goes on to the lookup", ctx do
      missing = put_item(ctx, "skip_head", "404", ref: nil)

      assert missing.status == 404, show(ctx, missing)
      assert missing.body == "http_status"

      found = put_item(ctx, "skip_head", "200", ref: nil)
      assert found.status == 200, show(ctx, found)
    end

    test "skip_head: a bad body is 400", ctx do
      response = put_item(ctx, "skip_head", "200", ref: nil, body: @bad_body)

      assert response.status == 400, show(ctx, response)
      assert response.body == "validation"
    end

    test "skip_head: the body run checks the Content-Type, and says it skipped the head",
         ctx do
      typed = put_item(ctx, "skip_head", "200", ref: nil, content_type: "text/plain")
      assert typed.status == 400, show(ctx, typed)

      passed = put_item(ctx, "skip_head", "200", ref: nil)
      assert passed.status == 200, show(ctx, passed)

      check = assert_ran(ctx, passed, "check")

      assert %{
               "checked" => "body",
               "left_out" => "head",
               "left_out_by" => "request_check: skip_head"
             } = check["request_body"]["summary"],
             "#{ctx.label}: #{inspect(check)}"
    end

    test "skip: a bad header and a bad body both pass", ctx do
      response = put_item(ctx, "skip", "200", ref: nil, body: @bad_body)

      assert response.status == 200, show(ctx, response)
      assert response.body == "found"
      refute_ran(ctx, response, "check")
    end
  end

  describe "5. the response side" do
    test "run: a matching answer passes", ctx do
      response = get_order(ctx, "run", "200", "application/json", ~s({"order":1}))

      assert response.status == 200, show(ctx, response)
      assert response.body == ~s({"order":1})
    end

    test "run: a wrong status, header, content type or body is 502", ctx do
      for {status, ctype, ref, body} <- [
            {"201", "application/json", @good_ref, ~s({"order":1})},
            {"200", "application/json", "nope", ~s({"order":1})},
            {"200", "text/plain", @good_ref, ~s({"order":1})},
            {"200", "application/json", @good_ref, ~s({"other":1})}
          ] do
        response = get_order(ctx, "run", status, ctype, body, ref)

        assert response.status == 502,
               "#{status} #{ctype} #{ref} #{body}: " <> show(ctx, response)

        refute response.body == body
      end
    end

    test "skip_body: a wrong status, header or content type is still 502", ctx do
      for {status, ctype, ref} <- [
            {"201", "application/json", @good_ref},
            {"200", "application/json", "nope"},
            {"200", "text/plain", @good_ref}
          ] do
        response = get_order(ctx, "skip_body", status, ctype, ~s({"order":1}), ref)
        assert response.status == 502, "#{status} #{ctype} #{ref}: " <> show(ctx, response)
      end
    end

    test "skip_body: a schema-breaking body goes through, recorded as head only", ctx do
      response = get_order(ctx, "skip_body", "200", "application/json", ~s({"other":1}))

      assert response.status == 200, show(ctx, response)
      assert response.body == ~s({"other":1})

      check = assert_ran(ctx, response, "check-response")

      assert %{
               "checked" => "head",
               "left_out" => "body",
               "left_out_by" => "response_check: skip_body"
             } = check["summary"],
             "#{ctx.label}: #{inspect(check)}"
    end
  end

  # The definition, over MCP (it has no JSON:API route). Imported over the
  # one a crashed run left, if any.
  defp import_definition!(api_key) do
    result =
      mcp!(api_key, "import_api_definition", %{
        name: @definition,
        namespace: "systest-validate-api",
        hosts: ["localhost", "*.alternera-systest.test"],
        base_path: @base_path,
        text: Jason.encode!(document())
      })

    case result do
      {:ok, _} -> :ok
      {:error, text} -> raise "could not import the API definition: #{text}"
    end
  end

  defp delete_definition(api_key) do
    case mcp!(api_key, "delete_api_definition", %{name: @definition}) do
      {:ok, _} -> :ok
      {:error, text} -> IO.puts("could not delete the API definition #{@definition}: #{text}")
    end
  end

  defp mcp!(api_key, tool, arguments) do
    url = String.replace_suffix(H.api_base(), "/api", "") <> "/mcp"

    body = %{
      jsonrpc: "2.0",
      id: System.unique_integer([:positive]),
      method: "tools/call",
      params: %{name: tool, arguments: %{input: arguments}}
    }

    headers = [{"authorization", "Bearer #{api_key}"}, {"content-type", "application/json"}]

    # The first call may wait for a dev server's code reloader.
    case Req.post(url, json: body, headers: headers, retry: false, receive_timeout: 120_000) do
      {:ok, %{status: 200, body: %{"result" => %{"isError" => true} = result}}} ->
        {:error, text(result)}

      {:ok, %{status: 200, body: %{"result" => result}}} ->
        {:ok, text(result)}

      other ->
        raise "MCP #{tool} failed: #{inspect(other)}"
    end
  end

  defp text(%{"content" => [%{"text" => text} | _]}), do: text
  defp text(other), do: inspect(other)
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
