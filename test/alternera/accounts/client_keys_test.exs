defmodule Alternera.Accounts.ClientKeysTest do
  @moduledoc """
  A guest who handles a client's keys (plan 072 phase 9): the right is an
  Ash policy on `ClientApiKey` (`Checks.HandlesClientKeys`), so the guest
  makes, replaces, ends and removes that client's keys and nothing else;
  a replaced key works seven more days; the key log keeps who did what and
  never the hash; a person without the part, or whose login is taken away,
  is refused.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.{ClientApiKey, ClientKeys, GuestLogins, User}
  alias Alternera.Landscape.{Guests, People}
  alias Alternera.SystemActor

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    shop = create_client(tenant, %{display_name: "Web shop"})
    other = create_client(tenant, %{display_name: "Warehouse"})

    {:ok, anna} =
      People.create(tenant.id, admin, %{
        name: "Anna Reed",
        email: "anna#{System.unique_integer([:positive])}@example.com"
      })

    {:ok, _} = Guests.invite(anna, admin, %{"email" => anna.email})
    login = GuestLogins.of_person(tenant.id, anna.id)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    {:ok, anna} = People.get(tenant.id, admin, anna.id)

    {:ok, made_by_admin, _text} = ClientKeys.make(tenant.id, shop.id, "checkout", admin)
    {:ok, elsewhere, _text} = ClientKeys.make(tenant.id, other.id, "stock", admin)

    %{
      tenant: tenant,
      admin: admin,
      shop: shop,
      other: other,
      anna: anna,
      user: user,
      login: login,
      checkout: made_by_admin,
      elsewhere: elsewhere
    }
  end

  test "without the part a guest sees and makes no key", ctx do
    assert {:ok, []} = ClientKeys.list(ctx.tenant.id, ctx.shop.id, ctx.user)

    assert {:error, %Ash.Error.Forbidden{}} =
             ClientKeys.make(ctx.tenant.id, ctx.shop.id, "mine", ctx.user)

    assert {:error, %Ash.Error.Forbidden{}} = ClientKeys.end_now(ctx.checkout, ctx.user)
  end

  test "with the part a guest handles that client's keys and no other's", ctx do
    {:ok, _} = People.set_client_part(ctx.anna, ctx.shop, ctx.admin, true)

    assert {:ok, [%{id: id}]} = ClientKeys.list(ctx.tenant.id, ctx.shop.id, ctx.user)
    assert id == ctx.checkout.id
    assert {:ok, []} = ClientKeys.list(ctx.tenant.id, ctx.other.id, ctx.user)

    assert {:error, %Ash.Error.Forbidden{}} =
             ClientKeys.make(ctx.tenant.id, ctx.other.id, "x", ctx.user)

    assert {:error, _} = ClientKeys.remove(ctx.elsewhere, ctx.user)

    {:ok, made, text} = ClientKeys.make(ctx.tenant.id, ctx.shop.id, "product pages", ctx.user)
    assert String.starts_with?(text, ClientApiKey.key_prefix())
    assert made.key_hint == binary_part(text, 0, byte_size(made.key_hint))

    # Replacing keeps the old key working seven more days.
    {:ok, new, new_text, old} = ClientKeys.replace(ctx.checkout, ctx.user)
    assert new.name == "checkout" and new_text != text
    assert DateTime.diff(old.expires_at, DateTime.utc_now(), :day) in 6..7
    assert ClientKeys.works?(old)

    # "End it now" stops it at once; removing deletes it.
    {:ok, ended} = ClientKeys.end_now(old, ctx.user)
    refute ClientKeys.works?(ended)
    assert :ok = ClientKeys.remove(made, ctx.user)

    # Any other change is the admin's.
    assert {:error, %Ash.Error.Forbidden{}} =
             new
             |> Ash.Changeset.for_update(:update, %{expires_at: nil, active: true},
               actor: ctx.user,
               tenant: ctx.tenant.id
             )
             |> Ash.update()

    {:ok, log} = ClientKeys.log(ctx.tenant.id, ctx.shop.id, ctx.admin)
    whats = Enum.map(log, &{&1.what, &1.name, &1.who && &1.who.id})
    assert {:removed, "product pages", ctx.user.id} in whats
    assert {:ended, "checkout", ctx.user.id} in whats
    assert {:phased_out, "checkout", ctx.user.id} in whats
    assert {:made, "checkout", ctx.admin.id} in whats
    refute Enum.any?(log, &Map.has_key?(&1, :key_hash))

    {:ok, versions} = Ash.read(ClientApiKey.Version, authorize?: false, tenant: ctx.tenant.id)
    refute Enum.any?(versions, &Map.has_key?(&1.changes, "key_hash"))
    assert {:ok, ^log} = ClientKeys.log(ctx.tenant.id, ctx.shop.id, ctx.user)
  end

  test "taking the login away ends the right; the part stays", ctx do
    {:ok, _} = People.set_client_part(ctx.anna, ctx.shop, ctx.admin, true)
    :ok = GuestLogins.take_away(ctx.login, ctx.admin)

    assert {:ok, []} = ClientKeys.list(ctx.tenant.id, ctx.shop.id, ctx.user)

    assert {:error, %Ash.Error.Forbidden{}} =
             ClientKeys.make(ctx.tenant.id, ctx.shop.id, "x", ctx.user)

    assert {:ok, [_part]} = People.client_parts(ctx.anna, ctx.admin)
  end

  test "a part never reaches a client of another tenant", ctx do
    elsewhere = create_tenant()
    foreign = create_client(elsewhere, %{display_name: "Their shop"})
    elsewhere_admin = create_user(%{current_tenant_id: elsewhere.id})

    {:ok, foreign_key, _text} =
      ClientKeys.make(elsewhere.id, foreign.id, "theirs", elsewhere_admin)

    # A part naming another tenant's client, as a crafted id would make it.
    {:ok, _} = People.set_client_part(ctx.anna, foreign, ctx.admin, true)

    assert {:ok, []} = ClientKeys.list(elsewhere.id, foreign.id, ctx.user)

    assert {:error, %Ash.Error.Forbidden{}} =
             ClientKeys.make(elsewhere.id, foreign.id, "mine", ctx.user)

    assert {:error, _} = ClientKeys.end_now(foreign_key, ctx.user)
  end

  test "makers names who made each key, beyond the log's newest entries", ctx do
    {:ok, keys} = ClientKeys.list(ctx.tenant.id, ctx.shop.id, ctx.admin)
    {:ok, makers} = ClientKeys.makers(ctx.tenant.id, keys)
    assert makers[ctx.checkout.id].id == ctx.admin.id
    assert {:ok, %{}} = ClientKeys.makers(ctx.tenant.id, [])
  end

  test "only an admin gives the part", ctx do
    assert {:error, %Ash.Error.Forbidden{}} =
             People.set_client_part(ctx.anna, ctx.shop, ctx.user, true)
  end
end
