defmodule AlterneraProxy.Testing.PipelineTestReviewTest do
  @moduledoc """
  Spec 067 S5 (T053): the failure review's verdicts on a pipeline test.
  `PipelineTests.failing_tests/2` is the queue, `ignorable/2` what Ignore
  this field offers, and `Testing.Review.accept_pipeline_result/3` and
  `ignore_pipeline_field/4` the writes: guarded by the `updated_at` the
  reviewer read, broadcast as `"pipeline_failure:<id>"`, and followed by a
  stored run of the owner's tests.
  """
  # async: false — a tenant-wide ignore is read through SettingsCache, which
  # its own process refills and which cannot see a sandboxed transaction.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Review.Session
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.Review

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
        implementation: [%{"id" => "up", "plugin" => "upstream"}],
        after: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        direction: :reverse,
        request_headers: %{"accept" => "application/json"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"partNo":"100000001D","stock":3}),
        response_body_size: 33
      })

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "tenant:#{tenant.id}:tests")

    %{tenant: tenant, admin: admin, pipeline: pipeline, saved: test}
  end

  defp opts(ctx), do: [actor: ctx.admin, tenant: ctx.tenant.id]

  defp fresh(ctx),
    do:
      Ash.get!(PipelineTest, ctx.saved.id, tenant: ctx.tenant.id, authorize?: false, load: :stubs)

  # The After step that sets X-Part is gone: the test fails on that header.
  defp drop_header_step(ctx) do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{after: []})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
  end

  # The recorded upstream answers another stock: the body fails on $.stock.
  defp change_stub_body(ctx) do
    [stub] = fresh(ctx).stubs

    stub
    |> Ash.Changeset.for_update(:update_answer, %{
      response_text_body: ~s({"partNo":"100000001D","stock":7})
    })
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp stored_outcome(ctx) do
    PipelineTests.latest_results([to_string(ctx.pipeline.id)], ctx.tenant.id)
    |> Map.fetch!(to_string(ctx.saved.id))
    |> Map.fetch!(:outcome)
  end

  defp failures(ctx) do
    test = fresh(ctx)
    result = PipelineTests.run(test, ctx.tenant.id)
    {test, result, List.wrap(result.detail[:failed])}
  end

  test "the session takes a pipeline failure as an item" do
    assert Session.item?("pipeline_failure:#{Ecto.UUID.generate()}")
    refute Session.item?("pipeline_failure:nope")
  end

  test "the queue holds the tests whose latest stored run failed", ctx do
    {:ok, _run, _} = PipelineTests.run_scope(:all, ctx.tenant.id)
    assert PipelineTests.failing_tests(:all, ctx.tenant.id) == []

    drop_header_step(ctx)
    {:ok, _run, _} = PipelineTests.run_scope({:pipeline, ctx.pipeline.id}, ctx.tenant.id)

    assert [%{id: id}] = PipelineTests.failing_tests(:all, ctx.tenant.id)
    assert id == ctx.saved.id
    assert [_] = PipelineTests.failing_tests({:pipeline, ctx.pipeline.id}, ctx.tenant.id)
  end

  test "Accept new result makes the run's result the expectations", ctx do
    drop_header_step(ctx)
    {test, result, [_ | _]} = failures(ctx)

    assert {:ok, accepted} = Review.accept_pipeline_result(test, result, opts(ctx))
    refute accepted.expectations == test.expectations

    assert_receive {:review_decided, %{item: item, verdict: :accepted_result}}
    assert item == "pipeline_failure:#{ctx.saved.id}"
    assert stored_outcome(ctx) == :passed

    # The reviewer's read is now old: a second verdict on it is refused,
    # naming who wrote since (read from `PipelineTest.Version`).
    assert {:error, {:stale, by}} = Review.accept_pipeline_result(test, result, opts(ctx))
    refute by == "someone"
  end

  test "Accept refuses a result of a pipeline version that is no longer the latest", ctx do
    drop_header_step(ctx)
    {test, result, [_ | _]} = failures(ctx)
    assert is_binary(result.pipeline_version_id)

    # The owner is saved again after the reviewed run.
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "moved"})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    assert {:error, :pipeline_changed} = Review.accept_pipeline_result(test, result, opts(ctx))
    assert fresh(ctx).expectations == test.expectations
    refute_receive {:review_decided, _}

    # A run on the pipeline as saved now is accepted.
    assert {:ok, _} =
             Review.accept_pipeline_result(
               test,
               PipelineTests.run(test, ctx.tenant.id),
               opts(ctx)
             )
  end

  test "Ignore this field on a header, for this test", ctx do
    drop_header_step(ctx)
    {test, _result, [failure]} = failures(ctx)

    assert [{:header, "response_header", "x-part"} = field] =
             PipelineTests.ignorable(test, failure)

    assert {:ok, _} = Review.ignore_pipeline_field(test, field, :test, opts(ctx))
    assert_receive {:review_decided, %{verdict: :ignored_field}}
    assert stored_outcome(ctx) == :passed

    assert %{"headers" => %{"ignored" => [%{"name" => "x-part"}]}} =
             fresh(ctx).ignored_diff_patterns
  end

  test "Ignore this field on a body path, for this test", ctx do
    change_stub_body(ctx)
    {test, _result, failed} = failures(ctx)

    fields = Enum.flat_map(failed, &PipelineTests.ignorable(test, &1))

    assert {:body, "response_body", "$.stock"} =
             field = Enum.find(fields, &match?({:body, _, _}, &1))

    assert {:ok, _} = Review.ignore_pipeline_field(test, field, :test, opts(ctx))
    {_test, result, _} = failures(ctx)
    assert result.outcome == :passed
  end

  test "Ignore this field on a body path, tenant-wide", ctx do
    ctx.tenant
    |> Ash.Changeset.for_update(:update_testing, %{
      assertion_ignored_field_patterns: [%{"path" => "$.ts", "reason" => "Clock"}]
    })
    |> Ash.update!(authorize?: false)

    change_stub_body(ctx)
    {test, _result, failed} = failures(ctx)
    field = failed |> Enum.flat_map(&PipelineTests.ignorable(test, &1)) |> hd()

    assert {:ok, _} = Review.ignore_pipeline_field(test, field, :tenant, opts(ctx))

    tenant = Ash.get!(AlterneraProxy.Accounts.Tenant, ctx.tenant.id, authorize?: false)

    assert %{"reason" => "Ignored from the review of pipeline test " <> _} =
             Enum.find(tenant.assertion_ignored_field_patterns, &(&1["path"] == "$.stock"))

    assert %{"path" => "$.ts", "reason" => "Clock"} in tenant.assertion_ignored_field_patterns
    assert stored_outcome(ctx) == :passed
  end

  test "only a tenant admin may ignore a body path tenant-wide", ctx do
    change_stub_body(ctx)
    {test, _result, failed} = failures(ctx)
    field = failed |> Enum.flat_map(&PipelineTests.ignorable(test, &1)) |> hd()
    test_admin = MaskingFixtures.member(ctx.tenant, "test_admin")

    refute Review.may_ignore_tenant_wide?(test_admin, ctx.tenant.id)
    assert Review.may_ignore_tenant_wide?(ctx.admin, ctx.tenant.id)

    assert {:error, :tenant_admin_only} =
             Review.ignore_pipeline_field(test, field, :tenant,
               actor: test_admin,
               tenant: ctx.tenant.id
             )

    tenant = Ash.get!(AlterneraProxy.Accounts.Tenant, ctx.tenant.id, authorize?: false)
    refute Enum.any?(tenant.assertion_ignored_field_patterns || [], &(&1["path"] == "$.stock"))
  end

  test "a header cannot be ignored tenant-wide", ctx do
    assert {:error, :not_ignorable} =
             Review.ignore_pipeline_field(
               ctx.saved,
               {:header, "response_header", "x-part"},
               :tenant,
               opts(ctx)
             )
  end

  test "a stale read is refused for an ignore too", ctx do
    drop_header_step(ctx)
    {test, result, _} = failures(ctx)
    {:ok, _} = Review.accept_pipeline_result(test, result, opts(ctx))

    assert {:error, {:stale, _}} =
             Review.ignore_pipeline_field(
               test,
               {:header, "response_header", "x-part"},
               :test,
               opts(ctx)
             )

    assert is_nil(fresh(ctx).ignored_diff_patterns)
  end
end
