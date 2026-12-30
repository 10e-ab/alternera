defmodule Alternera.Proxy.ClientSecretSignInTest do
  @moduledoc """
  A client ID and secret from another platform
  (`Accounts.ClientApiKey`'s `:add_existing`) and its sign-in at a reverse
  site (`Proxy.ApiKeySignIn.attempt_pair/3` through `Proxy.ReverseSignIn`),
  apart from the codecs.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.{Client, ClientApiKey, ClientKeys}
  alias Alternera.Pipelines.Store.ResponseLookup
  alias Alternera.Proxy.ApiKeySignIn
  alias Alternera.Proxy.ClientUse.Flusher
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.Proxy.ReverseSite
  alias Alternera.TestHelpers

  @id "0a1b2c3d-orders"
  @secret "s3cr3t-of-the-old-platform"

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    site_id = Ecto.UUID.generate()

    client =
      TestHelpers.create_client(tenant, %{auth_methods: [:api_key], reverse_site_ids: [site_id]})

    pair = add!(client, tenant, admin)

    {:ok,
     tenant: tenant,
     admin: admin,
     client: client,
     pair: pair,
     reverse: %{
       site_id: site_id,
       sign_in: :required,
       sign_in_methods: [:client_secret],
       client_id_header: "client-id",
       client_secret_header: "client-secret"
     }}
  end

  defp add(client, tenant, actor, attrs \\ %{}) do
    ClientApiKey.add_existing(
      Map.merge(
        %{
          client_id: client.id,
          tenant_id: tenant.id,
          name: "orders",
          existing_client_id: @id,
          secret: @secret
        },
        attrs
      ),
      actor: actor,
      tenant: tenant.id
    )
  end

  defp add!(client, tenant, actor) do
    {:ok, pair} = add(client, tenant, actor)
    pair
  end

  defp headers(id \\ @id, secret \\ @secret), do: [{"client-id", id}, {"client-secret", secret}]

  defp check(ctx, headers, changes \\ %{}),
    do: ReverseSignIn.check(Map.merge(ctx.reverse, changes), headers, ctx.tenant.id)

  defp update!(pair, ctx, attrs),
    do: ClientApiKey.update!(pair, attrs, actor: ctx.admin, tenant: ctx.tenant.id)

  describe "adding a pair" do
    test "keeps the ID and only a hash of the secret", ctx do
      assert ctx.pair.existing_client_id == @id
      assert ctx.pair.key_hint == @id
      assert ctx.pair.key_hash == ClientApiKey.pair_hash(ctx.tenant.id, @id, @secret)
      refute inspect(Map.from_struct(ctx.pair)) =~ @secret

      assert {:ok, [version]} =
               ClientApiKey.Version
               |> Ash.Query.filter_input(client_id: ctx.client.id)
               |> Ash.read(authorize?: false, tenant: ctx.tenant.id)

      refute inspect(Map.from_struct(version)) =~ @secret
      refute inspect(version.changes) =~ ctx.pair.key_hash
    end

    test "the same pair is taken once in a tenant, and again in another", ctx do
      assert {:error, _} = add(ctx.client, ctx.tenant, ctx.admin)

      other = TestHelpers.create_tenant()
      TestHelpers.create_membership(ctx.admin, other, "tenant_admin")
      client = TestHelpers.create_client(other, %{auth_methods: [:api_key]})
      assert {:ok, _} = add(client, other, ctx.admin)
    end

    test "needs an ID and a secret of at least 16 characters, and never says the secret", ctx do
      short = "only15characte!"

      assert {:error, error} = add(ctx.client, ctx.tenant, ctx.admin, %{secret: short})
      refute Exception.message(error) =~ short
      refute inspect(error) =~ short

      assert {:error, _} = add(ctx.client, ctx.tenant, ctx.admin, %{existing_client_id: nil})
    end

    test "is refused to a member with no role for it", ctx do
      viewer = TestHelpers.create_user()
      TestHelpers.create_membership(viewer, ctx.tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} =
               add(ctx.client, ctx.tenant, viewer, %{existing_client_id: "other"})
    end

    test "cannot be replaced with a key made here", ctx do
      assert {:error, :existing} = ClientKeys.replace(ctx.pair, ctx.admin)
      assert {:ok, [_only]} = ClientKeys.list(ctx.tenant.id, ctx.client.id, ctx.admin)
    end
  end

  describe "signing in" do
    test "signs the client in and removes both headers", ctx do
      assert {:signed_in, identity, drop} = check(ctx, headers())
      assert identity.method == :client_secret
      assert identity.client_id == ctx.client.id
      assert identity.api_key_id == ctx.pair.id
      assert Enum.sort(drop) == ["client-id", "client-secret"]
    end

    test "reads the headers the site names", ctx do
      named = %{client_id_header: "client_id", client_secret_header: "client_secret"}

      assert {:signed_in, _, ["client_id", "client_secret"]} =
               check(ctx, [{"client_id", @id}, {"client_secret", @secret}], named)

      assert {:refuse, _} = check(ctx, headers(), named)
    end

    test "a wrong secret or ID fails, and half a pair is none", ctx do
      assert {:failed, _} = check(ctx, headers(@id, "another-secret-entirely"))
      assert {:failed, _} = check(ctx, headers("other", @secret))
      assert {:refuse, _} = check(ctx, [{"client-id", @id}])
      assert :anonymous = check(ctx, [{"client-id", @id}], %{sign_in: :optional})
      assert {:failed, _} = check(ctx, [{"client-secret", @secret}], %{sign_in: :optional})
    end

    test "a header sent twice fails", ctx do
      assert {:failed, detail} = check(ctx, headers() ++ [{"client-id", "other"}])
      assert detail =~ "more than once"
    end

    test "is not looked at where the site does not accept it", ctx do
      assert :anonymous =
               check(ctx, headers(), %{sign_in: :optional, sign_in_methods: [:api_key]})
    end

    test "turned off, removed or at another site it stops at once", ctx do
      assert {:signed_in, _, _} = check(ctx, headers())
      assert {:failed, _} = check(ctx, headers(), %{site_id: Ecto.UUID.generate()})

      pair = update!(ctx.pair, ctx, %{active: false})
      assert {:failed, _} = check(ctx, headers())

      update!(pair, ctx, %{active: true})
      assert {:signed_in, _, _} = check(ctx, headers())

      :ok = ClientApiKey.destroy(pair, actor: ctx.admin, tenant: ctx.tenant.id)
      assert {:failed, _} = check(ctx, headers())
    end

    test "a client without the API key method is refused", ctx do
      client =
        TestHelpers.create_client(ctx.tenant, %{
          auth_methods: [:jwt],
          reverse_site_ids: [ctx.reverse.site_id]
        })

      {:ok, _} = add(client, ctx.tenant, ctx.admin, %{existing_client_id: "tokens"})
      assert {:failed, _} = check(ctx, headers("tokens"))
    end
  end

  describe "while the upstream still checks the pair" do
    setup ctx do
      %{
        reverse:
          Map.merge(ctx.reverse, %{sign_in: :optional, upstream_checks_client_secret: true})
      }
    end

    test "a known pair signs in and its headers stay", ctx do
      assert {:signed_in, %{client_id: id}, []} = check(ctx, headers())
      assert id == ctx.client.id
    end

    test "an unknown pair is passed on for the upstream to judge", ctx do
      assert {:passed_on, %{credential_passed_on: true}, []} = check(ctx, headers("someone-else"))

      assert {:passed_on, %{credential_passed_on: true}, []} =
               check(ctx, headers(@id, "another-secret-entirely"))

      assert {:passed_on, %{credential_passed_on: true}, []} =
               check(ctx, [{"client-secret", @secret}])

      assert {:passed_on, %{credential_passed_on: true}, []} = check(ctx, [{"client-id", @id}])
      assert :anonymous = check(ctx, [])
      assert {:failed, _} = check(ctx, headers("someone-else"), %{sign_in: :required})
      assert {:refuse, _} = check(ctx, [], %{sign_in: :required})
    end

    test "a pair of a client is refused in a header read as the site's", ctx do
      twins = [{"client_id", @id}, {"client.secret", @secret}]
      junk = headers("someone-else", "another-secret-entirely")
      underscores = %{client_id_header: "client_id", client_secret_header: "client_secret"}

      assert {:failed, _} = check(ctx, twins)
      assert {:failed, _} = check(ctx, junk ++ twins)
      assert {:failed, _} = check(ctx, [{"client-id", @id}, {"client_secret", @secret}])
      assert {:failed, _} = check(ctx, headers(), underscores)

      # The same values once more change nothing, and an unknown pair's twin
      # is the upstream's business.
      assert {:signed_in, _, []} = check(ctx, headers() ++ twins)

      assert {:passed_on, %{credential_passed_on: true}, []} =
               check(ctx, junk ++ [{"client_id", "for-another-use"}])
    end

    test "a deleted client's pair stays refused", ctx do
      assert :ok = Client.destroy(ctx.client, actor: ctx.admin)
      assert {:failed, _} = check(ctx, headers())
    end

    test "a blocked address keeps an unknown pair, and nothing else unproved", ctx do
      blocked = fn headers ->
        ReverseSignIn.check_blocked(ctx.reverse, headers, ctx.tenant.id, "blocked-address")
      end

      assert {:passed_on, %{credential_passed_on: true}, []} = blocked.(headers("someone-else"))
      assert {:signed_in, _, []} = blocked.(headers())
      assert :blocked = blocked.([])
      assert :blocked = blocked.([{"client-id", "x"} | headers()])
    end

    test "a pair turned off does not get past with a second header", ctx do
      update!(ctx.pair, ctx, %{active: false})
      assert {:failed, _} = check(ctx, headers() ++ [{"client-id", "x"}])
      assert {:failed, _} = check(ctx, headers() ++ [{"client-secret", "x"}])
    end

    test "a removed pair stays refused, and signs in when it is added again", ctx do
      :ok = ClientApiKey.destroy(ctx.pair, actor: ctx.admin, tenant: ctx.tenant.id)
      assert {:failed, _} = check(ctx, headers())

      later = DateTime.add(DateTime.utc_now(), 400, :day)
      Flusher.sweep(later, 1, 90)
      ApiKeySignIn.forget_tenant(ctx.tenant.id)
      assert {:failed, _} = check(ctx, headers())

      add!(ctx.client, ctx.tenant, ctx.admin)
      assert {:signed_in, _, []} = check(ctx, headers())
    end

    test "a pair added or turned off counts at once", ctx do
      assert {:passed_on, %{credential_passed_on: true}, []} = check(ctx, headers("new-one"))
      {:ok, pair} = add(ctx.client, ctx.tenant, ctx.admin, %{existing_client_id: "new-one"})
      assert {:signed_in, _, []} = check(ctx, headers("new-one"))

      update!(pair, ctx, %{active: false})
      assert {:failed, _} = check(ctx, headers("new-one"))
    end

    test "a pair of another tenant is unknown here", ctx do
      other = TestHelpers.create_tenant()
      TestHelpers.create_membership(ctx.admin, other, "tenant_admin")
      client = TestHelpers.create_client(other, %{auth_methods: [:api_key]})
      {:ok, _} = add(client, other, ctx.admin, %{existing_client_id: "theirs"})

      assert {:passed_on, %{credential_passed_on: true}, []} = check(ctx, headers("theirs"))
    end

    test "an unknown pair does not sign in by its address", ctx do
      methods = %{sign_in_methods: [:client_secret, :client_address], client_ip: "192.0.2.7"}

      assert {:passed_on, %{credential_passed_on: true}, []} =
               check(ctx, headers("someone-else"), methods)
    end
  end

  test "a refused request is recorded without the secret", ctx do
    headers = [{"accept", "*/*"} | headers()]

    assert [{"accept", "*/*"}, {"client-id", @id}] =
             ReverseSignIn.strip_credentials(ctx.reverse, headers)

    assert [{"accept", "*/*"}, {"client-id", @id}] =
             ReverseSignIn.strip_key_header(ctx.reverse, headers)
  end

  test "a site keeps the API key's header apart from the pair's", ctx do
    attrs = %{
      name: "Orders",
      hostnames: ["orders-#{System.unique_integer([:positive])}.example.com"],
      upstream_url: "http://127.0.0.1:9",
      sign_in: :optional,
      sign_in_methods: [:api_key, :client_secret],
      api_key_header: "client-secret"
    }

    create = fn attrs ->
      ReverseSite
      |> Ash.Changeset.for_create(:create, attrs, actor: ctx.admin, tenant: ctx.tenant.id)
    end

    errors = &Enum.map(create.(&1).errors, fn error -> Map.get(error, :field) end)

    assert :api_key_header in errors.(attrs)
    refute :api_key_header in errors.(%{attrs | sign_in_methods: [:client_secret]})
    refute :api_key_header in errors.(%{attrs | api_key_header: "x-api-key"})
  end

  test "the token endpoint never takes a pair for a key", ctx do
    text =
      "13:client_secret36:#{ctx.tenant.id}#{byte_size(@id)}:#{@id}#{byte_size(@secret)}:#{@secret}"

    assert ClientApiKey.hash(text) == ctx.pair.key_hash

    assert {:error, _} = ApiKeySignIn.resolve_client(text, ctx.tenant.id)
  end

  test "a refused request is recorded without the secret, whatever its spelling", ctx do
    headers = [{"client-id", @id}, {"client_secret", @secret}, {"client-secret", "x"}]
    assert [{"client-id", @id}] = ReverseSignIn.strip_credentials(ctx.reverse, headers)
    assert [{"client-id", @id}] = ReverseSignIn.strip_key_header(ctx.reverse, headers)
  end

  test "a pair added on another node signs in at once where sign-in is required", ctx do
    site = %{upstream_checks_client_secret: true}
    assert {:failed, _} = check(ctx, headers("orders-two"), site)

    # The write of another node: no cache of this one is dropped.
    hash = ClientApiKey.pair_hash(ctx.tenant.id, "orders-two", @secret)

    Alternera.Repo.query!("UPDATE client_api_keys SET key_hash = $1 WHERE key_hash = $2", [
      hash,
      ctx.pair.key_hash
    ])

    # The set still lacks it; a second ID beside it is refused all the same.
    second = headers("orders-two") ++ [{"client_id", "another"}]
    assert {:failed, _} = check(ctx, second, site)
    assert {:signed_in, _, []} = check(ctx, headers("orders-two"), site)
  end

  test "where sign-in is required, another credential settles an unknown pair", ctx do
    site = %{
      upstream_checks_client_secret: true,
      sign_in_methods: [:api_key, :client_secret],
      api_key_header: "x-api-key"
    }

    {:ok, _key, text} = ClientKeys.make(ctx.tenant.id, ctx.client.id, "new", ctx.admin)
    unknown = headers("someone-else")
    parent = self()

    # Not looked up: neither a read nor a refusal of its own.
    :telemetry.attach(
      "pair-lookup-#{inspect(parent)}",
      [:alternera, :repo, :query],
      fn _event, _times, %{source: source}, _config ->
        if self() == parent, do: send(parent, {:read, source})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("pair-lookup-#{inspect(parent)}") end)

    signed = [{"x-api-key", text} | unknown]
    assert {:signed_in, %{method: :api_key}, ["x-api-key"]} = check(ctx, signed, site)

    # A change to any client, by a test beside this one, drops what was cached
    # and costs one more read. A pair that is looked up reads every time.
    assert Enum.any?(1..20, fn _attempt ->
             flush_reads()
             assert {:signed_in, %{method: :api_key}, ["x-api-key"]} = check(ctx, signed, site)
             not read?()
           end)

    flush_reads()

    assert {:failed, _} = check(ctx, unknown, site)
    assert_received {:read, "client_api_keys"}

    assert {:refuse, _} = check(ctx, [{"client-id", @id}], site)
    assert {:failed, _} = check(ctx, [{"client-secret", @secret}], site)
    assert {:failed, _} = check(ctx, [{"client-id", "x"}, {"client_secret", @secret}], site)
  end

  defp read? do
    receive do
      {:read, _source} -> true
    after
      0 -> false
    end
  end

  defp flush_reads do
    receive do
      {:read, _source} -> flush_reads()
    after
      0 -> :ok
    end
  end

  test "a response cache bypasses a request whose pair is passed on" do
    cache = %{response: %{cache_authorized: false}}
    request = %{method: "GET", headers: %{}, auth_info: ReverseSignIn.passed_on_identity()}
    facts = %{tenant: "t", ref: "r"}

    assert {{:bypass, "authorization"}, _} =
             ResponseLookup.decide(cache, request, facts)
  end

  test "the 401 names the two headers", ctx do
    assert ReverseSignIn.www_authenticate(ctx.reverse) ==
             ~s(ClientSecret realm="api", id_header="client-id", secret_header="client-secret")
  end
end
