defmodule Alternera.Plugins.ValidateTest do
  @moduledoc """
  The Validate JSON plugin (FR-091): a body checked against a JSON Schema, a
  `validation` failure (400 on the request, 502 on the response) that
  names where it failed and never a value from the body, and a body that
  must be held: when the proxy could not hold it the step fails instead
  of being skipped.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Validate
  alias Alternera.Proxy.Streaming.BodyRewrite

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

  # A step as the runner prepares one, run in its body phase the way the
  # runner runs it (`Plugin.CallAdapter`): the body goes in through the view.
  defp step!(settings), do: PluginTest.step!(Validate, Map.put_new(settings, "schema", @schema))

  defp check(body, settings \\ %{"direction" => "request"}, context \\ %{}) do
    step = step!(settings)
    phase = if settings["direction"] == "response", do: :response_body, else: :request_body
    side = if phase == :request_body, do: :request, else: :response
    context = PluginTest.context(Map.merge(%{phase: phase, side: side}, context))
    PluginTest.run_step(step, phase, body, context)
  end

  describe "init/1" do
    test "takes a schema and the direction its section gives" do
      assert %{direction: :request, schema: @schema} = init!()
      assert %{direction: :response} = init!("response")
    end

    test "refuses a missing, non-object, invalid or oversized schema, and unknown keys" do
      assert {:error, [message]} = Validate.init(%{"direction" => "request"})
      assert message == "schema or schemas is required"

      assert {:error, [message]} = Validate.init(%{"direction" => "request", "schema" => "x"})
      assert message == "schema must be an object"

      assert {:error, [message]} =
               Validate.init(%{"direction" => "request", "schema" => %{"type" => "nope"}})

      assert message =~ "not valid"

      big = %{"description" => String.duplicate("d", 300_000)}
      assert {:error, [message]} = Validate.init(%{"direction" => "request", "schema" => big})
      assert message =~ "over 262144"

      assert {:error, [message]} =
               Validate.init(%{"direction" => "request", "schema" => @schema, "extra" => 1})

      assert message == "extra is not a setting"
    end

    test "a schema that is not JSON is refused, not raised" do
      for schema <- [%{"title" => <<0xFF, 0xFE>>}, %{"x" => {:tuple}}] do
        assert {:error, [message]} =
                 Validate.init(%{"direction" => "request", "schema" => schema})

        assert message =~ "the schema is not JSON"
      end
    end

    test "the body phase of its direction, and the body is required" do
      for {direction, phase} <- [{"request", :request_body}, {"response", :response_body}] do
        settings = %{"direction" => direction, "schema" => @schema}
        extras = CallAdapter.extras(Validate, settings)
        assert CallAdapter.requirements(Validate, init!(direction), extras) == [phase]
        assert CallAdapter.flag(Validate, :body_required?, init!(direction), extras)
        refute CallAdapter.flag(Validate, :stoppable?, init!(direction), extras)
      end
    end
  end

  describe "the body phase" do
    test "a matching body passes, unchanged" do
      body = ~s({"texts": ["a", "b"]})

      assert {:ok, ^body, %{validated: true}, %{values: %{"valid" => true, "errors" => []}}} =
               check(body)
    end

    test "a body that does not match fails validation, naming where and never the value" do
      body = ~s({"texts": ["fine", {"secret": "do-not-leak"}]})

      assert {:error, "validation", message, %{status: 400}} = check(body)
      assert message =~ "the request body does not match the schema"
      assert message =~ "$.texts[1]: type must be string"
      refute message =~ "do-not-leak"
    end

    test "a missing required property is named" do
      assert {:error, "validation", message, %{status: 400}} = check("{}")
      assert message =~ "$: missing texts"
    end

    test "a response body failing is the upstream's: 502" do
      assert {:error, "validation", _message, %{status: 502}} =
               check("[]", %{"direction" => "response"})
    end

    test "a body that is not JSON fails validation" do
      assert {:error, "validation", "the request body is not JSON", %{status: 400}} =
               check("not json")
    end

    # stdlib's decoder makes a bignum of any integer literal and raises
    # system_limit past about 1.26 million digits: a step error, not the
    # client's "not JSON", and 0.13 s of CPU per MiB of digits before that.
    test "a number literal too long to be meant is not JSON, refused at once" do
      body = ~s({"texts": [], "n": ) <> String.duplicate("9", 1_300_000) <> "}"

      {us, result} = :timer.tc(fn -> check(body) end)

      assert {:error, "validation", "the request body is not JSON", %{status: 400}} = result
      assert us < 100_000, "took #{div(us, 1000)} ms"

      assert {:ok, _, %{validated: true}, _} =
               check(~s({"texts": ["a"], "n": 12345678901234567890, "f": 1.5e10}))
    end

    test "a body the proxy did not hold fails with the reason, 502: not the client's fault" do
      context = %{unheld: "body transformations are off for this tenant"}

      assert {:error, "validation", message, %{status: 502}} =
               check("", %{"direction" => "request"}, context)

      assert message ==
               "the request body could not be checked: body transformations are off for this tenant"
    end

    test "a request sent without a body fails, saying it has none" do
      context = %{unheld: "request has no body", body_absent?: true}

      assert {:error, "validation", "the request has no body for the schema to check",
              %{status: 400}} = check("", %{"direction" => "request"}, context)
    end

    test "a body the step cannot read is named and logged, not called not JSON" do
      # The test env runs at `level: :none`; a module level lets it through.
      Logger.put_module_level(Validate, :error)
      on_exit(fn -> Logger.delete_module_level(Validate) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, "validation", message, %{status: 502}} = check(nil)
          assert message == "the request body could not be read: the request body is not held"
        end)

      assert log =~ "Validate could not read the request body: the request body is not held"
    end

    test "the message stays within 2000 bytes" do
      schema = %{"type" => "array", "items" => %{"type" => "string"}}
      body = Jason.encode!(Enum.to_list(1..500))

      assert {:error, "validation", message, %{status: 400}} =
               check(body, %{"direction" => "request", "schema" => schema})

      assert byte_size(message) <= 2_000
      assert message =~ "more)"
    end
  end

  describe "a body the codec could not hold" do
    defp pipeline(steps, over_limit \\ "refuse") do
      %{
        id: "p",
        name: "x",
        tenant_id: nil,
        over_limit: over_limit,
        on_receive:
          steps
          |> Enum.with_index()
          |> Enum.map(fn {{module, settings}, index} ->
            Runner.prepare_with(module, settings, "on_receive/#{index}", %{pipeline_name: "x"})
          end),
        on_send: []
      }
    end

    @transform {Alternera.Plugins.Transform,
                %{
                  "direction" => "request",
                  "actions" => [%{"action" => "append", "value" => "!"}]
                }}

    test "with Bypass and a Validate step: the phase runs without the body and the exchange stops" do
      validate = {Validate, %{"direction" => "request", "schema" => @schema}}
      pipelines = [pipeline([@transform, validate], "bypass")]

      assert Runner.requires_body?(pipelines, :request_body)

      assert {:unchanged, [[transform, failed]], exchange} =
               BodyRewrite.unheld(pipelines, :request, "body over the cap")

      assert transform.outcome == :skipped
      assert transform.summary.reason == "body over the cap"
      assert failed.outcome == :failed
      assert failed.error_type == "validation"
      assert failed.error == "the request body could not be checked: body over the cap"
      assert %{status: :error} = Runner.stop(exchange)
    end

    test "with Bypass and without one: skipped as before" do
      pipelines = [pipeline([@transform], "bypass")]
      refute Runner.requires_body?(pipelines, :request_body)

      assert {:skip, "body over the cap"} =
               BodyRewrite.unheld(pipelines, :request, "body over the cap")
    end

    test "with Refuse: the first body step fails body_too_large before the Validate runs" do
      validate = {Validate, %{"direction" => "request", "schema" => @schema}}
      pipelines = [pipeline([@transform, validate])]

      assert {:unchanged, [[failed]], exchange} =
               BodyRewrite.unheld(pipelines, :request, "body over the cap")

      assert failed.error_type == "body_too_large"
      assert %{status: :error, error: %{status: 413}} = Runner.stop(exchange)
    end

    test "a request without a body is not refused: the Validate still fails validation" do
      validate = {Validate, %{"direction" => "request", "schema" => @schema}}
      pipelines = [pipeline([@transform, validate])]

      assert {:unchanged, [[transform, failed]], _exchange} =
               BodyRewrite.unheld(pipelines, :request, "request has no body")

      assert transform.outcome == :skipped
      assert failed.error_type == "validation"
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

  describe "outputs" do
    defp rows(on_invalid) do
      %{
        "direction" => "request",
        "on_invalid" => on_invalid,
        "targets" => [
          %{"output" => "valid", "to" => %{"in" => "vars", "name" => "ok"}},
          %{"output" => "errors", "to" => %{"in" => "vars", "name" => "problems"}}
        ]
      }
    end

    test "registers valid and errors; on_invalid is fail or continue" do
      assert [%{name: "valid"}, %{name: "errors"}] = Validate.outputs()
      assert %{on_invalid: :fail, targets: []} = init!()

      assert {:ok, %{on_invalid: :continue}} =
               Validate.init(Map.put(rows("continue"), "schema", @schema))

      assert {:error, ["on_invalid must be fail or continue"]} =
               Validate.init(%{
                 "direction" => "request",
                 "schema" => @schema,
                 "on_invalid" => "maybe"
               })
    end

    test "a match writes valid true and no errors" do
      body = ~s({"texts": ["a"]})

      assert {:ok, ^body, %{validated: true}, %{writes: writes}} =
               check(body, rows("continue"))

      assert [{%{name: "ok"}, true}, {%{name: "problems"}, []}] = writes
    end

    test "continue: a mismatch is a result, written, never naming a value" do
      body = ~s({"texts": ["fine", {"secret": "do-not-leak"}]})

      assert {:ok, ^body, %{validated: false, errors: 1}, %{writes: writes}} =
               check(body, rows("continue"))

      assert [{_, false}, {_, [%{"path" => "$.texts[1]", "message" => message}]}] = writes
      assert message =~ "type must be string"
      refute inspect(writes) =~ "do-not-leak"
    end

    test "continue: a body that is not JSON or not held is a mismatch with the reason" do
      assert {:ok, _, _,
              %{writes: [{_, false}, {_, [%{"message" => "the request body is not JSON"}]}]}} =
               check("nope", rows("continue"))

      assert {:ok, _, _, %{writes: [{_, false}, {_, [%{"message" => message}]}]}} =
               check("{}", rows("continue"), %{unheld: "over the cap"})

      assert message =~ "could not be checked: over the cap"
    end

    test "fail: the step fails and its rows' values ride on the error" do
      assert {:error, "validation", _message, %{status: 400, outputs: outputs}} =
               check("{}", rows("fail"))

      assert %{"ok" => false, "problems" => [%{"path" => "$", "message" => "missing texts"}]} =
               outputs
    end

    test "run by the runner, the outputs are the step's, with no rows" do
      step =
        Validate
        |> Runner.prepare_with(
          %{"direction" => "request", "schema" => @schema, "on_invalid" => "continue"},
          "on_receive/0",
          %{pipeline_name: "x"}
        )
        |> Map.put(:id, "v")

      pipeline = %{id: "p", name: "x", tenant_id: nil, on_receive: [step], on_send: []}
      result = Runner.run_body([pipeline], :request_body, "{}")

      assert [[%{outcome: :applied, outputs: outputs}]] = result.outcomes

      assert %{"valid" => false, "errors" => [%{"path" => "$", "message" => "missing texts"}]} =
               outputs
    end

    test "errors are capped, with a last entry counting the rest" do
      schema = %{"type" => "array", "items" => %{"type" => "string"}}

      settings = %{
        "direction" => "request",
        "schema" => schema,
        "on_invalid" => "continue",
        "targets" => [%{"output" => "errors", "to" => %{"in" => "vars", "name" => "e"}}]
      }

      body = Jason.encode!(Enum.to_list(1..60))
      assert {:ok, _, _, %{writes: [{_, errors}]}} = check(body, settings)
      assert length(errors) == 51
      assert List.last(errors) == %{"path" => "", "message" => "… and 10 more"}
    end
  end
end
