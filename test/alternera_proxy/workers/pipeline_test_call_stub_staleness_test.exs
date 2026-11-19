defmodule AlterneraProxy.Workers.PipelineTestCallStubStalenessTest do
  @moduledoc """
  Staleness on a pipeline test's call stubs, and on a Camel step's call to
  its Camel host in particular (`PluginHosts.HttpCall`). Several steps POST
  to one host and one path, `/ops/main`, told apart by the route they wrote
  (`Alternera-Definition`) and the headers they pass it
  (`Alternera-Headers`, where the company picks the database); the host's
  port is a member's loopback port, which changes when the host restarts.
  A call stub is compared only with a call that is the same request in all
  of that, and the per-call `Alternera-Trace` the host answers with is
  never a change.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.PipelineTestStub
  alias AlterneraProxy.Testing.SimilarityMatcher
  alias AlterneraProxy.Testing.StubView
  alias AlterneraProxy.Testing.TestUpdateCandidate
  alias AlterneraProxy.Workers.TestStalenessChecker

  require Ash.Query

  @select "33d68014d40bc297d6da21d7f5011c0a"
  @health "0f6d3f7c2a1b4e5d8c9a0b1c2d3e4f50"
  @request_body ~s({"code":"","limit":"100"})

  setup do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        priority: 100,
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    saved =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        method: "GET",
        direction: :reverse,
        request_headers: %{"host" => "parts.example"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        response_content_type: "application/json",
        response_storage_type: :inline_text,
        response_text_body: "{}",
        response_body_size: 2,
        requested_at: DateTime.add(DateTime.utc_now(), -2 * 86_400, :second)
      })
      |> backdate(-2 * 86_400)

    {:ok, test} = PipelineTests.save_from_exchange(saved.id, pipeline.id, admin, tenant.id)

    # Compared in full, values too, as a mock is: the structure-only
    # default is `PipelineTestStructureStalenessTest`'s.
    test =
      test
      |> Ash.Changeset.for_update(:update, %{staleness: %{"compare" => "full"}})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, pipeline: pipeline, saved: test, host: "orders.#{tenant.id}.camel.internal"}
  end

  # The staleness window reads `created_at`.
  defp backdate(exchange, offset_s) do
    import Ecto.Query

    at = DateTime.add(DateTime.utc_now(), offset_s, :second)

    AlterneraProxy.Repo.update_all(
      from(e in AlterneraProxy.Proxy.HttpExchange, where: e.id == ^exchange.id),
      set: [created_at: at]
    )

    exchange
  end

  defp call_stub(ctx, step_id, attrs) do
    PipelineTestStub
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          pipeline_test_id: ctx.saved.id,
          kind: :call,
          pipeline_id: ctx.pipeline.id,
          step_id: step_id,
          ordinal: 0,
          status_code: 200,
          response_storage_type: :inline_text
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  # A Camel call as `PluginHosts.HttpCall` sends it and the host answers it.
  defp camel_request(ctx, port, definition, company, body \\ @request_body) do
    %{
      method: "POST",
      url: "http://#{ctx.host}:#{port}/ops/main",
      request_headers: %{
        "host" => "#{ctx.host}:#{port}",
        "content-type" => "application/json",
        "alternera-definition" => definition,
        "alternera-headers" => ~s({"company":"#{company}"}),
        "alternera-deadline-ms" => "65000"
      },
      query_params: %{},
      request_text_body: body,
      request_content_type: "application/json",
      request_body_size: byte_size(body),
      request_storage_type: :inline_text
    }
  end

  defp camel_answer(company, body, trace_ms) do
    %{
      status_code: 200,
      response_headers: %{
        "content-type" => "application/json",
        "alternera-answer-headers" => ~s({"company":"#{company}"}),
        "alternera-trace" =>
          ~s({"trace":[{"route":"main","step":"toD1","label":"toD[sql:SELECT 1]","ms":#{trace_ms}}]})
      },
      response_content_type: "application/json",
      response_text_body: body,
      response_body_size: byte_size(body)
    }
  end

  defp camel_stub(ctx, step_id, port, definition, company, body) do
    call_stub(
      ctx,
      step_id,
      Map.merge(camel_request(ctx, port, definition, company), camel_answer(company, body, 30))
    )
  end

  defp camel_call(ctx, port, definition, company, body, trace_ms, request_body \\ @request_body) do
    ListFixtures.create_http_exchange(
      ctx.tenant,
      camel_request(ctx, port, definition, company, request_body)
      |> Map.merge(camel_answer(company, body, trace_ms))
      |> Map.merge(%{
        direction: :forward,
        upstream: "called",
        response_storage_type: :inline_text,
        requested_at: DateTime.add(DateTime.utc_now(), -60, :second)
      })
    )
    |> backdate(-60)
  end

  defp candidates(ctx, stub) do
    TestUpdateCandidate
    |> Ash.Query.filter(pipeline_test_stub_id == ^stub.id)
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp check(ctx), do: TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

  # A stub written by hand (the test's text, the editor, a tool) holds an
  # answer and no request: there is no request to find again. Read as a
  # mock it was `GET /` on any host, and a Salesforce login page at `/`
  # became a newer version of a Camel health check's `{"health":1}`.
  test "a call stub without a recorded request is not compared with anything", ctx do
    stub =
      call_stub(ctx, "check-223", %{
        response_headers: %{"content-type" => "application/json"},
        response_content_type: "application/json",
        response_text_body: ~s({"health":1}),
        response_body_size: 12
      })

    ListFixtures.create_http_exchange(ctx.tenant, %{
      url: "https://example.my.salesforce.com/",
      method: "GET",
      direction: :forward,
      request_headers: %{"host" => "example.my.salesforce.com"},
      status_code: 200,
      upstream: "called",
      response_headers: %{
        "content-type" => "text/html; charset=UTF-8",
        "x-sfdc-request-id" => "897415f661feae39884f32f77d956183",
        "strict-transport-security" => "max-age=63072000; includeSubDomains"
      },
      response_content_type: "text/html; charset=UTF-8",
      response_storage_type: :inline_text,
      response_text_body: "<html></html>",
      response_body_size: 13,
      requested_at: DateTime.add(DateTime.utc_now(), -60, :second)
    })
    |> backdate(-60)

    check(ctx)

    assert candidates(ctx, stub) == []

    # Its view is still built, without a URL: dismissing or reviewing an
    # update such a stub got before it was skipped reads it.
    test = Ash.get!(PipelineTest, ctx.saved.id, tenant: ctx.tenant.id, authorize?: false)
    assert %StubView{url: nil} = StubView.new(stub, test)
  end

  test "a call to the same route with another company's headers is another request", ctx do
    stub = camel_stub(ctx, "select", 63_913, @select, "254", ~s([{"Client":1}]))
    camel_call(ctx, 63_913, @select, "223", ~s([{"Client":2}]), 30)

    check(ctx)

    assert candidates(ctx, stub) == []
  end

  test "a call to another route on the same host and path is another request", ctx do
    stub = camel_stub(ctx, "select", 63_913, @select, "254", ~s([{"Client":1}]))
    camel_call(ctx, 63_913, @health, "254", ~s([{"Client":2}]), 30)

    check(ctx)

    assert candidates(ctx, stub) == []

    # Not this endpoint's traffic either: no evidence of its drift.
    test = Ash.get!(PipelineTest, ctx.saved.id, tenant: ctx.tenant.id, authorize?: false)

    assert %{matches: [], drift_pool: []} =
             SimilarityMatcher.analyze(StubView.new(stub, test),
               tenant_id: ctx.tenant.id,
               newer_than: DateTime.add(DateTime.utc_now(), -3600, :second)
             )
  end

  # A stub is one recorded request (FR-042): a call with the same keys and
  # other values (another upsert, another query) is another request, and
  # its answer no newer version of the recorded one. A mock keeps the
  # structural rule: it answers every body of its shape.
  test "a call with the same keys and other values is another request", ctx do
    stub = camel_stub(ctx, "select", 63_913, @select, "254", ~s([{"Client":1}]))
    camel_call(ctx, 63_913, @select, "254", ~s([{"Client":2}]), 30, ~s({"code":"X","limit":"5"}))

    check(ctx)

    assert candidates(ctx, stub) == []
  end

  test "the trace a Camel host answers with differs on every call and is no change", ctx do
    stub = camel_stub(ctx, "select", 63_913, @select, "254", ~s([{"Client":1}]))
    camel_call(ctx, 63_913, @select, "254", ~s([{"Client":1}]), 3)

    check(ctx)

    assert candidates(ctx, stub) == []
  end

  # The port is a member's loopback port: it changes when the host
  # restarts, and the host's name (its name and the tenant's id) already
  # names it. The same call after a restart is the same request.
  test "the same call on another port of the host is a sample, and its change a candidate",
       ctx do
    stub = camel_stub(ctx, "select", 63_913, @select, "254", ~s([{"Client":1}]))
    newer = camel_call(ctx, 64_737, @select, "254", ~s([{"Client":7}]), 3)

    check(ctx)

    assert [candidate] = candidates(ctx, stub)
    assert candidate.exchange_id == newer.id
    refute Map.has_key?(candidate.headers_diff || %{}, "alternera-trace")
  end
end
