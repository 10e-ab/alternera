defmodule Alternera.Integration.ReverseProxySignInTest do
  @moduledoc """
  API-key sign-in at a reverse site over HTTP/1.1 (`Proxy.ApiKeySignIn`,
  `H1PoolForwarder.forward_admitted_request/2`): the site's `sign_in`
  policy, the key removed before the upstream and the recording see it, a
  refusal answered 401 and recorded as `proxy_refused` / `unauthenticated`,
  ten failed sign-ins from an address answered 429 (`sign_in_blocked`) until
  the block lapses, a client outside its client's allowed networks
  answered 403 (`source_not_allowed`), and the answer decided per request
  on a keep-alive
  connection. The
  HTTP/2 door's twin is in `ReverseProxyH2Test`.
  """

  # async: false — shared reverse listeners and named sign-in caches.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers
  import Alternera.TestHelpers, only: [assert_eventually: 1, create_client: 2]

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Pipelines
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.TrafficRepo

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    upstream = start_upstream!(body: "upstream-ok", keep_alive: true)
    host = unique_hostname("sign-in")
    site = create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    user =
      create_client(tenant, %{
        auth_methods: [:api_key, :jwt, :client_cert],
        groups: ["partners"],
        reverse_site_ids: [site.id]
      })

    %{
      http_port: listeners.http_port,
      tenant: tenant,
      upstream: upstream,
      host: host,
      site: site,
      user: user,
      key: mint_key!(user, tenant)
    }
  end

  describe "a site that requires sign-in" do
    setup ctx do
      %{site: update_reverse_site!(ctx.site, %{sign_in: :required})}
    end

    test "a request without a key gets 401, recorded and never dialed", ctx do
      assert {:ok, response} = h1_request(ctx.http_port, "GET", "/no-key", [{"Host", ctx.host}])

      assert response.status == 401
      assert response.body == "Unauthorized"
      assert header_value(response.headers, "www-authenticate") == ~s(Bearer realm="api")
      assert upstream_request_count(ctx.upstream) == 0

      assert_eventually(fn ->
        assert [[401, "proxy_refused", "unauthenticated", "not_called", "reverse"]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/no-key",
                   "status_code, termination, termination_reason, upstream, direction"
                 )
      end)
    end

    test "a key signs in: the upstream never sees it, the exchange names the user", ctx do
      assert {:ok, %{status: 200, body: "upstream-ok"}} =
               h1_request(ctx.http_port, "GET", "/signed-in", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key}
               ])

      assert [forwarded] = upstream_requests(ctx.upstream)
      refute forwarded =~ ctx.key
      refute String.downcase(forwarded) =~ "authorization:"

      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "api_key", ^user_id, headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/signed-in",
                   "status_code, auth_method, client_id::text, request_headers::text"
                 )

        refute headers =~ ctx.key
      end)
    end

    test "a key that does not sign in is refused and not recorded", ctx do
      bad_key = ctx.key <> "x"

      assert {:ok, %{status: 401}} =
               h1_request(ctx.http_port, "GET", "/bad-key", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> bad_key}
               ])

      assert_eventually(fn ->
        assert [[401, headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/bad-key",
                   "status_code, request_headers::text"
                 )

        refute headers =~ bad_key
      end)
    end

    test "a turned-off key, an expired key and a site not allowed are refused", ctx do
      off = create_key!(ctx.user, ctx.tenant, %{name: "off"})
      update_key!(off, %{active: false})

      expired =
        create_key!(ctx.user, ctx.tenant, %{
          name: "expired",
          expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
        })

      elsewhere =
        create_client(ctx.tenant, %{
          auth_methods: [:api_key, :jwt, :client_cert],
          reverse_site_ids: []
        })

      elsewhere_key = mint_key!(elsewhere, ctx.tenant)

      for key <- [plaintext(off), plaintext(expired), elsewhere_key] do
        assert {:ok, %{status: 401}} =
                 h1_request(ctx.http_port, "GET", "/refused", [
                   {"Host", ctx.host},
                   {"Authorization", "Bearer " <> key}
                 ])
      end

      assert upstream_request_count(ctx.upstream) == 0
    end

    test "each request on a keep-alive connection is signed in on its own", ctx do
      {:ok, client} = open_http_client(ctx.http_port)

      try do
        :ok =
          send_raw(
            client,
            "GET /first HTTP/1.1\r\nHost: #{ctx.host}\r\nAuthorization: Bearer #{ctx.key}\r\n\r\n"
          )

        assert {:ok, %{status: 200}} = recv_http_response(client)

        :ok = send_raw(client, "GET /second HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n")
        assert {:ok, second} = recv_http_response(client)
        assert second.status == 401
        assert header_value(second.headers, "connection") == "keep-alive"

        :ok =
          send_raw(
            client,
            "GET /third HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
              "Authorization: Bearer #{ctx.key}\r\nConnection: close\r\n\r\n"
          )

        assert {:ok, %{status: 200}} = recv_http_response(client)
      after
        close_client(client)
      end
    end

    test "a refused request with a body closes the connection", ctx do
      {:ok, client} = open_http_client(ctx.http_port)

      try do
        :ok =
          send_raw(
            client,
            "POST /upload HTTP/1.1\r\nHost: #{ctx.host}\r\nContent-Length: 5\r\n\r\nhello"
          )

        assert {:ok, response} = recv_http_response(client)
        assert response.status == 401
        assert header_value(response.headers, "connection") == "close"
      after
        close_client(client)
      end
    end

    test "ten keys that do not sign in block the address: 429, but not for a good key", ctx do
      for n <- 1..10 do
        assert {:ok, %{status: 401}} =
                 h1_request(ctx.http_port, "GET", "/guess-#{n}", [
                   {"Host", ctx.host},
                   {"Authorization", "Bearer " <> ctx.key <> "x"}
                 ])
      end

      assert {:ok, blocked} =
               h1_request(ctx.http_port, "GET", "/blocked", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key <> "x"}
               ])

      assert blocked.status == 429
      assert blocked.body == "Too Many Requests"
      assert String.to_integer(header_value(blocked.headers, "retry-after")) in 1..60

      assert {:ok, %{status: 429}} =
               h1_request(ctx.http_port, "GET", "/blocked-no-key", [{"Host", ctx.host}])

      assert upstream_request_count(ctx.upstream) == 0

      # F47: every client behind a balancer shares its address; a good key is
      # no guess and still signs in while the address is blocked.
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/good-while-blocked", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key}
               ])

      assert_eventually(fn ->
        assert [[429, "proxy_refused", "sign_in_blocked", "not_called", headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/blocked",
                   "status_code, termination, termination_reason, upstream, request_headers::text"
                 )

        refute headers =~ ctx.key
      end)
    end

    test "a client outside its user's allowed networks gets 403, not counted", ctx do
      update_user!(ctx.user, %{allowed_networks: ["198.51.100.0/24"]})
      headers = [{"Host", ctx.host}, {"Authorization", "Bearer " <> ctx.key}]

      # More than the ten failures that block an address: none is counted.
      for _ <- 1..11 do
        assert {:ok, %{status: 403, body: "Forbidden"}} =
                 h1_request(ctx.http_port, "GET", "/outside", headers)
      end

      assert upstream_request_count(ctx.upstream) == 0

      assert_eventually(fn ->
        rows =
          exchange_rows(
            ctx.tenant.id,
            "/outside",
            "status_code, termination, termination_reason, upstream, request_headers::text"
          )

        assert length(rows) == 11

        for [status, termination, reason, upstream, recorded] <- rows do
          assert [status, termination, reason, upstream] ==
                   [403, "proxy_refused", "source_not_allowed", "not_called"]

          refute recorded =~ ctx.key
        end
      end)

      update_user!(ctx.user, %{allowed_networks: ["127.0.0.0/8", "::1"]})

      assert {:ok, %{status: 200, body: "upstream-ok"}} =
               h1_request(ctx.http_port, "GET", "/inside", headers)
    end

    # F47: one site's failures, which a balancer in front relays from one
    # address for every client, block neither another site nor the address
    # anywhere else (the forward door, the token endpoint, loopback calls).
    test "failures at one site block the address there only", ctx do
      other_host = unique_hostname("sign-in-other")

      other =
        create_reverse_site!(ctx.tenant, hostname: other_host, upstream_port: ctx.upstream.port)

      update_reverse_site!(other, %{sign_in: :required})

      for _ <- 1..10 do
        assert {:ok, %{status: 401}} =
                 h1_request(ctx.http_port, "GET", "/site-guess", [
                   {"Host", ctx.host},
                   {"Authorization", "Bearer " <> ctx.key <> "x"}
                 ])
      end

      assert {:ok, %{status: 429}} =
               h1_request(ctx.http_port, "GET", "/site-blocked", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key <> "x"}
               ])

      assert {:ok, %{status: 401}} =
               h1_request(ctx.http_port, "GET", "/other-site", [
                 {"Host", other_host},
                 {"Authorization", "Bearer " <> ctx.key <> "x"}
               ])

      refute AuthRateLimiter.blocked?("127.0.0.1")
    end

    test "a request without a key is refused but not counted", ctx do
      for _ <- 1..12 do
        assert {:ok, %{status: 401}} =
                 h1_request(ctx.http_port, "GET", "/no-key-again", [{"Host", ctx.host}])
      end

      assert AuthRateLimiter.get_failure_count("127.0.0.1") == 0

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/after-no-keys", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key}
               ])
    end

    test "the block lapses", ctx do
      shorten_block!(300)

      for _ <- 1..10 do
        assert {:ok, %{status: 401}} =
                 h1_request(ctx.http_port, "GET", "/lapse-guess", [
                   {"Host", ctx.host},
                   {"Authorization", "Bearer " <> ctx.key <> "x"}
                 ])
      end

      guess = fn ->
        h1_request(ctx.http_port, "GET", "/lapsed", [
          {"Host", ctx.host},
          {"Authorization", "Bearer " <> ctx.key <> "x"}
        ])
      end

      assert {:ok, %{status: 429}} = guess.()
      assert_eventually(fn -> assert {:ok, %{status: 401}} = guess.() end)
    end

    test "the client's groups are matched by a pipeline", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "partners answer",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "client_group", "value" => "partners"}],
        on_receive: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "partners", "content_type" => "text/plain"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert {:ok, %{status: 200, body: "partners"}} =
               h1_request(ctx.http_port, "GET", "/grouped", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key}
               ])
    end
  end

  describe "a pipeline with an access block" do
    setup ctx do
      site = update_reverse_site!(ctx.site, %{sign_in: :optional})

      for {name, priority, attrs} <- [
            {"partners only", 10, %{access_groups: ["partners"]}},
            {"catch-all", 20, %{}}
          ] do
        insert_pipeline(
          Map.merge(attrs, %{
            tenant_id: ctx.tenant.id,
            name: name,
            host_pattern: ctx.host,
            enabled: true,
            priority: priority,
            on_receive: [
              %{
                "id" => "answer",
                "plugin" => "respond",
                "settings" => %{"status" => 200, "body" => name, "content_type" => "text/plain"}
              }
            ]
          })
        )
      end

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{site: site}
    end

    test "runs for a client in its group", ctx do
      assert {:ok, %{status: 200, body: "partners only"}} =
               h1_request(ctx.http_port, "GET", "/access-partner", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key}
               ])
    end

    test "refuses another client with 403, without falling through", ctx do
      other =
        create_client(ctx.tenant, %{
          auth_methods: [:api_key, :jwt, :client_cert],
          groups: ["ops"],
          all_reverse_sites: true
        })

      for {path, headers} <- [
            {"/access-anonymous", []},
            {"/access-other", [{"Authorization", "Bearer " <> mint_key!(other, ctx.tenant)}]}
          ] do
        assert {:ok, response} =
                 h1_request(ctx.http_port, "GET", path, [{"Host", ctx.host} | headers])

        assert response.status == 403
        assert response.body =~ "forbidden"
        refute response.body =~ "catch-all"
      end

      assert upstream_request_count(ctx.upstream) == 0

      assert_eventually(fn ->
        assert [[403]] = exchange_rows(ctx.tenant.id, "/access-anonymous", "status_code")
      end)
    end
  end

  describe "a site where sign-in is optional" do
    setup ctx do
      %{site: update_reverse_site!(ctx.site, %{sign_in: :optional})}
    end

    test "a request without a key goes on anonymous", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/anon", [{"Host", ctx.host}])
    end

    test "another bearer token goes on to the upstream as it came", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/upstream-token", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer upstream-token-123"}
               ])

      assert [forwarded] = upstream_requests(ctx.upstream)
      assert forwarded =~ "Bearer upstream-token-123"
    end

    test "a key that does not sign in is refused", ctx do
      assert {:ok, %{status: 401}} =
               h1_request(ctx.http_port, "GET", "/bad", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ClientApiKey.key_prefix() <> "nope"}
               ])
    end
  end

  describe "a site that reads the key from a header of its own" do
    setup ctx do
      %{site: update_reverse_site!(ctx.site, %{sign_in: :required, api_key_header: "api-key"})}
    end

    test "signs in from that header, removes it, and names it in the 401", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/own-header", [
                 {"Host", ctx.host},
                 {"Api-Key", ctx.key}
               ])

      assert [forwarded] = upstream_requests(ctx.upstream)
      refute forwarded =~ ctx.key

      assert {:ok, refused} =
               h1_request(ctx.http_port, "GET", "/own-header-bearer", [
                 {"Host", ctx.host},
                 {"Authorization", "Bearer " <> ctx.key}
               ])

      assert refused.status == 401

      assert header_value(refused.headers, "www-authenticate") ==
               ~s(ApiKey realm="api", header="api-key")
    end
  end

  test "an open site does not refuse a blocked address", ctx do
    for _ <- 1..10, do: AuthRateLimiter.record_failure("127.0.0.1")
    assert AuthRateLimiter.blocked?("127.0.0.1")

    assert {:ok, %{status: 200}} =
             h1_request(ctx.http_port, "GET", "/open-blocked", [{"Host", ctx.host}])
  end

  test "an open site passes the key through untouched", ctx do
    assert {:ok, %{status: 200}} =
             h1_request(ctx.http_port, "GET", "/open", [
               {"Host", ctx.host},
               {"Authorization", "Bearer " <> ctx.key}
             ])

    assert [forwarded] = upstream_requests(ctx.upstream)
    assert forwarded =~ ctx.key
  end

  # The limiter reads its block duration from :persistent_term on each failure.
  defp shorten_block!(ms) do
    key = {AuthRateLimiter, :block_duration_ms}
    original = :persistent_term.get(key, nil)

    on_exit(fn ->
      if original, do: :persistent_term.put(key, original), else: :persistent_term.erase(key)
    end)

    :persistent_term.put(key, ms)
  end

  # The method `:client_secret`: a client ID and secret from another platform.
  describe "a site that takes an existing client ID and secret" do
    setup ctx do
      secret = "s3cr3t-of-the-old-platform"

      ClientApiKey.add_existing!(
        %{
          client_id: ctx.user.id,
          tenant_id: ctx.tenant.id,
          name: "orders",
          existing_client_id: "orders-app",
          secret: secret
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

      %{secret: secret}
    end

    defp pair_request(ctx, path, id, secret) do
      h1_request(ctx.http_port, "GET", path, [
        {"Host", ctx.host},
        {"Client-Id", id},
        {"Client-Secret", secret}
      ])
    end

    test "signs in, and the upstream sees neither header", ctx do
      update_reverse_site!(ctx.site, %{sign_in: :required, sign_in_methods: [:client_secret]})

      assert {:ok, %{status: 200}} = pair_request(ctx, "/pair", "orders-app", ctx.secret)
      assert [forwarded] = upstream_requests(ctx.upstream)
      refute String.downcase(forwarded) =~ "client-"

      assert {:ok, %{status: 401} = refused} =
               pair_request(ctx, "/bad-pair", "orders-app", "wrong-" <> ctx.secret)

      assert header_value(refused.headers, "www-authenticate") =~ "ClientSecret"
      assert upstream_request_count(ctx.upstream) == 1
      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "client_secret", ^user_id, headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/pair",
                   "status_code, auth_method, client_id::text, request_headers::text"
                 )

        refute headers =~ ctx.secret

        assert [[401, headers]] =
                 exchange_rows(ctx.tenant.id, "/bad-pair", "status_code, request_headers::text")

        refute headers =~ ctx.secret
      end)
    end

    test "while the upstream still checks it, both headers go on as they came", ctx do
      update_reverse_site!(ctx.site, %{
        sign_in: :optional,
        sign_in_methods: [:client_secret],
        upstream_checks_client_secret: true
      })

      assert {:ok, %{status: 200}} = pair_request(ctx, "/known", "orders-app", ctx.secret)
      assert {:ok, %{status: 200}} = pair_request(ctx, "/unknown", "other-app", "their-secret")

      assert [known, unknown] = upstream_requests(ctx.upstream)
      assert known =~ "Client-Id: orders-app\r\nClient-Secret: #{ctx.secret}\r\n"
      assert unknown =~ "Client-Id: other-app\r\nClient-Secret: their-secret\r\n"
      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[^user_id]] = exchange_rows(ctx.tenant.id, "/known", "client_id::text")
        assert [[nil]] = exchange_rows(ctx.tenant.id, "/unknown", "client_id::text")
      end)
    end

    test "a pipeline for everyone but a group refuses only the others", ctx do
      update_reverse_site!(ctx.site, %{
        sign_in: :optional,
        sign_in_methods: [:client_secret],
        upstream_checks_client_secret: true
      })

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "client check",
        host_pattern: ctx.host,
        enabled: true,
        priority: 5,
        conditions: [%{"type" => "client_group", "value" => "partners", "negate" => true}],
        on_receive: [
          %{
            "id" => "refuse",
            "plugin" => "respond",
            "settings" => %{
              "status" => 401,
              "body" => "Authentication denied.",
              "content_type" => "text/plain"
            }
          }
        ]
      })

      assert {:ok, %{status: 200}} = pair_request(ctx, "/known", "orders-app", ctx.secret)

      assert {:ok, %{status: 401, body: "Authentication denied."}} =
               pair_request(ctx, "/unknown", "other-app", "their-secret")

      assert upstream_request_count(ctx.upstream) == 1
    end
  end

  defp mint_key!(user, tenant, attrs \\ %{}) do
    user |> create_key!(tenant, attrs) |> plaintext()
  end

  defp create_key!(user, tenant, attrs) do
    ClientApiKey
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{client_id: user.id, tenant_id: tenant.id, name: "test key"}, attrs)
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp plaintext(%ClientApiKey{} = key), do: key.__metadata__.plaintext_key
  defp plaintext(key) when is_binary(key), do: key

  defp update_user!(user, attrs) do
    user |> Ash.Changeset.for_update(:update, attrs) |> Ash.update!(authorize?: false)
  end

  defp update_key!(key, attrs) do
    key |> Ash.Changeset.for_update(:update, attrs) |> Ash.update!(authorize?: false)
  end

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment]) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end
end
