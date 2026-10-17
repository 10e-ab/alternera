defmodule ReactiveProxy.Testing.TestChangedBroadcastTest do
  @moduledoc """
  A Test write tells the tenant's `"tests:<tenant_id>"` topic; destroying a
  test also removes its editing draft.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Editing.Draft
  alias ReactiveProxy.SystemActor
  alias ReactiveProxy.TestHelpers
  alias ReactiveProxy.Testing.Test

  setup do
    tenant = TestHelpers.create_tenant()
    Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tests:#{tenant.id}")
    {:ok, tenant: tenant}
  end

  defp create_test(tenant) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "t",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      response_text_body: "{}",
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "create, update and destroy broadcast", %{tenant: t} do
    tid = t.id
    test = create_test(t)
    id = test.id
    assert_receive {:test_changed, ^tid, ^id}

    test
    |> Ash.Changeset.for_update(:update, %{name: "q"}, actor: SystemActor.new(), tenant: tid)
    |> Ash.update!()

    assert_receive {:test_changed, ^tid, ^id}

    Ash.destroy!(test, authorize?: false, tenant: tid)
    assert_receive {:tests_deleted, ^tid, [^id]}
  end

  test "a failed write broadcasts nothing", %{tenant: t} do
    test = create_test(t)
    assert_receive {:test_changed, _, _}

    assert {:error, _} =
             test
             |> Ash.Changeset.for_update(
               :update,
               %{name: "x", expected_updated_at: DateTime.add(test.updated_at, -5, :second)},
               actor: SystemActor.new(),
               tenant: t.id
             )
             |> Ash.update()

    refute_receive {:test_changed, _, _}, 100
  end

  test "destroying a test removes its editing draft", %{tenant: t} do
    test = create_test(t)
    opts = [actor: SystemActor.new(), tenant: t.id]

    Draft
    |> Ash.Changeset.for_create(
      :start,
      %{
        tenant_id: t.id,
        kind: :test,
        document_id: to_string(test.id),
        document: %{"name" => "a"}
      },
      opts
    )
    |> Ash.create!()

    Ash.destroy!(test, authorize?: false, tenant: t.id)

    assert {:ok, nil} =
             Draft
             |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: to_string(test.id)}, opts)
             |> Ash.read_one()
  end
end
