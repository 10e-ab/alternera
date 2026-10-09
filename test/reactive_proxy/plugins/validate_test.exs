defmodule ReactiveProxy.Plugins.ValidateTest do
  @moduledoc """
  The Validate plugin (FR-091): a body checked against a JSON Schema, a
  `validation` failure (400 on the request, 502 on the response) that
  names where it failed and never a value from the body, and a body that
  must be held: when the proxy could not hold it the step fails instead
  of being skipped.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Plugins.Validate
  alias ReactiveProxy.Proxy.Streaming.BodyRewrite

  @schema %{
    "type" => "object",
    "required" => ["texts"],
    "properties" => %{
      "texts" => %{"type" => "array", "items" => %{"type" => "string"}}
    }
  }

  defp init!(direction \\ "request", schema \\ @schema) do
    {:ok, opts} = Validate.init(%{"direction" => direction, "schema" => schema})
    opts
  end

  describe "init/1" do
    test "takes a schema and the direction its section gives" do
      assert %{direction: :request, schema: @schema} = init!()
      assert %{direction: :response} = init!("response")
    end

    test "refuses a missing, non-object, invalid or oversized schema, and unknown keys" do
      assert {:error, [message]} = Validate.init(%{"direction" => "request"})
      assert message =~ "needs a schema"

      assert {:error, [message]} = Validate.init(%{"direction" => "request", "schema" => "x"})
      assert message =~ "JSON object"

      assert {:error, [message]} =
               Validate.init(%{"direction" => "request", "schema" => %{"type" => "nope"}})

      assert message =~ "not valid"

      big = %{"description" => String.duplicate("d", 300_000)}
      assert {:error, [message]} = Validate.init(%{"direction" => "request", "schema" => big})
      assert message =~ "over 262144"

      assert {:error, [message]} =
               Validate.init(%{"direction" => "request", "schema" => @schema, "extra" => 1})

      assert message =~ "unknown Validate setting"
    end

    test "a schema that is not JSON is refused, not raised" do
      for schema <- [%{"title" => <<0xFF, 0xFE>>}, %{"x" => {:tuple}}] do
        assert {:error, [message]} =
                 Validate.init(%{"direction" => "request", "schema" => schema})

        assert message =~ "the schema is not JSON"
      end
    end

    test "the body phase of its direction, and the body is required" do
      assert Validate.requirements(init!()) == [:request_body]
      assert Validate.requirements(init!("response")) == [:response_body]
      assert Validate.body_required?(init!())
      refute Validate.stoppable?(init!())
    end
  end

  describe "the body phase" do
    test "a matching body passes, unchanged" do
      body = ~s({"texts": ["a", "b"]})
      assert {:ok, ^body, %{validated: true}} = Validate.request_body(body, init!(), %{})
    end

    test "a body that does not match fails validation, naming where and never the value" do
      body = ~s({"texts": ["fine", {"secret": "do-not-leak"}]})

      assert {:error, "validation", message, 400} = Validate.request_body(body, init!(), %{})
      assert message =~ "the request body does not match the schema"
      assert message =~ "$.texts[1]: type must be string"
      refute message =~ "do-not-leak"
    end

    test "a missing required property is named" do
      assert {:error, "validation", message, 400} = Validate.request_body("{}", init!(), %{})
      assert message =~ "$: missing texts"
    end

    test "a response body failing is the upstream's: 502" do
      assert {:error, "validation", _message, 502} =
               Validate.response_body("[]", init!("response"), %{})
    end

    test "a body that is not JSON fails validation" do
      assert {:error, "validation", "the request body is not JSON", 400} =
               Validate.request_body("not json", init!(), %{})
    end

    test "a body the proxy did not hold fails with the reason" do
      context = %{unheld: "body transformations are off for this tenant"}

      assert {:error, "validation", message, 400} = Validate.request_body("", init!(), context)

      assert message ==
               "the request body could not be checked: body transformations are off for this tenant"
    end

    test "the message stays within 2000 bytes" do
      schema = %{"type" => "array", "items" => %{"type" => "string"}}
      body = Jason.encode!(Enum.to_list(1..500))

      assert {:error, "validation", message, 400} =
               Validate.request_body(body, init!("request", schema), %{})

      assert byte_size(message) <= 2_000
      assert message =~ "more)"
    end
  end

  describe "a body the codec could not hold" do
    defp pipeline(steps) do
      %{
        id: "p",
        name: "x",
        tenant_id: nil,
        on_receive:
          steps
          |> Enum.with_index()
          |> Enum.map(fn {{module, settings}, index} ->
            Runner.prepare_with(module, settings, "on_receive/#{index}", %{pipeline_name: "x"})
          end),
        on_send: []
      }
    end

    @transform {ReactiveProxy.Plugins.Transform,
                %{
                  "direction" => "request",
                  "actions" => [%{"action" => "append", "value" => "!"}]
                }}

    test "with a Validate step: the phase runs without the body and the exchange stops" do
      validate = {Validate, %{"direction" => "request", "schema" => @schema}}
      pipelines = [pipeline([@transform, validate])]

      assert Runner.requires_body?(pipelines, :request_body)

      assert {:unchanged, [[transform, failed]], exchange} =
               BodyRewrite.unheld(pipelines, :request, "over the cap")

      assert transform.outcome == :skipped
      assert transform.summary.reason == "over the cap"
      assert failed.outcome == :failed
      assert failed.error_type == "validation"
      assert %{status: :error} = Runner.stop(exchange)
    end

    test "without one: skipped as before" do
      pipelines = [pipeline([@transform])]
      refute Runner.requires_body?(pipelines, :request_body)
      assert {:skip, "over the cap"} = BodyRewrite.unheld(pipelines, :request, "over the cap")
    end

    test "rewrite/7 on a coding it cannot decode reaches the Validate step" do
      validate = {Validate, %{"direction" => "request", "schema" => @schema}}
      pipelines = [pipeline([validate])]

      assert {:unchanged, [[%{outcome: :failed}]], exchange} =
               BodyRewrite.rewrite(
                 "x",
                 "compress",
                 1_000,
                 pipelines,
                 :request,
                 nil,
                 Runner.exchange(nil)
               )

      assert %{status: :error} = Runner.stop(exchange)
    end
  end
end
