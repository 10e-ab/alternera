defmodule Alternera.Mcp.FlowCompareToolsTest do
  @moduledoc """
  `compare_traffic_with_pipeline` (`Mcp.FlowCompareTools`): what it answers
  for one request and for many, whose masking applies and who may run it. How
  flows compare is `FlowRunTest`'s and `FlowBatchTest`'s.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_client: 2, create_tenant: 1, member_with_key: 2]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Mcp.FlowCompareTools
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.HttpExchange

  setup do
    tenant = create_tenant(%{mask_body_patterns: [~S("phone":\s*"[^"]*")]})
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    client = create_client(tenant, %{pipelines_may_act_as: true})

    %{
      tenant: tenant,
      client: client,
      actor: member_with_key(tenant, :developer)
    }
  end

  # A request that came in `ago` seconds ago, and its one backend call.
  defp flow(tenant, ago, answer, type \\ "application/json") do
    id = "flow-#{ago}"

    record(tenant, ago - 1, %{
      correlation_id: id,
      direction: :forward,
      url: "https://crm.example.com/customers/5512",
      response_text_body: ~s({"id":5512})
    })

    record(tenant, ago, %{
      correlation_id: id,
      direction: :reverse,
      url: "https://old.example.com/customers/5512",
      response_headers: %{"content-type" => type},
      response_content_type: type,
      response_text_body: answer
    })
  end

  defp record(tenant, ago, attrs) do
    at = DateTime.add(DateTime.utc_now(), -ago, :second)

    base = %{
      tenant_id: tenant.id,
      method: "GET",
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      request_headers: %{},
      requested_at: at,
      responded_at: at
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7.from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp pipeline(ctx, opts \\ []) do
    call = %{
      "id" => "customer",
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => "https://crm.example.com/customers/5512",
        "as_client_id" => ctx.client.id,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]
      }
    }

    answer = %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{
        "status" => 200,
        "content_type" => opts[:type] || "application/json",
        "body" => opts[:body] || ~s({"state":"NEW","phone":"555-0100"})
      }
    }

    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "Customer (new)",
      enabled: false,
      host_pattern: "new.example.com",
      conditions: [
        %{"type" => "method", "operator" => "equals", "value" => opts[:method] || "GET"}
      ],
      implementation:
        (opts[:before] || []) ++ if(opts[:call] == false, do: [answer], else: [call, answer])
    })
  end

  defp compare(ctx, args, actor \\ nil) do
    FlowCompareTools
    |> Ash.ActionInput.for_action(:compare_traffic_with_pipeline, args,
      actor: actor || ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.run_action()
  end

  defp message({:error, error}), do: Exception.message(error)

  @same ~s({"state":"NEW","phone":"555-0100"})

  test "one request is answered call by call, and can be written as JSON", ctx do
    exchange = flow(ctx.tenant, 300, ~s({"state":"OPEN","phone":"555-0177"}))
    pipeline = pipeline(ctx)

    assert {:ok, found} =
             compare(ctx, %{exchange_id: exchange.id, pipeline: "Customer (new)"})

    assert %{result: :different, pipeline_id: id, calls: [call]} = found
    assert id == pipeline.id
    assert %{method: "GET", outcome: :same, made_by: "customer", recorded_status: 200} = call

    assert %{old: ~s("OPEN"), new: ~s("NEW"), outcome: :different} =
             Enum.find(found.answer, &(&1[:name] == "$.state"))

    # Masked, as this developer sees recorded traffic.
    json = Jason.encode!(found)
    assert json =~ "$.phone"
    refute json =~ "555-0177"
  end

  test "the caller's own masking applies: an administrator's key reads the values", ctx do
    exchange = flow(ctx.tenant, 300, ~s({"state":"NEW","phone":"555-0177"}))
    pipeline(ctx)
    args = %{exchange_id: exchange.id, pipeline: "Customer (new)"}

    assert {:ok, found} = compare(ctx, args, member_with_key(ctx.tenant, :tenant_admin))
    assert Jason.encode!(found) =~ "555-0177"
  end

  test "many requests are added up, each difference once with its requests", ctx do
    same = flow(ctx.tenant, 300, @same)
    one = flow(ctx.tenant, 200, ~s({"state":"OPEN","phone":"555-0100"}))
    two = flow(ctx.tenant, 100, ~s({"state":"OPEN","phone":"555-0100"}))
    pipeline = pipeline(ctx)

    assert {:ok, found} =
             compare(ctx, %{exchange_id: same.id, pipeline: pipeline.id, requests: 100})

    assert %{requests: 3, outcomes: %{same: 1, different: 2}, scanned: 3} = found

    assert [%{where: "answer to the client", name: "$.state", requests: 2, exchange_ids: ids}] =
             found.findings

    assert ids == [two.id, one.id]
    assert Jason.encode!(found)
  end

  test "a call the pipeline leaves out is a finding", ctx do
    exchange = flow(ctx.tenant, 300, @same)
    pipeline(ctx, call: false)
    args = %{exchange_id: exchange.id, pipeline: "Customer (new)"}

    assert {:ok, %{result: :different, calls: [%{outcome: :missing} = call]}} = compare(ctx, args)
    refute Map.has_key?(call, :made_by)

    assert {:ok, %{findings: [%{where: where, note: "Only the old platform makes this call"}]}} =
             compare(ctx, Map.put(args, :requests, 2))

    assert where =~ "crm.example.com"
  end

  test "a step the recording cannot answer is named, and the rest is not called the same",
       ctx do
    exchange = flow(ctx.tenant, 300, @same)

    publish = %{
      "id" => "publish",
      "plugin" => "sqs",
      "on_error" => "continue",
      "settings" => %{
        "operation" => "delete",
        "queue_url" => "https://sqs.eu-north-1.amazonaws.com/123456789012/orders",
        "as_client_id" => ctx.client.id,
        "access_key_id" => "key",
        "secret_access_key" => "{{secret.AWS_SECRET_ACCESS_KEY}}",
        "receipt_handle" => "handle"
      }
    }

    pipeline(ctx, before: [publish])
    args = %{exchange_id: exchange.id, pipeline: "Customer (new)"}

    assert {:ok, %{result: :not_compared, not_replayable_steps: [%{step: "publish"}]} = one} =
             compare(ctx, args)

    refute Map.has_key?(one, :failed_steps)

    assert {:ok, %{outcomes: %{not_compared: 1}, findings: [finding]}} =
             compare(ctx, Map.put(args, :requests, 2))

    assert %{part: "publish", where: "step", outcome: :not_compared, note: "Not run" <> _} =
             finding
  end

  test "a body that is not JSON shows its changed lines, masked", ctx do
    old = "state: OPEN\n\"phone\": \"555-0177\"\nend"
    exchange = flow(ctx.tenant, 300, old, "text/plain")
    pipeline(ctx, body: "state: NEW\nend", type: "text/plain")

    assert {:ok, %{answer: rows}} =
             compare(ctx, %{exchange_id: exchange.id, pipeline: "Customer (new)"})

    assert %{diff: diff} = Enum.find(rows, &(&1.part == "Body"))
    assert diff =~ "OPEN"
    assert diff =~ "NEW"
    refute diff =~ "555-0177"
  end

  test "a value masked by a pattern over several lines is masked in the changed lines", ctx do
    tenant =
      Ash.update!(ctx.tenant, %{mask_body_patterns: [~S(<ssn>\s*\d+\s*</ssn>)]},
        authorize?: false
      )

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    old = "<state>OPEN</state>\n<ssn>\n  5550177\n</ssn>\n<end/>"
    exchange = flow(ctx.tenant, 300, old, "text/plain")

    pipeline(ctx,
      body: "<state>NEW</state>\n<ssn>\n  5550188\n</ssn>\n<end/>",
      type: "text/plain"
    )

    assert {:ok, %{answer: rows}} =
             compare(ctx, %{exchange_id: exchange.id, pipeline: "Customer (new)"})

    assert %{diff: diff} = Enum.find(rows, &(&1.part == "Body"))
    assert diff =~ "OPEN"
    assert diff =~ "NEW"
    refute diff =~ "5550177"
    refute diff =~ "5550188"
  end

  test "a long list is cut, and says how much was left out", ctx do
    orders = &Jason.encode!(for n <- 1..60, do: %{id: n, date: &1})
    exchange = flow(ctx.tenant, 300, orders.("2026-12-01"))
    pipeline(ctx, body: orders.("01.12.2026"))

    assert {:ok, %{answer: rows, answer_left_out: left_out}} =
             compare(ctx, %{exchange_id: exchange.id, pipeline: "Customer (new)"})

    assert length(rows) == 50
    assert Enum.all?(rows, &(&1.outcome == :different))
    assert left_out >= 10
  end

  test "none that match the pipeline is said, not left to look like no differences", ctx do
    exchange = flow(ctx.tenant, 300, @same)
    pipeline(ctx, method: "POST")
    args = %{exchange_id: exchange.id, pipeline: "Customer (new)", requests: 100}

    assert {:ok, %{requests: 0, findings: [], note: "Nothing was compared" <> _}} =
             compare(ctx, args)
  end

  test "requests written out as null is one request", ctx do
    exchange = flow(ctx.tenant, 300, @same)
    pipeline(ctx)
    args = %{exchange_id: exchange.id, pipeline: "Customer (new)", requests: nil}
    assert {:ok, %{calls: [_call]}} = compare(ctx, args)
  end

  test "what cannot be compared is said in words", ctx do
    exchange = flow(ctx.tenant, 300, @same)
    fresh = flow(ctx.tenant, 5, @same)
    pipeline(ctx, method: "POST")
    args = %{exchange_id: exchange.id, pipeline: "Customer (new)"}

    assert message(compare(ctx, args)) =~ "conditions do not match this request: method POST"
    assert message(compare(ctx, %{args | exchange_id: fresh.id})) =~ "may still arrive"
    assert message(compare(ctx, %{args | exchange_id: Ecto.UUID.generate()})) =~ "is not stored"
    assert message(compare(ctx, %{args | exchange_id: "42"})) =~ "could not be read"
    assert message(compare(ctx, %{args | pipeline: "Nothing"})) =~ "Nothing"

    sent = record(ctx.tenant, 400, %{direction: :forward, url: "https://crm.example.com/"})
    assert message(compare(ctx, %{args | exchange_id: sent.id})) =~ "not a request that came in"
  end

  test "a viewer may not run it, and another tenant's request is not found", ctx do
    exchange = flow(ctx.tenant, 300, @same)
    pipeline(ctx)
    args = %{exchange_id: exchange.id, pipeline: "Customer (new)"}
    viewer = member_with_key(ctx.tenant, :log_viewer)
    assert {:error, %Ash.Error.Forbidden{}} = compare(ctx, args, viewer)

    other = flow(create_tenant(%{}), 300, @same)
    assert message(compare(ctx, %{args | exchange_id: other.id})) =~ "is not stored"
  end
end
