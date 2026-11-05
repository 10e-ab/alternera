defmodule AlterneraProxy.Integration.ReverseProxyJwtCertSignInTest do
  @moduledoc """
  JWT and client-certificate sign-in at a reverse site over HTTP/1.1
  (`Proxy.ReverseSignIn`): a token from a trusted issuer whose key set the
  proxy fetches (`Proxy.JwksCache`, its fetch answered by
  `StubInternalHttpClient`), its scopes against a pipeline's access block,
  and a client certificate the TLS listener asks for. API keys are in
  `ReverseProxySignInTest`; the HTTP/2 door's twins in `ReverseProxyH2Test`.
  """

  # async: false — shared reverse listeners, the global :features env and named sign-in caches.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.JwtTestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1, create_proxy_user: 2]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Proxy.CallerAssertion
  alias AlterneraProxy.Proxy.JwtSignIn
  alias AlterneraProxy.SecureIngressTestHelpers
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.TrafficRepo

  setup do
    put_client_auth_feature()
    Stub.install()

    on_exit(fn ->
      JwtSignIn.clear()
      CallerAssertion.clear()
    end)

    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    upstream = start_upstream!(body: "upstream-ok", keep_alive: true)
    host = unique_hostname("jwt")
    {cert, _fixture} = create_server_certificate!(tenant, hostname: host)

    site =
      create_reverse_site!(tenant,
        hostname: host,
        upstream_port: upstream.port,
        server_certificate_id: cert.id
      )

    # A token and a certificate sign in only a user with their methods
    # (`Accounts.SignInMethods`).
    user =
      create_proxy_user(tenant, %{
        auth_methods: [:jwt, :client_cert],
        groups: ["partners"],
        reverse_site_ids: [site.id]
      })

    %{
      http_port: listeners.http_port,
      tls_port: listeners.tls_port,
      tenant: tenant,
      upstream: upstream,
      host: host,
      site: site,
      user: user
    }
  end

  describe "a site that signs callers in with JWTs" do
    setup ctx do
      key = signing_key()
      issuer = create_issuer!(ctx.tenant, %{jwks_url: "https://idp.example.com/jwks"})
      map_subject!(ctx.user, issuer, "orders-client")
      test = self()

      Stub.stub(fn req ->
        send(test, {:jwks_fetch, req.url, req.opts[:tenant_id]})
        {:ok, %{status: 200, headers: [], body: jwks_document([key])}}
      end)

      site =
        update_reverse_site!(ctx.site, %{
          sign_in: :required,
          sign_in_methods: [:jwt],
          trusted_issuer_ids: [issuer.id]
        })

      claims = %{"iss" => issuer.issuer, "aud" => "orders-api", "sub" => "orders-client"}
      %{key: key, issuer: issuer, site: site, claims: claims}
    end

    test "a token signs in: the key set is fetched once, the upstream never sees it", ctx do
      token = token(ctx.key, ctx.claims)

      for path <- ["/jwt-1", "/jwt-2"] do
        assert {:ok, %{status: 200, body: "upstream-ok"}} =
                 h1_request(ctx.http_port, "GET", path, [
                   {"Host", ctx.host},
                   {"Authorization", "Bearer " <> token}
                 ])
      end

      tenant_id = ctx.tenant.id
      assert_received {:jwks_fetch, "https://idp.example.com/jwks", ^tenant_id}
      refute_received {:jwks_fetch, _, _}

      for forwarded <- upstream_requests(ctx.upstream) do
        refute forwarded =~ token
        refute String.downcase(forwarded) =~ "authorization:"
      end

      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "jwt", ^user_id, headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/jwt-1",
                   "status_code, auth_method, proxy_user_id::text, request_headers::text"
                 )

        refute headers =~ token
      end)
    end

    test "a token of another key is refused, recorded without it", ctx do
      token = token(signing_key(), ctx.claims)

      assert {:ok, %{status: 401} = response} =
               h1_request(ctx.http_port, "GET", "/jwt-forged", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> token}
               ])

      assert header_value(response.headers, "www-authenticate") == ~s(Bearer realm="api")
      assert upstream_request_count(ctx.upstream) == 0

      assert_eventually(fn ->
        assert [[401, "unauthenticated", headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/jwt-forged",
                   "status_code, termination_reason, request_headers::text"
                 )

        refute headers =~ token
      end)
    end

    test "a forged token counts against the address, a key set out of reach does not", ctx do
      assert {:ok, %{status: 401}} =
               h1_request(ctx.http_port, "GET", "/jwt-forged-counted", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> token(signing_key(), ctx.claims)}
               ])

      assert AuthRateLimiter.get_failure_count("127.0.0.1") == 1

      JwtSignIn.clear()
      Stub.stub(fn _req -> {:ok, %{status: 503, headers: [], body: "down"}} end)

      for _ <- 1..12 do
        assert {:ok, %{status: 401}} =
                 h1_request(ctx.http_port, "GET", "/jwt-idp-down", [
                   {"Host", ctx.host},
                   {"Authorization", "Bearer " <> token(ctx.key, ctx.claims)}
                 ])
      end

      assert AuthRateLimiter.get_failure_count("127.0.0.1") == 1
      refute AuthRateLimiter.blocked?("127.0.0.1")
    end

    test "a pipeline's access block reads the token's scopes", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "orders writes",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        access_scopes: ["orders:write"],
        on_receive: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "written", "content_type" => "text/plain"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      request = fn path, scope ->
        token = token(ctx.key, Map.put(ctx.claims, "scope", scope))

        h1_request(ctx.http_port, "POST", path, [
          {"Host", ctx.host},
          {"Authorization", "Bearer " <> token},
          {"Content-Length", "0"}
        ])
      end

      assert {:ok, %{status: 200, body: "written"}} =
               request.("/orders-w", "orders:read orders:write")

      assert {:ok, %{status: 403}} = request.("/orders-r", "orders:read")
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "a site that passes tokens on sends the one that signed in to the upstream", ctx do
      update_reverse_site!(ctx.site, %{pass_token_upstream: true})
      token = token(ctx.key, ctx.claims)

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/jwt-passed", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> token}
               ])

      assert [forwarded] = upstream_requests(ctx.upstream)
      assert forwarded =~ "Bearer " <> token
    end

    test "an Assert caller step tells the upstream who signed in, verifiably", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "assert the caller",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        on_receive: [
          %{
            "id" => "assert",
            "plugin" => "assert_caller",
            "settings" => %{"audience" => "orders-service"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      token = token(ctx.key, Map.put(ctx.claims, "scope", "orders:read"))

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/asserted", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> token},
                 {"Alternera-Caller", "forged"}
               ])

      assert [forwarded] = upstream_requests(ctx.upstream)
      refute forwarded =~ "forged"

      [_, assertion] = Regex.run(~r/alternera-caller: ([^\r\n]+)/i, forwarded)
      {:ok, %{"keys" => keys}} = CallerAssertion.key_set(ctx.tenant.id)
      [jwk] = Enum.map(keys, &JOSE.JWK.from_map/1)

      assert {true, %JOSE.JWT{fields: claims}, _} =
               JOSE.JWT.verify_strict(jwk, ["ES256"], assertion)

      assert claims["sub"] == ctx.user.id
      assert claims["aud"] == "orders-service"
      assert claims["auth_method"] == "jwt"
      assert claims["token_sub"] == "orders-client"
      assert claims["groups"] == ["partners"]
      assert claims["scope"] == "orders:read"

      assert_eventually(fn ->
        assert [[headers]] = exchange_rows(ctx.tenant.id, "/asserted", "request_headers::text")
        refute headers =~ assertion
      end)
    end

    test "a template reads the caller that signed in", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "name the caller",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        on_receive: [
          %{
            "id" => "name",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [
                %{
                  "type" => "headers",
                  "set" => %{
                    "X-Caller" =>
                      "${caller.id}|${caller.method}|${caller.subject}|" <>
                        "${caller.groups}|${caller.scopes}"
                  }
                }
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      token = token(ctx.key, Map.put(ctx.claims, "scope", "orders:read orders:write"))

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/named", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> token}
               ])

      assert [forwarded] = upstream_requests(ctx.upstream)

      assert forwarded =~
               "X-Caller: #{ctx.user.id}|jwt|orders-client|partners|orders:read,orders:write"
    end
  end

  describe "a site that signs callers in with client certificates" do
    setup ctx do
      SecureIngressTestHelpers.register_cert!(ctx.tenant, ctx.user)
      SecureIngressTestHelpers.refresh_cert_store!()
      on_exit(fn -> SecureIngressTestHelpers.refresh_cert_store!() end)

      site =
        update_reverse_site!(ctx.site, %{
          sign_in: :required,
          sign_in_methods: [:client_certificate]
        })

      fx = MtlsFixtures.fixtures()

      %{
        site: site,
        client_cert: [
          certs_keys: [%{cert: [fx.client.cert_der | fx.client.chain_ders], key: fx.client.key}]
        ]
      }
    end

    test "the certificate the client presents signs it in as its proxy user", ctx do
      assert {:ok, %{status: 200, body: "upstream-ok"}} =
               tls_h1_request(ctx.tls_port,
                 sni: ctx.host,
                 path: "/cert-signed-in",
                 ssl: ctx.client_cert
               )

      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "client_certificate", ^user_id]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/cert-signed-in",
                   "status_code, auth_method, proxy_user_id::text"
                 )
      end)
    end

    test "a client without one connects and is answered 401", ctx do
      assert {:ok, %{status: 401} = response} =
               tls_h1_request(ctx.tls_port, sni: ctx.host, path: "/cert-none")

      assert header_value(response.headers, "www-authenticate") ==
               ~s(ClientCertificate realm="api")
    end

    test "a certificate registered to no one is refused and counted", ctx do
      stranger = MtlsFixtures.stranger_client()

      assert {:ok, %{status: 401}} =
               tls_h1_request(ctx.tls_port,
                 sni: ctx.host,
                 path: "/cert-stranger",
                 ssl: [certs_keys: [%{cert: stranger.cert_der, key: stranger.key}]]
               )

      assert AuthRateLimiter.get_failure_count("127.0.0.1") == 1
    end

    test "a site that does not accept certificates does not look at one", ctx do
      update_reverse_site!(ctx.site, %{sign_in_methods: [:api_key]})

      assert {:ok, %{status: 401}} =
               tls_h1_request(ctx.tls_port,
                 sni: ctx.host,
                 path: "/cert-not-accepted",
                 ssl: ctx.client_cert
               )
    end
  end

  # A site that both verifies certificates against its own CA bundle
  # (`ReverseSite.client_certificate`) and signs callers in by certificate:
  # the chain is verified in the handshake first, and the request is then
  # signed in by fingerprint as at a site without a bundle.
  describe "a site with a client CA bundle that signs callers in with certificates" do
    setup ctx do
      ca = new_ca("Partner CA")
      registered = issue(ca, "/O=Acme/CN=orders")
      SecureIngressTestHelpers.register_cert!(ctx.tenant, ctx.user, cert_pem: registered.pem)
      SecureIngressTestHelpers.refresh_cert_store!()
      on_exit(fn -> SecureIngressTestHelpers.refresh_cert_store!() end)

      site =
        update_reverse_site!(ctx.site, %{
          client_certificate: :required,
          client_ca_pem: ca.pem,
          sign_in: :required,
          sign_in_methods: [:client_certificate]
        })

      %{site: site, ca: ca, partner: registered}
    end

    test "a registered certificate from the bundle's CA signs its proxy user in", ctx do
      assert {:ok, %{status: 200, body: "upstream-ok"}} =
               bundle_request(ctx, ctx.partner, "/bundle-signed-in")

      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "client_certificate", ^user_id]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/bundle-signed-in",
                   "status_code, auth_method, proxy_user_id::text"
                 )
      end)
    end

    test "a certificate the bundle verifies but no one registered is answered 401", ctx do
      unregistered = issue(ctx.ca, "/O=Acme/CN=billing")

      assert {:ok, %{status: 401}} = bundle_request(ctx, unregistered, "/bundle-unregistered")
      assert upstream_requests(ctx.upstream) == []
    end

    test "a registered certificate from another CA is refused in the handshake", ctx do
      other = issue(new_ca("Other CA"), "/CN=orders")
      SecureIngressTestHelpers.register_cert!(ctx.tenant, ctx.user, cert_pem: other.pem)
      SecureIngressTestHelpers.refresh_cert_store!()

      assert {:error, _reason} = bundle_request(ctx, other, "/bundle-other-ca")
      assert upstream_requests(ctx.upstream) == []
    end

    test "a client without a certificate is refused in the handshake", ctx do
      assert {:error, _reason} =
               tls_h1_request(ctx.tls_port, sni: ctx.host, path: "/bundle-none")

      assert upstream_requests(ctx.upstream) == []
    end
  end

  defp bundle_request(ctx, client, path) do
    tls_h1_request(ctx.tls_port,
      sni: ctx.host,
      path: path,
      ssl: [cert: client.der, key: {:ECPrivateKey, X509.PrivateKey.to_der(client.key)}]
    )
  end

  defp new_ca(name) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{name}", template: :root_ca)
    %{key: key, cert: cert, pem: X509.Certificate.to_pem(cert)}
  end

  defp issue(ca, subject) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      key
      |> X509.PublicKey.derive()
      |> X509.Certificate.new(subject, ca.cert, ca.key)

    %{key: key, der: X509.Certificate.to_der(cert), pem: X509.Certificate.to_pem(cert)}
  end

  defp put_client_auth_feature do
    original = Application.fetch_env(:alternera_proxy, :features)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:alternera_proxy, :features, value)
        :error -> Application.delete_env(:alternera_proxy, :features)
      end
    end)

    features = Map.new(Application.get_env(:alternera_proxy, :features, %{}))
    Application.put_env(:alternera_proxy, :features, Map.put(features, :client_auth, true))
  end

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment]) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end
end
