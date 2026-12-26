defmodule Alternera.Testing.FlowDiffTest do
  use ExUnit.Case, async: true

  alias Alternera.Testing.FlowDiff

  @start ~U[2026-12-22 14:03:11.000000Z]
  @marker Alternera.DataRedactor.redacted_value()

  # The `POST /api/orders` flow of the design's mock-up.
  defp old_flow do
    %{
      inbound:
        inbound(%{orderId: "A-88213", status: "CREATED", total: 1249.0}, "application/json"),
      calls: [
        call("GET", "https://crm.internal/customers/5512", nil, 0, 38),
        call("GET", "https://stock.internal/items?sku=KB-204", nil, 40, 61),
        call("GET", "https://erp.internal/prices/KB-204", nil, 110, 44),
        call("POST", "https://erp.internal/orders", order(%{currency: "EUR"}), 160, 187),
        call("POST", "https://mail.internal/send", %{to: "a@b.test"}, 350, 23)
      ]
    }
  end

  # `currency` is not sent, and nobody calls the mail service.
  defp new_flow do
    calls = old_flow().calls

    %{
      inbound:
        inbound(
          %{orderId: "A-00001", status: "created", total: 1249.0},
          "application/json; charset=utf-8"
        ),
      calls:
        Enum.take(calls, 3) ++
          [call("POST", "https://erp.internal/orders", order(%{}), 160, 187)]
    }
  end

  defp order(more),
    do: Map.merge(%{customer: 5512, sku: "KB-204", quantity: 2, unitPrice: 624.5}, more)

  defp inbound(json, content_type) do
    %{
      method: "POST",
      url: "https://api.itab.test/api/orders",
      status_code: 201,
      response_headers: %{"Content-Type" => content_type, "Date" => inspect(json)},
      response_content_type: content_type,
      response_text_body: Jason.encode!(json)
    }
  end

  defp call(method, url, json, at_ms, took_ms) do
    %{
      method: method,
      url: url,
      request_headers: %{},
      request_text_body: json && Jason.encode!(json),
      request_content_type: json && "application/json",
      requested_at: DateTime.add(@start, at_ms, :millisecond),
      response_time_us: took_ms * 1_000
    }
  end

  defp keys(diff), do: Enum.map(diff.differences, & &1.key)
  defp put_answer(flow, attrs), do: %{flow | inbound: Map.merge(flow.inbound, attrs)}

  test "the order flow: one changed call, one missing call, and the answer" do
    rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.orderId"}]}}
    diff = FlowDiff.diff(old_flow(), new_flow(), rules: rules)

    assert diff.result == :different
    assert diff.order == nil

    assert keys(diff) == [
             "answer|header|content-type|changed",
             "answer|body|$.orderId|changed",
             "answer|body|$.status|changed",
             "POST erp.internal/orders|body|$.currency|removed",
             "call|POST mail.internal/send|removed"
           ]

    assert Enum.map(diff.answer.differences, & &1.ignored?) == [false, true, false]
    assert Enum.map(diff.calls, & &1.result) == [:same, :same, :same, :different, :different]

    assert Enum.map(diff.calls, & &1.match) ==
             [:same_content, :same_content, :same_content, :closest, :missing]

    assert [%{old: "EUR", new: nil}] = Enum.at(diff.calls, 3).differences
    assert %{old: %{url: "https://mail.internal/send"}, new: nil} = List.last(diff.calls)
  end

  test "a flow is the same as itself, and as a struct with other fields" do
    flow = Map.merge(old_flow(), %{ambiguous?: false, complete?: true, nested: []})
    assert %{result: :same, differences: [], not_comparable: []} = FlowDiff.diff(old_flow(), flow)
  end

  test "an extra call" do
    diff = FlowDiff.diff(new_flow(), %{new_flow() | calls: old_flow().calls})
    assert "call|POST mail.internal/send|added" in keys(diff)
  end

  test "the same difference has one key for every id" do
    key = fn id ->
      url = "https://crm.internal/customers/#{id}"
      old = %{old_flow() | calls: [call("GET", url <> "?v=1", nil, 0, 1)]}
      new = %{old_flow() | calls: [call("GET", url <> "?v=2", nil, 0, 1)]}
      keys(FlowDiff.diff(old, new))
    end

    assert key.(5512) == ["GET crm.internal/customers/{}|query|v|changed"]
    assert key.(5512) == key.(9)
  end

  describe "order" do
    defp swapped do
      [a, b | rest] = old_flow().calls
      %{old_flow() | calls: [b, a | rest]}
    end

    test "a changed order is one difference of its own" do
      diff = FlowDiff.diff(old_flow(), swapped())
      assert [%{part: :order} = order] = diff.differences
      assert diff.order == order
      assert Enum.all?(diff.calls, &(&1.result == :same))
      assert order.old == ["GET crm.internal/customers/{}", "GET stock.internal/items"]
      assert order.new == Enum.reverse(order.old)
    end

    test "calls that overlapped in the old flow had no order" do
      old =
        update_in(
          old_flow().calls,
          &List.update_at(&1, 0, fn c -> %{c | response_time_us: 90_000} end)
        )

      assert FlowDiff.diff(old, swapped()).result == :same
      # The new side's overlap does not excuse it.
      assert FlowDiff.diff(swapped_in_time(), old).result == :different
    end

    # The first two calls the other way round, one after the other.
    defp swapped_in_time do
      [a, b | rest] = old_flow().calls

      %{
        old_flow()
        | calls: [
            %{b | requested_at: @start},
            %{a | requested_at: DateTime.add(@start, 65, :millisecond)} | rest
          ]
      }
    end

    test "calls to one endpoint whose content changed are not said to have moved" do
      calls = fn first, second ->
        Enum.map([first, second], fn {at, seq} ->
          call("GET", "https://a.test/i?at=#{at}", nil, at * 10, 1)
          |> Map.put(:request_headers, %{"ALTERNERA-MIGRATION-SEQ" => seq})
        end)
      end

      old = %{old_flow() | calls: calls.({1, "2"}, {2, "3"})}
      new = %{old_flow() | calls: calls.({8, "1"}, {9, "2"})}
      assert FlowDiff.diff(old, new).order == nil
    end

    test "calls with one sequence number had no order" do
      numbered =
        update_in(old_flow().calls, fn [a, b | rest] ->
          headers = %{"alternera-migration-seq" => "1"}
          [%{a | request_headers: headers}, %{b | request_headers: headers} | rest]
        end)

      assert FlowDiff.diff(numbered, swapped()).result == :same
    end
  end

  describe "the answer" do
    test "another status is the only difference reported, unless the rules allow it" do
      new = put_answer(new_flow(), %{status_code: 200})
      new = %{new | calls: old_flow().calls}
      assert keys(FlowDiff.diff(old_flow(), new)) == ["answer|status|201|200"]

      rules = %{"status_code" => %{"allowed_status_codes" => [200, 201]}}
      diff = FlowDiff.diff(old_flow(), new, rules: rules)
      assert [%{part: :status, ignored?: true} | rest] = diff.differences
      assert length(rest) == 3
    end

    test "is the body the client got, after a rewrite" do
      rewritten = %{
        "response" => %{
          "storage_type" => "inline_text",
          "content_type" => "application/json",
          "text" => old_flow().inbound.response_text_body
        }
      }

      new = put_answer(old_flow(), %{response_text_body: "{}", rewritten_bodies: rewritten})
      assert FlowDiff.diff(old_flow(), new).result == :same
    end

    test "a refusal and an On error answer reached the client and are compared" do
      for ended <- [
            %{termination: :proxy_refused},
            %{
              termination: :upstream_aborted,
              termination_phase: :awaiting_response_head,
              answered_by: "pipeline"
            }
          ] do
        ended = Map.put(ended, :status_code, 503)
        old = put_answer(old_flow(), %{status_code: 503})
        assert FlowDiff.diff(old, put_answer(old_flow(), ended)).result == :same

        other = Map.put(ended, :response_text_body, ~s({"e":2}))
        assert FlowDiff.diff(old, put_answer(old_flow(), other)).result == :different
      end
    end

    test "cut, redacted or never delivered is not comparable" do
      for {attrs, part, reason} <- [
            {%{response_is_truncated: true, response_body_size: 99_999}, :body, :truncated},
            {%{response_text_body: ~s({"t":"#{@marker}"})}, :body, :redacted},
            {%{response_headers: %{"X-Token" => @marker}}, :header, :redacted},
            {%{termination: :client_aborted}, :answer, :not_completed},
            {%{termination: :upstream_aborted}, :answer, :not_completed},
            {%{status_code: nil}, :answer, :not_completed}
          ] do
        flow = put_answer(old_flow(), attrs)
        diff = FlowDiff.diff(flow, flow)
        assert diff.result == :not_comparable
        assert [%{part: ^part, reason: ^reason, key: "answer|" <> _}] = diff.not_comparable
      end
    end
  end

  test "a call whose body was cut is not comparable, never the same" do
    flow =
      update_in(old_flow().calls, fn calls ->
        List.update_at(calls, 3, &Map.put(&1, :request_is_truncated, true))
      end)

    diff = FlowDiff.diff(flow, flow)
    assert diff.result == :not_comparable
    assert Enum.at(diff.calls, 3).result == :not_comparable
    assert [%{key: "POST erp.internal/orders|body|not_comparable"}] = diff.not_comparable
  end

  test "an ambiguous or incomplete flow is not compared" do
    assert %{result: :not_comparable, reason: :ambiguous, calls: []} =
             FlowDiff.diff(Map.put(old_flow(), :ambiguous?, true), new_flow())

    assert %{result: :not_comparable, reason: :incomplete} =
             FlowDiff.diff(old_flow(), Map.put(new_flow(), :complete?, false))
  end

  test "flows without calls compare their answers" do
    old = %{old_flow() | calls: []}
    assert FlowDiff.diff(old, old).result == :same
  end
end
