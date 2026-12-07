defmodule Alternera.Plugins.FailTargetTest do
  @moduledoc """
  A Fail step's `error_target` (spec 065 S2): a template naming what in
  the request the error is about. It resolves with plain variables only,
  an empty result is no target, and it is the error's `error.target`,
  readable as a template, a location and a condition, kept on the
  recorded error, and the OData `target` of the answer the client gets
  when nothing answers it.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Plugins.Fail

  @request %{
    method: "GET",
    host: "h",
    url: "http://h/orders",
    path: "/orders",
    headers: %{},
    id: "exch-1"
  }

  defp pipeline(sections) do
    %{id: "p", name: "p", tenant_id: "t", priority: 100}
    |> Map.merge(
      Runner.prepare(Map.put(sections, :continue, false), %{
        tenant_id: "t",
        pipeline_id: "p",
        pipeline_name: "p"
      })
    )
  end

  defp cascade(pipeline, request \\ @request) do
    {request, one, _continue?} = Runner.cascade_step(pipeline, request)
    {request, _applied} = Runner.finish_cascade(request, [one])
    request.pipeline_result
  end

  defp fail(extra),
    do: %{
      "id" => "check",
      "plugin" => "fail",
      "settings" =>
        Map.merge(
          %{"type" => "bad_request", "message" => "q is required", "status" => 400},
          extra
        )
    }

  defp respond(body_or_settings) do
    settings =
      if is_map(body_or_settings),
        do: body_or_settings,
        else: %{"body" => body_or_settings}

    %{
      "plugin" => "respond",
      "settings" => Map.merge(%{"status" => 200, "content_type" => "text/plain"}, settings)
    }
  end

  describe "settings" do
    test "error_target is a template of at most 256 bytes" do
      assert {:ok, %{target: "${var.missing}"}} =
               Fail.init(%{"type" => "bad_request", "error_target" => "${var.missing}"})

      assert {:ok, %{target: nil}} = Fail.init(%{"error_target" => ""})
      assert {:ok, %{target: nil}} = Fail.init(%{})

      assert {:error, [message]} = Fail.init(%{"error_target" => String.duplicate("x", 257)})
      assert message == "error_target must be text of at most 256 bytes"

      assert {:error, [_message]} = Fail.init(%{"error_target" => 7})

      # An empty message is a message, a default none.
      assert {:ok, %{message: {:template, ""}}} = Fail.init(%{"message" => ""})
      assert {:ok, %{message: "failed on purpose"}} = Fail.init(%{})

      # A status stored as a string of digits is its number.
      assert {:ok, %{status: 404}} = Fail.init(%{"status" => "404"})
    end

    test "the save-time checks see it as a template, as they see the message" do
      assert Fail.templates(%{"message" => "m ${path}", "error_target" => "${var.f}"}) == [
               {"m ${path}", :plain},
               {"${var.f}", :plain}
             ]

      assert Fail.templates(%{"error_target" => "q"}) == [{"q", :plain}]
    end
  end

  describe "the error" do
    test "the target resolves, reaches On error as ${error.target}, and is recorded" do
      result =
        cascade(
          pipeline(%{
            on_receive: [fail(%{"error_target" => "${path}"})],
            on_error: [respond("${error.type}|${error.target}")]
          })
        )

      assert %{status: :respond, answer: %{body: "bad_request|/orders"}, error: error} = result
      assert error.target == "/orders"
      assert Error.summary(error).target == "/orders"
      assert Error.to_map(error)["target"] == "/orders"
    end

    test "the error location and an error condition read it" do
      is_q = %{"type" => "error", "name" => "target", "operator" => "equals", "value" => "q"}

      on_error = [
        %{
          "id" => "pick",
          "type" => "choice",
          "branches" => [
            %{
              "when" => [is_q],
              "steps" => [respond(%{"body_from" => %{"in" => "error", "name" => "target"}})]
            }
          ],
          "otherwise" => [respond("other")]
        }
      ]

      assert %{answer: %{body: "q"}} =
               cascade(
                 pipeline(%{on_receive: [fail(%{"error_target" => "q"})], on_error: on_error})
               )

      assert %{answer: %{body: "other"}} =
               cascade(
                 pipeline(%{on_receive: [fail(%{"error_target" => "z"})], on_error: on_error})
               )
    end

    test "a resolved target is cut as the answer cuts it, for the record too" do
      result =
        cascade(pipeline(%{on_receive: [fail(%{"error_target" => "${path}${path}"})]}))

      assert result.error.target == "/orders/orders"

      long = "/" <> String.duplicate("t", 400)

      result =
        cascade(pipeline(%{on_receive: [fail(%{"error_target" => "${path}"})]}), %{
          @request
          | path: long,
            url: "http://h" <> long
        })

      assert byte_size(result.error.target) == 256
      assert String.ends_with?(result.error.target, "…")
    end

    test "an empty result is no target" do
      result =
        cascade(pipeline(%{on_receive: [fail(%{"error_target" => "${var.nothing}"})]}))

      assert %{status: :error, error: %Error{target: nil}} = result
      refute Map.has_key?(Error.summary(result.error), :target)
    end

    test "a secret reference does not resolve in it" do
      result =
        cascade(pipeline(%{on_receive: [fail(%{"error_target" => "{{secret.KEY}}"})]}))

      # It resolves to nothing, so there is no target.
      assert %{status: :error, error: %Error{target: nil}} = result
    end

    test "unanswered, it is the answer's OData target (examples.md §6)" do
      result =
        cascade(
          pipeline(%{
            on_receive: [fail(%{"error_target" => "${path}"})]
          })
        )

      assert %{status: :error, fail_closed_answer: answer} = result
      assert answer.status == 400

      assert answer.body ==
               ~s({"error":{"code":"bad_request","message":"q is required","target":"/orders","innererror":{"request_id":"exch-1"}}})
    end
  end

  describe "the answer" do
    test "a target is cut at 256 bytes, at every level" do
      error =
        Error.new("bad_request", "m",
          status: 400,
          target: String.duplicate("t", 300),
          step: %{"plugin" => "fail"}
        )

      for level <- ErrorAnswer.levels() do
        %{"error" => %{"target" => target}} =
          error
          |> ErrorAnswer.build(level, "id", "application/json")
          |> Map.get(:body)
          |> Jason.decode!()

        assert byte_size(target) == 256
        assert String.ends_with?(target, "…")
      end
    end

    test "XML carries it after the message" do
      error =
        Error.new("bad_request", "m",
          status: 400,
          target: "q",
          on_purpose: true,
          step: %{"plugin" => "fail"}
        )

      assert ErrorAnswer.build(error, :none, "id", "application/xml").body =~
               "<message>m</message><target>q</target><innererror>"
    end
  end
end
