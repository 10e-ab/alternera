defmodule Alternera.Integration.DraftRunTest do
  @moduledoc """
  What a call with an accepted `Alternera-Draft` header runs (`Proxy.DraftCall`,
  `Pipelines.Engine`): the request's drafts laid over what is saved, or what is
  saved, in stores and gates of its own, with the calls its steps make; and
  what its answer and its recording say of it.
  """

  # async: false — shared listeners, named site tables, and rows written by
  # the application's recorder.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.DraftTokenFixtures
  import Alternera.ReverseProxyTestHelpers
  import Alternera.SpecsFixtures, only: [member: 2]
  import Alternera.TestHelpers, only: [assert_eventually: 1, create_client: 2]

  alias Alternera.Alerts.Book
  alias Alternera.Alerts.Live
  alias Alternera.CallCounts
  alias Alternera.H2TestClient
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.ProxyHook
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Plugins.Throttle.Gate
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.RaisingPipelineHook
  alias Alternera.TenantFeatures
  alias Alternera.TrafficRepo

  @public [
    {"Cache-Control", "public, max-age=600"},
    {"CDN-Cache-Control", "max-age=600"},
    {"Alternera-Ran", "draft forged"}
  ]

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    admin = member(tenant, "tenant_admin")
    upstream = start_upstream!(keep_alive: true, response_headers: @public)
    host = unique_hostname("draft-run")

    site =
      create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)
      |> update_reverse_site!(%{accept_draft_calls: true, sign_in: :optional})

    {client, key} = client_with_key!(tenant, site)
    pipeline = pipeline!(tenant, host, [respond("live")])
    request = request!(tenant, admin, [pipeline])
    draft = draft!(request, admin, pipeline, %{implementation: [respond("draft")]})
    Engine.clear_cache(tenant.id)

    %{
      tenant: tenant,
      admin: admin,
      client: client,
      key: "Authorization: Bearer #{key}",
      host: host,
      site: site,
      upstream: upstream,
      pipeline: pipeline,
      request: request,
      draft: draft,
      token: token!(tenant, admin, request),
      ran: "draft " <> DraftCall.reference(request.id),
      http_port: listeners.http_port
    }
  end

  defp save(ctx, changes), do: save_draft!(ctx.draft, ctx.admin, ctx.pipeline, changes)

  defp get(ctx, path, opts \\ []) do
    raw_h1_request(ctx.http_port, head(ctx, path, Keyword.get(opts, :token, ctx.token)))
  end

  # The replay of what the call to `path` ran, sent in the app with no token.
  defp replay(ctx, path, draft) do
    ReplayExecutor.replay(
      Map.merge(
        %{
          method: "GET",
          url: "http://#{ctx.host}#{path}",
          headers: [],
          body: nil,
          direction: :reverse,
          tenant_id: ctx.tenant.id
        },
        draft
      )
    )
  end

  defp again(ctx, path) do
    fact = ExchangeMetadata.get(row(ctx, path)["metadata"], :draft)
    %{draft_call: DraftCall.again(fact)}
  end

  # Signed in, as an Async step needs a client.
  defp get_live(ctx, path) do
    raw_h1_request(
      ctx.http_port,
      "GET #{path} HTTP/1.1\r\nHost: #{ctx.host}\r\n#{ctx.key}\r\n\r\n"
    )
  end

  defp live(ctx, path), do: raw_h1_request(ctx.http_port, head(ctx, path, nil))

  defp head(ctx, path, token) do
    line = if token, do: "#{ctx.key}\r\nAlternera-Draft: #{token}\r\n", else: ""
    "GET #{path} HTTP/1.1\r\nHost: #{ctx.host}\r\n#{line}\r\n"
  end

  defp header(headers, name) do
    for {key, value} <- headers, String.downcase(key) == name, do: value
  end

  defp assert_marked(headers, ran) do
    assert header(headers, "alternera-ran") == [ran]
    assert header(headers, "cache-control") == ["private, no-store"]
    assert header(headers, "cdn-cache-control") == []
  end

  defp h2(ctx, port \\ nil) do
    H2TestClient.connect(ctx.tenant.id,
      auth_info: %{client_id: ctx.client.id},
      reverse: %{
        site_id: ctx.site.id,
        fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: port || ctx.upstream.port},
        host_header_policy: :preserve,
        forward_headers: false,
        accept_draft_calls: true,
        client_ip: "127.0.0.1"
      }
    )
  end

  defp h2_get(conn, sid, ctx, path, extra) do
    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", ctx.host},
      {":path", path}
    ]

    conn |> H2TestClient.send_request(sid, headers ++ extra) |> H2TestClient.read_response(sid)
  end

  defp draft_header(ctx), do: [{"alternera-draft", ctx.token}]

  defp row(ctx, path) do
    assert_eventually(fn -> assert [_one] = rows(ctx, path) end)
    hd(rows(ctx, path))
  end

  defp rows(ctx, path) do
    sql =
      "SELECT row_to_json(e)::text FROM http_exchanges e " <>
        "WHERE tenant_id = $1 AND url LIKE $2 AND status_code IS NOT NULL"

    %{rows: rows} = TrafficRepo.query!(sql, [Ecto.UUID.dump!(ctx.tenant.id), "%" <> path])
    Enum.map(rows, fn [json] -> Jason.decode!(json) end)
  end

  defp executions(ctx) do
    sql = "SELECT pipeline_revision, summary FROM pipeline_executions WHERE tenant_id = $1"
    Alternera.Repo.query!(sql, [Ecto.UUID.dump!(ctx.tenant.id)]).rows
  end

  describe "what runs" do
    test "the draft for a call that names it, Live for the next one on the connection", ctx do
      {:ok, sock} = open_http_client(ctx.http_port)

      ask = fn token ->
        :ok = send_raw(sock, head(ctx, "/one", token))
        {:ok, response} = recv_http_response(sock)
        response
      end

      assert %{body: "draft", headers: headers} = ask.(ctx.token)
      assert_marked(headers, ctx.ran)
      assert %{body: "live", headers: headers} = ask.(nil)
      assert header(headers, "alternera-ran") == []
      assert %{body: "draft"} = ask.(ctx.token)
      close_client(sock)
    end

    test "each stream of an HTTP/2 connection its own", ctx do
      {conn, "200", body, headers} = h2_get(h2(ctx), 1, ctx, "/h2-one", draft_header(ctx))
      assert body == "draft"
      assert_marked(headers, ctx.ran)
      {conn, "200", "live", headers} = h2_get(conn, 3, ctx, "/h2-two", [])
      assert header(headers, "alternera-ran") == []
      assert {_conn, "200", "draft", _} = h2_get(conn, 5, ctx, "/h2-three", draft_header(ctx))
    end

    test "a draft for a host no live pipeline names", ctx do
      elsewhere = pipeline!(ctx.tenant, "nowhere.test", [respond("live")])

      {:ok, _link} =
        Submissions.link(ctx.request, ctx.admin, :pipeline, elsewhere.id)

      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
      save(ctx, %{enabled: false})

      Ash.update!(
        Ash.Changeset.for_update(ctx.pipeline, :update, %{enabled: false}, authorize?: false),
        tenant: ctx.tenant.id
      )

      draft!(request, ctx.admin, elsewhere, %{
        host_pattern: ctx.host,
        implementation: [respond("moved")]
      })

      Engine.clear_cache(ctx.tenant.id)

      assert {:ok, %{body: "moved"}} = get(ctx, "/moved")
      assert {_conn, "200", "moved", _} = h2_get(h2(ctx), 1, ctx, "/h2-moved", draft_header(ctx))
      assert {:ok, %{body: "upstream-ok"}} = live(ctx, "/moved")
    end

    test "what is saved, for a token of Saved under release control", ctx do
      release_control!(ctx.tenant, true)
      {:ok, token, _record} = make(ctx.tenant, ctx.admin, %{kind: :saved})

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{implementation: [respond("saved")]},
        authorize?: false
      )
      |> Ash.update!(tenant: ctx.tenant.id)

      Engine.clear_cache(ctx.tenant.id)

      # Nothing is released, so Live runs none of it.
      assert {:ok, %{body: "upstream-ok"}} = live(ctx, "/saved")
      assert {:ok, %{body: "saved", headers: headers}} = get(ctx, "/saved-call", token: token)
      assert_marked(headers, "saved")

      assert %{"ran" => "saved", "request_id" => nil} =
               row(ctx, "/saved-call")["metadata"]["draft"]

      assert {:ok, %{body: "saved"}} = replay(ctx, "/saved-again", again(ctx, "/saved-call"))

      assert %{"ran" => "saved", "token_id" => nil} =
               row(ctx, "/saved-again")["metadata"]["draft"]
    end

    test "nothing when the request holds no draft any more, and nothing is dialled", ctx do
      Ash.destroy!(ctx.draft, authorize?: false, tenant: ctx.tenant.id)
      refused = DraftCall.refused_text()

      assert {:ok, %{status: 403, body: ^refused}} = get(ctx, "/gone")
      assert {_, "403", ^refused, _} = h2_get(h2(ctx), 1, ctx, "/gone-h2", draft_header(ctx))
      assert upstream_connection_count(ctx.upstream) == 0
      assert row(ctx, "/gone")["metadata"]["draft"]["refused"] =~ "holds no draft any more"
    end

    # Discarded between the door's look at the token and the run.
    test "nothing when the last draft goes while the call is under way", ctx do
      Ash.destroy!(ctx.draft, authorize?: false, tenant: ctx.tenant.id)
      draft = %{kind: :request, request_id: ctx.request.id, reference: "x", token_id: "t"}

      conn =
        H2TestClient.connect(ctx.tenant.id,
          auth_info: %{draft_call: draft, inherited_environment: true},
          reverse: nil
        )

      url = [{":method", "GET"}, {":scheme", "http"}, {":path", "/race"}]
      head = url ++ [{":authority", "127.0.0.1:#{ctx.upstream.port}"}]
      conn = H2TestClient.send_request(conn, 1, head)
      assert {_conn, "503", _body, _headers} = H2TestClient.read_response(conn, 1)
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "nothing once its only draft is put into the pipeline", ctx do
      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      Engine.clear_cache(ctx.tenant.id)

      # Live is what the draft was, and the token still does not run it.
      assert {:ok, %{status: 200, body: "draft"}} = live(ctx, "/released")
      assert {:ok, %{status: 403}} = get(ctx, "/released-call")
    end

    test "the drafts left once another is put into its pipeline, over what is saved", ctx do
      release_control!(ctx.tenant, true)
      other = pipeline!(ctx.tenant, ctx.host <> ".other", [respond("other live")])
      {:ok, _} = Submissions.link(ctx.request, ctx.admin, :pipeline, other.id)
      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
      draft!(request, ctx.admin, other, %{implementation: [respond("other draft")]})

      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      Engine.clear_cache(ctx.tenant.id)

      # Saved and not released: Live runs neither, the call what it asked for.
      assert {:ok, %{body: "upstream-ok"}} = live(ctx, "/partly")
      assert {:ok, %{body: "draft", headers: headers}} = get(ctx, "/partly-call")
      assert_marked(headers, ctx.ran)

      # Its replay lays the drafts over what is saved as well, and so does the
      # replay of that; a draft sent from the app lies over what is live.
      assert {:ok, %{body: "draft"}} = replay(ctx, "/partly-2", again(ctx, "/partly-call"))
      assert {:ok, %{body: "draft"}} = replay(ctx, "/partly-3", again(ctx, "/partly-2"))
      sent = %{request_draft: ctx.request.id}
      assert {:ok, %{body: "upstream-ok"}} = replay(ctx, "/partly-4", sent)
      assert again(ctx, "/partly-4") == %{draft_call: nil}
    end

    test "the draft as it is once brought up to date", ctx do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{description: "Saved after"}, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      assert {:ok, %{body: "draft"}} = get(ctx, "/behind")
      saved = row(ctx, "/behind")["metadata"]["draft"]
      assert {:ok, merged} = Drafts.up_to_date(ctx.draft)
      assert {:ok, _result} = Drafts.bring_up_to_date(merged, ctx.admin)
      assert {:ok, %{body: "draft", headers: headers}} = get(ctx, "/current")
      assert_marked(headers, ctx.ran)
      assert row(ctx, "/current")["metadata"]["draft"] == saved
    end

    test "nothing when the tenant's pipelines are turned off", ctx do
      {:ok, _tenant} = TenantFeatures.put(ctx.tenant, :pipelines, false, ctx.admin)
      assert {:ok, %{status: 503}} = get(ctx, "/off")
      assert {:ok, %{status: 503}} = replay(ctx, "/off", %{request_draft: ctx.request.id})
      assert {:ok, %{status: 503}} = replay(ctx, "/off", %{open_draft: ctx.pipeline})
      assert upstream_connection_count(ctx.upstream) == 0
      assert {:ok, %{status: 200, body: "upstream-ok"}} = live(ctx, "/off")
    end
  end

  # The draft empties the block: without the token the call is refused.
  describe "a pipeline whose access block the draft drops" do
    setup ctx do
      staff = create_client(ctx.tenant, %{pipelines_may_act_as: true})

      guarded =
        ctx.pipeline
        |> Ash.Changeset.for_update(:update, %{access_clients: [staff.id]}, authorize?: false)
        |> Ash.update!(tenant: ctx.tenant.id)

      save_draft!(ctx.draft, ctx.admin, guarded, %{
        access_clients: [],
        implementation: [respond("draft")]
      })

      Engine.clear_cache(ctx.tenant.id)
      %{staff: staff}
    end

    test "is refused as without the token, over HTTP/1.1, HTTP/2 and as a WebSocket", ctx do
      assert {:ok, %{status: 403, body: refusal}} = live(ctx, "/live")
      assert {:ok, %{status: 403, body: body}} = get(ctx, "/draft")
      assert without_id(body) == without_id(refusal)

      conn = h2(ctx)
      assert {conn, "403", _, _} = h2_get(conn, 1, ctx, "/live-h2", [])
      assert {_conn, "403", _, _} = h2_get(conn, 3, ctx, "/draft-h2", draft_header(ctx))

      upgrade =
        "GET /ws HTTP/1.1\r\nHost: #{ctx.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n" <>
          "#{ctx.key}\r\nAlternera-Draft: #{ctx.token}\r\n\r\n"

      assert {:ok, %{status: 403}} = raw_h1_request(ctx.http_port, upgrade)
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "is refused to a call a step of the draft makes, unless Live lets its client in", ctx do
      other = create_client(ctx.tenant, %{pipelines_may_act_as: true})
      host = "open-#{System.unique_integer([:positive])}.test"

      call = fn client ->
        %{
          "id" => "call",
          "plugin" => "request",
          "settings" => %{
            "url" => "http://#{ctx.host}/inner",
            "method" => "GET",
            "as_client_id" => client.id,
            "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
          }
        }
      end

      open = pipeline!(ctx.tenant, host, [respond("open")])
      {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, open.id)
      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
      draft = draft!(request, ctx.admin, open, %{implementation: [call.(other)]})
      site = create_reverse_site!(ctx.tenant, hostname: host, upstream_port: ctx.upstream.port)
      update_reverse_site!(site, %{accept_draft_calls: true, sign_in: :optional})
      {_client, key} = client_with_key!(ctx.tenant, site)
      Engine.clear_cache(ctx.tenant.id)

      ctx = %{ctx | host: host, key: "Authorization: Bearer #{key}"}
      assert {:ok, %{body: body}} = get(ctx, "/as-other")
      refute body == "draft"

      save_draft!(draft, ctx.admin, open, %{implementation: [call.(ctx.staff)]})
      assert {:ok, %{body: "draft"}} = get(ctx, "/as-staff")
    end
  end

  defp without_id(body), do: String.replace(body, ~r/"request_id":"[^"]+"/, "")

  describe "the decision" do
    test "is not made in the connection's own process: the draft's steps may wait", ctx do
      draft = %{kind: :request, request_id: ctx.request.id, reference: "x", token_id: "t"}
      saved = %{draft | kind: :saved, request_id: nil}

      request = %{
        method: "GET",
        url: "http://nowhere.test/",
        host: "nowhere.test",
        path: "/",
        headers: []
      }

      assert {:ok, _decision} =
               PipelineHook.decide_without_steps(request, ctx.tenant.id, false, [])

      for call <- [draft, saved] do
        request = Map.put(request, :auth_info, %{draft_call: call})
        assert :steps = PipelineHook.decide_without_steps(request, ctx.tenant.id, false, [])
      end
    end

    test "that raises refuses the draft call; an ordinary one goes on as before", ctx do
      PipelineHook.register(RaisingPipelineHook)
      on_exit(fn -> PipelineHook.register(ProxyHook) end)

      for path <- ["/raise-inline", "/raise-decision"] do
        assert {:ok, %{status: 500, headers: headers}} = get(ctx, path)
        assert_marked(headers, ctx.ran)
        {_conn, "500", _body, headers} = h2_get(h2(ctx), 1, ctx, path, draft_header(ctx))
        assert_marked(headers, ctx.ran)
        assert {:ok, %{status: 500}} = replay(ctx, path, %{request_draft: ctx.request.id})
      end

      assert upstream_connection_count(ctx.upstream) == 0
      assert {:ok, %{status: 200, body: "upstream-ok"}} = live(ctx, "/raise-decision")
    end
  end

  describe "the answer" do
    setup ctx do
      up = [%{"id" => "up", "type" => "upstream"}]
      save(ctx, %{implementation: up})

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{implementation: up}, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      Engine.clear_cache(ctx.tenant.id)
      :ok
    end

    defp prefer_h2!(ctx) do
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{outbound_protocol_preference: :http2},
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      "127.0.0.1:" <> port =
        H2TestClient.start_raw_upstream(fn _headers ->
          public = Enum.map(@public, fn {name, value} -> {String.downcase(name), value} end)
          [{:headers, [{":status", "200"} | public], false}, {:data, "h2-ok", true}]
        end)

      String.to_integer(port)
    end

    defp assert_public(headers) do
      assert header(headers, "alternera-ran") == []
      assert header(headers, "cache-control") == ["public, max-age=600"]
      assert header(headers, "cdn-cache-control") == ["max-age=600"]
    end

    test "of a public upstream is private, over HTTP/1.1; an ordinary call's is as sent", ctx do
      assert {:ok, %{body: "upstream-ok", headers: headers}} = get(ctx, "/public")
      assert_marked(headers, ctx.ran)
      assert {:ok, %{headers: headers}} = live(ctx, "/public")
      assert_public(headers)
    end

    test "from HTTP/2 to an HTTP/1.1 upstream", ctx do
      {conn, "200", _body, headers} = h2_get(h2(ctx), 1, ctx, "/public", draft_header(ctx))
      assert_marked(headers, ctx.ran)
      {_conn, "200", _body, headers} = h2_get(conn, 3, ctx, "/public", [])
      assert_public(headers)
    end

    test "from HTTP/2 to an HTTP/2 upstream", ctx do
      # At the forward door: the authority names the upstream.
      ctx = %{ctx | host: "127.0.0.1:#{prefer_h2!(ctx)}"}
      conn = H2TestClient.connect(ctx.tenant.id, auth_info: %{client_id: ctx.client.id})
      {conn, "200", "h2-ok", headers} = h2_get(conn, 1, ctx, "/public", draft_header(ctx))
      assert_marked(headers, ctx.ran)
      {_conn, "200", "h2-ok", headers} = h2_get(conn, 3, ctx, "/public", [])
      assert_public(headers)
    end

    test "from HTTP/1.1 to an HTTP/2 upstream", ctx do
      update_reverse_site!(ctx.site, %{upstream_port: prefer_h2!(ctx)})
      assert {:ok, %{body: "5\r\nh2-ok" <> _, headers: headers}} = get(ctx, "/public")
      assert_marked(headers, ctx.ran)
      assert {:ok, %{headers: headers}} = live(ctx, "/public")
      assert_public(headers)
    end

    test "of a handshake the upstream answers as a plain request", ctx do
      # No pipeline runs on it, so that the answer is relayed as it came.
      save(ctx, %{host_pattern: "elsewhere.test"})

      raw =
        "GET /ws HTTP/1.1\r\nHost: #{ctx.host}\r\nUpgrade: websocket\r\n" <>
          "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" <>
          "Sec-WebSocket-Version: 13\r\n#{ctx.key}\r\nAlternera-Draft: #{ctx.token}\r\n\r\n"

      assert {:ok, %{status: 200, headers: headers}} = raw_h1_request(ctx.http_port, raw)
      assert_marked(headers, ctx.ran)
    end

    test "of an upstream that cannot be reached says what ran too", ctx do
      {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listen)
      :gen_tcp.close(listen)

      conn = h2(ctx, port)
      {_conn, "502", _body, headers} = h2_get(conn, 1, ctx, "/dead", draft_header(ctx))
      assert_marked(headers, ctx.ran)

      update_reverse_site!(ctx.site, %{upstream_port: port})
      assert {:ok, %{status: 502, headers: headers}} = get(ctx, "/dead")
      assert_marked(headers, ctx.ran)
    end
  end

  describe "a space of its own" do
    defp count(store),
      do: %{
        "id" => "count",
        "plugin" => "store",
        "settings" => %{
          "operation" => "update",
          "store" => store,
          "key" => "count",
          "mode" => "increment",
          "by" => 1,
          "create_if_missing" => true,
          "target" => %{"in" => "vars", "name" => "count"}
        }
      }

    test "its stores are not the live ones", ctx do
      save(ctx, %{implementation: [count("runs"), respond("counted")]})
      assert {:ok, %{body: "counted"}} = get(ctx, "/count")
      assert :miss = Store.get(ctx.tenant.id, {:named, "runs"}, "count")

      assert {:ok, 1, _meta} =
               Store.get(Scope.draft(ctx.tenant.id, ctx.request.id), {:named, "runs"}, "count")
    end

    test "a throttle it uses up lets live calls through", ctx do
      name = "erp-#{System.unique_integer([:positive])}"

      gate = %{
        "id" => "gate",
        "plugin" => "throttle",
        "settings" => %{"name" => name, "calls" => 1, "per_ms" => 60_000, "max_wait_ms" => 0}
      }

      close = %{"id" => "gate-close", "plugin" => "close", "settings" => %{"of" => "gate"}}
      save(ctx, %{before: [gate], implementation: [respond("draft")], after: [close]})

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{before: [gate], after: [close]}, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      Engine.clear_cache(ctx.tenant.id)

      assert {:ok, %{status: 200, body: "draft"}} = get(ctx, "/gate")
      assert {:ok, %{status: 429, headers: headers}} = get(ctx, "/gate")
      assert_marked(headers, ctx.ran)
      assert {:ok, %{status: 200, body: "live"}} = live(ctx, "/gate")

      states = for state <- Gate.list(ctx.tenant.id), state.name == name, do: state.environment_id
      assert Enum.sort(states) == Enum.sort([nil, "#draft-" <> ctx.request.id])
    end

    test "of the draft and its environment, for both kinds of gate" do
      scope = Scope.draft(Scope.environment("t", "env"), "r1")
      assert Scope.gates(scope, "env") == "env#draft-r1"
      assert Scope.gates(Scope.draft("t", "r1"), nil) == "#draft-r1"
      assert Scope.gates(Scope.new("t"), "env") == "env"
      assert Scope.gates(nil, "env") == "env"
      assert Scope.gates(nil, nil) == nil
    end
  end

  describe "the calls its steps make" do
    setup ctx do
      client = create_client(ctx.tenant, %{pipelines_may_act_as: true})
      host = "called-#{System.unique_integer([:positive])}.test"
      called = pipeline!(ctx.tenant, host, [respond("live called")])

      {:ok, _link} =
        Submissions.link(ctx.request, ctx.admin, :pipeline, called.id)

      {:ok, request} =
        Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)

      called_draft =
        draft!(request, ctx.admin, called, %{
          implementation: [count("calls"), respond("draft called")]
        })

      Engine.clear_cache(ctx.tenant.id)
      %{client: client, called: called, called_draft: called_draft, called_host: host}
    end

    test "a Request step reaches the draft, and its answer has no marker for the steps", ctx do
      request_step = %{
        "id" => "call",
        "plugin" => "request",
        "settings" => %{
          "url" => "http://#{ctx.called_host}/called",
          "method" => "GET",
          "as_client_id" => ctx.client.id,
          "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
        }
      }

      save(ctx, %{implementation: [request_step]})
      assert {:ok, %{body: "draft called", headers: headers}} = get(ctx, "/request-step")
      assert_marked(headers, ctx.ran)

      called = row(ctx, "/called")
      assert %{"ran" => "draft", "token_id" => nil} = called["metadata"]["draft"]
      refute inspect(called["response_headers"]) =~ "alternera-ran"
    end

    test "a throttle around a step's call is the draft's own", ctx do
      name = "around-#{System.unique_integer([:positive])}"

      around = %{
        "id" => "around",
        "type" => "around",
        "plugin" => "throttle",
        "settings" => %{"name" => name, "calls" => 1, "per_ms" => 60_000, "max_wait_ms" => 0},
        "steps" => [
          %{
            "id" => "call",
            "plugin" => "request",
            "settings" => %{
              "url" => "http://#{ctx.called_host}/around",
              "method" => "GET",
              "as_client_id" => ctx.client.id,
              "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
            }
          }
        ]
      }

      save(ctx, %{implementation: [around]})
      assert {:ok, %{body: "draft called"}} = get(ctx, "/around-step")

      assert ["#draft-" <> ctx.request.id] ==
               for(
                 state <- Gate.list(ctx.tenant.id),
                 state.name == name,
                 do: state.environment_id
               )
    end

    test "a Call step reaches the draft", ctx do
      save(ctx, %{
        implementation: [
          %{"id" => "c", "plugin" => "call", "settings" => %{"pipeline_id" => ctx.called.id}}
        ]
      })

      assert {:ok, %{body: "draft called"}} = get(ctx, "/call-step")
    end

    test "an Async step's run reaches the draft", ctx do
      save(ctx, %{
        implementation: [
          %{
            "id" => "later",
            "type" => "async",
            "settings" => %{"pipeline_id" => ctx.called.id, "as_client_id" => ctx.client.id}
          },
          respond("started")
        ]
      })

      assert {:ok, %{body: "started"}} = get(ctx, "/async-step")
      scope = Scope.draft(ctx.tenant.id, ctx.request.id)

      assert_eventually(fn ->
        assert {:ok, 1, _meta} = Store.get(scope, {:named, "calls"}, "count")
      end)

      assert :miss = Store.get(ctx.tenant.id, {:named, "calls"}, "count")
    end
  end

  describe "alerts" do
    setup ctx do
      on_exit(fn -> CallCounts.put_live(ctx.tenant.id, nil) end)
      :ok = Live.refresh(ctx.tenant.id)

      # A pipeline around it and one it calls, both live, raise too.
      insert_around(ctx)

      called =
        pipeline!(ctx.tenant, "called.test", [
          raises("called"),
          %{"id" => "back", "plugin" => "return", "settings" => %{"value" => "x"}}
        ])

      %{called: called}
    end

    defp insert_around(ctx) do
      pipeline!(ctx.tenant, ctx.host, [%{"id" => "next", "type" => "continue"}], %{
        priority: 10,
        before: [raises("around")],
        after: [raises("around, after")]
      })
    end

    defp raises(title, action \\ "raise") do
      %{
        "id" => "alert-" <> String.replace(title, ~r/\W+/, "-"),
        "plugin" => "raise_alert",
        "settings" => %{"title" => title, "action" => action}
      }
    end

    defp calls(plugin, pipeline) do
      %{"id" => plugin, "plugin" => plugin, "settings" => %{"pipeline_id" => pipeline.id}}
    end

    defp async(pipeline) do
      %{"id" => "async", "type" => "async", "settings" => %{"pipeline_id" => pipeline.id}}
    end

    defp store_live(ctx, changes) do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, changes, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      Engine.clear_cache(ctx.tenant.id)
    end

    defp alerts(ctx) do
      {:ok, alerts} = Book.list(ctx.tenant.id, ctx.admin)
      alerts |> Enum.map(&{&1.title, &1.state}) |> Enum.sort()
    end

    defp counted(ctx) do
      {counts, _histograms} = CallCounts.rows(ctx.tenant.id, CallCounts.minute_now() - 2)

      for {{_subject, nil, _minute}, counters} <- counts,
          reduce: 0,
          do: (n -> n + elem(counters, 0))
    end

    # The reason each Raise an alert step of `path`'s own exchange gave.
    defp reasons(ctx, path) do
      sql =
        "SELECT summary FROM pipeline_executions WHERE tenant_id = $1 AND original_url LIKE $2"

      params = [Ecto.UUID.dump!(ctx.tenant.id), "%" <> path]

      for [summary] <- Alternera.Repo.query!(sql, params).rows,
          %{"plugin" => "raise_alert"} = step <- summary["steps"] || [],
          do: step["summary"]["reason"]
    end

    test "a token's call neither raises nor ends one, in the pipelines around and called", ctx do
      steps = [raises("own"), calls("call", ctx.called), async(ctx.called)]
      store_live(ctx, %{before: steps})
      save(ctx, %{before: steps, implementation: [respond("draft")]})

      assert {:ok, %{body: "draft"}} = get(ctx, "/draft-alert")
      assert {_, "200", "draft", _} = h2_get(h2(ctx), 1, ctx, "/draft-h2", draft_header(ctx))

      # Sent from the app it has no client, which the Async step needs.
      save(ctx, %{before: Enum.take(steps, 2), implementation: [respond("draft")]})
      assert {:ok, %{body: "draft"}} = replay(ctx, "/sent", %{request_draft: ctx.request.id})

      assert_eventually(fn ->
        # The draft's own and the two around it, each saying why.
        assert [reason] = ctx |> reasons("/draft-alert") |> Enum.uniq()
        assert reason =~ "a draft ran"
        assert length(reasons(ctx, "/draft-alert")) >= 2
        # The Async step's two runs are over too.
        assert length(rows(ctx, "/async")) == 2
      end)

      assert alerts(ctx) == []
      assert counted(ctx) == 0

      # The same steps, live.
      assert {:ok, %{body: "live"}} = get_live(ctx, "/live-alert")

      assert_eventually(fn ->
        assert [{"around", :open}, {"around, after", :open}, {"called", :open}, {"own", :open}] =
                 alerts(ctx)

        assert counted(ctx) > 0
      end)

      # A draft whose step ends it leaves the live pipeline's alert open.
      save(ctx, %{before: [raises("own", "end")], implementation: [respond("draft")]})
      assert {:ok, %{body: "draft"}} = get(ctx, "/draft-end")
      assert {"own", :open} in alerts(ctx)
    end

    test "unsaved changes sent from the app raise none", ctx do
      open = %{ctx.pipeline | implementation: [raises("open"), respond("open")]}
      assert {:ok, %{body: "open"}} = replay(ctx, "/open", %{open_draft: open})
      assert alerts(ctx) == []
      assert counted(ctx) == 0
    end

    test "the calls a draft makes are not counted, nor its failures", ctx do
      ask = %{
        "id" => "ask",
        "plugin" => "request",
        "settings" => %{
          "url" => "http://127.0.0.1:#{ctx.upstream.port}/inner",
          "method" => "GET",
          "as_client_id" => create_client(ctx.tenant, %{pipelines_may_act_as: true}).id
        }
      }

      failing = %{respond("down") | "settings" => %{"status" => 502, "body" => "down"}}
      save(ctx, %{before: [ask], implementation: [failing]})
      assert {:ok, %{status: 502}} = get(ctx, "/failing")
      assert upstream_request_count(ctx.upstream) == 1
      assert row(ctx, "/failing")["status_code"] == 502
      assert row(ctx, "/inner")["status_code"] == 200
      assert counted(ctx) == 0

      store_live(ctx, %{before: [ask], implementation: [failing]})
      assert {:ok, %{status: 502}} = get_live(ctx, "/failing-live")
      assert_eventually(fn -> assert counted(ctx) == 2 end)
    end
  end

  describe "the recording" do
    test "says which draft ran, at which save, and with which token", ctx do
      assert {:ok, %{status: 200}} = get(ctx, "/recorded")
      row = row(ctx, "/recorded")
      ran = DraftCall.reference(ctx.request.id)

      assert %{
               "ran" => "draft",
               "request_id" => request_id,
               "reference" => ^ran,
               "token_id" => token_id,
               "refused" => nil
             } = row["metadata"]["draft"]

      assert request_id == ctx.request.id
      assert is_binary(token_id)
      refute inspect(row, limit: :infinity, printable_limit: :infinity) =~ ctx.token

      number =
        Ash.get!(RequestDraft, ctx.draft.id, authorize?: false, tenant: ctx.tenant.id).save_number

      assert number > 0

      assert_eventually(fn ->
        assert [[nil, %{"draft_run" => true, "draft_save" => ^number}]] = executions(ctx)
      end)
    end

    test "keeps why a header was refused", ctx do
      assert {:ok, %{status: 403}} = get(ctx, "/refused", token: "bad")
      assert %{"ran" => nil, "refused" => why} = row(ctx, "/refused")["metadata"]["draft"]
      assert why =~ "malformed"
    end

    test "keeps the head when a step turns recording off", ctx do
      off = [
        %{"id" => "set", "plugin" => "configuration", "settings" => %{"record_exchange" => false}}
      ]

      save(ctx, %{before: off, implementation: [respond("draft")]})

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{before: off}, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      Engine.clear_cache(ctx.tenant.id)
      assert {:ok, %{body: "live"}} = live(ctx, "/unrecorded")
      assert {:ok, %{body: "draft"}} = get(ctx, "/kept")
      row = row(ctx, "/kept")
      assert row["status_code"] == 200
      assert row["metadata"]["draft"]["ran"] == "draft"
      refute inspect(row["response_text_body"]) =~ "draft"
      assert rows(ctx, "/unrecorded") == []
    end
  end
end
