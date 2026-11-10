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
