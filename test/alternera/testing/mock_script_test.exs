defmodule Alternera.Testing.MockScriptTest do
  @moduledoc """
  A mock with a `response_script` runs it on every serve
  (`Testing.MockScript`): the script reads the request and the stored
  response and returns the body to send, or a `{status, headers, body}`
  table for the whole response. These drive the compiled path — the
  baked map the forwarder serves inline — so the bake and the serve are
  covered together; the save-time check is at the end.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Testing.MockScript
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecutor
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.TestsCompiler

  setup do
    {:ok, tenant: Ecto.UUID.generate()}
  end

  defp compiled_mock(tenant, attrs) do
    test =
      Map.merge(
        %{
          "id" => Ecto.UUID.generate(),
          "name" => "GET /orders",
          "type" => "mock",
          "enabled" => true,
          "priority" => 100,
          "conditions" => [
            %{"type" => "path", "operator" => "starts_with", "pattern" => "/orders"}
          ],
          "status_code" => 200,
          "response_headers" => %{"content-type" => "application/json; charset=UTF-8"},
          "response_text_body" => ~s({"id":0,"status":"open"}),
          "response_content_type" => "application/json; charset=UTF-8"
        },
        attrs
      )

    {:ok, result} = TestsCompiler.compile_tests(tenant, [test], version: 1, test_type: :mock)

    {:match, data, _info} =
      result.module_name.match_mock("GET", "/orders/42", "example.com", %{}, %{}, nil, "https")

    data
  end

  defp serve(data, tenant, request \\ %{}) do
    request =
      Map.merge(
        %{method: "GET", path: "/orders/42", query_string: "expand=lines", headers: %{}},
        request
      )

    {:ok, response} = TestExecutor.execute_mock(data, request, tenant)
    response
  end

  test "the script is baked into the compiled map and gates inline serving", %{tenant: tenant} do
    data = compiled_mock(tenant, %{"response_script" => "return nil"})

    assert data.response_script == "return nil"
    assert TestMatcher.servable_from_compiled_data?(data)
    refute TestMatcher.servable_from_compiled_data?(Map.delete(data, :response_script))
  end

  test "without a script the stored response is served", %{tenant: tenant} do
    response = tenant |> compiled_mock(%{}) |> serve(tenant)

    assert response.status_code == 200
    assert response.body == ~s({"id":0,"status":"open"})
    refute Map.has_key?(response.metadata, :response_script)
  end

  test "the script reads the request and the stored response", %{tenant: tenant} do
    script = """
    local output = json.decode(res.body)
    output.id = tonumber(string.match(req.path, "/orders/(%d+)"))
    output.expand = req.query.expand
    output.method = req.method
    output.was = res.status
    return json.encode(output)
    """

    response = tenant |> compiled_mock(%{"response_script" => script}) |> serve(tenant)

    assert response.status_code == 200

    assert Jason.decode!(response.body) == %{
             "id" => 42,
             "status" => "open",
             "expand" => "lines",
             "method" => "GET",
             "was" => 200
           }

    # The stored type is already JSON, so it stays as it was.
    assert response.headers["content-type"] == "application/json; charset=UTF-8"
    assert response.metadata.response_script == :ok
  end

  test "a string and a second value set the body and its content type", %{tenant: tenant} do
    response =
      tenant
      |> compiled_mock(%{"response_script" => ~s|return "created", "text/plain"|})
      |> serve(tenant)

    assert response.status_code == 200
    assert response.body == "created"
    assert response.headers["content-type"] == "text/plain"
    refute Map.has_key?(response.headers, "Content-Type")
  end

  test "a table sets the status, headers and body", %{tenant: tenant} do
    script = """
    return {
      status = 201,
      headers = { ["X-Order"] = "42", Location = "/orders/42" },
      body = json.encode(obj("id", 42)),
    }
    """

    response = tenant |> compiled_mock(%{"response_script" => script}) |> serve(tenant)

    assert response.status_code == 201
    assert response.body == ~s({"id":42})
    assert response.headers["x-order"] == "42"
    assert response.headers["location"] == "/orders/42"
    assert response.headers["content-type"] == "application/json; charset=UTF-8"
    assert response.metadata.response_script == :ok
  end

  test "a table's missing fields keep the stored ones", %{tenant: tenant} do
    response =
      tenant
      |> compiled_mock(%{"response_script" => "return { status = 404 }"})
      |> serve(tenant)

    assert response.status_code == 404
    assert response.body == ~s({"id":0,"status":"open"})
    assert response.headers["content-type"] == "application/json; charset=UTF-8"
  end

  test "a Content-Type in the table's headers wins over the encoded body's", %{tenant: tenant} do
    script = """
    return {
      headers = { ["Content-Type"] = "application/vnd.order+json" },
      body = json.encode(obj("id", 1)),
    }
    """

    response = tenant |> compiled_mock(%{"response_script" => script}) |> serve(tenant)
    assert response.headers["content-type"] == "application/vnd.order+json"
  end

  test "returning nothing serves the stored response", %{tenant: tenant} do
    response =
      tenant |> compiled_mock(%{"response_script" => "local x = 1"}) |> serve(tenant)

    assert response.status_code == 200
    assert response.body == ~s({"id":0,"status":"open"})
    assert response.metadata.response_script == :skipped
  end

  test "fail() answers with its status and message", %{tenant: tenant} do
    script = ~s|fail("not_found", "no order " .. req.path, 404)|

    response = tenant |> compiled_mock(%{"response_script" => script}) |> serve(tenant)

    assert response.status_code == 404
    assert response.body =~ "no order /orders/42"
    assert response.metadata.response_script == :failed
  end

  test "a script error answers 500 naming the line", %{tenant: tenant} do
    script = "local x = nil\nreturn x.y"

    response = tenant |> compiled_mock(%{"response_script" => script}) |> serve(tenant)

    assert response.status_code == 500
    assert response.body =~ "Mock response script failed"
    assert response.headers["content-type"] =~ "text/plain"
  end

  for {name, script, message} <- [
        {"a status outside 200..599", "return { status = 99 }", "status must be"},
        {"a 1xx status", "return { status = 101 }", "status must be an integer of 200..599"},
        {"a framing header", ~s|return { headers = { ["Content-Length"] = "1" } }|, "framing"},
        {"a table body", ~s|return { body = { id = 1 } }|, "body must be a string"},
        {"an unknown field", ~s|return { code = 201 }|, "not code"},
        {"a list", ~s|return { 1, 2 }|, "not a list"},
        {"outputs", "outputs.status = 201", "outputs is not used"},
        {"a table with a second value", ~s|return { status = 201 }, "text/plain"|,
         "content type in headers"}
      ] do
    test "#{name} answers 500 naming it", %{tenant: tenant} do
      response =
        tenant
        |> compiled_mock(%{"response_script" => unquote(script)})
        |> serve(tenant)

      assert response.status_code == 500
      assert response.body =~ unquote(message)
      assert response.metadata.response_script == :failed
    end
  end

  test "a scripted body is compressed per serve, not cached per version", %{tenant: tenant} do
    data =
      compiled_mock(tenant, %{
        "response_script" => "return json.encode(obj(\"path\", req.path))",
        "response_content_encoding" => "gzip"
      })

    gzip = %{headers: %{"accept-encoding" => "gzip"}}

    first = serve(data, tenant, Map.put(gzip, :path, "/orders/1"))
    second = serve(data, tenant, Map.put(gzip, :path, "/orders/2"))

    assert first.headers["content-encoding"] == "gzip"
    assert :zlib.gunzip(first.body) == ~s({"path":"/orders/1"})
    assert :zlib.gunzip(second.body) == ~s({"path":"/orders/2"})
  end

  describe "preview_mock/3" do
    test "runs an unsaved script on the working copy's stored response", %{tenant: tenant} do
      working_copy = %{
        id: nil,
        name: "draft",
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"id":0}),
        response_storage_type: :inline_text,
        response_delay_ms: 5_000,
        response_content_encoding: "gzip",
        response_script: """
        local o = json.decode(res.body)
        o.path = req.path
        return { status = 201, body = json.encode(o) }
        """
      }

      request = %{method: "GET", path: "/orders/9", headers: %{"accept-encoding" => "gzip"}}

      started = System.monotonic_time(:millisecond)
      assert {:ok, response} = TestExecutor.preview_mock(working_copy, request, tenant)

      # No delay slept and no re-compression: the preview shows the bytes
      # the script made.
      assert System.monotonic_time(:millisecond) - started < 5_000
      assert response.status_code == 201
      assert Jason.decode!(response.body) == %{"id" => 0, "path" => "/orders/9"}
      refute Map.has_key?(response.headers, "content-encoding")
      assert response.metadata.response_script == :ok
    end

    test "without a script it shows the stored response", %{tenant: tenant} do
      working_copy = %{
        status_code: 418,
        response_headers: %{},
        response_text_body: "stored",
        response_storage_type: :inline_text
      }

      assert {:ok, response} = TestExecutor.preview_mock(working_copy, %{}, tenant)
      assert response.status_code == 418
      assert response.body == "stored"
      refute Map.has_key?(response.metadata, :response_script)
    end
  end

  describe "delay" do
    test "a table's delay replaces the stored Response Delay", %{tenant: tenant} do
      slow =
        compiled_mock(tenant, %{
          "response_delay_ms" => 5_000,
          "response_script" => "return { delay = 0 }"
        })

      started = System.monotonic_time(:millisecond)
      response = serve(slow, tenant)
      assert System.monotonic_time(:millisecond) - started < 2_000
      assert response.metadata.response_delay_ms == 0

      delayed = compiled_mock(tenant, %{"response_script" => "return { delay = 120 }"})
      response = serve(delayed, tenant)
      assert response.metadata.response_delay_ms == 120
      assert response.metadata.response_delay_us >= 120_000
    end

    test "without one the stored Response Delay is slept", %{tenant: tenant} do
      mock =
        compiled_mock(tenant, %{"response_delay_ms" => 80, "response_script" => ~s|return "x"|})

      assert serve(mock, tenant).metadata.response_delay_us >= 80_000
    end

    test "a delay outside 0..60000 answers 500", %{tenant: tenant} do
      response =
        tenant
        |> compiled_mock(%{"response_script" => "return { delay = 60001 }"})
        |> serve(tenant)

      assert response.status_code == 500
      assert response.body =~ "delay must be"
    end
  end

  describe "req.path_params" do
    @template_conditions [
      %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}/lines/{line}"}
    ]
    @script ~s|return json.encode(obj("id", req.path_params.id, "line", req.path_params.line))|

    test "a compiled mock's template condition fills them", %{tenant: tenant} do
      test = %{
        "id" => Ecto.UUID.generate(),
        "name" => "templated",
        "type" => "mock",
        "enabled" => true,
        "priority" => 100,
        "conditions" => @template_conditions,
        "status_code" => 200,
        "response_headers" => %{},
        "response_text_body" => "",
        "response_script" => @script
      }

      {:ok, result} = TestsCompiler.compile_tests(tenant, [test], version: 1, test_type: :mock)

      {:match, data, _info} =
        result.module_name.match_mock(
          "GET",
          "/orders/42/lines/3",
          "example.com",
          %{},
          %{},
          nil,
          "https"
        )

      assert data.path_template == "/orders/{id}/lines/{line}"

      response = serve(data, tenant, %{path: "/orders/42/lines/3"})
      assert Jason.decode!(response.body) == %{"id" => "42", "line" => "3"}
    end

    test "a stored mock's conditions, as a map, fill them", %{tenant: tenant} do
      test = %{
        conditions: %{"0" => hd(@template_conditions)},
        status_code: 200,
        response_headers: %{},
        response_text_body: "",
        response_storage_type: :inline_text,
        response_script: @script
      }

      {:ok, response} =
        TestExecutor.preview_mock(test, %{method: "GET", path: "/orders/7/lines/1"}, tenant)

      assert Jason.decode!(response.body) == %{"id" => "7", "line" => "1"}
    end

    test "without a template they are empty", %{tenant: tenant} do
      response =
        tenant
        |> compiled_mock(%{"response_script" => "return tostring(next(req.path_params))"})
        |> serve(tenant)

      assert response.body == "nil"
    end
  end

  test "a failing script's answer is re-compressed like any other", %{tenant: tenant} do
    mock =
      compiled_mock(tenant, %{
        "response_content_encoding" => "gzip",
        "response_script" => ~s|fail("not_found", "no such order", 404)|
      })

    response = serve(mock, tenant, %{headers: %{"accept-encoding" => "gzip"}})

    assert response.status_code == 404
    assert response.headers["content-encoding"] == "gzip"
    assert response.headers["content-type"] =~ "text/plain"
    assert :zlib.gunzip(response.body) =~ "Mock response script failed: no such order"
  end

  describe "a status that carries no content" do
    test "a stored 204 is sent without its body", %{tenant: tenant} do
      response = tenant |> compiled_mock(%{"status_code" => 204}) |> serve(tenant)

      assert response.status_code == 204
      assert response.body == ""
    end

    for status <- [204, 205, 304] do
      test "a script's #{status} is sent without a body, and not re-compressed", %{tenant: tenant} do
        mock =
          compiled_mock(tenant, %{
            "response_content_encoding" => "gzip",
            "response_script" => ~s|return { status = #{unquote(status)}, body = "scripted" }|
          })

        response = serve(mock, tenant, %{headers: %{"accept-encoding" => "gzip"}})

        assert response.status_code == unquote(status)
        assert response.body == ""
        refute Map.has_key?(response.headers, "content-encoding")
      end
    end

    test "the preview shows the same", %{tenant: tenant} do
      working_copy = %{
        status_code: 200,
        response_headers: %{},
        response_text_body: "stored",
        response_storage_type: :inline_text,
        response_script: ~s|return { status = 304, body = "scripted" }|
      }

      assert {:ok, %{status_code: 304, body: ""}} =
               TestExecutor.preview_mock(working_copy, %{}, tenant)
    end
  end

  describe "req.body" do
    @echo ~s|if req.body == nil then return "unread" end return "got:" .. req.body|

    test "whether the script reads it is baked into the compiled map", %{tenant: tenant} do
      reads = compiled_mock(tenant, %{"response_script" => @echo})
      assert reads.response_script_reads_body
      assert MockScript.reads_request_body?(reads)

      other = compiled_mock(tenant, %{"response_script" => "return req.path"})
      refute other.response_script_reads_body
      refute MockScript.reads_request_body?(other)
    end

    test "a test without the baked flag is analysed" do
      assert MockScript.reads_request_body?(%{response_script: @echo})
      refute MockScript.reads_request_body?(%{response_script: "return res.body"})
      refute MockScript.reads_request_body?(%{response_script: "  "})
      refute MockScript.reads_request_body?(%{})

      # `req` handed on where the analysis cannot follow counts as a read.
      assert MockScript.reads_request_body?(%{response_script: "local r = req\nreturn r[1]"})
    end

    test "the body the codec read is the script's", %{tenant: tenant} do
      response =
        tenant
        |> compiled_mock(%{"response_script" => @echo})
        |> serve(tenant, %{method: "POST", body: ~s({"a":1}), has_body: true})

      assert response.body == ~s(got:{"a":1})
      refute Map.has_key?(response.metadata, :response_script_request_body)
    end

    test "a request without a body has the empty string", %{tenant: tenant} do
      # Matched with body conditions failing, as a tenant without body
      # matching matches every request, but its head declares no body.
      request = %{body: "", has_body: false, body_match: :unavailable}
      response = tenant |> compiled_mock(%{"response_script" => @echo}) |> serve(tenant, request)

      assert response.body == "got:"
    end

    test "a body the codec did not read is nil, and the metadata says so", %{tenant: tenant} do
      request = %{method: "POST", body: "", has_body: true, body_match: :unavailable}
      response = tenant |> compiled_mock(%{"response_script" => @echo}) |> serve(tenant, request)

      assert response.body == "unread"
      assert response.metadata.response_script_request_body == :unread
    end
  end

  test "scripted?/1 ignores a blank script" do
    refute MockScript.scripted?(%{response_script: "  \n"})
    refute MockScript.scripted?(%{})
    assert MockScript.scripted?(%{response_script: "return nil"})
  end

  # A test admin writes a mock's script; the stores are kept by the tenant
  # admin's pipelines, and a store marked secret is shown to no one. The
  # script reads stores, never a secret one, and writes none.
  describe "store" do
    alias Alternera.Pipelines.Store
    alias Alternera.Pipelines.StoreConfig

    @token "live-upstream-token-7f3a"

    setup do
      tenant = create_tenant()

      {:ok, _} =
        StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
          authorize?: false,
          tenant: tenant.id
        )

      limits = Store.Limits.new(%{})
      :ok = Store.put(tenant.id, {:named, "tokens"}, "erp", @token, limits: limits)
      :ok = Store.put(tenant.id, {:named, "lookup"}, "erp", "plain-value", limits: limits)
      {:ok, tenant: tenant.id}
    end

    defp preview(script, tenant) do
      working_copy = %{
        status_code: 200,
        response_headers: %{},
        response_text_body: "stored",
        response_storage_type: :inline_text,
        response_script: script
      }

      {:ok, response} = TestExecutor.preview_mock(working_copy, %{path: "/x"}, tenant)
      response
    end

    test "reads a store not marked secret", %{tenant: tenant} do
      response = preview(~S|return store.get("lookup", "erp")|, tenant)
      assert response.status_code == 200
      assert response.body == "plain-value"
    end

    test "a store marked secret is refused, by get and by list", %{tenant: tenant} do
      for script <- [
            ~S|return store.get("tokens", "erp")|,
            ~S|return json.encode(store.list("tokens"))|
          ] do
        response = preview(script, tenant)
        refute inspect(response) =~ @token
        assert response.metadata.response_script == :failed
        assert response.body =~ "tokens is marked secret, and this script may not read it"
      end

      # Caught, the refusal still hands the script no value.
      response =
        preview(~S|local ok, v = pcall(store.get, "tokens", "erp"); return tostring(v)|, tenant)

      refute inspect(response) =~ @token
    end

    test "writes are refused, on a serve too", %{tenant: tenant} do
      data =
        compiled_mock(tenant, %{"response_script" => ~S|store.put("lookup", "erp", "planted")|})

      response = serve(data, tenant)
      assert response.status_code == 500
      assert response.body =~ "may read stores, not write them"

      for script <- [
            ~S|store.update("lookup", "erp", {mode = "replace", value = "x"})|,
            ~S|store.delete("lookup", "erp")|
          ] do
        assert preview(script, tenant).metadata.response_script == :failed
      end

      assert {:ok, "plain-value", _meta} = Store.get(tenant, {:named, "lookup"}, "erp")
    end
  end

  describe "saving a script" do
    setup do
      {:ok, tenant: create_tenant()}
    end

    defp create_mock(tenant, script) do
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Scripted #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          status_code: 200,
          response_script: script
        },
        authorize?: false
      )
      |> Ash.create(authorize?: false, tenant: tenant.id)
    end

    test "a script that parses is stored", %{tenant: tenant} do
      assert {:ok, test} = create_mock(tenant, "return res.body")
      assert test.response_script == "return res.body"
    end

    test "a script that does not parse is refused on its field", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{errors: errors}} = create_mock(tenant, "return (")
      assert Enum.any?(errors, &(&1.field == :response_script))
    end
  end
end
