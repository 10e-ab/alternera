defmodule AlterneraProxy.Testing.PipelineTestCreatorTest do
  @moduledoc """
  Spec 067 S9 (T077, T078): `pipeline` as a value of the capture headers,
  and what CREATE, UPDATE and DELETE do with it: a test of the innermost
  pipeline that applied, saved once per test id and input, refreshed by
  UPDATE, removed by DELETE, with a mock's depth and URL filters.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestCreator
  alias AlterneraProxy.Testing.TestMatcher

  setup do
    tenant = TestHelpers.create_tenant()

    wrapper =
      add_pipeline(tenant, %{
        priority: 10,
        implementation: [%{"id" => "n", "plugin" => "continue"}]
      })

    endpoint = add_pipeline(tenant, %{priority: 100})
    %{tenant: tenant, wrapper: wrapper, endpoint: endpoint}
  end

  defp add_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "a.example",
          implementation: [%{"id" => "up", "plugin" => "upstream"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp exchange(ctx, attrs \\ %{}) do
    create_http_exchange(
      ctx.tenant,
      Map.merge(
        %{
          url: "http://a.example/parts/1",
          request_headers: %{
            "alternera-proxy-test-id" => "cap-1",
            "alternera-proxy-test-create" => "pipeline"
          },
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: [ctx.wrapper.id, ctx.endpoint.id],
          response_storage_type: :inline_text,
          response_text_body: "v1",
          response_body_size: 2
        },
        attrs
      )
    )
  end

  defp tests(ctx), do: Ash.read!(PipelineTest, tenant: ctx.tenant.id, authorize?: false)

  test "the CREATE header takes pipeline beside mock and spy; true stays mock" do
    assert {:auto_create, "t", %{types: [:pipeline]}} =
             TestMatcher.check_test_header(%{
               "ALTERNERA-PROXY-TEST-ID" => "t",
               "ALTERNERA-PROXY-TEST-CREATE" => "pipeline"
             })

    assert {:auto_create, "t", %{types: [:mock, :pipeline]}} =
             TestMatcher.check_test_header(%{
               "ALTERNERA-PROXY-TEST-ID" => "t",
               "ALTERNERA-PROXY-TEST-CREATE" => "mock,pipeline"
             })

    assert {:auto_create, "t", %{types: [:mock]}} =
             TestMatcher.check_test_header(%{
               "ALTERNERA-PROXY-TEST-ID" => "t",
               "ALTERNERA-PROXY-TEST-CREATE" => "true"
             })
  end

  test "CREATE saves a test of the innermost pipeline, once per input", ctx do
    view = exchange(ctx)

    assert {:ok, test} = PipelineTestCreator.create_from_view(view, "cap-1", ctx.tenant.id, %{})
    assert test.pipeline_id == ctx.endpoint.id
    assert test.capture_test_id == "cap-1"
    refute Map.has_key?(test.input["headers"], "alternera-proxy-test-create")
    refute Map.has_key?(test.input["headers"], "alternera-proxy-test-id")

    again = exchange(ctx)

    assert {:skipped, :already_exists} =
             PipelineTestCreator.create_from_view(again, "cap-1", ctx.tenant.id, %{})

    assert [_one] = tests(ctx)
  end

  test "an exchange no pipeline applied to creates nothing", ctx do
    view = exchange(ctx, %{applied_pipeline_ids: []})

    assert {:skipped, :no_pipeline} =
             PipelineTestCreator.create_from_view(view, "cap-1", ctx.tenant.id, %{})

    assert tests(ctx) == []
  end

  test "the URL filters apply as for a mock", ctx do
    view = exchange(ctx)

    assert {:skipped, :excluded} =
             PipelineTestCreator.create_from_view(view, "cap-1", ctx.tenant.id, %{
               exclude_url: "parts"
             })

    assert tests(ctx) == []
  end

  test "UPDATE refreshes the saved answer and the snapshot; DELETE removes the tests", ctx do
    {:ok, test} = PipelineTestCreator.create_from_view(exchange(ctx), "cap-1", ctx.tenant.id, %{})

    newer = exchange(ctx, %{response_text_body: "v2"})
    :ok = PipelineTestCreator.update_from_view(newer, "cap-1", ctx.tenant.id)

    [updated] = tests(ctx) |> Ash.load!(:stubs, authorize?: false)
    assert updated.id == test.id
    assert [%{response_text_body: "v2"}] = updated.stubs
    refute updated.expectations == test.expectations

    :ok = PipelineTestCreator.delete("cap-1", ctx.tenant.id)
    assert tests(ctx) == []
  end
end
