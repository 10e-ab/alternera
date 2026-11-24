defmodule AlterneraProxyWeb.Components.RecordedCallerDetailsTest do
  @moduledoc """
  Who the caller was (`Proxy.RecordedCaller`) in an HTTP exchange's details
  and a pipeline execution's (`RecordedCallerFields.caller_fields/1`), and
  the execution details' collapsible groups, each remembered per browser.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.HttpExchangeComponents
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.Components.RecordedCallerFields

  @key "user:0192f3a0-0000-7000-8000-000000000001"
  @plan_id "0192f3a0-0000-7000-8000-0000000000bb"

  defp exchange(extra) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        method: "GET",
        url: "https://shop.example/orders",
        status_code: 200,
        response_time_us: 1_000,
        response_text_body: "ok"
      },
      extra
    )
  end

  defp execution(extra) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        tenant_id: Ecto.UUID.generate(),
        pipeline_id: Ecto.UUID.generate(),
        pipeline: nil,
        exchange_id: Ecto.UUID.generate(),
        request_id: "req-1",
        method: "GET",
        original_url: "https://shop.example/orders",
        transformed_url: "https://shop.example/orders",
        conditions_matched: true,
        success: true,
        error_message: nil,
        execution_time_us: 1_500,
        reductions: 4_200,
        summary: %{},
        inserted_at: DateTime.utc_now()
      },
      extra
    )
  end

  describe "an exchange's details" do
    test "name the caller, its key and its plan" do
      html =
        render_component(&HttpExchangeComponents.http_exchange_details/1,
          exchange:
            exchange(%{
              caller_key: @key,
              caller_name: "Partner A",
              usage_plan_id: @plan_id,
              usage_plan_name: "Gold partners"
            })
        )

      text = html |> LazyHTML.from_fragment() |> LazyHTML.text()
      assert text =~ "Caller"
      assert text =~ "Partner A"
      assert text =~ "Caller Key"
      assert text =~ @key
      assert text =~ "Usage Plan"
      assert text =~ "Gold partners"
    end

    test "a request that did not sign in shows only the plan it was counted against" do
      html =
        render_component(&HttpExchangeComponents.http_exchange_details/1,
          exchange:
            exchange(%{usage_plan_id: @plan_id, usage_plan_name: nil, usage_plan_deleted: true})
        )

      text = html |> LazyHTML.from_fragment() |> LazyHTML.text()
      refute text =~ "Caller Key"
      assert text =~ "(deleted plan)"
    end
  end

  describe "an execution's details" do
    test "come in collapsible groups, each remembered per browser" do
      execution = execution(%{caller_key: @key, caller_name: "Partner A"})

      doc =
        render_component(&PipelineExecutionComponents.pipeline_execution_details/1,
          execution: execution
        )
        |> LazyHTML.from_fragment()

      for {group, key} <- [
            {"summary", "execution-details-summary"},
            {"pipeline", "execution-details-pipeline"},
            {"caller", "execution-details-caller"},
            {"timing", "execution-details-timing"},
            {"ids", "execution-details-ids"}
          ] do
        toggle = LazyHTML.query(doc, "#execution-#{group}-#{execution.id}-toggle")
        assert LazyHTML.attribute(toggle, "data-remember") == [key]
        assert LazyHTML.attribute(toggle, "phx-hook") == ["RememberCollapse"]
      end

      caller =
        doc |> LazyHTML.query("#execution-caller-#{execution.id}-content") |> LazyHTML.text()

      assert caller =~ "Partner A"
      assert caller =~ @key
    end

    # Two executions expanded on one page each keep their own Step Reductions:
    # a shared id made LiveView patch one panel's count into the other's and
    # left the first blank.
    test "give each execution's Step Reductions an id of its own, marked when work ran outside" do
      inside = execution(%{reductions: 4_200})

      outside =
        execution(%{reductions: 8_711, outside_us: 198_000, outside_kinds: ["Camel host"]})

      doc =
        [inside, outside]
        |> Enum.map_join(fn execution ->
          render_component(&PipelineExecutionComponents.pipeline_execution_details/1,
            execution: execution
          )
        end)
        |> LazyHTML.from_fragment()

      inside_span = LazyHTML.query(doc, "#execution-detail-reductions-#{inside.id}")
      outside_span = LazyHTML.query(doc, "#execution-detail-reductions-#{outside.id}")

      assert LazyHTML.text(inside_span) =~ "4,200"
      assert LazyHTML.text(outside_span) =~ "8,711"
      assert Enum.empty?(LazyHTML.query(inside_span, "[data-outside-mark]"))

      assert [title] =
               outside_span
               |> LazyHTML.query("[data-outside-mark]")
               |> LazyHTML.attribute("title")

      assert title =~ "Camel host"

      ids = doc |> LazyHTML.query("[id]") |> LazyHTML.attribute("id")
      assert ids -- Enum.uniq(ids) == []
    end

    test "have no Caller group for an execution with no caller or plan" do
      execution = execution(%{})

      doc =
        render_component(&PipelineExecutionComponents.pipeline_execution_details/1,
          execution: execution
        )
        |> LazyHTML.from_fragment()

      assert Enum.empty?(LazyHTML.query(doc, "#execution-caller-#{execution.id}-content"))
      refute Enum.empty?(LazyHTML.query(doc, "#execution-ids-#{execution.id}-content"))
    end
  end

  test "labels: the name, else the key; the plan's name, else deleted or unavailable" do
    assert RecordedCallerFields.caller_label(%{caller_name: nil, caller_key: @key}) == @key
    assert RecordedCallerFields.caller_label(%{caller_name: "", caller_key: nil}) == nil
    assert RecordedCallerFields.plan_label(%{usage_plan_id: nil}) == nil

    assert RecordedCallerFields.plan_label(%{
             usage_plan_id: @plan_id,
             usage_plan_name: nil,
             usage_plan_deleted: true
           }) == "(deleted plan)"

    assert RecordedCallerFields.plan_label(%{usage_plan_id: @plan_id, usage_plan_name: nil}) ==
             "(plan unavailable)"
  end
end
