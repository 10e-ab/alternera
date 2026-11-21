defmodule AlterneraProxy.Pipelines.PreviewWayOutTest do
  @moduledoc """
  The preview's way out (`Preview.run/3`'s `:outer`): the pipelines
  outside the previewed one run their response side on what it sends back,
  from the innermost outward, over the cascade as traffic runs it; the
  result's `way_out` lists their outcomes and sets the response this
  pipeline sent beside the one the client gets. The body they run on is
  the one this pipeline's own response side saw (its sample while
  sampling), held as the codecs hold it, so a refusing pipeline's limit
  refuses it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  defp exchange(attrs \\ %{}) do
    Map.merge(
      %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: @tenant,
        method: "GET",
        url: "https://api.example.com/orders",
        request_headers: %{"accept" => "application/json"},
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true})
      },
      attrs
    )
  end

  defp pipeline(id, response_steps, attrs \\ %{}) do
    Map.merge(
      %{id: id, name: id, tenant_id: @tenant, host_pattern: "api.example.com", conditions: []},
      PipelineFactory.sections_from(PipelineFactory.side_steps("response", response_steps))
    )
    |> Map.merge(attrs)
  end

  defp set_header(name, value), do: %{"type" => "headers", "set" => %{name => value}}
  @append %{"type" => "body", "action" => "append", "value" => "!"}

  defp run(own, outer, exchange, opts \\ []),
    do:
      Preview.run(
        own,
        exchange,
        Keyword.merge([body_transformations_enabled: true, body_cap: 1_000, outer: outer], opts)
      )

  test "the outer pipelines run after this one, from the innermost outward" do
    own = pipeline("own", [set_header("x-own", "1")])
    outermost = pipeline("outermost", [set_header("x-outer", "outermost")])
    inner = pipeline("inner", [set_header("x-outer", "inner")])

    result = run(own, [outermost, inner], exchange())

    assert Enum.map(result.way_out.pipelines, & &1.id) == ["inner", "outermost"]
    assert [%{outcome: :applied}] = hd(result.way_out.pipelines).outcomes
    # What this pipeline sent, as the Response section shows it.
    assert result.way_out.response.before == result.response.after
    refute Map.has_key?(result.way_out.response.before.headers, "x-outer")
    # The outermost one runs last, so its value is what the client gets.
    assert result.way_out.response.after.headers["x-outer"] == "outermost"
    assert result.way_out.response.after.headers["x-own"] == "1"
  end

  test "no outer pipelines, a disabled one only: no way out" do
    own = pipeline("own", [])
    assert run(own, [], exchange()).way_out == nil

    disabled = pipeline("off", [set_header("x-off", "1")], %{enabled: false})
    assert run(own, [disabled], exchange()).way_out == nil
  end

  test "while sampling, the outer body steps run on the sample this pipeline saw" do
    items = Enum.map_join(1..8_000, ",", &~s({"n":#{&1}}))
    body = ~s({"items":[#{items}]})
    own = pipeline("own", [])
    outer = pipeline("outer", [@append])

    result =
      run(own, [outer], exchange(%{response_text_body: body}),
        body_cap: 1_000_000,
        sample: %{max_items: 2, max_bytes: 100_000}
      )

    assert byte_size(result.way_out.body.before) < byte_size(body)
    assert result.way_out.body.after == result.way_out.body.before <> "!"
  end

  test "over a refusing outer pipeline's limit the body is refused: the client gets a 502" do
    own = pipeline("own", [])
    outer = pipeline("outer", [@append], %{body_max_bytes: 100})
    big = exchange(%{response_text_body: String.duplicate("a", 200)})

    result = run(own, [outer], big, body_cap: 10)

    assert %{status: :error, error: %{type: "body_too_large"}} = result.way_out.stop
    assert result.way_out.response.after.status == 502
    assert [%{outcome: :failed}] = hd(result.way_out.pipelines).body_outcomes
  end

  test "over the tenant's cap a refusing outer pipeline's body step fails body_too_large" do
    own = pipeline("own", [])
    outer = pipeline("outer", [@append])
    big = exchange(%{response_text_body: String.duplicate("a", 200)})

    result = run(own, [outer], big, body_cap: 10)

    assert %{status: :error, error: %{type: "body_too_large"}} = result.way_out.stop
    assert result.way_out.response.after.status == 502
  end

  test "over the tenant's cap a bypassing outer pipeline lets the body go on as it came" do
    own = pipeline("own", [])
    outer = pipeline("outer", [@append], %{over_limit: "bypass"})
    big = exchange(%{response_text_body: String.duplicate("a", 200)})

    result = run(own, [outer], big, body_cap: 10)

    assert result.way_out.stop == nil
    assert result.way_out.body.after == result.way_out.body.before
    refute result.way_out.body.changed?
  end

  # The whole chain as the codecs run it (`BodyRewrite.run_opts/2`): a
  # Warn pipeline raises the hold past the exchange's number, and every
  # other pipeline in the cascade still meets the number as a refusal.
  describe "a hold raised by a Warn pipeline on the way out" do
    @prepend %{"type" => "body", "action" => "prepend", "value" => ">"}
    # Leaves the body as it was, so only the number can refuse it.
    @same %{"type" => "body", "action" => "append", "value" => ""}

    test "the Warn pipeline runs its steps; a refusing one past the number fails, 502" do
      own = pipeline("own", [])
      warns = pipeline("warns", [@prepend], %{body_max_bytes: 10, over_limit: "warn"})
      refuses = pipeline("refuses", [@same], %{body_max_bytes: 30})
      big = exchange(%{response_text_body: String.duplicate("a", 50)})

      result = run(own, [refuses, warns], big, body_cap: 20)

      assert Enum.map(result.way_out.pipelines, & &1.id) == ["warns", "refuses"]
      [warned, refused] = result.way_out.pipelines
      assert [%{outcome: :applied}] = warned.body_outcomes
      assert [%{outcome: :failed, error_type: "body_too_large"}] = refused.body_outcomes
      assert %{status: :error, error: %{type: "body_too_large"}} = result.way_out.stop
      assert result.way_out.response.after.status == 502
    end

    test "within the number every pipeline runs its steps" do
      own = pipeline("own", [])
      warns = pipeline("warns", [@prepend], %{body_max_bytes: 10, over_limit: "warn"})
      refuses = pipeline("refuses", [@append], %{body_max_bytes: 30})
      small = exchange(%{response_text_body: String.duplicate("a", 25)})

      result = run(own, [refuses, warns], small, body_cap: 20)

      assert result.way_out.stop == nil
      assert result.way_out.body.after == ">" <> String.duplicate("a", 25) <> "!"
    end
  end

  # A body traffic would not hold for the outer pipelines' body steps is
  # refused or skipped as the codecs do it (`BodyRewrite.unheld/5`), by
  # each pipeline's own `over_limit`.
  describe "a body not held on the way out" do
    @answer %{
      "plugin" => "respond",
      "settings" => %{"status" => 503, "body" => "${error.type}", "content_type" => "text/plain"}
    }

    test "transformations off: a refusing outer pipeline fails body_unavailable, On error answers" do
      own = pipeline("own", [])
      outer = pipeline("outer", [@append], %{on_error: [@answer]})

      result = run(own, [outer], exchange(), body_transformations_enabled: false)

      assert %{status: :respond, error: %{type: "body_unavailable"}} = result.way_out.stop
      assert result.way_out.response.after.status == 503
      assert result.way_out.body.after == "body_unavailable"

      assert [%{outcome: :failed, error_type: "body_unavailable"} | _] =
               hd(result.way_out.pipelines).body_outcomes
    end

    test "transformations off: a bypassing outer pipeline's body step is skipped" do
      own = pipeline("own", [])
      outer = pipeline("outer", [@append], %{over_limit: "bypass"})

      result = run(own, [outer], exchange(), body_transformations_enabled: false)

      assert result.way_out.stop == nil
      assert result.way_out.response.after.status == 200

      assert [%{outcome: :skipped, summary: %{reason: reason}}] =
               hd(result.way_out.pipelines).body_outcomes

      assert reason =~ "body transformations are off"
    end

    test "a recorded 206 is not held: a refusing outer pipeline fails body_unavailable" do
      own = pipeline("own", [])
      outer = pipeline("outer", [@append])

      partial =
        exchange(%{
          status_code: 206,
          response_headers: %{
            "content-type" => "application/json",
            "content-range" => "bytes 0-10/100"
          }
        })

      result = run(own, [outer], partial)

      assert %{status: :error, error: %{type: "body_unavailable"}} = result.way_out.stop
      assert result.way_out.response.after.status == 502

      assert [%{outcome: :failed, error_type: "body_unavailable"}] =
               hd(result.way_out.pipelines).body_outcomes
    end
  end

  test "a Continue on the way out is one line, and a step lists only what it changed" do
    own = pipeline("own", [])

    script = fn id, source, var ->
      %{
        "id" => id,
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => source,
          "target" => %{"in" => "vars", "name" => var}
        }
      }
    end

    wrapper = %{
      id: "wrapper",
      name: "wrapper",
      tenant_id: @tenant,
      host_pattern: "api.example.com",
      conditions: [],
      before: [],
      implementation: [%{"id" => "continue", "type" => "continue"}],
      after: [script.("mark", "return 'out'", "visit")],
      on_error: []
    }

    result =
      run(own, [wrapper], exchange(), inputs: %{start: %{"request_id" => "r-1"}})

    [entry] = result.way_out.pipelines
    [continue, mark] = entry.outcomes

    assert continue.summary == %{}
    refute Map.has_key?(continue, :outputs)
    refute Map.has_key?(continue, :vars)
    # `request_id` came in unchanged: only the variable the step wrote.
    assert mark.vars == %{"visit" => "out"}
  end

  test "the way out's body carries its content type, so the diff can format it" do
    own = pipeline("own", [])
    outer = pipeline("outer", [@append])

    result = run(own, [outer], exchange())

    assert result.way_out.body.content_type == "application/json"
  end
end
