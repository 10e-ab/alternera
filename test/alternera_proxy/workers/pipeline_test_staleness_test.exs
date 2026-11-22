defmodule AlterneraProxy.Workers.PipelineTestStalenessTest do
  @moduledoc """
  Spec 067 S7 (T064): staleness on a pipeline test's stubs. The upstream
  stub is checked as a mock (`Testing.StubView`) against newer traffic for
  the same request; a changed answer becomes a candidate owned by the stub
  (`pipeline_test_stub_id`), and the stub carries the update badge.
  **Update the saved answer** writes the stub, settles the candidate and
  reruns the owner's tests; **Ignore this field** writes the pipeline
  test's rule and sweeps the candidate.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTestApi
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.PipelineTestStub
  alias AlterneraProxy.Testing.Review
  alias AlterneraProxy.Testing.TestUpdateCandidate
  alias AlterneraProxy.Workers.TestStalenessChecker

  require Ash.Query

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

    # Outside the staleness window (24 h): the saved answer is not a live
    # sample of its own.
    saved = exchange(tenant, pipeline, ~s({"partNo":"1","stock":3}), -2 * 86_400)
    {:ok, test} = PipelineTests.save_from_exchange(saved.id, pipeline.id, admin, tenant.id)

    # Compared in full, values too, as a mock is: the structure-only
    # default is `PipelineTestStructureStalenessTest`'s.
    test =
      test
      |> Ash.Changeset.for_update(:update, %{staleness: %{"compare" => "full"}})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, admin: admin, pipeline: pipeline, saved: test}
  end

  defp exchange(tenant, pipeline, body, offset_s) do
    ListFixtures.create_http_exchange(tenant, %{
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
    })
    |> backdate(offset_s)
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

  defp stub(ctx) do
    PipelineTestStub
    |> Ash.Query.filter(pipeline_test_id == ^ctx.saved.id and kind == :upstream)
    |> Ash.read_one!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp candidates(ctx) do
    stub_id = stub(ctx).id

    TestUpdateCandidate
    |> Ash.Query.filter(pipeline_test_stub_id == ^stub_id)
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp opts(ctx), do: [actor: ctx.admin, tenant: ctx.tenant.id]

  describe "the tenant's pipeline test switch (pipeline_test_staleness_enabled)" do
    setup ctx do
      exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":7}), -60)

      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update_testing, %{pipeline_test_staleness_enabled: false})
        |> Ash.update!(authorize?: false)

      %{tenant: tenant}
    end

    test "off, an on-demand check reports it is off and checks no stub", ctx do
      assert %{disabled: true, stubs_checked: 0, candidates_created: 0} =
               TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

      assert candidates(ctx) == []
      assert stub(ctx).last_staleness_check_at == nil
    end

    test "off, the tenant scan skips the stubs", ctx do
      assert {:ok, %{stubs_checked: 0}} =
               TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => ctx.tenant.id}})

      assert candidates(ctx) == []
    end

    test "off, the API refuses the check", ctx do
      assert {:error, %Ash.Error.Forbidden{} = error} =
               PipelineTestApi.check_staleness(
                 %{id: ctx.saved.id},
                 %{actor: ctx.admin, tenant: ctx.tenant.id}
               )

      assert Exception.message(error) =~ "off in this tenant's settings"
    end

    test "on again, the stub is checked", ctx do
      ctx.tenant
      |> Ash.Changeset.for_update(:update_testing, %{pipeline_test_staleness_enabled: true})
      |> Ash.update!(authorize?: false)

      assert %{stubs_checked: 1, candidates_created: 1} =
               TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)
    end
  end

  test "unchanged traffic finds nothing", ctx do
    exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":3}), -60)

    assert %{test_found: true, stubs_checked: 1, candidates_created: 0} =
             TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

    assert candidates(ctx) == []
    assert stub(ctx).last_staleness_check_at
  end

  # A staleness sample is only an answer the upstream gave: an exchange a
  # pipeline, a cache or a mock answered (or whose upstream failed) is no
  # newer version of the upstream's answer, however different it is.
  for {upstream, answered_by} <- [
        {"not_called", "pipeline"},
        {"not_called", "cache"},
        {"not_called", "mock"},
        {"failed", nil},
        {nil, "pipeline"}
      ] do
    test "an exchange with upstream #{inspect(upstream)}, answered by #{inspect(answered_by)}, " <>
           "is no sample",
         ctx do
      ListFixtures.create_http_exchange(ctx.tenant, %{
        url: "http://parts.example/parts/1",
        method: "GET",
        direction: :reverse,
        request_headers: %{"accept" => "application/json", "host" => "parts.example"},
        status_code: 200,
        upstream: unquote(upstream),
        answered_by: unquote(answered_by),
        applied_pipeline_ids: [ctx.pipeline.id],
        response_headers: %{"content-type" => "application/json; charset=utf-8"},
        response_content_type: "application/json",
        response_storage_type: :inline_text,
        response_text_body: ~s({"status":"UP"}),
        response_body_size: 15,
        requested_at: DateTime.add(DateTime.utc_now(), -60, :second)
      })
      |> backdate(-60)

      assert %{stubs_checked: 1, candidates_created: 0} =
               TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

      assert candidates(ctx) == []
      refute stub(ctx).update_available
    end
  end

  test "a changed answer becomes the stub's candidate, and Update the saved answer takes it",
       ctx do
    newer = exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":7}), -60)

    assert %{candidates_created: created} =
             TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

    assert created >= 1
    assert [candidate | _] = candidates(ctx)
    assert candidate.test_id == nil
    assert stub(ctx).update_available

    assert {:ok, %{stub: stub, candidate: settled}} =
             Review.update_stub_answer(candidate.id, opts(ctx))

    assert stub.response_text_body == ~s({"partNo":"1","stock":7})
    assert stub.last_updated_from_exchange_id == newer.id
    assert settled.applied_at

    # The test ran again on the new answer: its snapshot holds the old
    # stock, so the stored run fails and goes to Review failures.
    assert [%{id: id}] = PipelineTests.failing_tests(:all, ctx.tenant.id)
    assert id == ctx.saved.id
  end

  test "the updates of a scope, their count per test, and what each may ignore", ctx do
    newer = exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":7}), -60)
    TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

    assert [%{candidate: candidate, test: test, stub: stub}] =
             PipelineTests.pending_updates({:pipeline, ctx.pipeline.id}, ctx.tenant.id)

    assert test.id == ctx.saved.id
    assert %{} = counts = PipelineTests.update_counts([ctx.saved.id], ctx.tenant.id)
    assert counts[ctx.saved.id] == 1

    assert [{:body, "response_body", "$.stock"}] =
             PipelineTests.update_ignorable(test, candidate, stub, newer)
  end

  test "Ignore this field covers the change and sweeps the candidate", ctx do
    exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":7}), -60)
    TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)
    assert [candidate | _] = candidates(ctx)

    assert {:ok, _test} =
             Review.ignore_stub_change(
               candidate.id,
               {:body, "response_body", "$.stock"},
               :test,
               opts(ctx)
             )

    assert Enum.all?(candidates(ctx), &(&1.dismissed_at != nil))
    refute stub(ctx).update_available
  end

  test "the tenant scan checks the stubs that are due", ctx do
    exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":7}), -60)

    assert {:ok, %{stubs_checked: 1, candidates_created: created}} =
             TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => ctx.tenant.id}})

    assert created >= 1
    assert [_ | _] = candidates(ctx)
  end

  test "without test_staleness an update's ignore is refused", ctx do
    exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":7}), -60)
    TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)
    assert [candidate | _] = candidates(ctx)

    AlterneraProxy.Licensing.put_test_override(:features, %{test_staleness: false})
    on_exit(fn -> AlterneraProxy.Licensing.delete_test_override(:features) end)

    assert {:error, :not_licensed} =
             Review.ignore_stub_change(
               candidate.id,
               {:body, "response_body", "$.stock"},
               :test,
               opts(ctx)
             )
  end

  test "a mock's candidate is not a stub's", ctx do
    assert {:error, _} = Review.update_stub_answer(Ecto.UUID.generate(), opts(ctx))
  end
end
