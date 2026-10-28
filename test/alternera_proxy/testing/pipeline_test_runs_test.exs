defmodule AlterneraProxy.Testing.PipelineTestRunsTest do
  @moduledoc """
  Spec 067 S4 (T044–T046): stored runs of pipeline tests. A run of a
  pipeline, a label group or the tenant stores itself and one result per
  enabled test, with the owner's version; the latest result per test and a
  test's history read them back.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestRun
  alias AlterneraProxy.Testing.PipelineTests

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    %{tenant: tenant, admin: admin}
  end

  defp set_header(value),
    do: %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => value}}]}
    }

  defp add_pipeline(tenant, host, labels \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "p#{System.unique_integer([:positive])}",
      host_pattern: host,
      labels: labels,
      implementation: [%{"id" => "up", "plugin" => "upstream"}],
      after: [set_header("1")]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp saved_test(tenant, pipeline, admin) do
    exchange =
      create_http_exchange(tenant, %{
        url: "http://#{pipeline.host_pattern}/parts/1",
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"a":1}),
        response_body_size: 7
      })

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)
    test
  end

  defp change_after(pipeline, value, tenant) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{after: [set_header(value)]})
    |> Ash.update!(authorize?: false, tenant: tenant.id)
  end

  test "a pipeline's run stores itself and a result per test, with the owner's version",
       %{tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, "a.example")
    test = saved_test(tenant, pipeline, admin)
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipeline_tests:#{tenant.id}")

    assert {:ok, run, [result]} =
             PipelineTests.run_scope({:pipeline, pipeline.id}, tenant.id, actor: admin)

    assert run.trigger == :manual
    assert run.actor_user_id == admin.id
    assert run.scope == %{"kind" => "pipeline", "pipeline_id" => pipeline.id}
    assert run.counts == %{"passed" => 1}
    assert result.pipeline_test_id == test.id
    assert result.outcome == :passed
    assert result.pipeline_version_id == PipelineTests.latest_version_id(pipeline.id, tenant.id)
    refute is_nil(result.pipeline_version_id)

    run_id = run.id
    assert_receive {:pipeline_test_run, ^run_id, %{"passed" => 1}}
  end

  test "a label group runs the tests of every pipeline carrying the label, each once",
       %{tenant: tenant, admin: admin} do
    a = add_pipeline(tenant, "a.example", %{"team" => "erp"})
    b = add_pipeline(tenant, "b.example", %{"team" => "erp"})
    other = add_pipeline(tenant, "c.example", %{"team" => "google"})
    for pipeline <- [a, b, other], do: saved_test(tenant, pipeline, admin)

    assert {:ok, _run, results} = PipelineTests.run_scope({:label, "team", "erp"}, tenant.id)
    assert results |> Enum.map(& &1.pipeline_id) |> Enum.sort() == Enum.sort([a.id, b.id])
  end

  test "a disabled test is left out", %{tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, "a.example")
    test = saved_test(tenant, pipeline, admin)
    {:ok, _} = PipelineTest.update(test, %{enabled: false}, actor: admin, tenant: tenant.id)

    assert {:ok, _run, []} = PipelineTests.run_scope(:all, tenant.id)
  end

  test "the latest result per test and a test's history name the versions",
       %{tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, "a.example")
    test = saved_test(tenant, pipeline, admin)

    {:ok, _run, _} = PipelineTests.run_scope({:pipeline, pipeline.id}, tenant.id)
    change_after(pipeline, "2", tenant)
    {:ok, _run, _} = PipelineTests.run_scope({:pipeline, pipeline.id}, tenant.id)

    assert %{outcome: :failed} = PipelineTests.latest_results([pipeline.id], tenant.id)[test.id]

    assert [%{outcome: :failed, version: later}, %{outcome: :passed, version: earlier}] =
             PipelineTests.history(test, tenant.id)

    assert later == earlier + 1
  end

  test "a run with no tests is stored with no counts", %{tenant: tenant} do
    assert {:ok, run, []} = PipelineTests.run_scope(:all, tenant.id, trigger: :schedule)
    assert run.counts == %{}

    assert [%{trigger: :schedule}] =
             Ash.read!(PipelineTestRun, tenant: tenant.id, authorize?: false)
  end

  test "a result holding a struct JSON cannot encode is stored, the struct as its text" do
    result = %{
      "url" => URI.parse("http://a.example/x"),
      "at" => ~U[2026-10-27 10:00:00Z],
      "status" => 200
    }

    ExUnit.CaptureLog.capture_log(fn ->
      assert %{"url" => url, "at" => "2026-10-27T10:00:00Z", "status" => 200} =
               PipelineTests.plain(result)

      assert url =~ "a.example"
    end)
  end
end
