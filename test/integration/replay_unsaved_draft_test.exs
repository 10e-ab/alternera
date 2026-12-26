defmodule Alternera.Integration.ReplayUnsavedDraftTest do
  @moduledoc """
  A request sent through a pipeline's unsaved draft: the shared editing draft
  (`Editing.UnsavedPipeline`) runs in place of the saved pipeline, served in
  the app (`Proxy.ReplayExecutor`'s `:open_draft`), with nothing saved. A draft
  that cannot run is refused and never falls back to the saved pipeline.
  """

  use Alternera.DataCase, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Editing.UnsavedPipeline
  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.ReplayExecutor

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  setup do
    tenant = create_tenant()
    user = create_user(%{name: "Unsaved"})
    create_membership(user, tenant, "tenant_admin")
    host = "unsaved-#{System.unique_integer([:positive])}.test"

    %{id: id} =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "unsaved: respond",
        host_pattern: host,
        enabled: true,
        priority: 10,
        on_receive: [answer("saved")]
      })

    pipeline = Ash.get!(Pipeline, id, tenant: tenant.id, authorize?: false)
    {:ok, tenant: tenant, user: user, host: host, pipeline: pipeline}
  end

  defp answer(body) do
    %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => body, "content_type" => "text/plain"}
    }
  end

  # The draft as a session writes it, its answer reading "unsaved".
  defp draft!(ctx, change \\ & &1, dirty \\ true) do
    document =
      ctx.pipeline
      |> Document.from_stored()
      |> Jason.encode!()
      |> String.replace(~s("saved"), ~s("unsaved"))
      |> Jason.decode!()
      |> change.()

    Draft
    |> Ash.Changeset.for_create(:start, %{
      tenant_id: ctx.tenant.id,
      kind: :pipeline,
      document_id: to_string(ctx.pipeline.id),
      document: document,
      dirty: dirty,
      base_updated_at: ctx.pipeline.updated_at,
      last_editor: "someone"
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp send_request(ctx, extra) do
    ReplayExecutor.replay(
      Map.merge(
        %{
          method: "GET",
          url: "http://#{ctx.host}/health",
          headers: [{"Host", ctx.host}],
          body: nil,
          client_protocol: "HTTP/1.1",
          mode: :proxy,
          tenant_id: ctx.tenant.id,
          direction: :forward
        },
        extra
      ),
      timeout: 10_000
    )
  end

  for direction <- [:forward, :reverse] do
    test "runs the unsaved changes on a #{direction} request, and saves nothing", ctx do
      draft!(ctx)
      assert {:ok, pipeline} = UnsavedPipeline.read(ctx.pipeline, ctx.user)

      assert {:ok, %{status: 200, body: "unsaved"}} =
               send_request(ctx, %{open_draft: pipeline, direction: unquote(direction)})

      assert {:ok, %{status: 200, body: "saved"}} =
               send_request(ctx, %{in_app: true, direction: unquote(direction)})

      stored = Ash.get!(Pipeline, ctx.pipeline.id, tenant: ctx.tenant.id, authorize?: false)
      assert stored.revision == ctx.pipeline.revision
      assert stored.updated_at == ctx.pipeline.updated_at
    end
  end

  test "runs a draft that switches a disabled pipeline on", ctx do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{enabled: false})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    stored = Ash.get!(Pipeline, ctx.pipeline.id, tenant: ctx.tenant.id, authorize?: false)
    ctx = %{ctx | pipeline: stored}
    draft!(ctx, &Map.put(&1, "enabled", true))

    assert {:ok, pipeline} = UnsavedPipeline.read(stored, ctx.user)
    assert {:ok, %{body: "unsaved"}} = send_request(ctx, %{open_draft: pipeline})
  end

  test "another tenant's draft is refused", ctx do
    draft!(ctx)
    {:ok, pipeline} = UnsavedPipeline.read(ctx.pipeline, ctx.user)
    other = create_tenant()

    result = send_request(%{ctx | tenant: other}, %{open_draft: pipeline})
    refute match?({:ok, %{status: 200}}, result)
  end

  test "a draft that cannot run is refused with the reason", ctx do
    assert {:error, :none} = UnsavedPipeline.read(ctx.pipeline, ctx.user)

    draft = draft!(ctx, &Map.put(&1, "name", ""))
    assert {:error, {:invalid, [_ | _]}} = UnsavedPipeline.read(ctx.pipeline, ctx.user)
    Ash.destroy!(draft, authorize?: false, tenant: ctx.tenant.id)

    draft = draft!(ctx, &Map.put(&1, "enabled", false))
    assert {:error, :disabled} = UnsavedPipeline.read(ctx.pipeline, ctx.user)
    Ash.destroy!(draft, authorize?: false, tenant: ctx.tenant.id)

    draft!(ctx, & &1, false)
    assert {:error, :none} = UnsavedPipeline.read(ctx.pipeline, ctx.user)
  end

  test "someone outside the tenant reads no draft", ctx do
    draft!(ctx)
    assert {:error, _none} = UnsavedPipeline.read(ctx.pipeline, create_user(%{name: "Outside"}))
  end

  test "the calls its steps make keep the draft", ctx do
    request = %{auth_info: %{open_draft: ctx.pipeline}}

    assert %{open_draft: %Pipeline{}, request_draft: nil} =
             OutboundCall.context_fields(%{exchange_request: request, tenant_id: ctx.tenant.id})
  end
end
