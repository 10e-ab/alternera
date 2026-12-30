defmodule AlterneraWeb.JsonApi.TrafficMaskingTest do
  @moduledoc """
  JSON:API reads of recorded traffic (HTTP exchanges, WebSocket sessions and
  messages, and tests) are masked per `Alternera.MaskingAccess` for a
  caller who may not see the tenant's recorded values unmasked — a
  tenant-admin key of a tenant admin reads the stored values, everyone else
  (including a tenant-admin key whose user was later demoted) reads masked.
  The internal `:read` action stays raw for every actor, since the web UI,
  replay and the recorder need it unmasked and mask for display themselves.
  """

  use AlterneraWeb.ConnCase, async: true

  require Ash.Query

  alias Alternera.Accounts.ApiKey
  alias Alternera.ListFixtures
  alias Alternera.Proxy.HttpExchange
  alias Alternera.TestHelpers
  alias Alternera.Testing.Test

  @secret "sup3r-s3cret-value"
  @bearer "Bearer abc123"
  @ws_secret "ws-s3cret-value"

  setup do
    tenant =
      TestHelpers.create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: ["client_secret=[^&\\s]*"],
        allow_filter_on_masked_data: false
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = TestHelpers.create_user(%{})
    membership = TestHelpers.create_membership(admin, tenant, "tenant_admin")

    viewer = TestHelpers.create_user(%{})
    TestHelpers.create_membership(viewer, tenant, "log_viewer")

    developer = TestHelpers.create_user(%{})
    TestHelpers.create_membership(developer, tenant, "developer")

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://idp.example.com/token?token=#{@secret}",
        status_code: 200,
        request_headers: %{"authorization" => @bearer},
        query_params: %{"token" => @secret},
        response_headers: %{},
        request_trailing_headers: %{"authorization" => @bearer},
        response_trailing_headers: %{"authorization" => @bearer},
        original_request: %{
          "method" => "POST",
          "url" => "https://idp.example.com/token?token=#{@secret}",
          "headers" => %{"authorization" => @bearer}
        },
        request_storage_type: :inline_text,
        request_text_body: "client_secret=#{@secret}",
        request_body_size: byte_size("client_secret=#{@secret}"),
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    session =
      ListFixtures.create_ws_session(tenant, %{
        upstream_url: "wss://ws.example.com/feed?token=#{@ws_secret}",
        headers: %{"authorization" => @bearer}
      })

    message =
      ListFixtures.create_ws_message(tenant, session, %{
        payload_text: "client_secret=#{@ws_secret}"
      })

    test_record =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "masked mock",
        type: :mock,
        status_code: 200,
        response_headers: %{"authorization" => @bearer},
        response_text_body: "client_secret=#{@secret}",
        conditions: %{
          "0" => %{
            "type" => "header",
            "field" => "authorization",
            "operator" => "equals",
            "value" => @bearer
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{
      tenant: tenant,
      admin: admin,
      admin_membership: membership,
      viewer: viewer,
      developer: developer,
      exchange: exchange,
      session: session,
      message: message,
      test_record: test_record
    }
  end

  defp mint_api_key(user, role) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "test key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end

  defp authed_conn(conn, user, role) do
    conn
    |> put_req_header("authorization", "Bearer #{mint_api_key(user, role)}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp demote!(membership) do
    membership
    |> Ash.Changeset.for_update(:update, %{role: :log_viewer})
    |> Ash.update!(authorize?: false)
  end

  describe "HTTP exchanges" do
    test "a tenant-admin key reads the stored values", ctx do
      conn = authed_conn(ctx.conn, ctx.admin, :tenant_admin)

      index =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges")
        |> json_response(200)

      attrs = hd(index["data"])["attributes"]
      assert attrs["request_headers"]["authorization"] == @bearer
      assert attrs["query_params"]["token"] == @secret
      assert attrs["request_text_body"] =~ @secret

      single =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges/#{ctx.exchange.id}")
        |> json_response(200)

      assert single["data"]["attributes"]["request_headers"]["authorization"] == @bearer
    end

    test "a log-viewer key reads masked", ctx do
      conn = authed_conn(ctx.conn, ctx.viewer, :log_viewer)

      index =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges")
        |> json_response(200)

      attrs = hd(index["data"])["attributes"]
      refute attrs["request_headers"]["authorization"] == @bearer
      refute attrs["query_params"]["token"] == @secret
      refute attrs["request_text_body"] =~ @secret

      single =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges/#{ctx.exchange.id}")
        |> json_response(200)

      refute single["data"]["attributes"]["request_headers"]["authorization"] == @bearer
    end

    test "trailers are not served, and are masked where the API actions load them", ctx do
      # The trailer attributes are private, so a sparse fieldset cannot ask
      # for them.
      path =
        "/api/json/tenants/#{ctx.tenant.id}/http-exchanges/#{ctx.exchange.id}" <>
          "?fields[http_exchange]=request_trailing_headers"

      assert %{"errors" => [%{"code" => "invalid_field"}]} =
               ctx.conn
               |> authed_conn(ctx.viewer, :log_viewer)
               |> get(path)
               |> json_response(400)

      # Should they be made public, the API actions already mask them.
      read = fn actor ->
        HttpExchange
        |> Ash.Query.for_read(:api_get, %{}, actor: actor, tenant: ctx.tenant.id)
        |> Ash.Query.filter(id == ^ctx.exchange.id)
        |> Ash.read_one!()
      end

      masked = read.(ctx.viewer)
      assert Map.has_key?(masked.request_trailing_headers, "authorization")
      refute masked.request_trailing_headers["authorization"] == @bearer
      refute masked.response_trailing_headers["authorization"] == @bearer

      stored = read.(ctx.admin)
      assert stored.request_trailing_headers["authorization"] == @bearer
      assert stored.response_trailing_headers["authorization"] == @bearer
    end

    test "the original request head is masked like the recorded one", ctx do
      read = fn actor ->
        HttpExchange
        |> Ash.Query.for_read(:api_get, %{}, actor: actor, tenant: ctx.tenant.id)
        |> Ash.Query.filter(id == ^ctx.exchange.id)
        |> Ash.read_one!()
      end

      masked = read.(ctx.viewer).original_request
      refute masked["headers"]["authorization"] == @bearer
      refute masked["url"] =~ @secret
      assert masked["method"] == "POST"

      stored = read.(ctx.admin).original_request
      assert stored["headers"]["authorization"] == @bearer
      assert stored["url"] =~ @secret
    end

    test "a tenant-admin key whose user was demoted reads masked", ctx do
      demote!(ctx.admin_membership)
      conn = authed_conn(ctx.conn, ctx.admin, :tenant_admin)

      index =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges")
        |> json_response(200)

      attrs = hd(index["data"])["attributes"]
      refute attrs["request_headers"]["authorization"] == @bearer
      refute attrs["query_params"]["token"] == @secret
    end

    test "the internal :read action stays raw for every actor", ctx do
      {:ok, exchange} =
        Ash.get(HttpExchange, ctx.exchange.id,
          actor: Alternera.SystemActor.new(),
          tenant: ctx.tenant.id
        )

      assert exchange.request_headers["authorization"] == @bearer
      assert exchange.query_params["token"] == @secret

      {:ok, as_viewer} =
        Ash.get(HttpExchange, ctx.exchange.id, actor: ctx.viewer, tenant: ctx.tenant.id)

      assert as_viewer.request_headers["authorization"] == @bearer
    end
  end

  describe "WebSocket sessions and messages" do
    test "a tenant-admin key reads the stored values", ctx do
      conn = authed_conn(ctx.conn, ctx.admin, :tenant_admin)

      sessions =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/websocket-sessions")
        |> json_response(200)

      assert hd(sessions["data"])["attributes"]["upstream_url"] =~ @ws_secret

      session =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/websocket-sessions/#{ctx.session.id}")
        |> json_response(200)

      assert session["data"]["attributes"]["upstream_url"] =~ @ws_secret

      messages =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/websocket-messages")
        |> json_response(200)

      assert hd(messages["data"])["attributes"]["payload_preview"] =~ @ws_secret

      message =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/websocket-messages/#{ctx.message.id}")
        |> json_response(200)

      assert message["data"]["attributes"]["payload_preview"] =~ @ws_secret
    end

    test "a log-viewer key reads masked", ctx do
      conn = authed_conn(ctx.conn, ctx.viewer, :log_viewer)

      sessions =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/websocket-sessions")
        |> json_response(200)

      refute hd(sessions["data"])["attributes"]["upstream_url"] =~ @ws_secret

      messages =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/websocket-messages")
        |> json_response(200)

      refute hd(messages["data"])["attributes"]["payload_preview"] =~ @ws_secret

      message =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/websocket-messages/#{ctx.message.id}")
        |> json_response(200)

      refute message["data"]["attributes"]["payload_preview"] =~ @ws_secret
    end
  end

  describe "Tests" do
    test "a tenant-admin key reads the stored response and conditions", ctx do
      conn = authed_conn(ctx.conn, ctx.admin, :tenant_admin)

      index =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/tests")
        |> json_response(200)

      attrs = hd(index["data"])["attributes"]
      assert attrs["response_headers"]["authorization"] == @bearer
      assert attrs["response_text_body"] =~ @secret
      assert get_in(attrs, ["conditions", "0", "value"]) == @bearer

      single =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/tests/#{ctx.test_record.id}")
        |> json_response(200)

      assert single["data"]["attributes"]["response_headers"]["authorization"] == @bearer
    end

    test "a log-viewer key reads the response and conditions masked", ctx do
      conn = authed_conn(ctx.conn, ctx.viewer, :log_viewer)

      index =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/tests")
        |> json_response(200)

      attrs = hd(index["data"])["attributes"]
      refute attrs["response_headers"]["authorization"] == @bearer
      refute attrs["response_text_body"] =~ @secret
      refute get_in(attrs, ["conditions", "0", "value"]) == @bearer

      single =
        conn
        |> get("/api/json/tenants/#{ctx.tenant.id}/tests/#{ctx.test_record.id}")
        |> json_response(200)

      refute single["data"]["attributes"]["response_headers"]["authorization"] == @bearer
    end

    # The masking runs after the read, so a filter or a sort on a stored
    # value ran on the raw data: which rows came back told a masked reader
    # whether the secret contained what they guessed, one character at a time.
    test "a log-viewer key cannot filter or sort on the stored values", ctx do
      conn = authed_conn(ctx.conn, ctx.viewer, :log_viewer)
      base = "/api/json/tenants/#{ctx.tenant.id}/tests"

      hit = get(conn, base <> "?filter[response_text_body][contains]=#{@secret}")
      miss = get(conn, base <> "?filter[response_text_body][contains]=not-the-secret")

      assert hit.status == miss.status
      assert Jason.decode!(hit.resp_body)["data"] == Jason.decode!(miss.resp_body)["data"]

      # A second record whose stored body sorts before the first one's; its
      # priority puts it after it in the action's own order.
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "second mock",
        type: :mock,
        priority: 200,
        status_code: 200,
        response_text_body: "client_secret=0000"
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      ids = fn query ->
        conn
        |> get(base <> query)
        |> json_response(200)
        |> Map.fetch!("data")
        |> Enum.map(& &1["id"])
      end

      assert ids.("?sort=response_text_body") == ids.("?sort=-response_text_body")
    end

    test "the internal :read action stays raw", ctx do
      {:ok, test_record} =
        Ash.get(Test, ctx.test_record.id, actor: ctx.viewer, tenant: ctx.tenant.id)

      assert test_record.response_headers["authorization"] == @bearer
    end
  end

  # A test's version records hold the values it stored, so the
  # `test-versions` routes mask them as the tests' own routes do.
  describe "test versions" do
    defp version_attrs(conn, tenant) do
      index =
        conn
        |> get("/api/json/tenants/#{tenant.id}/test-versions")
        |> json_response(200)

      [version | _] = index["data"]

      single =
        conn
        |> get("/api/json/tenants/#{tenant.id}/test-versions/#{version["id"]}")
        |> json_response(200)

      {version["attributes"], single["data"]["attributes"]}
    end

    test "a log-viewer key reads them masked", ctx do
      {listed, single} = version_attrs(authed_conn(ctx.conn, ctx.viewer, :log_viewer), ctx.tenant)

      for attrs <- [listed, single] do
        refute Jason.encode!(attrs) =~ @bearer
        refute Jason.encode!(attrs) =~ @secret
      end
    end

    test "a tenant-admin key reads the stored values", ctx do
      {listed, _single} =
        version_attrs(authed_conn(ctx.conn, ctx.admin, :tenant_admin), ctx.tenant)

      assert Jason.encode!(listed) =~ @bearer
    end
  end

  # ash_json_api serialises the record a create, update or destroy returns,
  # and a relationship named in `fields[...]` through the related resource's
  # primary read. Neither is the masked API read, so each answered with the
  # stored values.
  describe "a write's answer to a key that reads masked" do
    defp stored_test(id, tenant) do
      Ash.get!(Test, id, authorize?: false, tenant: tenant.id)
    end

    defp test_payload(attributes),
      do: Jason.encode!(%{data: %{type: "test", attributes: attributes}})

    test "a test made from an exchange is answered masked, and stored whole", ctx do
      conn = authed_conn(ctx.conn, ctx.developer, :developer)

      created =
        conn
        |> post(
          "/api/json/tenants/#{ctx.tenant.id}/tests/from-exchange",
          test_payload(%{exchange_id: ctx.exchange.id, type: "spy"})
        )
        |> json_response(201)

      refute Jason.encode!(created) =~ @bearer
      refute Jason.encode!(created) =~ @secret

      stored = stored_test(created["data"]["id"], ctx.tenant)
      assert stored.request_headers["authorization"] == @bearer
    end

    test "an update is answered masked, and what is stored is not", ctx do
      conn = authed_conn(ctx.conn, ctx.developer, :developer)

      updated =
        conn
        |> patch(
          "/api/json/tenants/#{ctx.tenant.id}/tests/#{ctx.test_record.id}",
          Jason.encode!(%{
            data: %{
              type: "test",
              id: ctx.test_record.id,
              attributes: %{description: "only this"}
            }
          })
        )
        |> json_response(200)

      assert updated["data"]["attributes"]["description"] == "only this"
      refute Jason.encode!(updated) =~ @bearer
      refute Jason.encode!(updated) =~ @secret

      stored = stored_test(ctx.test_record.id, ctx.tenant)
      assert stored.response_headers["authorization"] == @bearer
      assert stored.response_text_body =~ @secret
    end

    test "a create stores the values sent, whatever it answers", ctx do
      conn = authed_conn(ctx.conn, ctx.developer, :developer)

      created =
        conn
        |> post(
          "/api/json/tenants/#{ctx.tenant.id}/tests",
          test_payload(%{
            tenant_id: ctx.tenant.id,
            name: "made over the API",
            type: "mock",
            status_code: 200,
            response_headers: %{"authorization" => "Bearer mine"},
            response_text_body: "plain"
          })
        )
        |> json_response(201)

      stored = stored_test(created["data"]["id"], ctx.tenant)
      assert stored.response_headers["authorization"] == "Bearer mine"
    end

    test "a delete is answered masked", ctx do
      conn = authed_conn(ctx.conn, ctx.developer, :developer)

      deleted = delete(conn, "/api/json/tenants/#{ctx.tenant.id}/tests/#{ctx.test_record.id}")

      assert deleted.status in [200, 204]
      refute deleted.resp_body =~ @bearer
      refute deleted.resp_body =~ @secret
    end

    test "a tenant-admin key is answered with the stored values", ctx do
      conn = authed_conn(ctx.conn, ctx.admin, :tenant_admin)

      created =
        conn
        |> post(
          "/api/json/tenants/#{ctx.tenant.id}/tests/from-exchange",
          test_payload(%{exchange_id: ctx.exchange.id, type: "spy"})
        )
        |> json_response(201)

      assert Jason.encode!(created) =~ @bearer

      updated =
        conn
        |> patch(
          "/api/json/tenants/#{ctx.tenant.id}/tests/#{ctx.test_record.id}",
          Jason.encode!(%{
            data: %{type: "test", id: ctx.test_record.id, attributes: %{description: "x"}}
          })
        )
        |> json_response(200)

      assert Jason.encode!(updated) =~ @bearer
    end
  end

  describe "a relationship named in fields" do
    test "one that leads to recorded values cannot be named", ctx do
      base = "/api/json/tenants/#{ctx.tenant.id}"

      for {user, role} <- [{ctx.viewer, :log_viewer}, {ctx.admin, :tenant_admin}],
          conn = authed_conn(ctx.conn, user, role),
          path <- [
            "/websocket-messages?fields[websocket_message]=session",
            "/websocket-messages?fields[websocket_message]=payload_binary",
            "/websocket-messages/#{ctx.message.id}?fields[websocket_message]=payload_file_path",
            "/websocket-sessions?fields[websocket_session]=messages",
            "/tests?fields[test]=update_candidates",
            "/tests/#{ctx.test_record.id}?fields[test]=update_candidates",
            "/spec-scenario-tests?fields[spec_scenario_test]=pipeline_test",
            "/test-versions?fields[test-version]=version_source"
          ] do
        answer = get(conn, base <> path)
        assert answer.status == 400, "#{role} #{path}: #{answer.status}"
        refute answer.resp_body =~ @ws_secret
      end
    end

    # A masked route is masked by its own read; a public relationship is
    # read by the other resource's primary one. Keep any that leads to a
    # resource holding recorded values off the API's resources.
    test "no resource with a JSON:API has a public one to recorded values" do
      recorded = [
        Alternera.Proxy.HttpExchange,
        Alternera.Proxy.WebSocketSession,
        Alternera.Proxy.WebSocketMessage,
        Alternera.Testing.Test,
        Alternera.Testing.TestUpdateCandidate,
        Alternera.Testing.PipelineTest,
        Alternera.Testing.CompiledTestModule,
        Alternera.Testing.ScenarioExecution
      ]

      leaks =
        for domain <- Application.fetch_env!(:alternera, :ash_domains),
            resource <- Ash.Domain.Info.resources(domain),
            AshJsonApi.Resource in Spark.extensions(resource),
            AshJsonApi.Resource.Info.routes(resource, [domain])
            |> Enum.any?(&(Ash.Resource.Info.action(resource, &1.action).type != :action)),
            relationship <- Ash.Resource.Info.public_relationships(resource),
            relationship.destination in recorded,
            AshJsonApi.Resource.Info.show_field?(resource, relationship.name),
            do: {resource, relationship.name}

      assert leaks == []
    end
  end

  describe "compiled modules" do
    test "the source, which holds the mocks' answers and the steps' settings, is not served" do
      for resource <- [Alternera.Testing.CompiledTestModule, Alternera.Pipelines.CompiledModule] do
        refute Ash.Resource.Info.attribute(resource, :source_code).public?, inspect(resource)
      end
    end
  end

  describe "test versions, filtered" do
    # The filter ran in SQL on the stored `changes`, before the masking:
    # which rows came back told a masked reader whether a guess was right.
    test "a log-viewer key cannot filter or sort on the stored changes", ctx do
      conn = authed_conn(ctx.conn, ctx.viewer, :log_viewer)
      base = "/api/json/tenants/#{ctx.tenant.id}/test-versions"

      path = "?filter[changes][at_path][]=response_text_body&filter[changes][contains]="
      hit = get(conn, base <> path <> @secret)
      miss = get(conn, base <> path <> "not-the-secret")

      assert hit.status == miss.status
      assert Jason.decode!(hit.resp_body)["data"] == Jason.decode!(miss.resp_body)["data"]
    end
  end
end
