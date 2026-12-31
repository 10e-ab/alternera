defmodule Alternera.Testing.FlowRunTest do
  @moduledoc """
  `Testing.FlowRun` and `Testing.RecordedAnswers`: a recorded request run
  through a pipeline whose calls the recorded backends answer, with nothing
  sent.

  async: false: the Request step's forward side is replaced through the
  application env, so a call that does leave reaches the test (none may).
  """
  use Alternera.DataCase, async: false

  import Alternera.TenantVarFixtures, only: [create_variable: 4]
  import Alternera.TestHelpers, only: [create_tenant: 0, create_client: 2]

  alias Alternera.DataRedactor
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Testing.FlowRun
  alias Alternera.UUIDv7TestHelper

  @correlation "order-88213"

  defmodule RefusingCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})
      {:error, :a_flow_run_made_a_call}
    end
  end

  setup do
    previous = Application.get_env(:alternera, :forward_call)
    Application.put_env(:alternera, :forward_call, RefusingCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera, :forward_call, previous),
        else: Application.delete_env(:alternera, :forward_call)
    end)

    tenant = create_tenant()

    client =
      create_client(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    %{tenant: tenant, client: client}
  end

  # -- Building blocks -----------------------------------------------------------

  defp record(tenant, ago, attrs) do
    at = DateTime.add(DateTime.utc_now(), -ago, :second)

    base = %{
      tenant_id: tenant.id,
      method: "GET",
      status_code: 200,
      request_headers: %{},
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      correlation_id: @correlation,
      requested_at: at,
      responded_at: at
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp inbound(tenant, answer, attrs \\ %{}) do
    record(
      tenant,
      120,
      Map.merge(
        %{
          direction: :reverse,
          url: "https://old.example/orders",
          method: "POST",
          request_headers: %{"content-type" => "application/json"},
          request_text_body: ~s({"customer":5512,"sku":"KB-204"}),
          response_text_body: Jason.encode!(answer)
        },
        attrs
      )
    )
  end

  defp backend(tenant, ago, method, url, sent, answer, attrs \\ %{}) do
    request =
      if sent,
        do: %{
          request_headers: %{"content-type" => "application/json"},
          request_content_type: "application/json",
          request_text_body: Jason.encode!(sent)
        },
        else: %{}

    record(
      tenant,
      ago,
      %{method: method, url: url, response_text_body: Jason.encode!(answer)}
      |> Map.merge(request)
      |> Map.merge(attrs)
    )
  end

  defp pipeline(steps, answer, attrs \\ %{}) do
    Map.merge(
      %{
        id: "new",
        name: "new",
        priority: 100,
        enabled: false,
        host_pattern: "new.example",
        conditions: [],
        before: [],
        implementation:
          steps ++
            [
              %{
                "id" => "answer",
                "plugin" => "respond",
                "settings" => %{
                  "status" => 200,
                  "content_type" => "application/json",
                  "body" => answer
                }
              }
            ],
        after: [],
        on_error: []
      },
      attrs
    )
  end

  defp request(client, id, settings) do
    %{
      "id" => id,
      "plugin" => "request",
      "settings" =>
        Map.merge(
          %{
            "method" => "GET",
            "target" => %{"in" => "vars", "name" => id},
            "as_client_id" => client.id
          },
          settings
        )
    }
  end

  defp run(inbound, pipeline, tenant, opts \\ []) do
    result = FlowRun.run(inbound, pipeline, [pipeline], [tenant: tenant] ++ opts)
    refute_received {:called, _call}
    result
  end

  defp keys(diff), do: Enum.map(diff.differences, & &1.key)
  defp matches(diff), do: Enum.map(diff.calls, & &1.match)

  # -- Answers --------------------------------------------------------------------

  test "each call gets the recorded answer to it, whatever the order", ctx do
    inbound = inbound(ctx.tenant, %{name: "Ada", price: 7})
    backend(ctx.tenant, 110, "GET", "https://crm.example/customers/5512", nil, %{name: "Ada"})
    backend(ctx.tenant, 109, "GET", "https://erp.example/prices/KB-204", nil, %{price: 7})

    pipeline =
      pipeline(
        [
          request(ctx.client, "price", %{"url" => "https://erp.example/prices/KB-204"}),
          request(ctx.client, "customer", %{"url" => "https://crm.example/customers/5512"})
        ],
        ~S({"name":"${var.customer.name}","price":${var.price.price}})
      )

    assert {:ok, %{diff: diff, new: new} = result} = run(inbound, pipeline, ctx.tenant)
    assert diff.answer.differences == []
    assert matches(diff) == [:same_content, :same_content]
    assert [%{part: :order}] = diff.differences
    assert Enum.map(new.calls, & &1.step_id) == ["price", "customer"]
    assert new.inbound.response_text_body == ~s({"name":"Ada","price":7})
    assert result.not_replayable == []
  end

  test "a changed call takes the closest answer, and a call left out is missing", ctx do
    inbound = inbound(ctx.tenant, %{id: 1})
    url = "https://erp.example/orders"

    backend(ctx.tenant, 110, "POST", url, %{customer: 5512, sku: "KB-204", currency: "EUR"}, %{
      id: 1
    })

    backend(ctx.tenant, 109, "POST", "https://mail.example/send", %{to: "a"}, %{})

    pipeline =
      pipeline(
        [
          request(ctx.client, "order", %{
            "url" => url,
            "method" => "POST",
            "source" => %{"in" => "request_body"}
          })
        ],
        ~S({"id":${var.order.id}})
      )

    assert {:ok, %{diff: diff}} = run(inbound, pipeline, ctx.tenant)
    assert matches(diff) == [:closest, :missing]

    # A Request step sends a body it reads from the request without a type.
    assert keys(diff) == [
             "POST erp.example/orders|header|content-type|removed",
             "POST erp.example/orders|body|$.currency|removed",
             "call|POST mail.example/send|removed"
           ]
  end

  test "a call the other system never made has no answer, and is extra", ctx do
    inbound = inbound(ctx.tenant, %{ok: true})
    step = request(ctx.client, "stock", %{"url" => "https://stock.example/items"})

    assert {:ok, %{diff: diff, new: new}} =
             run(inbound, pipeline([step], ~s({"ok":true})), ctx.tenant)

    assert matches(diff) == [:extra]
    assert [%{answered_by: nil, step_id: "stock"}] = new.calls
    # The step failed, so the pipeline answered with its error.
    assert "answer|status|200|502" in keys(diff)
  end

  test "equal calls take one recorded answer each, in order", ctx do
    inbound = inbound(ctx.tenant, %{a: 1, b: 2})
    url = "https://ids.example/next"
    backend(ctx.tenant, 110, "GET", url, nil, %{id: 1})
    backend(ctx.tenant, 109, "GET", url, nil, %{id: 2})

    pipeline =
      pipeline(
        [request(ctx.client, "a", %{"url" => url}), request(ctx.client, "b", %{"url" => url})],
        ~S({"a":${var.a.id},"b":${var.b.id}})
      )

    assert {:ok, %{diff: %{result: :same}}} = run(inbound, pipeline, ctx.tenant)
  end

  test "a step's retry takes the next recorded attempt", ctx do
    inbound = inbound(ctx.tenant, %{id: 2})
    url = "https://ids.example/next"
    backend(ctx.tenant, 110, "GET", url, nil, %{}, %{status_code: 503})
    backend(ctx.tenant, 109, "GET", url, nil, %{id: 2})

    step = fn attempts ->
      request(ctx.client, "a", %{
        "url" => url,
        "retry" => %{"max_attempts" => attempts, "on" => ["5xx"]}
      })
    end

    answer = ~S({"id":${var.a.id}})

    assert {:ok, %{diff: %{result: :same}, new: new}} =
             run(inbound, pipeline([step.(2)], answer), ctx.tenant)

    assert length(new.calls) == 2

    # Without the retry the step fails on the first, as it would live.
    assert {:ok, %{diff: diff}} = run(inbound, pipeline([step.(1)], answer), ctx.tenant)
    assert matches(diff) == [:same_content, :missing]
    assert "answer|status|200|502" in keys(diff)
  end

  test "an answer over 64 KiB reaches the step whole", ctx do
    long = String.duplicate("x", 100_000)
    inbound = inbound(ctx.tenant, %{size: 100_000})
    backend(ctx.tenant, 110, "GET", "https://big.example/", nil, %{text: long})

    pipeline =
      pipeline(
        [request(ctx.client, "big", %{"url" => "https://big.example/"})],
        "${var.big.text}"
      )

    assert {:ok, %{new: new}} = run(inbound, pipeline, ctx.tenant)
    assert new.inbound.response_text_body == long
  end

  test "a forwarded request is a backend call too", ctx do
    inbound = inbound(ctx.tenant, %{id: 9})
    sent = %{customer: 5512, sku: "KB-204"}
    backend(ctx.tenant, 110, "POST", "https://old.example/orders", sent, %{id: 9})

    pipeline = pipeline([], "", %{implementation: [%{"id" => "up", "type" => "upstream"}]})
    assert {:ok, %{diff: %{result: :same}, unanswered: nil}} = run(inbound, pipeline, ctx.tenant)

    # With no recorded call to forward to, there is no answer to compare.
    alone = inbound(ctx.tenant, %{id: 9}, %{correlation_id: "another"})
    assert {:ok, %{diff: diff, unanswered: :no_recorded_call}} = run(alone, pipeline, ctx.tenant)
    assert matches(diff) == [:extra]
    assert [%{part: :answer}] = diff.not_comparable
  end

  test "a recorded call that failed is retried and fails as a live one", ctx do
    inbound = inbound(ctx.tenant, %{id: 2})
    url = "https://ids.example/next"

    # The proxy's own status, for a backend that never answered.
    backend(ctx.tenant, 110, "GET", url, nil, %{}, %{
      status_code: 504,
      termination: :upstream_aborted,
      termination_reason: :upstream_timeout
    })

    backend(ctx.tenant, 109, "GET", url, nil, %{id: 2})

    step = fn on ->
      request(ctx.client, "a", %{"url" => url, "retry" => %{"max_attempts" => 2, "on" => [on]}})
    end

    answer = ~S({"id":${var.a.id}})

    assert {:ok, %{diff: %{result: :same}}} =
             run(inbound, pipeline([step.("timeout")], answer), ctx.tenant)

    assert {:ok, %{failures: [%{type: "timeout"}]}} =
             run(inbound, pipeline([step.("5xx")], answer), ctx.tenant)
  end

  test "a redirect the step follows is a call of its own", ctx do
    inbound = inbound(ctx.tenant, %{id: 2})

    backend(ctx.tenant, 110, "GET", "https://ids.example/a", nil, %{}, %{
      status_code: 302,
      response_headers: %{"location" => "/b"}
    })

    backend(ctx.tenant, 109, "GET", "https://ids.example/b", nil, %{id: 2})

    step =
      request(ctx.client, "a", %{"url" => "https://ids.example/a", "follow_redirects" => true})

    assert {:ok, %{diff: %{result: :same} = diff}} =
             run(inbound, pipeline([step], ~S({"id":${var.a.id}})), ctx.tenant)

    assert matches(diff) == [:same_content, :same_content]
  end

  test "an answer that is not text reaches the response whole", ctx do
    file = <<37, 80, 68, 70, 0, 255, 254>>

    binary = %{
      response_text_body: nil,
      response_binary_body: file,
      response_content_type: "application/pdf",
      response_headers: %{"content-type" => "application/pdf"}
    }

    inbound = inbound(ctx.tenant, nil, binary)
    backend(ctx.tenant, 110, "GET", "https://files.example/1", nil, nil, binary)

    step =
      request(ctx.client, "file", %{
        "url" => "https://files.example/1",
        "target" => %{"in" => "response_body"}
      })

    pipeline = pipeline([], "", %{implementation: [step]})

    assert {:ok, %{new: new}} = run(inbound, pipeline, ctx.tenant)
    assert new.inbound.response_binary_body == file
  end

  test "a forwarded request whose recorded answer was not kept is not compared", ctx do
    inbound = inbound(ctx.tenant, %{id: 9})
    sent = %{customer: 5512, sku: "KB-204"}

    backend(ctx.tenant, 110, "POST", "https://old.example/orders", sent, %{id: 9}, %{
      response_is_truncated: true
    })

    pipeline = pipeline([], "", %{implementation: [%{"id" => "up", "type" => "upstream"}]})

    assert {:ok, %{unanswered: {:body, :truncated}, diff: %{result: :not_comparable}}} =
             run(inbound, pipeline, ctx.tenant)
  end

  test "a secret is kept as the redaction marker and reported as not compared", ctx do
    inbound = inbound(ctx.tenant, %{ok: true})
    marker = DataRedactor.redacted_value()
    create_variable(ctx.tenant.id, "CRM_KEY", "k-1", secret: true)

    backend(ctx.tenant, 110, "GET", "https://crm.example/", nil, %{}, %{
      request_headers: %{"x-crm-key" => "k-1"}
    })

    step =
      request(ctx.client, "crm", %{
        "url" => "https://crm.example/",
        "headers" => [%{"name" => "x-crm-key", "value" => "{{secret.CRM_KEY}}"}]
      })

    assert {:ok, %{diff: diff, new: new}} =
             run(inbound, pipeline([step], ~s({"ok":true})), ctx.tenant)

    assert [%{request_headers: %{"x-crm-key" => ^marker}}] = new.calls
    assert diff.result == :not_comparable
    assert [%{name: "x-crm-key", reason: :redacted}] = diff.not_comparable
  end

  test "what the run's Configuration steps redact is not kept, and still finds its answer", ctx do
    marker = DataRedactor.redacted_value()
    inbound = inbound(ctx.tenant, %{card: "4111"})
    url = "https://erp.example/orders"
    sent = %{customer: 5512, sku: "KB-204"}

    attrs = %{request_headers: %{"content-type" => "application/json", "x-erp-key" => "h-1"}}

    # Alike but for a value that is redacted, and made first.
    backend(ctx.tenant, 111, "POST", url <> "?sig=q-1", %{sent | customer: 1}, %{id: 0}, attrs)
    %{id: right} = backend(ctx.tenant, 110, "POST", url <> "?sig=q-1", sent, %{id: 1}, attrs)

    configuration = %{
      "id" => "redact",
      "plugin" => "configuration",
      "settings" => %{
        "redact_headers" => ["x-erp-key"],
        "redact_query_params" => ["sig"],
        "redact_request_body" => [~S("customer":\s*\d+)],
        "redact_response_body" => [~S("card":"[^"]+")]
      }
    }

    order =
      request(ctx.client, "order", %{
        "url" => url <> "?sig=q-1",
        "method" => "POST",
        "source" => %{"in" => "request_body"},
        "headers" => [%{"name" => "x-erp-key", "value" => "h-1"}]
      })

    pipeline = pipeline([order], ~S({"card":"4111"}), %{before: [configuration]})
    assert {:ok, %{diff: diff, new: new}} = run(inbound, pipeline, ctx.tenant)

    # The answer was chosen by what the call really sent.
    assert [%{answered_by: %{id: ^right}} = call] = new.calls
    assert Enum.any?(diff.not_comparable, &(&1.reason == :redacted))
    assert call.request_headers["x-erp-key"] == marker
    refute call.url =~ "q-1"
    assert call.request_text_body =~ "KB-204"
    refute call.request_text_body =~ "5512"
    assert Jason.decode!(new.inbound.response_text_body) == %{"card" => marker}
  end

  # -- What is not run -----------------------------------------------------------

  test "a request the pipeline's conditions do not match names the condition", ctx do
    inbound = inbound(ctx.tenant, %{})
    condition = %{"type" => "method", "operator" => "equals", "value" => "GET"}
    pipeline = pipeline([], "", %{conditions: [condition]})

    assert {:error, {:not_matched, %{condition: ^condition}}} =
             run(inbound, pipeline, ctx.tenant)

    fits = pipeline([], "", %{id: "fits", conditions: [%{condition | "value" => "POST"}]})
    # The new pipeline's host is another than the old platform's.
    other_host = pipeline([], "", %{id: "host", host_pattern: "new.example"})

    with_body =
      pipeline([], "", %{
        id: "body",
        conditions: [%{"type" => "boolean", "field" => "has_request_body", "value" => true}]
      })

    assert {matching, [^pipeline]} =
             FlowRun.split_matching(inbound, [pipeline, fits, other_host, with_body])

    assert Enum.map(matching, & &1.id) == ["fits", "host", "body"]
  end

  test "a flow that may still grow, or that two requests claim, is refused", ctx do
    inbound = inbound(ctx.tenant, %{})
    pipeline = pipeline([], "")

    assert {:error, :incomplete} = run(inbound, pipeline, ctx.tenant, quiet_seconds: 3_600)

    inbound(ctx.tenant, %{})
    assert {:error, :ambiguous} = run(inbound, pipeline, ctx.tenant)
  end

  test "a request body the recording did not keep whole is refused", ctx do
    inbound = inbound(ctx.tenant, %{}, %{request_is_truncated: true})

    assert {:error, {:request_body, :truncated}} =
             run(inbound, pipeline([], ""), ctx.tenant)
  end
end
