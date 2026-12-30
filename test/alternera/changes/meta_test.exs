defmodule Alternera.Changes.MetaTest do
  @moduledoc """
  What a test or pipeline change event says about the write
  (`Changes.Meta`, spec 061): who made it, through what, from which page,
  what happened and to which record.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Changes.Meta
  alias Alternera.SystemActor
  alias Alternera.Testing.Test

  describe "actor_name/1" do
    test "a person by name, never by their address" do
      assert Meta.actor_name(%{name: "Anna", email: "a@x"}) == "Anna"
      assert Meta.actor_name(%{id: "user-1a2b", name: "", email: "a@x"}) == "Member 1a2b"
      assert Meta.actor_name(%{email: "a@x"}) == "A member"
    end

    test "the assistant's conversation key reads Assistant for <person>" do
      actor = put_key(%{name: "Bo", email: "b@x"}, %{conversation_id: "c1", name: "ignored"})
      assert Meta.actor_name(actor) == "Assistant for Bo"
    end

    test "a named API key by its name; an unnamed one by its person" do
      assert Meta.actor_name(put_key(%{name: "Bo"}, %{name: "deploy-agent"})) == "deploy-agent"
      assert Meta.actor_name(put_key(%{name: "Bo"}, %{role: :admin})) == "Bo"
    end

    test "no actor, the system actor, or no name at all: nil" do
      assert Meta.actor_name(nil) == nil
      assert Meta.actor_name(SystemActor.new()) == nil
      assert Meta.actor_name(%{}) == nil
    end
  end

  describe "via/1" do
    test "assistant, API key, user, system" do
      assert Meta.via(put_key(%{id: "u", name: "Bo"}, %{conversation_id: "c1"})) == :assistant
      assert Meta.via(put_key(%{id: "u", name: "Bo"}, %{name: "deploy-agent"})) == :api_key
      assert Meta.via(%{id: "u", name: "Bo"}) == :user
      assert Meta.via(SystemActor.new()) == :system
      assert Meta.via(nil) == :system
    end
  end

  describe "from_changeset/3" do
    setup do
      tenant = create_tenant()
      user = create_user(%{name: "Bo"})
      create_membership(user, tenant, "tenant_admin")
      %{tenant: tenant, user: user}
    end

    test "reads the action, the record's name, the actor and the origin", ctx do
      changeset =
        Test
        |> Ash.Changeset.for_create(:create, test_attrs(ctx.tenant),
          actor: ctx.user,
          tenant: ctx.tenant.id,
          context: %{change_origin: self()}
        )

      meta = Meta.from_changeset(changeset, %{name: "orders mock"})

      assert %Meta{
               action: :created,
               name: "orders mock",
               actor_name: "Bo",
               via: :user,
               origin: origin,
               at: %DateTime{time_zone: "Etc/UTC"}
             } = meta

      assert origin == self()
      assert meta.actor_id == ctx.user.id
    end

    test "update and destroy; no origin; the fallback actor; a name not loaded", ctx do
      record =
        Test
        |> Ash.Changeset.for_create(:create, test_attrs(ctx.tenant))
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      update = Ash.Changeset.for_update(record, :update, %{name: "q"}, tenant: ctx.tenant.id)
      meta = Meta.from_changeset(update, record, actor: ctx.user)
      assert %Meta{action: :updated, origin: nil, actor_name: "Bo", via: :user} = meta

      destroy = Ash.Changeset.for_destroy(record, :destroy, %{}, tenant: ctx.tenant.id)
      meta = Meta.from_changeset(destroy, %{name: %Ash.NotLoaded{}})
      assert %Meta{action: :destroyed, name: nil, actor_id: nil, via: :system} = meta
    end
  end

  defp put_key(actor, key), do: Map.put(actor, :__metadata__, %{api_key: key})

  defp test_attrs(tenant) do
    %{
      tenant_id: tenant.id,
      name: "t",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      response_text_body: "{}",
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    }
  end
end
