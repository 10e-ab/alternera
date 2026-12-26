defmodule Alternera.Intakes.DraftIntoPipelineRollbackTest do
  @moduledoc """
  A draft whose last write fails, after the pipeline was saved and the tests
  were moved: all of it is undone.
  """

  # async: false — a trigger on a shared table makes the last write fail, and
  # adding it waits for, and holds up, every other test that writes a draft.
  use Alternera.DataCase, async: false

  import Alternera.SpecsFixtures
  import ExUnit.CaptureLog

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Repo
  alias Alternera.TestHelpers

  test "a draft that cannot be removed leaves the pipeline as it was" do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    opts = [authorize?: false, tenant: tenant.id]

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = pipeline!(tenant, "orders")
    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Orders", %{}, [])
    {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, draft} = Drafts.take(request, pipeline.id, admin)

    draft =
      draft
      |> Ash.Changeset.for_update(
        :update,
        %{definition: Map.put(draft.definition, "description", "From the draft")},
        actor: admin,
        tenant: tenant.id
      )
      |> Ash.update!()

    Repo.query!("""
    CREATE FUNCTION pg_temp.keep_draft() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RAISE EXCEPTION 'kept'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER keep_draft BEFORE DELETE ON pipeline_request_drafts
    FOR EACH ROW EXECUTE FUNCTION pg_temp.keep_draft()
    """)

    Phoenix.PubSub.subscribe(Alternera.PubSub, RequestDraft.topic(tenant.id))

    capture_log(fn ->
      assert {:error, error} = Drafts.put_into_pipeline(draft, admin)
      assert Exception.message(error) =~ "kept"
    end)

    kept = Ash.get!(Pipeline, pipeline.id, opts)
    assert {kept.revision, kept.description} == {pipeline.revision, pipeline.description}
    assert Ash.get!(RequestDraft, draft.id, opts)
    refute_received {:request_draft_deleted, _tenant, _id, _meta}
  end
end
