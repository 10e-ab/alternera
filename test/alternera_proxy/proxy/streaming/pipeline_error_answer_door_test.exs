defmodule AlterneraProxy.Proxy.Streaming.PipelineErrorAnswerDoorTest do
  @moduledoc """
  The answer to a pipeline failure nothing answered (spec 065), through
  the doors: an OData error with `Content-Language: en`, the request id
  the monitor shows, a Fail step's status and an upstream 4xx passed
  through, XML for a client of XML, no body for HEAD, and the tenant's
  `pipeline_error_detail` deciding what else it names. HTTP/1.1 and
  HTTP/2. The Request step's call is stubbed (`:forward_call`) to answer
  404 in ERP's OData shape.

  async: false — the forwarder reads the tenant's settings from the
  global cache, and the stub is installed through the application env.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.H2TestClient, only: [connect: 2, send_request: 4, read_response: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder

  defmodule NotFoundCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(_call, _opts) do
      {:ok,
       %{
         status: 404,
         headers: [{"content-type", "application/json"}, {"x-backend", "erp-7"}],
         body: ~s({"error":{"code":"ODP_RESOURCE_NOTFOUND","message":"Resource not found."}}),
         exchange_id: "child"
       }}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, NotFoundCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    tenant = create_tenant()

    user =
      create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    {:ok, tenant: tenant, user: user}
  end

  defp create_pipeline(tenant, name, on_receive) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: name,
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
      on_receive: on_receive
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp fail_step do
    %{
      "id" => "check-q",
      "plugin" => "fail",
      "settings" => %{"type" => "bad_request", "message" => "q is required", "status" => 400}
    }
  end

  defp lookup_step(user) do
    %{
      "id" => "item",
      "plugin" => "request",
      "settings" => %{
        "url" => "https://erp.example/PartCatalogSet",
        "target" => %{"in" => "vars", "name" => "part"},
        "proxy_user_id" => user.id
      }
    }
  end

  defp set_level(tenant, level),
    do: update_tenant_and_sync(tenant, %{pipeline_error_detail: level})

  # Sends `raw` through the H1 codec; returns the head and the body. No
  # upstream: every request here fails before it would go there.
  defp h1(tenant, raw) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok = :gen_tcp.send(client, raw)
    response = recv_all(client)
    Task.await(task, 5_000)
    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    {head, body}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp get(method \\ "GET", extra \\ "") do
    "#{method} /orders HTTP/1.1\r\nHost: 127.0.0.1:1\r\n#{extra}Connection: close\r\n\r\n"
  end

  defp h2(tenant, extra \\ []) do
    conn = connect(tenant.id, auth_info: %{})

    headers =
      [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:1"},
        {":path", "/orders"}
      ] ++ extra

    conn = send_request(conn, 1, headers, "")
    {_conn, status, body, headers} = read_response(conn, 1)
    {status, headers, body}
  end

  # The id of the exchange the monitor shows for `tenant`.
  defp recorded_id(tenant, attempts \\ 150) do
    result =
      AlterneraProxy.TrafficRepo.query(
        "SELECT id FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant.id)]
      )

    case result do
      {:ok, %{rows: [[id]]}} ->
        Ecto.UUID.load!(id)

      _ when attempts > 0 ->
        Process.sleep(20)
        recorded_id(tenant, attempts - 1)

      other ->
        flunk("no exchange recorded: #{inspect(other)}")
    end
  end

  describe "HTTP/1.1" do
    test "a Fail step's status, code and message reach the client", ctx do
      create_pipeline(ctx.tenant, "validate", [fail_step()])

      {head, body} = h1(ctx.tenant, get())

      assert head =~ "HTTP/1.1 400"
      assert head =~ "Content-Type: application/json"
      assert head =~ "Content-Language: en"

      assert %{
               "error" => %{
                 "code" => "bad_request",
                 "message" => "q is required",
                 "innererror" => %{"request_id" => request_id} = inner
               }
             } = Jason.decode!(body)

      assert inner == %{"request_id" => request_id}
      assert request_id == recorded_id(ctx.tenant)
    end

    test "an upstream 404 passes through with its own code, and nothing else of it", ctx do
      create_pipeline(ctx.tenant, "erp · get item", [lookup_step(ctx.user)])

      {head, body} = h1(ctx.tenant, get())

      assert head =~ "HTTP/1.1 404"

      assert %{
               "error" => %{
                 "code" => "http_status",
                 "message" => "The upstream answered 404 Not Found.",
                 "innererror" => %{
                   "request_id" => _,
                   "innererror" => %{"code" => "ODP_RESOURCE_NOTFOUND", "status" => 404}
                 }
               }
             } = Jason.decode!(body)

      for leak <- ["erp.example", "item", "get item", "Resource not found", "erp-7"] do
        refute body =~ leak
      end
    end

    test "the detail level adds the pipeline, the step, the call and the upstream's message",
         ctx do
      create_pipeline(ctx.tenant, "erp · get item", [lookup_step(ctx.user)])

      set_level(ctx.tenant, :pipeline)
      {_head, body} = h1(ctx.tenant, get())

      assert %{
               "message" => "the call answered 404",
               "innererror" =>
                 %{
                   "pipeline" => "erp · get item",
                   "step" => %{"id" => "item", "plugin" => "request"},
                   "innererror" => upstream
                 } = inner
             } = Jason.decode!(body)["error"]

      refute Map.has_key?(inner, "request")
      refute Map.has_key?(upstream, "message")

      set_level(ctx.tenant, :full)
      {_head, body} = h1(ctx.tenant, get())

      assert %{
               "request" => %{
                 "method" => "GET",
                 "url" => "https://erp.example:443/PartCatalogSet"
               },
               "innererror" => %{"message" => "Resource not found."}
             } = Jason.decode!(body)["error"]["innererror"]
    end

    test "at full, a secret in the call's URL shows as its reference, never its value", ctx do
      AlterneraProxy.TenantVarFixtures.create_variable(ctx.tenant.id, "E065_KEY", "s3cr3t-e065",
        secret: true
      )

      step =
        put_in(
          lookup_step(ctx.user),
          ["settings", "url"],
          "https://translation.example/languages?key={{secret.E065_KEY}}"
        )

      create_pipeline(ctx.tenant, "google · languages", [step])
      set_level(ctx.tenant, :full)

      {head, body} = h1(ctx.tenant, get())

      assert head =~ "HTTP/1.1 404"
      refute body =~ "s3cr3t-e065"

      assert %{"url" => "https://translation.example:443/languages?key={{secret.E065_KEY}}"} =
               Jason.decode!(body)["error"]["innererror"]["request"]
    end

    test "a client of XML gets the OData XML error", ctx do
      create_pipeline(ctx.tenant, "validate", [fail_step()])

      {head, body} = h1(ctx.tenant, get("GET", "Accept: application/xml\r\n"))

      assert head =~ "HTTP/1.1 400"
      assert head =~ "Content-Type: application/xml"
      assert head =~ "Content-Language: en"

      assert body =~
               ~s(<error xmlns="http://docs.oasis-open.org/odata/ns/metadata"><code>bad_request</code><message>q is required</message><innererror><request_id>)
    end

    test "HEAD gets the status and headers, and no body", ctx do
      create_pipeline(ctx.tenant, "validate", [fail_step()])

      {head, body} = h1(ctx.tenant, get("HEAD"))

      assert head =~ "HTTP/1.1 400"
      assert head =~ "Content-Language: en"
      assert body == ""
    end
  end

  describe "HTTP/2" do
    test "a Fail step's status, code and message reach the client", ctx do
      create_pipeline(ctx.tenant, "validate", [fail_step()])

      {status, headers, body} = h2(ctx.tenant)

      assert status == "400"
      assert {"content-language", "en"} in headers
      assert {"content-type", "application/json"} in headers

      assert %{"error" => %{"code" => "bad_request", "message" => "q is required"}} =
               Jason.decode!(body)
    end

    test "an upstream 404 passes through with its own code", ctx do
      create_pipeline(ctx.tenant, "erp · get item", [lookup_step(ctx.user)])

      {status, _headers, body} = h2(ctx.tenant)

      assert status == "404"

      assert %{
               "error" => %{
                 "code" => "http_status",
                 "innererror" => %{"innererror" => %{"code" => "ODP_RESOURCE_NOTFOUND"}}
               }
             } = Jason.decode!(body)
    end

    test "a client of XML gets XML", ctx do
      create_pipeline(ctx.tenant, "validate", [fail_step()])

      {status, headers, body} = h2(ctx.tenant, [{"accept", "application/xml"}])

      assert status == "400"
      assert {"content-type", "application/xml"} in headers
      assert body =~ "<code>bad_request</code>"
    end
  end
end
