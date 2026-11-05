defmodule AlterneraProxy.Proxy.ReverseSignInTest do
  @moduledoc """
  The reverse door's sign-in decision (`Proxy.ReverseSignIn`) for a JWT from
  a trusted issuer (`Proxy.JwtSignIn`) and a client certificate
  (`ProxyClientCertStore.match_at_reverse_site/2`), apart from the codecs.
  API keys alone are in `ApiKeySignInTest`. The key sets are seeded into
  `JwksCache`; fetching one is in the integration tests.

  async: false — the client certificate fixture's fingerprint is global.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.JwtTestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.JwksCache
  alias AlterneraProxy.Proxy.JwtSignIn
  alias AlterneraProxy.Proxy.ReverseSignIn
  alias AlterneraProxy.SecureIngressTestHelpers
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    set_licence(true)
    site_id = Ecto.UUID.generate()
    key = signing_key()
    issuer = create_issuer!(tenant)
    JwksCache.put_keys(issuer, [public(key)])

    user =
      TestHelpers.create_proxy_user(tenant, %{
        auth_methods: [:api_key, :jwt, :client_cert],
        groups: ["partners"],
        reverse_site_ids: [site_id]
      })

    map_subject!(user, issuer, "client-42")

    on_exit(fn -> JwtSignIn.clear() end)

    {:ok,
     tenant: tenant,
     key: key,
     issuer: issuer,
     user: user,
     reverse: %{
       site_id: site_id,
       sign_in: :required,
       sign_in_methods: [:jwt],
       api_key_header: nil,
       trusted_issuer_ids: [issuer.id]
     }}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
  end

  defp claims(ctx, extra \\ %{}),
    do:
      Map.merge(%{"iss" => ctx.issuer.issuer, "aud" => "orders-api", "sub" => "client-42"}, extra)

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp check(ctx, headers, reverse \\ nil),
    do: ReverseSignIn.check(reverse || ctx.reverse, headers, ctx.tenant.id)

  # A change to an issuer drops its cached key set (`JwtSignIn.forget_issuer/1`):
  # seed it again, as the next request's fetch would.
  defp update_issuer!(issuer, attrs, key) do
    issuer = issuer |> Ash.Changeset.for_update(:update, attrs) |> Ash.update!(authorize?: false)
    JwksCache.put_keys(issuer, [public(key)])
    issuer
  end

  describe "a JWT" do
    test "of a mapped subject signs in as its proxy user, with its scopes", ctx do
      token = token(ctx.key, claims(ctx, %{"scope" => "orders:read orders:write"}))

      assert {:signed_in, identity, ["authorization"]} = check(ctx, bearer(token))
      assert identity.method == :jwt
      assert identity.proxy_user_id == ctx.user.id
      assert identity.trusted_issuer_id == ctx.issuer.id
      assert identity.subject == "client-42"
      assert identity.scopes == ["orders:read", "orders:write"]
      refute Map.has_key?(identity, :groups)
    end

    test "reads the subject and scopes from the claims the issuer names", ctx do
      update_issuer!(ctx.issuer, %{subject_claim: "client_id", scope_claim: "scp"}, ctx.key)

      token =
        token(
          ctx.key,
          claims(ctx, %{"sub" => "ignored", "client_id" => "client-42", "scp" => ["a"]})
        )

      assert {:signed_in, %{proxy_user_id: id, scopes: ["a"]}, _} = check(ctx, bearer(token))
      assert id == ctx.user.id
    end

    test "of an unmapped subject is refused, unless the issuer accepts it", ctx do
      token = token(ctx.key, claims(ctx, %{"sub" => "stranger", "groups" => ["ops", 7]}))
      assert {:failed, detail} = check(ctx, bearer(token))
      assert detail =~ "mapped to no proxy user"

      update_issuer!(
        ctx.issuer,
        %{accept_unmapped_subjects: true, groups_claim: "groups"},
        ctx.key
      )

      assert {:signed_in, identity, _} = check(ctx, bearer(token))
      assert identity.proxy_user_id == nil
      assert identity.display_name == "stranger"
      assert identity.groups == ["ops"]
    end

    test "an unmapped caller has no groups without the licence", ctx do
      update_issuer!(
        ctx.issuer,
        %{accept_unmapped_subjects: true, groups_claim: "groups"},
        ctx.key
      )

      set_licence(false)

      token = token(ctx.key, claims(ctx, %{"sub" => "stranger", "groups" => ["ops"]}))
      assert {:signed_in, %{groups: []}, _} = check(ctx, bearer(token))
    end

    test "that is expired, not yet valid, for another audience or without exp is refused", ctx do
      now = System.system_time(:second)

      for extra <- [
            %{"exp" => now - 120},
            %{"nbf" => now + 600},
            %{"aud" => ["billing-api"]},
            %{"exp" => nil}
          ] do
        assert {:failed, _} = check(ctx, bearer(token(ctx.key, claims(ctx, extra)))),
               inspect(extra)
      end

      assert {:signed_in, _, _} =
               check(ctx, bearer(token(ctx.key, claims(ctx, %{"exp" => now - 30}))))

      assert {:signed_in, _, _} =
               check(ctx, bearer(token(ctx.key, claims(ctx, %{"aud" => ["x", "orders-api"]}))))
    end

    test "typed as another kind of token is refused, typed as an access token or untyped signs in",
         ctx do
      for header <- [%{"typ" => "logout+jwt"}, %{"typ" => "secevent+jwt"}, %{"typ" => "dpop+jwt"}] do
        assert {:failed, detail} = check(ctx, bearer(token(ctx.key, claims(ctx), header))),
               inspect(header)

        assert detail =~ "not an access token"
      end

      for typ <- ["ID", "Refresh", "logout"] do
        assert {:failed, _} = check(ctx, bearer(token(ctx.key, claims(ctx, %{"typ" => typ})))),
               typ
      end

      for header <- [
            %{},
            %{"typ" => "JWT"},
            %{"typ" => "at+jwt"},
            %{"typ" => "application/AT+JWT"}
          ] do
        assert {:signed_in, _, _} = check(ctx, bearer(token(ctx.key, claims(ctx), header))),
               inspect(header)
      end

      assert {:signed_in, _, _} =
               check(ctx, bearer(token(ctx.key, claims(ctx, %{"typ" => "Bearer"}))))
    end

    test "signed by another key, with an HMAC or with alg none is refused", ctx do
      stranger = signing_key()
      assert {:failed, _} = check(ctx, bearer(token(stranger, claims(ctx))))

      hmac = JOSE.JWK.from_oct("a shared secret of enough length for HS256")
      {_, hs} = JOSE.JWT.sign(hmac, %{"alg" => "HS256"}, claims(ctx)) |> JOSE.JWS.compact()
      assert {:failed, detail} = check(ctx, bearer(hs))
      assert detail =~ "HS256"

      [_, payload, _] = String.split(token(ctx.key, claims(ctx)), ".")
      none = Base.url_encode64(~s({"alg":"none"}), padding: false) <> "." <> payload <> "."
      assert {:failed, _} = check(ctx, bearer(none))
    end

    test "of an issuer the site does not trust is not looked at", ctx do
      token = token(ctx.key, claims(ctx, %{"iss" => "https://elsewhere.example.com/"}))

      assert {:refuse, "no credential" <> _} = check(ctx, bearer(token))
      assert check(ctx, bearer(token), %{ctx.reverse | sign_in: :optional}) == :anonymous

      assert check(ctx, bearer("opaque-upstream-token"), %{ctx.reverse | sign_in: :optional}) ==
               :anonymous
    end

    test "is not looked at where the site does not accept JWTs", ctx do
      reverse = %{ctx.reverse | sign_in: :optional, sign_in_methods: [:api_key]}
      assert check(ctx, bearer(token(ctx.key, claims(ctx))), reverse) == :anonymous
    end

    test "of a turned-off issuer, or a proxy user not allowed at the site, is refused", ctx do
      token = token(ctx.key, claims(ctx))
      elsewhere = %{ctx.reverse | site_id: Ecto.UUID.generate()}
      assert {:failed, detail} = check(ctx, bearer(token), elsewhere)
      assert detail =~ "site not allowed"

      update_issuer!(ctx.issuer, %{active: false}, ctx.key)
      assert {:failed, detail} = check(ctx, bearer(token))
      assert detail =~ "turned off"
    end

    test "an unmapping applies on the next request", ctx do
      token = token(ctx.key, claims(ctx))
      assert {:signed_in, _, _} = check(ctx, bearer(token))

      [mapping] = Ash.read!(AlterneraProxy.Accounts.ProxyUserJwtSubject, authorize?: false)
      Ash.destroy!(mapping, authorize?: false)

      assert {:failed, _} = check(ctx, bearer(token))
    end

    test "with a kid the cached set lacks, fetched in the last 30 s, is refused", ctx do
      rotated = signing_key("k2")
      assert {:failed, _} = check(ctx, bearer(token(rotated, claims(ctx))))
    end
  end

  describe "a client certificate" do
    setup ctx do
      SecureIngressTestHelpers.register_cert!(ctx.tenant, ctx.user)
      SecureIngressTestHelpers.refresh_cert_store!()
      on_exit(fn -> SecureIngressTestHelpers.refresh_cert_store!() end)

      {:ok,
       der: MtlsFixtures.fixtures().client.cert_der,
       reverse: %{ctx.reverse | sign_in_methods: [:client_certificate]}}
    end

    test "registered to a proxy user allowed at the site signs in as that user", ctx do
      reverse = Map.put(ctx.reverse, :client_certificate_der, ctx.der)

      assert {:signed_in, %{method: :client_certificate, proxy_user_id: id}, []} =
               check(ctx, [], reverse)

      assert id == ctx.user.id
    end

    test "needs the proxy user's certificate method, as the forward door does", ctx do
      reverse = Map.put(ctx.reverse, :client_certificate_der, ctx.der)
      assert {:signed_in, _, _} = check(ctx, [], reverse)

      ctx.user
      |> Ash.Changeset.for_update(:update, %{auth_methods: [:api_key, :jwt]})
      |> Ash.update!(authorize?: false)

      assert {:failed, detail} = check(ctx, [], reverse)
      assert detail =~ "does not sign in with client certificate"
    end

    test "at a site the user may not sign in at, or unknown, is refused", ctx do
      elsewhere = %{ctx.reverse | site_id: Ecto.UUID.generate()}

      assert {:failed, detail} =
               check(ctx, [], Map.put(elsewhere, :client_certificate_der, ctx.der))

      assert detail =~ "site_not_allowed"

      stranger = MtlsFixtures.stranger_client().cert_der

      assert {:failed, _} =
               check(ctx, [], Map.put(ctx.reverse, :client_certificate_der, stranger))
    end

    test "none presented is anonymous under optional", ctx do
      assert check(ctx, [], %{ctx.reverse | sign_in: :optional}) == :anonymous
      assert {:refuse, _} = check(ctx, [], ctx.reverse)
    end
  end

  describe "several methods" do
    test "credentials of different callers are refused, of one caller sign in", ctx do
      other =
        TestHelpers.create_proxy_user(ctx.tenant, %{
          auth_methods: [:api_key, :jwt, :client_cert],
          all_reverse_sites: true
        })

      SecureIngressTestHelpers.register_cert!(ctx.tenant, other)
      SecureIngressTestHelpers.refresh_cert_store!()
      on_exit(fn -> SecureIngressTestHelpers.refresh_cert_store!() end)

      reverse =
        ctx.reverse
        |> Map.put(:sign_in_methods, [:jwt, :client_certificate])
        |> Map.put(:client_certificate_der, MtlsFixtures.fixtures().client.cert_der)

      token = token(ctx.key, claims(ctx))
      assert {:refuse, "credentials of different callers"} = check(ctx, bearer(token), reverse)

      map_subject!(other, ctx.issuer, "other")
      token = token(ctx.key, claims(ctx, %{"sub" => "other"}))

      assert {:signed_in, %{proxy_user_id: id}, ["authorization"]} =
               check(ctx, bearer(token), reverse)

      assert id == other.id
    end

    test "a presented credential that fails refuses though another signs in", ctx do
      reverse =
        ctx.reverse
        |> Map.put(:sign_in_methods, [:api_key, :jwt])
        |> Map.put(:api_key_header, "api-key")

      headers = [{"api-key", "alternera_ck_not-a-real-key"} | bearer(token(ctx.key, claims(ctx)))]
      assert {:failed, "unknown key"} = check(ctx, headers, reverse)
    end

    test "the challenge names every accepted method", ctx do
      reverse = %{
        ctx.reverse
        | sign_in_methods: [:api_key, :jwt, :client_certificate],
          api_key_header: "api-key"
      }

      assert ReverseSignIn.www_authenticate(reverse) ==
               ~s(ApiKey realm="api", header="api-key", Bearer realm="api", ClientCertificate realm="api")
    end

    test "a refused request is recorded without the token it presented", ctx do
      token = token(signing_key(), claims(ctx))
      headers = [{"accept", "*/*"} | bearer(token)]
      assert ReverseSignIn.strip_credentials(ctx.reverse, headers) == [{"accept", "*/*"}]
    end
  end

  describe "the trusted issuer" do
    test "needs the licence to be created or to change what it trusts, not to be turned off",
         ctx do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, ctx.tenant, "tenant_admin")
      set_licence(false)

      assert {:error, %Ash.Error.Forbidden{}} =
               AlterneraProxy.Accounts.TrustedIssuer
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   tenant_id: ctx.tenant.id,
                   name: "x",
                   issuer: "https://x.example.com",
                   jwks_url: "https://x.example.com/jwks",
                   audiences: ["a"]
                 },
                 actor: admin,
                 tenant: ctx.tenant.id
               )
               |> Ash.create(actor: admin, tenant: ctx.tenant.id)

      update = fn attrs ->
        ctx.issuer
        |> Ash.Changeset.for_update(:update, attrs, actor: admin, tenant: ctx.tenant.id)
        |> Ash.update(actor: admin, tenant: ctx.tenant.id)
      end

      assert {:error, %Ash.Error.Forbidden{}} = update.(%{audiences: ["b"]})
      assert {:ok, %{active: false}} = update.(%{active: false})
    end

    test "refuses a key set URL in the clear, except on loopback", ctx do
      for url <- ["http://idp.example.com/jwks", "ftp://idp.example.com/jwks", "https:///jwks"] do
        assert_raise Ash.Error.Invalid, fn -> create_issuer!(ctx.tenant, %{jwks_url: url}) end
      end

      assert create_issuer!(ctx.tenant, %{jwks_url: "http://127.0.0.1:4010/jwks"})
    end
  end

  test "JwksCache.parse/1 keeps the signing keys of a key set" do
    key = signing_key()
    {_, oct} = JOSE.JWK.to_map(JOSE.JWK.from_oct("secret"))

    {_, enc} =
      key |> JOSE.JWK.to_public() |> JOSE.JWK.merge(%{"use" => "enc"}) |> JOSE.JWK.to_map()

    document = Jason.decode!(jwks_document([key]))
    document = %{document | "keys" => document["keys"] ++ [oct, enc]}

    assert {:ok, [parsed]} = JwksCache.parse(Jason.encode!(document))
    assert JwksCache.kid_of(parsed) == "k1"
    assert {:error, _} = JwksCache.parse(~s({"keys": []}))
    assert {:error, _} = JwksCache.parse("not json")
  end
end
