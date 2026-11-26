defmodule AlterneraProxy.Workers.PipelineTestStructureStalenessTest do
  @moduledoc """
  A pipeline test's stubs are compared with newer traffic on their
  structure by default (`Testing.StubDiff`): a status class, a content
  type family, the JSON key paths, and the presence of the response
  headers the pipelines read or a person watches. A value that changes is
  no update; `"compare" => "full"` compares values as a mock does. The
  sweeper dismisses a value-only update a structure-only test still holds.
  Traffic recorded before the exchange the saved answer came from is not
  compared at all.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.CandidateSweeper
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.PipelineTestStub
  alias AlterneraProxy.Testing.Review
  alias AlterneraProxy.Testing.StubView
  alias AlterneraProxy.Testing.TestUpdateCandidate
  alias AlterneraProxy.Workers.TestStalenessChecker

  require Ash.Query

  @stored ~s({"partNo":"1","stock":3})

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

    saved = exchange(tenant, pipeline, @stored, -2 * 86_400)
    {:ok, test} = PipelineTests.save_from_exchange(saved.id, pipeline.id, admin, tenant.id)

    %{tenant: tenant, admin: admin, pipeline: pipeline, saved: test}
  end

  defp exchange(tenant, pipeline, body, offset_s, attrs \\ %{}) do
    ListFixtures.create_http_exchange(
      tenant,
      Map.merge(
        %{
          url: "http://parts.example/parts/1",
          method: "GET",
          direction: :reverse,
          request_headers: %{"accept" => "application/json", "host" => "parts.example"},
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: [pipeline.id],
          response_headers: %{"content-type" => "application/json"},
          response_content_type: "application/json",
          response_storage_type: :inline_text,
          response_text_body: body,
          response_body_size: byte_size(body),
          requested_at: DateTime.add(DateTime.utc_now(), offset_s, :second)
        },
        attrs
      )
    )
    |> backdate(offset_s)
  end

  defp newer(ctx, body, attrs \\ %{}), do: exchange(ctx.tenant, ctx.pipeline, body, -60, attrs)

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

  defp upstream_stub(ctx) do
    PipelineTestStub
    |> Ash.Query.filter(pipeline_test_id == ^ctx.saved.id and kind == :upstream)
    |> Ash.read_one!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp candidates(ctx, stub \\ nil) do
    stub_id = (stub || upstream_stub(ctx)).id

    TestUpdateCandidate
    |> Ash.Query.filter(pipeline_test_stub_id == ^stub_id)
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp pending(ctx, stub \\ nil),
    do: Enum.filter(candidates(ctx, stub), &(is_nil(&1.dismissed_at) and is_nil(&1.applied_at)))

  defp set_staleness(ctx, setting) do
    ctx.saved
    |> Ash.Changeset.for_update(:update, %{staleness: setting})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp stub_headers(ctx, stub, headers) do
    stub
    |> Ash.Changeset.for_update(:edit, %{response_headers: headers})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp check(ctx), do: TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

  describe "traffic from before the saved answer" do
    # The answer was taken from an exchange that gained a key; traffic
    # recorded before it still lacks the key, and offering that would take
    # the update back.
    test "an exchange older than the one the answer was updated from is no update", ctx do
      taken = exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":3,"bin":"B"}), -3_600)

      upstream_stub(ctx)
      |> Ash.Changeset.for_update(:update_answer, %{
        response_text_body: ~s({"partNo":"1","stock":3,"bin":"B"}),
        last_updated_from_exchange_id: taken.id
      })
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":4}), -7_200)
      check(ctx)

      assert candidates(ctx) == []

      newer(ctx, ~s({"partNo":"1","stock":5}))
      check(ctx)

      assert [candidate] = candidates(ctx)
      assert candidate.diff_summary["paths_removed"] == ["$.bin"]
    end
  end

  describe "structure only (the default)" do
    test "a value that changed is no update", ctx do
      newer(ctx, ~s({"partNo":"1","stock":7}))
      check(ctx)

      assert candidates(ctx) == []
      refute upstream_stub(ctx).update_available
    end

    test "a key path the answer gained is an update naming it", ctx do
      newer(ctx, ~s({"partNo":"1","stock":9,"warehouse":"A"}))
      check(ctx)

      assert [candidate] = candidates(ctx)
      assert candidate.diff_summary["comparison"] == "structure"
      assert candidate.diff_summary["paths_added"] == ["$.warehouse"]
      assert candidate.diff_summary["paths_removed"] == []
      refute candidate.response_diff =~ "9"
      assert upstream_stub(ctx).update_available
    end

    test "the same added path from exchanges with other values is one update", ctx do
      newer(ctx, ~s({"partNo":"1","stock":9,"warehouse":"A"}))
      newer(ctx, ~s({"partNo":"1","stock":4,"warehouse":"B"}))
      check(ctx)

      assert [_one] = candidates(ctx)
    end

    test "a key path the answer lost is an update naming it", ctx do
      newer(ctx, ~s({"partNo":"2"}))
      check(ctx)

      assert [candidate] = candidates(ctx)
      assert candidate.diff_summary["paths_removed"] == ["$.stock"]
    end

    test "rows where the stub has an empty list are no change of shape", ctx do
      ctx
      |> upstream_stub()
      |> Ash.Changeset.for_update(:edit, %{response_text_body: ~s({"rows":[]})})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      newer(ctx, ~s({"rows":[{"id":1}]}))
      check(ctx)

      assert candidates(ctx) == []
    end

    test "a content type of another family is an update", ctx do
      newer(ctx, "<html></html>", %{
        response_headers: %{"content-type" => "text/html"},
        response_content_type: "text/html"
      })

      check(ctx)

      assert [candidate] = candidates(ctx)
      assert Map.keys(candidate.headers_diff) == ["content-type"]
      assert candidate.response_diff in [nil, ""]
    end

    test "a header nothing reads is not compared", ctx do
      newer(ctx, @stored, %{
        response_headers: %{"content-type" => "application/json", "x-version" => "2"}
      })

      check(ctx)

      assert candidates(ctx) == []
    end

    test "a header the test watches is compared by presence, never by value", ctx do
      set_staleness(ctx, %{"headers" => %{"upstream" => ["ETag"]}})

      stub_headers(ctx, upstream_stub(ctx), %{
        "content-type" => "application/json",
        "etag" => "v1"
      })

      newer(ctx, @stored, %{
        response_headers: %{"content-type" => "application/json", "etag" => "v2"}
      })

      check(ctx)
      assert candidates(ctx) == []

      newer(ctx, @stored)
      check(ctx)

      assert [candidate] = candidates(ctx)
      assert %{"etag" => %{"change" => "removed"}} = candidate.headers_diff
    end
  end

  describe "full comparison" do
    test "a value that changed is an update, as for a mock", ctx do
      set_staleness(ctx, %{"compare" => "full"})
      newer(ctx, ~s({"partNo":"1","stock":7}))
      check(ctx)

      assert [candidate | _] = candidates(ctx)
      refute candidate.diff_summary["comparison"] == "structure"
      assert candidate.response_diff =~ "7"
    end
  end

  describe "the sweeper" do
    test "dismisses a value-only update once the test compares structure only", ctx do
      set_staleness(ctx, %{"compare" => "full"})
      newer(ctx, ~s({"partNo":"1","stock":7}))
      check(ctx)
      assert [candidate] = pending(ctx)

      test = set_staleness(ctx, %{"compare" => "structure"})
      test = Ash.load!(test, :stubs, authorize?: false, tenant: ctx.tenant.id)
      view = StubView.new(upstream_stub(ctx), test)

      assert {:ok, 1} = CandidateSweeper.sweep_test(view, ctx.tenant.id)

      swept =
        Ash.get!(TestUpdateCandidate, candidate.id, tenant: ctx.tenant.id, authorize?: false)

      assert swept.dismissed_reason == CandidateSweeper.structure_reason()
      refute upstream_stub(ctx).update_available

      # The test's comparison dismissed it and would again: no restore, and
      # the log names the comparison, not ignore rules.
      AlterneraProxy.LogLevelHelpers.raise_module_level(Review, :warning)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :covered_by_rules} =
                   Review.restore_candidate(candidate.id, actor: ctx.admin, tenant: ctx.tenant.id)
        end)

      assert log =~ "Covered by structure-only comparison"
    end
  end

  describe "a call stub" do
    setup ctx do
      # A step that reads the call's `etag` header (`${steps.fetch.headers.etag}`).
      # Written past the resource: the reader is all this test needs of it.
      import Ecto.Query

      steps = [
        %{
          "id" => "fetch",
          "plugin" => "request",
          "settings" => %{"url" => "http://erp.example/orders/1"}
        },
        %{
          "id" => "tag",
          "plugin" => "set_header",
          "settings" => %{"name" => "x-tag", "value" => "${steps.fetch.headers.etag}"}
        },
        %{"id" => "up", "type" => "upstream"}
      ]

      AlterneraProxy.Repo.update_all(
        from(p in Pipeline, where: p.id == ^ctx.pipeline.id),
        set: [implementation: steps]
      )

      stub =
        PipelineTestStub
        |> Ash.Changeset.for_create(:create, %{
          pipeline_test_id: ctx.saved.id,
          kind: :call,
          pipeline_id: ctx.pipeline.id,
          step_id: "fetch",
          ordinal: 0,
          method: "GET",
          url: "http://erp.example/orders/1",
          request_headers: %{"host" => "erp.example"},
          query_params: %{},
          status_code: 200,
          response_headers: %{"content-type" => "application/json", "etag" => "a1"},
          response_content_type: "application/json",
          response_text_body: ~s({"order":1}),
          response_body_size: 11,
          response_storage_type: :inline_text
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      %{call_stub: stub}
    end

    defp call(ctx, headers) do
      ListFixtures.create_http_exchange(ctx.tenant, %{
        url: "http://erp.example/orders/1",
        method: "GET",
        direction: :forward,
        request_headers: %{"host" => "erp.example"},
        query_params: %{},
        status_code: 200,
        upstream: "called",
        response_headers: headers,
        response_content_type: "application/json",
        response_storage_type: :inline_text,
        response_text_body: ~s({"order":2}),
        response_body_size: 11,
        requested_at: DateTime.add(DateTime.utc_now(), -60, :second)
      })
      |> backdate(-60)
    end

    test "a header a step reads is watched: its value is no update", ctx do
      call(ctx, %{"content-type" => "application/json", "etag" => "b2"})
      check(ctx)

      assert candidates(ctx, ctx.call_stub) == []
    end

    test "a header a step reads that disappears is an update", ctx do
      call(ctx, %{"content-type" => "application/json"})
      check(ctx)

      assert [candidate] = candidates(ctx, ctx.call_stub)
      assert %{"etag" => %{"change" => "removed"}} = candidate.headers_diff
    end

    test "a header a step reads that appears is an update", ctx do
      stub_headers(ctx, ctx.call_stub, %{"content-type" => "application/json"})
      call(ctx, %{"content-type" => "application/json", "etag" => "b2"})
      check(ctx)

      assert [candidate] = candidates(ctx, ctx.call_stub)
      assert %{"etag" => %{"change" => "added"}} = candidate.headers_diff
    end

    test "a header nobody reads or watches that appears is no update", ctx do
      call(ctx, %{"content-type" => "application/json", "etag" => "a1", "x-seen" => "1"})
      check(ctx)

      assert candidates(ctx, ctx.call_stub) == []
    end

    test "a header the test watches on the call that appears is an update", ctx do
      set_staleness(ctx, %{"headers" => %{"owner/fetch" => ["x-seen"]}})
      call(ctx, %{"content-type" => "application/json", "etag" => "a1", "x-seen" => "1"})
      check(ctx)

      assert [candidate] = candidates(ctx, ctx.call_stub)
      assert %{"x-seen" => %{"change" => "added"}} = candidate.headers_diff
    end
  end

  # A sample whose answer a pipeline replaced (On error, Respond) is
  # compared on the upstream's own answer, kept as `original_response`:
  # never on the pipeline's status, content type or headers.
  test "a replaced answer is compared on the upstream's status and content type", ctx do
    newer(ctx, ~s({"partNo":"1","stock":9}), %{
      upstream: "replaced",
      answered_by: "pipeline",
      status_code: 200,
      response_content_type: "text/html",
      response_headers: %{"content-type" => "text/html"},
      original_response: %{"status" => 200, "headers" => %{"content-type" => "application/json"}}
    })

    TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)
    assert pending(ctx) == []
  end

  test "the setting is refused when it is not one", ctx do
    for {setting, message} <- [
          {%{"compare" => "values"}, "compare"},
          {%{"other" => 1}, "unknown key"},
          {%{"headers" => %{"upstream" => "etag"}}, "list of header names"},
          {%{"headers" => %{"nowhere" => ["etag"]}}, "no answer"}
        ] do
      assert {:error, error} =
               ctx.saved
               |> Ash.Changeset.for_update(:update, %{staleness: setting})
               |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      assert Exception.message(error) =~ message
    end

    stored = set_staleness(ctx, %{"headers" => %{"upstream" => [" ETag ", "etag"]}})
    assert %PipelineTest{staleness: %{"headers" => %{"upstream" => ["etag"]}}} = stored

    # The test's own pipeline written `owner` is stored under its id, as
    # the stubs are.
    owner = ctx.pipeline.id
    stored = set_staleness(ctx, %{"headers" => %{"owner/fetch" => ["x-a"]}})
    assert stored.staleness == %{"headers" => %{"#{owner}/fetch" => ["x-a"]}}
  end
end
