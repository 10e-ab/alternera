defmodule ReactiveProxy.DocsDemoSeed do
  @moduledoc """
  Deterministic demo data behind the user-guide screenshots
  (`specs/039-user-guide-full/data-model.md` § Demo seed).

  Everything here is invented: the tenant is "Acme" (no relation to any real
  organization), and every host is under `example.com`.

  `run/0` is idempotent — it is keyed on the "acme" tenant (by name, since
  `ReactiveProxy.Accounts.Tenant` has no separate slug column) and looks each
  row up before creating it, so running it twice produces the same summary
  and the same row counts. It is driven by the `mix docs.seed_demo` task,
  which is the only thing allowed to run it outside a test — the task
  refuses to run against a database that isn't clearly a docs/dev database.
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.Accounts.ProxyIpAddress
  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Accounts.User
  alias ReactiveProxy.Accounts.UserTenantMembership
  alias ReactiveProxy.Observatory.TestRun
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.WebSocketMessage
  alias ReactiveProxy.Proxy.WebSocketSession
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Testing.TestUpdateCandidate

  @tenant_name "Acme"
  @tenant_slug "acme"
  @admin_email "docs-admin@example.com"
  @viewer_email "viewer@example.com"
  @admin_password "docs-admin-demo-password"

  @base_time ~U[2026-03-01 10:00:00.000000Z]
  @ws_session_id "docs-demo-acme-ws-feed"
  @ip_address "203.0.113.10"
  @observatory_seed_marker "#{@tenant_slug}-demo"

  @doc """
  The fixed login handed to a reader who wants to click around the seeded
  tenant themselves. The password is deterministic on purpose (this is demo
  data, not a real credential) so repeated runs of the seed keep working.
  """
  def credentials, do: %{email: @admin_email, password: @admin_password}

  @doc """
  Creates (or verifies) the full demo data set and returns a summary of row
  counts that exist for the "acme" tenant afterwards. Safe to call more than
  once — every step looks its row up before creating it.
  """
  @spec run() :: {:ok, map()} | {:error, term()}
  def run do
    with {:ok, tenant} <- ensure_tenant(),
         {:ok, _users} <- ensure_users(tenant),
         {:ok, proxy_users} <- ensure_proxy_users(tenant),
         {:ok, exchanges} <- ensure_exchanges(tenant),
         {:ok, session} <- ensure_websocket_session(tenant),
         {:ok, messages} <- ensure_websocket_messages(tenant, session),
         {:ok, rules} <- ensure_rules(tenant),
         {:ok, tests} <- ensure_tests(tenant),
         {:ok, executions} <- ensure_test_executions(tenant, tests, exchanges),
         {:ok, findings} <- ensure_staleness_findings(tenant, tests, exchanges),
         {:ok, runs} <- ensure_observatory_runs() do
      {:ok,
       %{
         tenant: @tenant_name,
         users: 2,
         proxy_users: length(proxy_users),
         exchanges: length(exchanges),
         websocket_sessions: 1,
         websocket_messages: length(messages),
         rules: length(rules),
         tests: length(tests),
         test_executions: length(executions),
         staleness_findings: length(findings),
         observatory_runs: length(runs)
       }}
    else
      {:error, reason} ->
        Logger.error("DocsDemoSeed: failed to seed demo data: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    error ->
      Logger.error(
        "DocsDemoSeed: raised while seeding demo data: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, error}
  end

  # -- Tenant -----------------------------------------------------------

  defp ensure_tenant do
    case find_tenant() do
      {:ok, tenant} ->
        {:ok, tenant}

      :not_found ->
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: @tenant_name,
          mask_body_patterns: ["password", "token"]
        })
        |> Ash.create(authorize?: false)
        |> log_on_error("create tenant #{@tenant_name}")

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp find_tenant do
    Tenant
    |> Ash.Query.filter(name == ^@tenant_name)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> :not_found
      {:ok, tenant} -> {:ok, tenant}
      {:error, reason} -> log_and_error(reason, "look up tenant #{@tenant_name}")
    end
  end

  # -- Users --------------------------------------------------------------

  defp ensure_users(tenant) do
    with {:ok, admin} <- ensure_admin_user(tenant),
         {:ok, viewer} <- ensure_viewer_user(tenant) do
      {:ok, [admin, viewer]}
    end
  end

  defp ensure_admin_user(tenant) do
    case find_user(@admin_email) do
      {:ok, user} ->
        {:ok, user}

      :not_found ->
        with {:ok, hashed_password} <- AshAuthentication.BcryptProvider.hash(@admin_password) do
          try do
            user =
              Ash.Seed.seed!(User, %{
                email: @admin_email,
                hashed_password: hashed_password,
                confirmed_at: DateTime.utc_now(),
                is_super_admin: true,
                current_tenant_id: tenant.id,
                setup_pending: false
              })

            ensure_membership(user, tenant, :tenant_admin)
            {:ok, user}
          rescue
            error -> log_and_error(error, "seed admin user #{@admin_email}")
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_viewer_user(tenant) do
    case find_user(@viewer_email) do
      {:ok, user} ->
        {:ok, user}

      :not_found ->
        with {:ok, hashed_password} <- AshAuthentication.BcryptProvider.hash(Ecto.UUID.generate()) do
          try do
            user =
              Ash.Seed.seed!(User, %{
                email: @viewer_email,
                hashed_password: hashed_password,
                confirmed_at: DateTime.utc_now(),
                is_super_admin: false,
                setup_pending: false
              })

            ensure_membership(user, tenant, :log_viewer)
            {:ok, user}
          rescue
            error -> log_and_error(error, "seed viewer user #{@viewer_email}")
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp find_user(email) do
    User
    |> Ash.Query.filter(email == ^email)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> :not_found
      {:ok, user} -> {:ok, user}
      {:error, reason} -> log_and_error(reason, "look up user #{email}")
    end
  end

  defp ensure_membership(user, tenant, role) do
    UserTenantMembership
    |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant.id)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        UserTenantMembership
        |> Ash.Changeset.for_create(:create, %{
          user_id: user.id,
          tenant_id: tenant.id,
          role: role
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)
        |> log_on_error("create #{role} membership for #{user.email}")

      {:ok, membership} ->
        {:ok, membership}

      {:error, reason} ->
        log_and_error(reason, "look up membership for #{user.email}")
    end
  end

  # -- Proxy users ----------------------------------------------------------

  defp ensure_proxy_users(tenant) do
    with {:ok, ip_user} <- ensure_ip_proxy_user(tenant),
         {:ok, password_user} <- ensure_named_proxy_user(tenant, "acme-ci", [:password]),
         {:ok, cert_user} <-
           ensure_named_proxy_user(tenant, "Acme mTLS client", [:client_cert]) do
      {:ok, [ip_user, password_user, cert_user]}
    end
  end

  defp ensure_ip_proxy_user(tenant) do
    case find_proxy_user(tenant, "Acme office IP") do
      {:ok, proxy_user} ->
        {:ok, proxy_user}

      :not_found ->
        with {:ok, proxy_user} <-
               ProxyUser
               |> Ash.Changeset.for_create(:create, %{
                 tenant_id: tenant.id,
                 display_name: "Acme office IP",
                 active: true,
                 auth_methods: [:ip],
                 auth_match: :any
               })
               |> Ash.create(authorize?: false)
               |> log_on_error("create IP proxy user") do
          ensure_ip_address(tenant, proxy_user)
          {:ok, proxy_user}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_ip_address(tenant, proxy_user) do
    ProxyIpAddress
    |> Ash.Query.filter(ip_address == ^@ip_address)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        ProxyIpAddress
        |> Ash.Changeset.for_create(:create, %{
          proxy_user_id: proxy_user.id,
          tenant_id: tenant.id,
          ip_address: @ip_address,
          description: "Acme office",
          active: true
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)
        |> log_on_error("create proxy IP address #{@ip_address}")

      {:ok, ip} ->
        {:ok, ip}

      {:error, reason} ->
        log_and_error(reason, "look up proxy IP address #{@ip_address}")
    end
  end

  defp ensure_named_proxy_user(tenant, display_name, auth_methods) do
    case find_proxy_user(tenant, display_name) do
      {:ok, proxy_user} ->
        {:ok, proxy_user}

      :not_found ->
        ProxyUser
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          display_name: display_name,
          active: true,
          auth_methods: auth_methods,
          auth_match: :any
        })
        |> Ash.create(authorize?: false)
        |> log_on_error("create proxy user #{display_name}")

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp find_proxy_user(tenant, display_name) do
    ProxyUser
    |> Ash.Query.filter(tenant_id == ^tenant.id and display_name == ^display_name)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> :not_found
      {:ok, proxy_user} -> {:ok, proxy_user}
      {:error, reason} -> log_and_error(reason, "look up proxy user #{display_name}")
    end
  end

  # -- HTTP exchanges -------------------------------------------------------

  @exchange_paths %{
    "api.example.com" => [
      {"GET", "/v1/orders", 200},
      {"GET", "/v1/orders/42", 200},
      {"POST", "/v1/orders", 201},
      {"GET", "/v1/products", 200},
      {"GET", "/v1/products/7", 404},
      {"PUT", "/v1/customers/3", 200},
      {"GET", "/v1/status", 200},
      {"DELETE", "/v1/orders/13", 200}
    ],
    "shop.example.com" => [
      {"GET", "/cart", 200},
      {"POST", "/checkout", 201},
      {"GET", "/orders", 200},
      {"GET", "/orders/99", 404},
      {"GET", "/products", 200},
      {"PUT", "/products/5", 200},
      {"POST", "/cart", 500},
      {"GET", "/customers/9", 200}
    ]
  }

  defp ensure_exchanges(tenant) do
    0..39
    |> Enum.reduce_while({:ok, []}, fn n, {:ok, acc} ->
      case ensure_exchange(tenant, n) do
        {:ok, exchange} -> {:cont, {:ok, [exchange | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, exchanges} -> {:ok, Enum.reverse(exchanges)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_exchange(tenant, n) do
    host = if rem(n, 2) == 0, do: "api.example.com", else: "shop.example.com"
    paths = Map.fetch!(@exchange_paths, host)
    {method, path, status_code} = Enum.at(paths, rem(n, length(paths)))
    url = "https://#{host}#{path}"
    requested_at = DateTime.add(@base_time, n * 90, :second)

    case find_exchange(tenant, url, requested_at) do
      {:ok, exchange} ->
        {:ok, exchange}

      :not_found ->
        create_exchange(tenant, method, url, status_code, requested_at, n)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp find_exchange(tenant, url, requested_at) do
    HttpExchange
    |> Ash.Query.filter(url == ^url and requested_at == ^requested_at)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, nil} -> :not_found
      {:ok, exchange} -> {:ok, exchange}
      {:error, reason} -> log_and_error(reason, "look up exchange #{url} at #{requested_at}")
    end
  end

  defp create_exchange(tenant, method, url, status_code, requested_at, n) do
    response_ms = 40 + rem(n * 17, 260)
    responded_at = DateTime.add(requested_at, response_ms, :millisecond)

    request_headers =
      if rem(n, 5) == 0 do
        %{"Content-Type" => "application/json", "Authorization" => "Bearer demo-token-#{n}"}
      else
        %{"Content-Type" => "application/json"}
      end

    request_body =
      if method in ["POST", "PUT"] do
        Jason.encode!(%{"id" => n, "note" => "demo request #{n}"})
      end

    response_body =
      Jason.encode!(%{
        "ok" => status_code < 400,
        "status" => status_code,
        "id" => n
      })

    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      method: method,
      url: url,
      request_headers: request_headers,
      query_params: %{},
      request_text_body: request_body,
      request_content_type: "application/json",
      request_body_size: byte_size(request_body || ""),
      request_storage_type: :inline_text,
      client_ip: @ip_address,
      user_agent: "docs-demo-seed/1.0",
      requested_at: requested_at,
      status_code: status_code,
      response_headers: %{"Content-Type" => "application/json"},
      response_text_body: response_body,
      response_content_type: "application/json",
      response_body_size: byte_size(response_body),
      response_storage_type: :inline_text,
      response_time_us: response_ms * 1000,
      responded_at: responded_at,
      tenant_id: tenant.id,
      client_protocol: "HTTP/1.1",
      upstream_protocol: "HTTP/1.1"
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
    |> log_on_error("create exchange #{method} #{url} at #{requested_at}")
  end

  # -- WebSocket session + messages -----------------------------------------

  defp ensure_websocket_session(tenant) do
    WebSocketSession
    |> Ash.Query.filter(session_id == ^@ws_session_id)
    |> Ash.Query.put_context(:unbounded_traffic_scan, "docs demo seed idempotency check")
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        create_websocket_session(tenant)

      {:ok, session} ->
        {:ok, session}

      {:error, reason} ->
        log_and_error(reason, "look up websocket session #{@ws_session_id}")
    end
  end

  defp create_websocket_session(tenant) do
    connected_at = DateTime.add(@base_time, 300, :second)

    with {:ok, session} <-
           WebSocketSession
           |> Ash.Changeset.for_create(:create, %{
             session_id: @ws_session_id,
             tenant_id: tenant.id,
             client_ip: @ip_address,
             client_port: 51_234,
             upstream_url: "wss://stream.example.com/feed",
             upstream_host: "stream.example.com",
             upstream_port: 443,
             protocol: "wss",
             query_params: %{},
             headers: %{"Origin" => "https://acme.example.com"},
             connected_at: connected_at
           })
           |> Ash.create(authorize?: false, tenant: tenant.id)
           |> log_on_error("create websocket session #{@ws_session_id}") do
      close_websocket_session(tenant, session)
    end
  end

  defp close_websocket_session(tenant, session) do
    session
    |> Ash.Changeset.for_update(:close_session, %{
      close_code: 1000,
      close_reason: "normal closure",
      bytes_sent: 2048,
      bytes_received: 4096,
      messages_sent: 6,
      messages_received: 6
    })
    |> Ash.update(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, closed} ->
        {:ok, closed}

      {:error, reason} ->
        Logger.error(
          "DocsDemoSeed: failed to close websocket session #{@ws_session_id}: #{inspect(reason)}"
        )

        # The session row exists either way (only its status didn't reach
        # "closed"); the demo is still usable, so this isn't fatal.
        {:ok, session}
    end
  end

  defp ensure_websocket_messages(tenant, session) do
    WebSocketMessage
    |> Ash.Query.filter(session_id == ^session.id)
    |> Ash.Query.put_context(:unbounded_traffic_scan, "docs demo seed idempotency check")
    |> Ash.read(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, existing} when length(existing) >= 12 ->
        {:ok, Enum.take(existing, 12)}

      {:ok, existing} ->
        create_websocket_messages(tenant, session, length(existing))

      {:error, reason} ->
        log_and_error(reason, "look up websocket messages for session #{@ws_session_id}")
    end
  end

  defp create_websocket_messages(tenant, session, already_created) do
    already_created..11
    |> Enum.reduce_while({:ok, []}, fn i, {:ok, acc} ->
      case create_websocket_message(tenant, session, i) do
        {:ok, message} -> {:cont, {:ok, [message | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, created} -> {:ok, Enum.reverse(created)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_websocket_message(tenant, session, i) do
    direction = if rem(i, 2) == 0, do: "inbound", else: "outbound"
    payload = Jason.encode!(%{"seq" => i, "event" => "tick"})
    timestamp = DateTime.add(session.connected_at || @base_time, i * 2, :second)

    WebSocketMessage
    |> Ash.Changeset.for_create(:create_text_message, %{
      session_id: session.id,
      direction: direction,
      payload_size: byte_size(payload),
      payload_preview: payload,
      payload_text: payload,
      payload_storage_type: "inline_text",
      is_truncated: false,
      is_masked: false,
      is_compressed: false,
      is_fragmented: false,
      sequence_number: i
    })
    |> Ash.Changeset.force_change_attribute(:timestamp, timestamp)
    |> Ash.create(authorize?: false, tenant: tenant.id)
    |> log_on_error("create websocket message #{i} for session #{@ws_session_id}")
  end

  # -- Routing rules --------------------------------------------------------

  defp ensure_rules(tenant) do
    [
      %{
        name: "Mock /v1/status",
        description: "Return a canned JSON response for the status endpoint",
        host_pattern: "api.example.com",
        priority: 10,
        conditions: [
          %{"type" => "path", "operator" => "equals", "value" => "/v1/status"}
        ],
        response_transformations: [
          %{"type" => "mock", "field" => "body", "value" => ~s({"status":"ok"})}
        ]
      },
      %{
        name: "Rewrite shop host",
        description: "Send shop.example.com traffic to the backend host",
        host_pattern: "shop.example.com",
        priority: 20,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "shop-backend.example.com"}
        ]
      },
      %{
        name: "Delay checkout",
        description: "Artificially delay the checkout endpoint",
        host_pattern: "shop.example.com",
        priority: 30,
        conditions: [
          %{"type" => "path", "operator" => "equals", "value" => "/checkout"}
        ],
        response_transformations: [
          %{"type" => "delay", "value" => "500"}
        ]
      }
    ]
    |> Enum.reduce_while({:ok, []}, fn attrs, {:ok, acc} ->
      case ensure_rule(tenant, attrs) do
        {:ok, rule} -> {:cont, {:ok, [rule | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rules} -> {:ok, Enum.reverse(rules)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_rule(tenant, attrs) do
    RoutingRule
    |> Ash.Query.filter(tenant_id == ^tenant.id and name == ^attrs.name)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        RoutingRule
        |> Ash.Changeset.for_create(:create, Map.put(attrs, :tenant_id, tenant.id))
        |> Ash.create(authorize?: false, tenant: tenant.id)
        |> log_on_error("create routing rule #{attrs.name}")

      {:ok, rule} ->
        {:ok, rule}

      {:error, reason} ->
        log_and_error(reason, "look up routing rule #{attrs.name}")
    end
  end

  # -- Tests + executions -----------------------------------------------

  @test_specs [
    %{
      name: "GET /v1/orders returns 200",
      target_url: "https://api.example.com/v1/orders",
      target_method: "GET",
      status_code: 200,
      response_text_body: ~s({"orders":[]}),
      conditions: %{
        "0" => %{"type" => "method", "value" => ["GET"]},
        "1" => %{
          "type" => "url",
          "operator" => "equals",
          "value" => "https://api.example.com/v1/orders"
        }
      }
    },
    %{
      name: "POST /v1/orders creates",
      target_url: "https://api.example.com/v1/orders",
      target_method: "POST",
      status_code: 201,
      response_text_body: ~s({"id":1,"status":"created"}),
      conditions: %{
        "0" => %{"type" => "method", "value" => ["POST"]},
        "1" => %{
          "type" => "url",
          "operator" => "equals",
          "value" => "https://api.example.com/v1/orders"
        }
      }
    }
  ]

  defp ensure_tests(tenant) do
    @test_specs
    |> Enum.reduce_while({:ok, []}, fn spec, {:ok, acc} ->
      case ensure_test(tenant, spec) do
        {:ok, test} -> {:cont, {:ok, [test | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, tests} -> {:ok, Enum.reverse(tests)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_test(tenant, spec) do
    Test
    |> Ash.Query.filter(tenant_id == ^tenant.id and name == ^spec.name)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: spec.name,
          type: :mock,
          enabled: true,
          target_url: spec.target_url,
          target_method: spec.target_method,
          status_code: spec.status_code,
          response_headers: %{"Content-Type" => "application/json"},
          response_text_body: spec.response_text_body,
          response_content_type: "application/json",
          conditions: spec.conditions
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)
        |> log_on_error("create test #{spec.name}")

      {:ok, test} ->
        {:ok, test}

      {:error, reason} ->
        log_and_error(reason, "look up test #{spec.name}")
    end
  end

  defp ensure_test_executions(tenant, tests, exchanges) do
    results = [:success, :failure, :success]

    tests
    |> Enum.reduce_while({:ok, []}, fn test, {:ok, acc} ->
      case ensure_test_executions_for(tenant, test, exchanges, results) do
        {:ok, executions} -> {:cont, {:ok, acc ++ executions}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp ensure_test_executions_for(tenant, test, exchanges, results) do
    TestExecution
    |> Ash.Query.filter(test_id == ^test.id)
    |> Ash.Query.put_context(:unbounded_traffic_scan, "docs demo seed idempotency check")
    |> Ash.read(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, existing} when length(existing) >= 3 ->
        {:ok, Enum.take(existing, 3)}

      {:ok, existing} ->
        missing = 3 - length(existing)

        results
        |> Enum.take(missing)
        |> Enum.with_index(length(existing))
        |> Enum.reduce_while({:ok, existing}, fn {result, index}, {:ok, acc} ->
          exchange = Enum.at(exchanges, rem(index, max(length(exchanges), 1)))

          case create_test_execution(tenant, test, exchange, result) do
            {:ok, execution} -> {:cont, {:ok, [execution | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      {:error, reason} ->
        log_and_error(reason, "look up test executions for #{test.name}")
    end
  end

  defp create_test_execution(tenant, test, exchange, result) do
    TestExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      test_id: test.id,
      http_exchange_id: exchange && exchange.id,
      match_type: :conditions,
      matched_conditions: test.conditions,
      execution_type: :mock,
      execution_result: result,
      failure_reason: if(result == :failure, do: "assertion failed: unexpected status code"),
      response_time_us: 12_000,
      request_snapshot: %{"method" => test.target_method, "url" => test.target_url},
      response_snapshot: %{"status_code" => test.status_code}
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
    |> log_on_error("create test execution for #{test.name}")
  end

  # -- Staleness finding ------------------------------------------------

  defp ensure_staleness_findings(tenant, [first_test | _], [first_exchange | _]) do
    TestUpdateCandidate
    |> Ash.Query.filter(test_id == ^first_test.id and exchange_id == ^first_exchange.id)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        TestUpdateCandidate
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          test_id: first_test.id,
          exchange_id: first_exchange.id,
          similarity_score: 0.92,
          diff_summary: %{
            "added" => ["meta"],
            "removed" => [],
            "changed" => ["orders"]
          },
          response_diff: "response body gained a \"meta\" field",
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.add(@base_time, 3600, :second)
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)
        |> log_on_error("create staleness finding for #{first_test.name}")
        |> case do
          {:ok, candidate} -> {:ok, [candidate]}
          {:error, reason} -> {:error, reason}
        end

      {:ok, candidate} ->
        {:ok, [candidate]}

      {:error, reason} ->
        log_and_error(reason, "look up staleness finding for #{first_test.name}")
    end
  end

  defp ensure_staleness_findings(_tenant, _tests, _exchanges), do: {:ok, []}

  # -- Observatory runs ---------------------------------------------------

  @observatory_types [:system, :load, :conformance, :download]

  defp ensure_observatory_runs do
    @observatory_types
    |> Enum.reduce_while({:ok, []}, fn type, {:ok, acc} ->
      case ensure_observatory_run(type) do
        {:ok, run} -> {:cont, {:ok, [run | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, runs} -> {:ok, Enum.reverse(runs)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_observatory_run(type) do
    case find_observatory_run(type) do
      {:ok, run} -> {:ok, run}
      :not_found -> create_observatory_run(type)
      {:error, reason} -> {:error, reason}
    end
  end

  defp find_observatory_run(type) do
    TestRun
    |> Ash.Query.filter(type == ^type)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, runs} ->
        case Enum.find(runs, &(get_in(&1.config, ["seed"]) == @observatory_seed_marker)) do
          nil -> :not_found
          run -> {:ok, run}
        end

      {:error, reason} ->
        log_and_error(reason, "look up observatory run (#{type})")
    end
  end

  defp create_observatory_run(type) do
    started_at = @base_time
    finished_at = DateTime.add(@base_time, 300, :second)

    try do
      run =
        Ash.Seed.seed!(TestRun, %{
          type: type,
          status: :passed,
          trigger: :manual,
          started_at: started_at,
          finished_at: finished_at,
          total_tests: 10,
          passed_count: 10,
          failed_count: 0,
          skipped_count: 0,
          config: %{"seed" => @observatory_seed_marker}
        })

      {:ok, run}
    rescue
      error -> log_and_error(error, "seed observatory run (#{type})")
    end
  end

  # -- Shared helpers -------------------------------------------------------

  defp log_on_error({:ok, _} = ok, _context), do: ok

  defp log_on_error({:error, reason}, context) do
    log_and_error(reason, context)
  end

  defp log_and_error(reason, context) do
    Logger.error("DocsDemoSeed: failed to #{context}: #{inspect(reason)}")
    {:error, reason}
  end
end
