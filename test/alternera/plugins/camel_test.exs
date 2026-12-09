defmodule Alternera.Plugins.CamelTest do
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugins.Camel

  defp settings(overrides \\ %{}),
    do:
      Map.merge(
        %{"direction" => "request", "host" => "erp", "route" => "customer.lookup"},
        overrides
      )

  describe "init/1" do
    test "takes a host, an operation, inputs and a To list" do
      assert {:ok, opts} =
               Camel.init(
                 settings(%{
                   "inputs" => [%{"name" => "id", "value" => "${path.id}"}],
                   "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "c"}}]
                 })
               )

      assert %{host: "erp", operation: "customer.lookup", direction: :request} = opts
      assert [%{name: "id", value: "${path.id}"}] = opts.inputs
      assert [%{output: "body", to: %{in: :vars, name: "c"}}] = opts.targets
    end

    test "the response side is the step's direction" do
      assert {:ok, %{direction: :response}} =
               Camel.init(settings(%{"direction" => "response"}))
    end

    test "refuses a missing or malformed host or route" do
      assert {:error, ["host is required"]} =
               Camel.init(%{"direction" => "request", "route" => "x"})

      assert {:error, ["route is required"]} =
               Camel.init(%{"direction" => "request", "host" => "erp"})

      assert {:error, ["direction is required"]} = Camel.init(Map.delete(settings(), "direction"))
      assert {:error, ["host must match " <> _]} = Camel.init(settings(%{"host" => "ERP host"}))
      assert {:error, ["route must match " <> _]} = Camel.init(settings(%{"route" => "a b"}))
      assert {:error, [_]} = Camel.init(settings(%{"host" => 3}))
    end

    test "refuses unknown settings, bad inputs and bad targets" do
      assert {:error, ["url is not a setting"]} = Camel.init(settings(%{"url" => "x"}))

      assert {:error, [_]} =
               Camel.init(settings(%{"inputs" => [%{"name" => "1x", "value" => "v"}]}))

      assert {:error, [_]} = Camel.init(settings(%{"targets" => [%{"output" => "status"}]}))
      assert {:error, ["settings must be an object"]} = Camel.init("x")
    end

    test "each input says where it goes: a field, or a header with a source, unless it says" do
      rows = [
        %{"name" => "a", "value" => "1"},
        %{"name" => "b", "value" => "2", "as" => "header"},
        %{"name" => "c", "value" => "3", "as" => "property"},
        %{"name" => "d", "value" => "4", "as" => "field"}
      ]

      assert {:ok, %{inputs: inputs}} = Camel.init(settings(%{"inputs" => rows}))
      assert Enum.map(inputs, & &1.as) == [:field, :header, :property, :field]

      source = %{"source" => %{"in" => "request_body"}}

      assert {:ok, %{inputs: inputs}} =
               Camel.init(settings(Map.put(source, "inputs", Enum.take(rows, 3))))

      assert Enum.map(inputs, & &1.as) == [:header, :header, :property]

      assert {:error, ["input 4: as field needs a call without a source" <> _]} =
               Camel.init(settings(Map.put(source, "inputs", rows)))

      assert {:error, ["input 1: as must be field, header or property"]} =
               Camel.init(
                 settings(%{"inputs" => [%{"name" => "a", "value" => "1", "as" => "x"}]})
               )
    end

    test "takes To rows of the answer's headers, one by key or all" do
      rows = [
        %{"output" => "headers", "key" => "ETag", "to" => %{"in" => "vars", "name" => "etag"}},
        %{"output" => "headers", "to" => %{"in" => "vars", "name" => "all"}}
      ]

      assert {:ok, %{targets: [%{key: "etag"}, %{key: nil}]}} =
               Camel.init(settings(%{"targets" => rows}))

      assert "headers" in Enum.map(Camel.outputs(), & &1.name)
    end

    test "refuses an input that names a Camel control header or the host's own, in any case" do
      for name <- [
            "CamelSqlQuery",
            "camelHttpUri",
            "CAMEL_x",
            "AlterneraErrorType",
            "alternera_x"
          ] do
        assert {:error, ["input 1: name " <> _]} =
                 Camel.init(settings(%{"inputs" => [%{"name" => name, "value" => "v"}]}))
      end

      assert {:ok, _} = Camel.init(settings(%{"inputs" => [%{"name" => "came", "value" => "v"}]}))
    end
  end

  test "input templates take plain variables only" do
    assert [{"${var.a}", :plain}] =
             Camel.templates(settings(%{"inputs" => [%{"name" => "a", "value" => "${var.a}"}]}))
  end

  test "runs in its side's head phase, or its body phase when a row writes that body; neutral when it writes only variables" do
    vars =
      settings(%{
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "v"}}]
      })

    assert requirements(vars) == [:request]
    assert flag(vars, :neutral?)

    body =
      settings(%{
        "direction" => "response",
        "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
      })

    assert requirements(body) == [:response_body]
    refute flag(body, :neutral?)
  end

  test "the settings schema names every setting init/1 takes" do
    keys = Enum.map(Camel.settings_schema(), & &1.key)

    assert Enum.sort(keys) ==
             Enum.sort(~w(direction host route definition inputs source content_type targets))
  end

  test "describe/1" do
    assert Camel.describe(settings()) == "Camel: erp customer.lookup"
    assert Camel.describe(%{}) == "Camel"
  end

  test "makes an Implementation's response through a To row to it, and only then" do
    answers = %{
      "id" => "e",
      "plugin" => "camel",
      "settings" =>
        settings(%{"targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]})
    }

    keeps = %{"id" => "e", "plugin" => "camel", "settings" => settings()}

    assert Runner.produces_response?([answers])
    refute Runner.produces_response?([keeps])
  end

  describe "a body source" do
    test "takes a location and a media type, and runs in its side's body phase" do
      assert {:ok, opts} =
               Camel.init(
                 settings(%{"source" => %{"in" => "request_body"}, "content_type" => "text/csv"})
               )

      assert opts.source == %{in: :request_body, path: nil}
      assert opts.content_type == "text/csv"

      body = settings(%{"source" => %{"in" => "request_body"}, "content_type" => "text/csv"})
      assert requirements(body) == [:request_body]
      refute flag(body, :neutral?)

      assert requirements(settings(%{"source" => %{"in" => "vars", "name" => "doc"}})) ==
               [:request]
    end

    test "refuses a content type without a source, or one that is not a media type" do
      assert {:error, [message]} = Camel.init(settings(%{"content_type" => "text/csv"}))
      assert message == "content_type needs source"

      assert {:error, [message]} =
               Camel.init(
                 settings(%{"source" => %{"in" => "request_body"}, "content_type" => "csv"})
               )

      assert message =~ "content_type must match"
    end

    test "a response-side step that sends the request body keeps it" do
      sends =
        settings(%{"direction" => "response", "source" => %{"in" => "request_body"}})

      assert flag(sends, :keeps_request_body?)
    end
  end

  describe "replay_recorded/2" do
    defp to_var(name), do: %{"output" => "body", "to" => %{"in" => "vars", "name" => name}}

    defp recorded(overrides) do
      Map.merge(
        %{
          id: "rec-1",
          method: "POST",
          url: "http://erp.camel.internal:4100/ops/customer.lookup",
          status_code: 200,
          request_headers: %{"content-type" => "application/json"},
          response_headers: %{"content-type" => "application/json"},
          request_storage_type: "inline_text",
          request_text_body: ~s({"id":"C-1"}),
          response_storage_type: "inline_text",
          response_text_body: ~s({"name":"Ada"})
        },
        overrides
      )
    end

    test "builds the writes, summary and record from the call's own exchange" do
      {:ok, opts} = Camel.init(settings(%{"targets" => [to_var("customer")]}))

      assert {:ok, [{%{in: :vars, name: "customer"}, %{"name" => "Ada"}}], summary, record} =
               Camel.replay_recorded(opts, recorded(%{}))

      assert [%{exchange_id: "rec-1", status: 200}] = summary.calls

      assert %{
               "request" => %{"method" => "POST", "body" => %{"text" => ~s({"id":"C-1"})}},
               "response" => %{
                 "status" => 200,
                 "body" => %{"text" => ~s({"name":"Ada"})},
                 "exchange_id" => "rec-1"
               }
             } = record
    end

    test "the answer's headers come from the recorded Alternera-Answer-Headers" do
      rows = [
        %{"output" => "headers", "key" => "ETag", "to" => %{"in" => "vars", "name" => "etag"}}
      ]

      {:ok, opts} = Camel.init(settings(%{"targets" => rows}))

      exchange =
        recorded(%{
          response_headers: %{
            "content-type" => "application/json",
            "alternera-answer-headers" => ~s({"ETag":"v2","who":"Ada"})
          }
        })

      assert {:ok, [{%{in: :vars, name: "etag"}, "v2"}], _summary, _record} =
               Camel.replay_recorded(opts, exchange)
    end

    test "a call with a body: the record keeps the body sent and its Alternera-Inputs" do
      {:ok, opts} =
        Camel.init(
          settings(%{"source" => %{"in" => "request_body"}, "targets" => [to_var("rows")]})
        )

      exchange =
        recorded(%{
          request_headers: %{
            "content-type" => "text/csv",
            "alternera-inputs" => ~s({"id":"C-2"})
          },
          request_text_body: "a,b",
          response_headers: %{"content-type" => "text/plain"},
          response_text_body: "2 rows"
        })

      assert {:ok, [{_location, "2 rows"}], _summary, record} =
               Camel.replay_recorded(opts, exchange)

      assert record["request"]["body"]["text"] == "a,b"
      assert ["alternera-inputs", ~s({"id":"C-2"})] in record["request"]["headers"]
    end

    test "a recorded failure is no output" do
      {:ok, opts} = Camel.init(settings())

      exchange =
        recorded(%{
          status_code: 404,
          response_text_body: ~s({"error":{"type":"unknown_op","message":"no route"}})
        })

      assert {:error, "the recorded call failed: unknown_op: no route"} =
               Camel.replay_recorded(opts, exchange)
    end
  end

  # What the host asks of a step with these settings, from its signature.
  defp requirements(settings) do
    {:ok, opts} = Camel.init(settings)
    CallAdapter.requirements(Camel, opts, CallAdapter.extras(Camel, settings))
  end

  defp flag(settings, name) do
    {:ok, opts} = Camel.init(settings)
    CallAdapter.flag(Camel, name, opts, CallAdapter.extras(Camel, settings))
  end
end
