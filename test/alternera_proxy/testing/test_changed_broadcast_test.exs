defmodule AlterneraProxy.Testing.TestChangedBroadcastTest do
  @moduledoc """
  A Test write tells the tenant's `"tests:<tenant_id>"` topic, with who made
  it and from where (`Changes.Meta`, spec 061); destroying a test also removes
  its editing draft.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Changes.Meta
  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Test

  setup do
    tenant = TestHelpers.create_tenant()
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "tests:#{tenant.id}")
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
    assert_receive {:test_changed, ^tid, ^id, %Meta{action: :created, name: "t"}}

    test =
      test
      |> Ash.Changeset.for_update(:update, %{name: "q"}, actor: SystemActor.new(), tenant: tid)
      |> Ash.update!()

    assert_receive {:test_changed, ^tid, ^id, %Meta{action: :updated, name: "q", via: :system}}

    Ash.destroy!(test, authorize?: false, tenant: tid)
    assert_receive {:tests_deleted, ^tid, [^id], %Meta{action: :destroyed, name: "q"}}
  end

  test "the event names the actor and carries the page that wrote", %{tenant: t} do
    user = TestHelpers.create_user(%{name: "Bo"})
    TestHelpers.create_membership(user, t, "tenant_admin")
    test = create_test(t)
    assert_receive {:test_changed, _, _, _}

    test
    |> Ash.Changeset.for_update(:update, %{name: "q"},
      actor: user,
      tenant: t.id,
      context: %{change_origin: self()}
    )
    |> Ash.update!()

    me = self()
    user_id = user.id

    assert_receive {:test_changed, _, _,
                    %Meta{actor_id: ^user_id, actor_name: "Bo", via: :user, origin: ^me}}
  end

  test "recording staleness state broadcasts nothing", %{tenant: t} do
    test = create_test(t)
    assert_receive {:test_changed, _, _, _}

    test
    |> Ash.Changeset.for_update(:record_staleness_state, %{update_available: true}, tenant: t.id)
    |> Ash.update!(authorize?: false)

    refute_receive {:test_changed, _, _, _}, 100
  end

  test "a failed write broadcasts nothing", %{tenant: t} do
    test = create_test(t)
    assert_receive {:test_changed, _, _, _}

    assert {:error, _} =
             test
             |> Ash.Changeset.for_update(
               :update,
               %{name: "x", expected_updated_at: DateTime.add(test.updated_at, -5, :second)},
               actor: SystemActor.new(),
               tenant: t.id
             )
             |> Ash.update()

    refute_receive {:test_changed, _, _, _}, 100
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
