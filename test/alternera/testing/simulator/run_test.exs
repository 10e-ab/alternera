defmodule Alternera.Testing.Simulator.RunTest do
  @moduledoc """
  A simulation's run through the real doors: what is sent, what answers it,
  what is dialled and what is not.

  async: false: starts the forward and reverse listeners, whose ports are
  global, and the run, the proxy and the recorder are processes of the
  application, which reach the test's data in shared sandbox mode only.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers
  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers

  alias Alternera.Accounts.UsagePlan
  alias Alternera.H2TestClient
  alias Alternera.Pipelines.Cache, as: PipelineCache
  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Pipelines.Triggers.MessageRun
  alias Alternera.Proxy.ClientLimits
  alias Alternera.Proxy.ClientLimits.Plans
  alias Alternera.Proxy.InternalAuth
  alias Alternera.Proxy.InternalHttpClient
  alias Alternera.Proxy.Simulated
  alias Alternera.SettingsCache
  alias Alternera.SSL.TenantCaProvisioner
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.Testing.Simulator.Run

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    %{port: port} = start_forward_proxy!()
    upstream = start_upstream!()
    # Masking off: a developer may then prepare with a pipeline.
    ctx = simulating(%{mask_headers: [], mask_query_params: [], mask_body_patterns: []})
    Map.merge(ctx, %{port: port, upstream: upstream, url: "http://127.0.0.1:#{upstream.port}"})
  end

  defp real(attrs \\ %{}),
    do: rule("real", "real", Map.merge(%{"host_pattern" => "127.0.0.1"}, attrs))

  # The counts of what a rule answered, once it has `calls` of them.
  defp await_answer(rule_id, calls) do
    assert_receive {:simulation_run, _id, %{totals: %{"answers" => answers}}}, 3_000

    Enum.find(answers, &(&1["answered_by"] == rule_id and &1["calls"] == calls)) ||
      await_answer(rule_id, calls)
  end

  # A quiet run: its one request goes to a mock, and the rest of the test
  # sends calls of its own in the run's traces.
  defp open_run(ctx, rules, attrs \\ %{}) do
    saved = saved_request(ctx, "http://sent.example/ping")
    row = send_row(saved, %{"rate" => 1, "per" => "hour"})

    quiet =
      rule("quiet", "mock", %{"host_pattern" => "sent.example", "mock_ids" => [mock(ctx).id]})

    start_run!(
      ctx,
      Map.merge(%{duration_seconds: 60, send_rows: [row], answer_rules: [quiet | rules]}, attrs)
    )
  end

  defp client(ctx),
    do: login(create_client(ctx.tenant, %{auth_methods: [:password], auth_match: :any}))

  # One request a minute.
  defp limited_client(ctx, attrs \\ %{}) do
    plan =
      UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: ctx.tenant.id, name: "one", rate_requests: 1, rate_per_seconds: 60},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

    user =
      create_client(ctx.tenant, Map.merge(%{auth_methods: [:password], auth_match: :any}, attrs))

    user
    |> Ash.Changeset.for_update(:update, %{usage_plan_id: plan.id}, tenant: ctx.tenant.id)
    |> Ash.update!(authorize?: false)

    :ok = Plans.load(Plans.table(), ctx.tenant.id)

    on_exit(fn ->
      :ets.match_delete(Plans.table(), {{ctx.tenant.id, :_}, :_})
      :ets.match_delete(Plans.table(), {{ctx.tenant.id, :_, :_}, :_})
      ClientLimits.forget(ctx.tenant.id, "client:" <> user.id)
    end)

    user
  end

  defp login(user) do
    Alternera.SecureIngressTestHelpers.basic_auth_header(
      user.username,
      user.__metadata__[:plaintext_password]
    )
  end

  # An ordinary client of the forward door, in the trace given.
  defp call(ctx, auth, path, trace, opts \\ []) do
    method = Keyword.get(opts, :method, "GET")
    {name, login} = auth |> String.split(": ", parts: 2) |> List.to_tuple()

    headers =
      [
        {"Host", "127.0.0.1:#{ctx.upstream.port}"},
        {name, login},
        {"Connection", Keyword.get(opts, :connection, "close")}
      ] ++
        Keyword.get(opts, :headers, []) ++ if(trace, do: [{"traceparent", trace}], else: [])

    {:ok, response} = h1_request(ctx.port, method, ctx.url <> path, headers)
    response
  end

  describe "what answers" do
    test "a mock that is off answers the run's requests; nothing is dialled", ctx do
      saved = saved_request(ctx, ctx.url <> "/orders")

      {run, result} =
        run_to_end!(ctx, %{send_rows: [send_row(saved)], rest_mock_ids: [mock(ctx).id]})

      assert result.status == :finished
      assert %{"sent" => 10, "failed" => 0, "not_sent" => 0} = result.totals
      assert upstream_request_count(ctx.upstream) == 0

      recorded = exchanges(ctx, 10)
      assert length(recorded) == 10
      assert Enum.all?(recorded, &(&1.simulation_run_id == run.id and &1.status_code == 200))
      assert recorded |> Enum.map(& &1.trace_id) |> Enum.uniq() |> length() == 10
    end

    test "the real system gets them when its host is allowed", ctx do
      allow_host(ctx, "127.0.0.1")
      saved = saved_request(ctx, ctx.url <> "/orders")
      {_run, result} = run_to_end!(ctx, %{send_rows: [send_row(saved)], answer_rules: [real()]})

      assert %{"sent" => 10, "failed" => 0} = result.totals
      requests = upstream_requests(ctx.upstream)
      assert length(requests) == 10
      assert Enum.all?(requests, &(&1 =~ ~r/^traceparent: 00-/mi))
      refute Enum.any?(requests, &(&1 =~ "Internal "))
    end

    test "a host that is not allowed is not called", ctx do
      saved = saved_request(ctx, ctx.url <> "/orders")
      {_run, result} = run_to_end!(ctx, %{send_rows: [send_row(saved)], answer_rules: [real()]})

      assert %{"sent" => 10, "failed" => 10} = result.totals
      assert upstream_connection_count(ctx.upstream) == 0
      assert Enum.all?(exchanges(ctx, 10), &(&1.status_code == 502))
    end

    test "a request nothing answers fails and is counted", ctx do
      allow_host(ctx, "127.0.0.1")
      saved = saved_request(ctx, ctx.url <> "/orders")
      {_run, result} = run_to_end!(ctx, %{send_rows: [send_row(saved)]})

      assert %{"sent" => 10, "failed" => 10} = result.totals
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "a request of a reverse site's is answered by the rules too", ctx do
      set_tenant_reverse_proxy!(ctx.tenant, true)
      ports = start_reverse_listeners!()
      put_reverse_proxy_config(http_port: ports.http_port)
      host = unique_hostname("sim")

      create_reverse_site!(ctx.tenant,
        hostnames: [host],
        upstream_scheme: :http,
        upstream_host: "127.0.0.1",
        upstream_port: ctx.upstream.port,
        redirect_http_to_https: false
      )

      refresh_site_cache()
      saved = saved_request(ctx, "http://#{host}/orders", %{direction: :reverse})

      {_run, result} =
        run_to_end!(ctx, %{send_rows: [send_row(saved)], rest_mock_ids: [mock(ctx).id]})

      assert %{"sent" => 10, "failed" => 0} = result.totals
      assert upstream_request_count(ctx.upstream) == 0
    end
  end

  describe "nothing is dialled for" do
    # The tunnel's own handshake must not reach the host either.
    test "an https request a mock answers, or one nothing answers", ctx do
      url = "https://127.0.0.1:#{ctx.upstream.port}/tls"
      saved = saved_request(ctx, url)
      rows = [send_row(saved, %{"rate" => 3})]

      # Without a CA the proxy cannot see into the tunnel, and opens none.
      {_run, result} = run_to_end!(ctx, %{send_rows: rows, rest_mock_ids: [mock(ctx).id]})

      assert %{"sent" => 0, "not_sent" => 3, "rows" => [%{"problems" => problems}]} =
               result.totals

      assert problems |> Map.keys() |> hd() =~ "active certificate authority"

      {:ok, _ca} = TenantCaProvisioner.provision_default_ca(ctx.tenant.id, ctx.tenant.name)
      SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)

      {_run, result} = run_to_end!(ctx, %{send_rows: rows, rest_mock_ids: [mock(ctx).id]})
      assert %{"sent" => 3, "failed" => 0} = result.totals

      {_run, result} = run_to_end!(ctx, %{send_rows: rows})
      assert %{"sent" => 3, "failed" => 3} = result.totals
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "a WebSocket handshake to a host that is not allowed", ctx do
      auth = client(ctx)
      run = open_run(ctx, [real()])

      upgrade = [
        {"Upgrade", "websocket"},
        {"Sec-WebSocket-Version", "13"},
        {"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="}
      ]

      trace = traceparent(run)

      assert %{status: 502} =
               call(ctx, auth, "/ws", trace, headers: upgrade, connection: "Upgrade")

      assert upstream_connection_count(ctx.upstream) == 0
    end
  end

  describe "a sent request's Prepared by" do
    test "gives each request the header it writes, a secret's value included, unrecorded", ctx do
      allow_host(ctx, "127.0.0.1")

      Alternera.TenantVarFixtures.create_variable(ctx.tenant.id, "API_KEY", "k3y-value",
        secret: true
      )

      prepare =
        AlterneraWeb.ReplaySimulatorHost.private_pipeline(
          ctx.tenant,
          [AlterneraWeb.ReplaySimulatorHost.set_header("X-Key", "{{secret.API_KEY}}")],
          %{host_pattern: "127.0.0.1"}
        )

      saved = saved_request(ctx, ctx.url <> "/prepared")
      row = send_row(saved, %{"rate" => 3, "pipeline_id" => prepare.id})
      {_run, result} = run_to_end!(ctx, %{send_rows: [row], answer_rules: [real()]})

      assert %{"sent" => 3, "failed" => 0} = result.totals
      assert Enum.all?(upstream_requests(ctx.upstream), &(&1 =~ ~r/x-key: k3y-value/i))
      refute inspect(exchanges(ctx, 3)) =~ "k3y-value"
    end

    test "ends the run when Pipelines are turned off; a run without one goes on", ctx do
      prepare =
        AlterneraWeb.ReplaySimulatorHost.private_pipeline(
          ctx.tenant,
          [AlterneraWeb.ReplaySimulatorHost.set_header("X-Key", "1")],
          %{host_pattern: "sent.example"}
        )

      saved = saved_request(ctx, "http://sent.example/ping")

      attrs = fn row ->
        %{
          duration_seconds: 60,
          send_rows: [send_row(saved, Map.merge(%{"rate" => 1, "per" => "hour"}, row))],
          rest_mock_ids: [mock(ctx).id]
        }
      end

      plain = start_run!(ctx, attrs.(%{}))
      prepared = start_run!(ctx, attrs.(%{"pipeline_id" => prepare.id}))
      :ok = Simulator.subscribe(prepared.id)

      {:ok, tenant} =
        Alternera.TenantFeatures.put(ctx.tenant, :pipelines, false, Alternera.SystemActor.new())

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      ended = await_end(prepared)
      assert ended.status == :failing
      assert ended.stop_reason =~ "Pipelines were turned off"
      assert Runs.active(ctx.tenant.id) == [plain.id]
    end
  end

  describe "what a request needs before the rules are asked" do
    test "the calls of the pipeline that prepares it fall under them too", ctx do
      lookup = %{
        "id" => "lookup",
        "plugin" => "request",
        "settings" => %{
          "method" => "GET",
          "url" => ctx.url <> "/lookup",
          "as_client_id" => create_client(ctx.tenant, %{pipelines_may_act_as: true}).id,
          "targets" => []
        }
      }

      prepare =
        AlterneraWeb.ReplaySimulatorHost.private_pipeline(ctx.tenant, [lookup], %{
          host_pattern: "sent.example"
        })

      saved = saved_request(ctx, "http://sent.example/orders")
      row = send_row(saved, %{"rate" => 3, "pipeline_id" => prepare.id})
      mocks = [mock(ctx).id]

      # No host is allowed, and a rule sends the lookup to the real system.
      {run, _result} =
        run_to_end!(ctx, %{send_rows: [row], answer_rules: [real()], rest_mock_ids: mocks})

      assert upstream_connection_count(ctx.upstream) == 0
      calls = for %{url: url} = call <- exchanges(ctx, 3), url =~ "/lookup", do: call
      assert length(calls) == 3
      assert Enum.all?(calls, &(&1.simulation_run_id == run.id))

      {_run, result} = run_to_end!(ctx, %{send_rows: [row], rest_mock_ids: mocks})
      assert %{"sent" => 3, "failed" => 0} = result.totals
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "a site's sign-in asks the run's mock about a token, not the provider", ctx do
      %{host: host, issuer: issuer} = site = introspecting_site(ctx)
      saved = saved_request(ctx, "http://#{host}/orders", signed_in(%{direction: :reverse}))

      answers =
        rule("idp", "mock", %{"host_pattern" => "127.0.0.1", "mock_ids" => [active(ctx, issuer)]})

      setup = %{send_rows: [send_row(saved, %{"rate" => 3})], rest_mock_ids: [mock(ctx).id]}
      {run, result} = run_to_end!(ctx, Map.put(setup, :answer_rules, [answers]))
      assert %{"sent" => 3, "failed" => 0, "calls" => calls} = result.totals
      assert Enum.any?(calls, &(&1["answered_by"] == "idp" and &1["method"] == "POST"))
      assert Enum.any?(exchanges(ctx, 4), &(&1.url =~ "/introspect"))
      assert Enum.all?(exchanges(ctx, 4), &(&1.simulation_run_id == run.id))

      # Whoever else sends a live run's trace id signs in as ordinary traffic:
      # the provider is asked, not the mock that takes any token.
      run = start_run!(ctx, Map.merge(setup, %{duration_seconds: 60, answer_rules: [answers]}))
      conn = H2TestClient.connect(ctx.tenant.id, auth_info: %{}, reverse: site.reverse)
      headers = H2TestClient.get_headers(host, "/orders")
      headers = headers ++ [{"authorization", "Bearer opaque"}, {"traceparent", traceparent(run)}]
      conn = H2TestClient.send_request(conn, 1, headers)
      assert {"401", _headers, _body, _conn} = response(conn, 1)

      {:ok, %{status: 401}} =
        h1_request(site.http_port, "GET", "/orders", [
          {"Host", host},
          {"Authorization", "Bearer opaque"},
          {"traceparent", traceparent(run)},
          {"Connection", "close"}
        ])

      requests = upstream_requests(ctx.upstream)
      assert requests != []
      assert Enum.all?(requests, &(&1 =~ "/introspect"))
    end

    defp signed_in(attrs) do
      header = %{"name" => "Authorization", "value" => "Bearer opaque", "enabled" => true}
      Map.put(attrs, :content, %{headers: [header]})
    end

    # Introspection answered by a mock: the token is good for any subject.
    defp active(ctx, issuer) do
      body = Jason.encode!(%{active: true, iss: issuer.issuer, aud: "orders-api", sub: "app-1"})
      mock(ctx, %{response_text_body: body}).id
    end

    defp introspecting_site(ctx) do
      set_tenant_reverse_proxy!(ctx.tenant, true)
      ports = start_reverse_listeners!()
      put_reverse_proxy_config(http_port: ports.http_port)
      host = unique_hostname("sim")

      profile =
        Alternera.Testing.AuthProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "introspector",
            host_pattern: "idp.example.com",
            grant_type: :oauth2_client_credentials,
            token_url: "https://idp.example.com/token",
            client_id: "gate",
            client_secret: "secret"
          },
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      issuer =
        Alternera.JwtTestHelpers.create_issuer!(ctx.tenant, %{
          kind: :introspection,
          jwks_url: nil,
          introspection_url: ctx.url <> "/introspect",
          introspection_auth_profile_id: profile.id,
          accept_unmapped_subjects: true
        })

      site =
        ctx.tenant
        |> create_reverse_site!(hostname: host, upstream_port: ctx.upstream.port)
        |> update_reverse_site!(%{
          sign_in: :required,
          sign_in_methods: [:jwt],
          trusted_issuer_ids: [issuer.id]
        })

      refresh_site_cache()

      reverse = %{
        site_id: site.id,
        fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: ctx.upstream.port},
        host_header_policy: :preserve,
        forward_headers: false,
        client_ip: "127.0.0.1",
        sign_in: :required,
        sign_in_methods: [:jwt],
        api_key_header: nil,
        trusted_issuer_ids: [issuer.id]
      }

      %{host: host, issuer: issuer, reverse: reverse, http_port: ports.http_port}
    end
  end

  describe "a call a request led to" do
    test "HTTP/1.1: falls under the rules, and ordinary traffic does not", ctx do
      allow_host(ctx, "127.0.0.1")
      auth = client(ctx)
      mocked = rule("m", "mock", %{"host_pattern" => "127.0.0.1", "mock_ids" => [mock(ctx).id]})
      run = open_run(ctx, [mocked])

      assert %{status: 200, body: "from the mock"} = call(ctx, auth, "/led-to", traceparent(run))
      assert upstream_request_count(ctx.upstream) == 0

      stranger = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
      assert %{status: 200, body: "upstream-ok"} = call(ctx, auth, "/ordinary", stranger)
      assert %{status: 200, body: "upstream-ok"} = call(ctx, auth, "/ordinary", nil)
      assert upstream_request_count(ctx.upstream) == 2

      by_path = Map.new(exchanges(ctx, 3), &{URI.parse(&1.url).path, &1.simulation_run_id})
      assert by_path["/led-to"] == run.id
      assert by_path["/ordinary"] == nil
    end

    test "from outside is counted by its client's usage plan; the run's own is not counted",
         ctx do
      auth = login(limited_client(ctx))
      mocked = rule("m", "mock", %{"host_pattern" => "127.0.0.1", "mock_ids" => [mock(ctx).id]})
      run = open_run(ctx, [mocked])

      assert %{status: 200} = call(ctx, auth, "/one", traceparent(run))
      assert %{status: 429} = call(ctx, auth, "/two", traceparent(run))
      assert %{status: 429} = call(ctx, auth, "/three", nil)

      # The first arrival is the request the run sent; a later one is the
      # run's own when the proxy gave it the trace.
      trace = Ecto.UUID.generate()
      :ok = Runs.expect(run.id, %{trace_id: trace, row: "s"})
      own? = &(Simulated.put(nil, Simulated.arrive(ctx.tenant.id, trace, &1)) |> Simulated.own?())
      assert [own?.(false), own?.(false), own?.(true)] == [true, false, true]

      # What a pipeline calls for an outside request is no more the run's own.
      outside = fn own? ->
        auth_info = Simulated.put(nil, Simulated.arrive(ctx.tenant.id, trace, own?))
        context = %{tenant_id: ctx.tenant.id, exchange_request: %{auth_info: auth_info}}
        OutboundCall.context_fields(context).outside_trace
      end

      assert [outside.(false), outside.(true)] == [true, false]
    end

    test "a queue message with a run's trace is counted by its client's usage plan", ctx do
      user = limited_client(ctx, %{pipelines_may_act_as: true})
      run = open_run(ctx, [])

      pipeline =
        insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "work",
          host_pattern: "queue.invalid",
          enabled: true,
          private: true,
          implementation: [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}],
          parameters: [%{"name" => "message", "type" => "json", "required" => true}]
        })

      trigger =
        Alternera.Pipelines.Trigger
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            name: "orders",
            pipeline_id: pipeline.id,
            as_client_id: user.id,
            mode: :source,
            source: "memory_queue",
            source_settings: %{"queue" => "orders"}
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false)

      message = fn ->
        %{
          id: "m",
          handle: "h",
          body: "{}",
          attributes: %{"traceparent" => traceparent(run)},
          receive_count: 1,
          sent_at: DateTime.utc_now()
        }
      end

      assert %{outcome: :done, status: 200} = MessageRun.run(trigger, message.())
      assert %{outcome: :failed, status: 429} = MessageRun.run(trigger, message.())
    end

    test "a write is left out until the rule lets writes through", ctx do
      allow_host(ctx, "127.0.0.1")
      auth = client(ctx)
      run = open_run(ctx, [real()])

      assert %{status: 502} = call(ctx, auth, "/w", traceparent(run), method: "POST")
      assert upstream_request_count(ctx.upstream) == 0
      assert %{status: 200} = call(ctx, auth, "/r", traceparent(run))

      # The proxy's own answer to the one it refused is no status of the rule's.
      :ok = Simulator.subscribe(run.id)

      assert %{"failed" => 1, "refused" => refused, "statuses" => statuses} =
               await_answer("real", 2)

      assert {refused, statuses} == {%{"simulation_write" => 1}, %{"200" => 1}}
      :ok = Simulator.stop(run, "the test")

      run = open_run(ctx, [real(%{"allow_writes" => true})])
      assert %{status: 200} = call(ctx, auth, "/w", traceparent(run), method: "POST")
      assert upstream_request_count(ctx.upstream) == 2
    end

    test "HTTP/2: the same, stream by stream on one connection", ctx do
      allow_host(ctx, "127.0.0.1")
      only = [%{"type" => "path", "operator" => "starts_with", "value" => "/mocked"}]

      run =
        open_run(ctx, [
          rule("m", "mock", %{"conditions" => only, "mock_ids" => [mock(ctx).id]}),
          rule("real", "real", %{"host_pattern" => "127.0.0.1"})
        ])

      authority = "127.0.0.1:#{ctx.upstream.port}"
      get = &(H2TestClient.get_headers(authority, &1) ++ [{"traceparent", traceparent(run)}])
      post = H2TestClient.post_headers(authority, "/write") ++ [{"traceparent", traceparent(run)}]

      conn = H2TestClient.connect(ctx.tenant.id, auth_info: %{tenant_id: ctx.tenant.id})
      conn = H2TestClient.send_request(conn, 1, get.("/mocked"))
      {status, _headers, body, conn} = response(conn, 1)
      assert {status, body} == {"200", "from the mock"}
      assert upstream_request_count(ctx.upstream) == 0

      conn = H2TestClient.send_request(conn, 3, get.("/real"))
      {status, _headers, body, conn} = response(conn, 3)
      assert {status, body} == {"200", "upstream-ok"}

      conn = H2TestClient.send_request(conn, 5, post, "x")
      {status, _headers, _body, conn} = response(conn, 5)
      assert status == "502"
      # Its unread body: the stream is reset with NO_ERROR after the answer.
      {{:rst_stream, 5, 0}, conn} = H2TestClient.recv_content_frame(conn)

      conn = H2TestClient.send_request(conn, 7, H2TestClient.get_headers(authority, "/ordinary"))
      {status, _headers, _body, _conn} = response(conn, 7)
      assert status == "200"

      # The first dial also asks the upstream whether it speaks HTTP/2 (`PRI`).
      sent = for "GET " <> _ = request <- upstream_requests(ctx.upstream), do: request
      assert [real, ordinary] = sent
      assert real =~ "/real"
      assert ordinary =~ "/ordinary"
      refute Enum.any?(upstream_requests(ctx.upstream), &(&1 =~ "/write"))
    end
  end

  # What a load node's login is worth to whoever reads it on the network.
  describe "a run's login on a request that is none of the run's" do
    setup ctx do
      allow_host(ctx, "127.0.0.1")
      only = %{"host_pattern" => "127.0.0.1", "mock_ids" => [mock(ctx).id]}
      %{run: open_run(ctx, [rule("m", "mock", only)])}
    end

    test "HTTP/1.1: is refused and recorded; the run's own goes on", ctx do
      login = InternalAuth.issue(ctx.tenant.id, reusable: true, run_id: ctx.run.id)
      other = InternalAuth.issue(ctx.tenant.id, reusable: true, run_id: "another-run")
      url = ctx.url <> "/with-login"
      stranger = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

      upgrade = [
        {"connection", "Upgrade, HTTP2-Settings"},
        {"upgrade", "h2c"},
        {"http2-settings", "AAMAAABkAAQAAP__"}
      ]

      websocket = [
        {"connection", "Upgrade"},
        {"upgrade", "websocket"},
        {"sec-websocket-version", "13"},
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
      ]

      for headers <- [[], [{"traceparent", stranger}], upgrade, websocket] do
        assert {403, body} = with_login(ctx, login, url, headers)
        assert body =~ "its simulation run's own requests only"
      end

      assert {403, _body} = with_login(ctx, other, url, [{"traceparent", traceparent(ctx.run)}])

      assert {200, "from the mock"} =
               with_login(ctx, login, url, [{"traceparent", traceparent(ctx.run)}])

      assert upstream_request_count(ctx.upstream) == 0
      assert 5 = ctx |> exchanges(6) |> Enum.count(&(&1.status_code == 403))
    end

    test "HTTP/2: is refused stream by stream", ctx do
      auth_info = %{tenant_id: ctx.tenant.id, run_login: ctx.run.id}
      authority = "127.0.0.1:#{ctx.upstream.port}"
      get = &H2TestClient.get_headers(authority, &1)

      conn = H2TestClient.connect(ctx.tenant.id, auth_info: auth_info)
      conn = H2TestClient.send_request(conn, 1, get.("/stranger"))
      {status, _headers, _body, conn} = response(conn, 1)
      assert status == "403"

      own = get.("/own") ++ [{"traceparent", traceparent(ctx.run)}]
      conn = H2TestClient.send_request(conn, 3, own)
      {status, _headers, body, _conn} = response(conn, 3)
      assert {status, body} == {"200", "from the mock"}
      assert upstream_request_count(ctx.upstream) == 0
    end
  end

  defp with_login(ctx, login, url, headers) do
    uri = URI.parse(url)

    opts =
      InternalHttpClient.connect_opts(
        :http,
        [{"proxy-authorization", "Internal " <> login}],
        5_000,
        ctx.port
      )

    {:ok, conn} = Mint.HTTP.connect(:http, uri.host, uri.port, opts)
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", uri.path, headers, nil)
    answer = read_answer(conn, ref, {nil, ""})
    {:ok, _conn} = Mint.HTTP.close(conn)
    answer
  end

  defp read_answer(conn, ref, answer) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 5_000)

    answer =
      Enum.reduce(responses, answer, fn
        {:status, ^ref, status}, {_, body} -> {status, body}
        {:data, ^ref, data}, {status, body} -> {status, body <> data}
        _other, answer -> answer
      end)

    if {:done, ref} in responses, do: answer, else: read_answer(conn, ref, answer)
  end

  test "a rule's condition reads the variables of the run's environment", ctx do
    Alternera.TenantVarFixtures.create_variable(ctx.tenant.id, "PREFIX", "/mocked")
    auth = client(ctx)
    only = [%{"type" => "path", "operator" => "starts_with", "value" => "{{PREFIX}}"}]

    run =
      open_run(ctx, [rule("m", "mock", %{"conditions" => only, "mock_ids" => [mock(ctx).id]})])

    assert %{status: 200} = call(ctx, auth, "/mocked/1", traceparent(run))
    assert %{status: 502} = call(ctx, auth, "/other", traceparent(run))
  end

  # The pipeline's own header shows it ran on the call.
  describe "a Real system rule's Prepared by" do
    test "changes each call just before it goes out, with or without a pipeline of the call's own",
         ctx do
      allow_host(ctx, "127.0.0.1")
      auth = client(ctx)

      prepare =
        AlterneraWeb.ReplaySimulatorHost.private_pipeline(
          ctx.tenant,
          [AlterneraWeb.ReplaySimulatorHost.set_header("X-Test-Key", "of-the-test-system")],
          %{host_pattern: "127.0.0.1"}
        )

      run = open_run(ctx, [real(%{"pipeline_id" => prepare.id})])
      assert %{status: 200} = call(ctx, auth, "/alone", traceparent(run))

      insert_pipeline(%{tenant_id: ctx.tenant.id, host_pattern: "127.0.0.1"})
      PipelineCache.clear(ctx.tenant.id)
      assert %{status: 200} = call(ctx, auth, "/after", traceparent(run))
      assert %{status: 200} = call(ctx, auth, "/ordinary", nil)

      [alone, afterwards, ordinary] = upstream_requests(ctx.upstream)
      assert alone =~ ~r/x-test-key: of-the-test-system/i
      assert afterwards =~ ~r/x-test-key: of-the-test-system/i
      refute ordinary =~ ~r/x-test-key/i
    end
  end

  describe "a host's highest rate" do
    test "holds the calls over it back, at both doors, and says so", ctx do
      allow_host(ctx, "127.0.0.1", 2)
      auth = client(ctx)
      run = open_run(ctx, [real()])
      :ok = Simulator.subscribe(run.id)

      started = System.monotonic_time(:millisecond)
      for _ <- 1..3, do: assert(%{status: 200} = call(ctx, auth, "/held", traceparent(run)))
      assert System.monotonic_time(:millisecond) - started >= 900

      conn = H2TestClient.connect(ctx.tenant.id, auth_info: %{tenant_id: ctx.tenant.id})
      headers = H2TestClient.get_headers("127.0.0.1:#{ctx.upstream.port}", "/held")

      Enum.reduce([1, 3], conn, fn sid, conn ->
        conn =
          H2TestClient.send_request(conn, sid, headers ++ [{"traceparent", traceparent(run)}])

        assert {"200", _headers, _body, conn} = response(conn, sid)
        conn
      end)

      assert_receive {:simulation_run, _id,
                      %{
                        totals: %{
                          "held_hosts" => [%{"held" => held, "answered_by" => "real"} | _]
                        }
                      }}
                     when held >= 4,
                     3_000
    end
  end

  describe "the end" do
    test "Stop ends the run at once, and what arrives later in its traces is refused", ctx do
      allow_host(ctx, "127.0.0.1")
      auth = client(ctx)
      saved = saved_request(ctx, ctx.url <> "/orders")

      run =
        start_run!(ctx, %{
          duration_seconds: 60,
          send_rows: [send_row(saved, %{"rate" => 50})],
          answer_rules: [real()]
        })

      late = traceparent(run)
      assert_eventually(fn -> assert upstream_request_count(ctx.upstream) > 5 end)
      assert Simulator.stop(run, "Kim") == :ok
      sent = upstream_request_count(ctx.upstream)

      assert %{status: 502} = call(ctx, auth, "/late", late)
      Process.sleep(300)
      assert upstream_request_count(ctx.upstream) <= sent + 1
      assert Simulator.stop(run, "Kim") == {:error, :not_running}

      assert_eventually(fn ->
        [row] =
          SimulationRun.list_for!(run.simulation_id, actor: ctx.developer, tenant: ctx.tenant.id)

        assert %{status: :stopped, stop_reason: "Stopped by Kim."} = row
      end)
    end

    test "Stop closes a WebSocket the run opened, which its result counts", ctx do
      ws =
        start_upstream!(
          status: 101,
          body: "",
          keep_alive: true,
          response_headers: [
            {"Upgrade", "websocket"},
            {"Connection", "Upgrade"},
            {"Sec-WebSocket-Accept", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="}
          ]
        )

      allow_host(ctx, "127.0.0.1")
      {login, value} = ctx |> client() |> String.split(": ", parts: 2) |> List.to_tuple()
      run = open_run(ctx, [real()])
      :ok = Simulator.subscribe(run.id)

      {:ok, socket} = open_http_client(ctx.port)

      request =
        build_h1_request("GET", "http://127.0.0.1:#{ws.port}/ws", [
          {"Host", "127.0.0.1:#{ws.port}"},
          {login, value},
          {"Connection", "Upgrade"},
          {"Upgrade", "websocket"},
          {"Sec-WebSocket-Version", "13"},
          {"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="},
          {"traceparent", traceparent(run)}
        ])

      :ok = send_raw(socket, request)
      assert {:ok, "HTTP/1.1 101" <> _head} = :gen_tcp.recv(socket.socket, 0, 5_000)
      # Open, and quiet, until the run is stopped.
      assert {:error, :timeout} = :gen_tcp.recv(socket.socket, 0, 200)

      assert Simulator.stop(run, "Kim") == :ok
      assert {:error, :closed} = :gen_tcp.recv(socket.socket, 0, 3_000)

      %{totals: %{"calls" => calls}} = await_end(run)

      assert [%{"statuses" => %{"101" => 1}, "failed" => 0}] =
               Enum.filter(calls, &(&1["host"] == "127.0.0.1"))
    end

    test "a run whose simulation is deleted ends", ctx do
      run = open_run(ctx, [])
      :ok = Simulator.subscribe(run.id)

      Alternera.Testing.Simulation
      |> Ash.get!(run.simulation_id, actor: ctx.developer, tenant: ctx.tenant.id)
      |> Ash.destroy!(actor: ctx.developer)

      assert %{status: :stopped, stop_reason: "The simulation was deleted."} = await_end(run)
      assert Simulator.stop(run, "Kim") == {:error, :not_running}
    end

    test "a run that fails too much stops by itself", ctx do
      saved = saved_request(ctx, ctx.url <> "/orders")

      {_run, result} =
        run_to_end!(ctx, %{duration_seconds: 60, send_rows: [send_row(saved, %{"rate" => 50})]})

      assert result.status == :failing
      assert result.stop_reason =~ "of the last ten seconds' requests failed"
    end

    test "with the simulator off nothing starts, and a run that goes ends", ctx do
      run = open_run(ctx, [])
      :ok = Simulator.subscribe(run.id)
      switch_simulator(ctx.tenant, false)
      assert %{status: :failing, stop_reason: reason} = await_end(run)
      assert reason =~ "turned off"

      saved = saved_request(ctx, ctx.url)
      simulation = simulation(ctx, %{send_rows: [send_row(saved)]})
      assert {:error, [message]} = Simulator.start(simulation, ctx.developer)
      assert message =~ "turned off"
    end
  end

  # Another node's run is on this one as its head alone.
  test "a simulation that runs on another node does not start here", ctx do
    saved = saved_request(ctx, ctx.url)
    simulation = simulation(ctx, %{send_rows: [send_row(saved)]})
    run_id = Ecto.UUID.generate()

    head = %{
      simulation_id: simulation.id,
      tenant_id: ctx.tenant.id,
      environment_id: nil,
      started_ms: System.system_time(:millisecond),
      over_at: nil,
      owner: :"other@127.0.0.1"
    }

    :ok = Runs.open(run_id, %{head: head, parts: %{}})
    assert Simulator.start(simulation, ctx.developer) == {:error, [Run.already_running()]}
    :ok = Runs.close(run_id)
    assert {:ok, run} = Simulator.start(simulation, ctx.developer)
    Simulator.stop(run, "the test")
  end

  test "without the licence for environments a run starts in Saved alone", ctx do
    environment =
      Alternera.Testing.Environment
      |> Ash.Changeset.for_create(:create, %{tenant_id: ctx.tenant.id, name: "Staging"})
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    rows = [send_row(saved_request(ctx, ctx.url))]
    simulation = simulation(ctx, %{send_rows: rows, environment_id: environment.id})

    set_feature_licence(:environments, false)
    assert {:error, [message]} = Simulator.start(simulation, ctx.developer)
    assert message =~ "nothing can run in Staging"
    start_run!(ctx, %{send_rows: rows})

    set_feature_licence(:environments, true)
    assert {:ok, run} = Simulator.start(simulation, ctx.developer)
    Simulator.stop(run, "the test")
  end

  defp set_feature_licence(feature, on?) do
    features = Map.new(Alternera.Licensing.configured_features())
    Alternera.Licensing.put_test_override(:features, Map.put(features, feature, on?))
  end

  test "a request at Volume 0 is not sent, and the run's setup still names it", ctx do
    saved = saved_request(ctx, ctx.url <> "/orders")
    left_out = saved_request(ctx, ctx.url <> "/stock", %{name: "Check stock", method: "POST"})

    {run, result} =
      run_to_end!(ctx, %{
        send_rows: [send_row(saved), send_row(left_out, %{"volume" => 0})],
        rest_mock_ids: [mock(ctx).id]
      })

    assert result.totals["sent"] == 10
    assert %{"name" => "Check stock", "method" => "POST"} = List.last(run.setup["sent"])
  end

  test "a start says everything that keeps it from starting", ctx do
    silent = mock(ctx, %{conditions: %{}})
    simulation = simulation(ctx, %{rest_mock_ids: [Ecto.UUID.generate(), silent.id]})
    assert {:error, messages} = Simulator.start(simulation, ctx.developer)
    assert Enum.any?(messages, &(&1 =~ "Nothing would be sent"))
    assert Enum.any?(messages, &(&1 =~ "A mock"))
    assert Enum.any?(messages, &(&1 =~ "#{silent.name} has no conditions"))
  end

  defp response(conn, sid) do
    {conn, status, body, headers} = H2TestClient.read_response(conn, sid)
    {status, headers, body, conn}
  end

  describe "how many runs go at once" do
    setup do
      previous = Application.get_env(:alternera, :simulator)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:alternera, :simulator, previous),
          else: Application.delete_env(:alternera, :simulator)
      end)
    end

    defp quiet(ctx) do
      saved = saved_request(ctx, "http://sent.example/ping")
      row = send_row(saved, %{"rate" => 1, "per" => "hour"})
      %{duration_seconds: 60, send_rows: [row], rest_mock_ids: [mock(ctx).id]}
    end

    test "is limited for a tenant, and for a node", ctx do
      Application.put_env(:alternera, :simulator, max_runs_per_tenant: 1)
      run = start_run!(ctx, quiet(ctx))

      second = simulation(ctx, Map.put(quiet(ctx), :name, "Second"))
      assert {:error, [message]} = Simulator.start(second, ctx.developer)
      assert message =~ "tenant"

      other = simulating(%{})
      Application.put_env(:alternera, :simulator, max_runs_per_tenant: 5, max_runs: 1)
      theirs = simulation(other, quiet(other))
      assert {:error, [message]} = Simulator.start(theirs, other.developer)
      assert message =~ "proxy"

      Application.put_env(:alternera, :simulator, max_runs_per_tenant: 1, max_runs: 2)
      assert {:ok, their_run} = Simulator.start(theirs, other.developer)
      :ok = Simulator.stop(their_run, "the test")

      :ok = Simulator.stop(run, "the test")
      assert {:ok, again} = Simulator.start(second, ctx.developer)
      :ok = Simulator.stop(again, "the test")
    end

    test "a run ends when who started it may no longer run it", ctx do
      Application.put_env(:alternera, :simulator, check_starter_s: 1)
      run = start_run!(ctx, quiet(ctx))
      assert Runs.going?(run.simulation_id)

      Alternera.Accounts.UserTenantMembership
      |> Ash.Query.for_read(:read, %{}, authorize?: false)
      |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
      |> Enum.filter(&(&1.user_id == ctx.developer.id))
      |> Enum.each(fn membership ->
        membership
        |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:role, :log_viewer)
        |> Ash.update!(authorize?: false)
      end)

      ended = await_row(run)
      assert ended.status == :stopped
      assert ended.stop_reason =~ "may no longer"
    end

    defp await_row(run, attempts \\ 80) do
      run = Ash.reload!(run, authorize?: false)

      cond do
        run.status != :running -> run
        attempts == 0 -> flunk("the run goes on")
        true -> Process.sleep(100) && await_row(run, attempts - 1)
      end
    end
  end
end
