defmodule AlterneraProxy.Editing.DraftTest do
  @moduledoc """
  `Editing.Draft`: the compare-and-set on `rev`, the log cap, rebase,
  divergence, the dirty list, the policies and the pipeline-destroy cascade.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp opts(tenant), do: [actor: SystemActor.new(), tenant: tenant.id]

  defp start(tenant, attrs \\ %{}) do
    Draft
    |> Ash.Changeset.for_create(
      :start,
      Map.merge(
        %{
          tenant_id: tenant.id,
          kind: :pipeline,
          document_id: Ecto.UUID.generate(),
          document: %{"name" => "a"}
        },
        attrs
      ),
      opts(tenant)
    )
    |> Ash.create!()
  end

  defp apply_op(draft, tenant, base_rev, doc \\ %{"name" => "b"}) do
    draft
    |> Ash.Changeset.for_update(
      :apply_op,
      %{base_rev: base_rev, document: doc, entry: %{"rev" => base_rev + 1}, last_editor: "ann"},
      opts(tenant)
    )
    |> Ash.update()
  end

  test "start makes a clean draft at rev 0", %{tenant: t} do
    draft = start(t)
    assert draft.rev == 0
    refute draft.dirty
    assert draft.log == []
  end

  test "start refuses a duplicate key", %{tenant: t} do
    draft = start(t)
    assert_raise Ash.Error.Invalid, fn -> start(t, %{document_id: draft.document_id}) end
  end

  test "by_key finds the draft", %{tenant: t} do
    draft = start(t)

    found =
      Draft
      |> Ash.Query.for_read(
        :by_key,
        %{kind: :pipeline, document_id: draft.document_id},
        opts(t)
      )
      |> Ash.read_one!()

    assert found.id == draft.id

    assert Draft
           |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: draft.document_id}, opts(t))
           |> Ash.read_one!() == nil
  end

  test "apply_op from the current rev bumps it and logs the entry", %{tenant: t} do
    draft = start(t)
    assert {:ok, updated} = apply_op(draft, t, 0)
    assert updated.rev == 1
    assert updated.dirty
    assert updated.document == %{"name" => "b"}
    assert updated.last_editor == "ann"
    assert [%{"rev" => 1}] = updated.log
  end

  test "apply_op from a stale rev returns StaleRecord", %{tenant: t} do
    draft = start(t)
    {:ok, _} = apply_op(draft, t, 0)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             apply_op(draft, t, 0)
  end

  test "two writers from the same base: exactly one wins", %{tenant: t} do
    draft = start(t)

    results =
      1..2
      |> Enum.map(fn n ->
        Task.async(fn -> apply_op(draft, t, 0, %{"name" => "w#{n}"}) end)
      end)
      |> Task.await_many()

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, _}, &1)) == 1
  end

  test "the log keeps the last 500 entries", %{tenant: t} do
    draft = start(t)

    final =
      Enum.reduce(0..501, draft, fn rev, acc ->
        {:ok, next} = apply_op(acc, t, rev)
        next
      end)

    assert final.rev == 502
    assert length(final.log) == 500
    assert hd(final.log)["rev"] == 3
    assert List.last(final.log)["rev"] == 502
  end

  test "rebase resets dirty and divergence and keeps rev rising", %{tenant: t} do
    draft = start(t)
    {:ok, d1} = apply_op(draft, t, 0)

    {:ok, d2} =
      d1
      |> Ash.Changeset.for_update(
        :mark_diverged,
        %{diverged_at: DateTime.utc_now(), diverged_by: "bob"},
        opts(t)
      )
      |> Ash.update()

    assert d2.rev == 1
    assert d2.diverged_by == "bob"

    version_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    {:ok, d3} =
      d2
      |> Ash.Changeset.for_update(
        :rebase,
        %{
          base_rev: 1,
          document: %{"name" => "saved"},
          base_updated_at: now,
          base_version_id: version_id,
          entry: %{"rev" => 2, "op" => "rebase"},
          last_editor: "ann"
        },
        opts(t)
      )
      |> Ash.update()

    assert d3.rev == 2
    refute d3.dirty
    assert d3.diverged_at == nil
    assert d3.diverged_by == nil
    assert d3.document == %{"name" => "saved"}
    assert d3.base_version_id == version_id
    assert length(d3.log) == 2
  end

  test "dirty_for_kind returns the tenant's dirty drafts of the kind only", %{tenant: t} do
    other = TestHelpers.create_tenant()
    dirty = start(t)
    {:ok, dirty} = apply_op(dirty, t, 0)
    _clean = start(t)
    _test_kind = start(t, %{kind: :test}) |> apply_op(t, 0)
    other_dirty = start(other)
    {:ok, _} = apply_op(other_dirty, other, 0)

    ids =
      Draft
      |> Ash.Query.for_read(:dirty_for_kind, %{kind: :pipeline}, opts(t))
      |> Ash.read!()
      |> Enum.map(& &1.id)

    assert ids == [dirty.id]
  end

  test "a tenant member can read but not write", %{tenant: t} do
    user = TestHelpers.create_user(%{current_tenant_id: t.id})
    outsider = TestHelpers.create_user(%{})
    draft = start(t)

    assert [found] =
             Draft |> Ash.Query.for_read(:read, %{}, actor: user, tenant: t.id) |> Ash.read!()

    assert found.id == draft.id

    assert [] ==
             Draft |> Ash.Query.for_read(:read, %{}, actor: outsider, tenant: t.id) |> Ash.read!()

    assert {:error, %Ash.Error.Forbidden{}} =
             Draft
             |> Ash.Changeset.for_create(
               :start,
               %{tenant_id: t.id, kind: :pipeline, document_id: "x", document: %{}},
               actor: user,
               tenant: t.id
             )
             |> Ash.create()

    assert {:error, %Ash.Error.Forbidden{}} =
             draft
             |> Ash.Changeset.for_update(
               :apply_op,
               %{base_rev: 0, document: %{}, entry: %{}},
               actor: user,
               tenant: t.id
             )
             |> Ash.update()
  end

  test "destroying the pipeline deletes its draft", %{tenant: t} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: t.id,
        name: "p",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(authorize?: false, tenant: t.id)

    start(t, %{document_id: pipeline.id})

    pipeline |> Ash.Changeset.for_destroy(:destroy, %{}, opts(t)) |> Ash.destroy!()

    assert [] == Draft |> Ash.Query.for_read(:read, %{}, opts(t)) |> Ash.read!()
  end

  test "destroying a pipeline without a draft works", %{tenant: t} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: t.id,
        name: "p2",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(authorize?: false, tenant: t.id)

    assert :ok == pipeline |> Ash.Changeset.for_destroy(:destroy, %{}, opts(t)) |> Ash.destroy()
  end
end
