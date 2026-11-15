defmodule AlterneraProxy.Plugins.ValidateContractTest do
  @moduledoc """
  The Validate JSON step keeps the plugin contract, checked with the SDK's
  own kit and no proxy around
  (`cd packages/alternera_plugin_validate && mix test`). The proxy's suite
  runs the step through the runner and the doors.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Validate
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @schema %{
    "type" => "object",
    "required" => ["texts"],
    "properties" => %{"texts" => %{"type" => "array", "items" => %{"type" => "string"}}}
  }

  plugin_contract(Validate,
    settings: [
      %{"direction" => "request", "schema" => @schema},
      %{"direction" => "response", "schema" => @schema, "on_invalid" => "continue"},
      %{"direction" => "response", "schemas" => %{"200" => @schema, "default" => %{}}}
    ]
  )

  test "it is shown as Validate JSON and keeps its id" do
    meta = Validate.__plugin__()
    assert meta.id == "validate"
    assert meta.name == "Validate JSON"
  end

  test "a matching body passes unchanged, a mismatch fails with validation" do
    opts = PluginTest.prepare!(Validate, %{"direction" => "request", "schema" => @schema})
    body = ~s({"texts": ["a"]})

    assert {:ok, ^body, %{validated: true}, %{values: %{"valid" => true, "errors" => []}}} =
             PluginTest.run(Validate, :request_body, body, opts)

    assert {:error, "validation", message, %{status: 400}} =
             PluginTest.run(Validate, :request_body, ~s({"texts": [1]}), opts)

    assert message =~ "the request body does not match the schema"
    assert {:error, "validation", _, %{status: 400}} = PluginTest.run(Validate, :request_body, "x", opts)
  end

  test "a response mismatch is the upstream's: status 502" do
    opts = PluginTest.prepare!(Validate, %{"direction" => "response", "schema" => @schema})
    assert {:error, "validation", _, %{status: 502}} = PluginTest.run(Validate, :response_body, "[]", opts)
  end

  test "init/1 names the step in what it refuses" do
    assert {:error, ["a Validate JSON step needs a schema"]} =
             Validate.init(%{"direction" => "request"})

    assert {:error, ["unknown Validate JSON setting(s): nope"]} =
             Validate.init(%{"direction" => "request", "schema" => @schema, "nope" => 1})

    assert {:error, ["the schema is not valid: " <> _]} =
             Validate.init(%{"direction" => "request", "schema" => %{"type" => "nope"}})
  end

  # Its outputs go only through its To rows, as a Call step's do.
  test "it writes only its To rows' places, and resolves no secret" do
    settings = %{
      "schema" => @schema,
      "targets" => [%{"output" => "valid", "to" => %{"in" => "request_headers", "name" => "X"}}]
    }

    assert Validate.writes(settings, "request") == [:request_headers]
    assert Validate.writes(%{"schema" => @schema}, "response") == []
    refute Validate.secret_references?(settings)
  end

  test "the JSON Schema checks name where a body failed, never its value" do
    assert JsonSchema.check(@schema) == :ok

    assert {:error, [%{path: path, message: message}]} =
             JsonSchema.validate(@schema, %{"texts" => ["secret-value", 1]})

    assert path =~ "texts"
    refute path =~ "secret-value"
    refute message =~ "secret-value"
  end

  describe "schemas by status" do
    @problem %{"type" => "object", "required" => ["title"]}

    defp response_run(settings, status, body) do
      step = PluginTest.step!(Validate, Map.put(settings, "direction", "response"))

      view =
        Map.merge(Location.empty_view(), %{response: %{status: status, headers: []}, response_body: body})

      PluginTest.run_step(
        step,
        :response_body,
        body,
        PluginTest.context(%{phase: :response_body, side: :response, view: view})
      )
    end

    test "the exact status wins over its class, a class over default" do
      settings = %{
        "schemas" => %{"200" => @schema, "4xx" => @problem, "default" => %{"type" => "array"}}
      }

      assert {:ok, _, %{validated: true}, _} = response_run(settings, 200, ~s({"texts": []}))
      assert {:error, "validation", _, %{status: 502}} = response_run(settings, 200, ~s({}))
      assert {:ok, _, %{validated: true}, _} = response_run(settings, 404, ~s({"title": "x"}))
      assert {:error, "validation", message, _} = response_run(settings, 404, ~s({"texts": []}))
      assert message =~ "missing title"
      assert {:ok, _, %{validated: true}, _} = response_run(settings, 500, "[]")
    end

    test "a status none covers is not checked and writes valid true" do
      assert {:ok, "not json", %{validated: false, no_schema_for_status: 302},
              %{values: %{"valid" => true, "errors" => []}}} =
               response_run(%{"schemas" => %{"2XX" => @schema}}, 302, "not json")
    end

    test "it reads the response status" do
      reads = Validate.signature(%{"schemas" => %{"200" => @schema}}, %{
        direction: :response,
        reads: [],
        writes: []
      })

      assert %{location: %{in: :response_status}, at: []} in reads.reads
    end

    test "init/1 refuses what it cannot use" do
      response = fn settings -> Validate.init(Map.put(settings, "direction", "response")) end

      assert {:error, ["a Validate JSON step has a schema or schemas by status, not both"]} =
               response.(%{"schema" => @schema, "schemas" => %{"200" => @schema}})

      assert {:error, ["schemas by status needs at least one status"]} =
               response.(%{"schemas" => %{}})

      assert {:error, ["status 2Y0: is not a status (100..599), a class (1XX..5XX) or default"]} =
               response.(%{"schemas" => %{"2Y0" => @schema}})

      assert {:error, ["status 4xx: is listed twice"]} =
               response.(%{"schemas" => %{"4XX" => @schema, "4xx" => @schema}})

      assert {:error, ["status 200: the schema is not valid: " <> _]} =
               response.(%{"schemas" => %{"200" => %{"type" => "nope"}}})

      assert {:error, ["schemas by status are for a response; a request has one schema"]} =
               Validate.init(%{"direction" => "request", "schemas" => %{"200" => @schema}})
    end
  end
end
