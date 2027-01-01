defmodule Alternera.Proxy.SignInCopy.TakenAccessTest do
  # async: false — the offline mode, the vault's key, the health check, the copy
  # and the sign-in caches are global to the node.
  use Alternera.DataCase, async: false

  import Alternera.OutageHelpers
  import Alternera.TestHelpers
  import Ecto.Query, only: [from: 2]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Accounts.Notification
  alias Alternera.Accounts.User
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Proxy.SignInCopy.Pending
  alias Alternera.Repo

  setup do
    Authenticator.init_cache()
    answers = start_health_check()
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: tenant.id})
    user = create_user(%{current_tenant_id: tenant.id})
    client = create_client(tenant, %{auth_methods: [:password, :ip]})
    turn_on()
    Loader.settle()
    %{answers: answers, tenant: tenant, admin: admin, user: user, client: client}
  end

  defp write_back(ctx) do
    come_back(ctx)
    :ok = Pending.write_now()
    refute Pending.any?()
  end

  test "a blocked user is out at once, and blocked in the database when it is back", ctx do
    go_offline(ctx)
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, "user_status:#{ctx.user.id}")
    refute SignInCopy.user(ctx.user.id).disabled

    assert :ok = SignInCopy.take_access(:user, ctx.user.id, ctx.admin)
    assert SignInCopy.user(ctx.user.id).disabled
    assert_receive :user_disabled

    email = to_string(ctx.user.email)
    assert [%{kind: :user, taken: %{by: by, at: %DateTime{}}}] = SignInCopy.find_access(email, 10)
    assert by == (ctx.admin.name || to_string(ctx.admin.email))

    write_back(ctx)
    assert Repo.get!(User, ctx.user.id).disabled

    assert [%{message: message}] =
             Notification
             |> Ash.read!(authorize?: false)
             |> Enum.filter(&String.starts_with?(&1.reference_id || "", "taken_access:"))

    assert message =~ "blocked the user #{ctx.user.name || email}"
  end

  test "a client that was turned off signs in no more, from a cache neither", ctx do
    ip = "10.77.0.9"
    create_proxy_ip(ctx.client, ctx.tenant, ip)
    go_offline(ctx)
    assert SignInCopy.active(SignInCopy.client(ctx.client.id))

    matched = {:ok, %{client_id: ctx.client.id}}
    assert SignInCopy.certificate(matched) == matched

    assert :ok = SignInCopy.take_access(:client, ctx.client.id, ctx.admin)
    refute SignInCopy.active(SignInCopy.client(ctx.client.id))
    assert SignInCopy.address(ip) == []
    assert SignInCopy.certificate(matched) == {:error, :user_inactive}

    write_back(ctx)
    refute Repo.get!(Client, ctx.client.id).active
  end

  test "keys are revoked", ctx do
    key =
      Ash.create!(
        ClientApiKey,
        %{client_id: ctx.client.id, tenant_id: ctx.tenant.id, name: "key"},
        authorize?: false,
        tenant: ctx.tenant.id
      )

    api_key = create_api_key(ctx.user, ctx.tenant)
    go_offline(ctx)

    assert :ok = SignInCopy.take_access(:client_key, key.id, ctx.admin)
    assert :ok = SignInCopy.take_access(:api_key, api_key.id, ctx.admin)
    refute SignInCopy.client_key(key.id).active

    write_back(ctx)
    refute Repo.get!(ClientApiKey, key.id).active
    assert Repo.get!(ApiKey, api_key.id).disabled
  end

  test "only an administrator takes access, not their own, and only in an outage", ctx do
    assert {:error, _} = SignInCopy.take_access(:user, ctx.user.id, ctx.admin)
    go_offline(ctx)
    assert {:error, _} = SignInCopy.take_access(:client, ctx.client.id, ctx.user)
    # The flag is the copy's, not what the caller holds.
    forged = %{ctx.user | is_super_admin: true}
    assert {:error, _} = SignInCopy.take_access(:client, ctx.client.id, forged)
    assert {:error, _} = SignInCopy.take_access(:user, ctx.admin.id, ctx.admin)
    assert {:error, _} = SignInCopy.take_access(:client, Ash.UUID.generate(), ctx.admin)
    refute Pending.any?()

    :ok = SignInCopy.take_access(:user, ctx.user.id, ctx.admin)
    second = %{ctx.user | is_super_admin: true}
    assert {:error, _} = SignInCopy.take_access(:client, ctx.client.id, second)
  end

  test "a node that comes back with an old file does not take it away again", ctx do
    go_offline(ctx)
    :ok = SignInCopy.take_access(:client, ctx.client.id, ctx.admin)
    entries = Pending.all()
    write_back(ctx)

    Repo.update_all(from(c in Client, where: c.id == ^ctx.client.id), set: [active: true])
    sealed = SealedTerm.seal(entries)
    send(Process.whereis(Pending), {:entries, :other@host, sealed})
    :sys.get_state(Pending)
    assert Pending.any?()
    :ok = Pending.write_now()
    refute Pending.any?()
    assert Repo.get!(Client, ctx.client.id).active
  end
end
