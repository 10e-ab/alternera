defmodule AlterneraProxy.PluginHosts.HttpCallTest do
  @moduledoc """
  Camel steps over a plugin host's HTTP channel (`PluginHosts.HttpCall`):
  a pool of the Camel host (the Camel package's plugin_host, built with `mvn package`;
  skipped when it is not) started with `protocol: :http2`, called by the pipeline
  runner through the forward side (`Proxy.ForwardCall`), each call recorded
  as an exchange of its own.

  async: false — the hosts are configured through the application env, and
  the rows are written by the application's recorder in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.{Error, Result}
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Definition, Endpoint, HttpCall, Pool}
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec
  alias AlterneraProxy.SsrfProtection
  alias AlterneraProxy.TrafficRepo

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  if reason = CamelHostRun.skip_reason(@root), do: @moduletag(skip: reason)

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  setup %{tmp_dir: tmp_dir} do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})
    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-http",
      pool: %{min: 2, max: 2},
      root: @root,
      routes: [@routes],
      debug_ops: true,
      protocol: :http2,
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: tenant.slug,
      written_routes: %{calls: ["greet"]}
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), tenant.id))

    assert wait_until(fn ->
             match?(
               {:ok, [%{http_port: p1}, %{http_port: p2}]} when is_integer(p1) and is_integer(p2),
               CamelHostRun.status(Camel, "camel-http")
             )
           end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    %{tenant: tenant}
  end

  defp wait_until(fun, timeout \\ 60_000), do: wait_until(fun, now() + timeout, :deadline)

  defp wait_until(fun, deadline, :deadline) do
    cond do
      fun.() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline, :deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp run(tenant, settings) do
    step = %{
      "plugin" => "camel",
      "id" => "ext",
      "settings" =>
        Map.merge(
          %{
            "host" => "camel-http",
            "route" => "greet",
            "inputs" => [%{"name" => "name", "value" => "${var.who}"}],
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
          },
          settings
        )
    }

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: tenant.id},
        Runner.prepare(%{on_receive: [step]}, %{tenant_id: tenant.id})
      )

    request = %{
      id: Uniq.UUID.uuid7(),
      method: "GET",
      url: "http://h/customers/C-1",
      path: "/customers/C-1",
      headers: %{},
      pipeline_vars: %{"who" => "Ada"},
      tenant_id: tenant.id
    }

    {Runner.run_request(pipeline, request), request}
  end

  defp summary(%Result{outcomes: outcomes}) do
    %{summary: summary} = Enum.find(outcomes, &(&1.plugin == "camel"))
    summary
  end

  defp rows(tenant, op, attempts \\ 150) do
    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT id, url, status_code, parent_exchange_id, upstream_protocol, request_headers " <>
          "FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2 ORDER BY requested_at",
        [Ecto.UUID.dump!(tenant.id), "%/ops/" <> op]
      )

    case rows do
      [_ | _] ->
        Enum.map(rows, fn [id, url, status, parent, protocol, headers] ->
          %{
            id: Ecto.UUID.cast!(id),
            url: url,
            status: status,
            parent: parent && Ecto.UUID.cast!(parent),
            protocol: protocol,
            headers: headers
          }
        end)

      [] when attempts > 0 ->
        Process.sleep(20)
        rows(tenant, op, attempts - 1)

      [] ->
        []
    end
  end

  test "a call goes over HTTP/2 and is recorded as the exchange's child, without its token",
       ctx do
    {result, request} = run(ctx.tenant, %{})

    assert result.status == :cont
    assert result.exchange.vars["answer"] == "Hello Ada"
    assert %{calls: [%{exchange_id: exchange_id, status: 200}]} = summary(result)

    assert [row] = rows(ctx.tenant, "greet")
    assert row.id == exchange_id
    assert row.url =~ ~r{\Ahttp://camel-http\.[0-9a-f-]+\.camel\.internal:\d+/ops/greet\z}
    assert row.status == 200
    assert row.parent == request.id
    assert row.protocol == "HTTP/2"
    refute Map.has_key?(row.headers, Endpoint.token_header())
  end

  test "a written route's first call on a member is defined over the frame channel and sent again",
       ctx do
    definition = """
    - route:
        from:
          uri: direct:main
          steps:
            - to: direct:greet
            - setBody:
                simple: "${body}!"
    """

    {result, request} = run(ctx.tenant, %{"route" => "main", "definition" => definition})

    assert result.status == :cont
    assert result.exchange.vars["answer"] == "Hello Ada!"

    # The member did not hold the document: a 404 unknown_definition, then
    # the same call again. Both are exchanges of the step's own.
    assert %{calls: [%{status: 404}, %{status: 200, exchange_id: answered}]} = summary(result)
    assert [first, second] = rows(ctx.tenant, "main")
    assert {first.status, second.status} == {404, 200}
    assert second.id == answered
    assert second.parent == request.id

    hash = Definition.new(ctx.tenant.id, definition).hash
    assert second.headers["alternera-definition"] == hash

    # Every later call finds the document on its member, whichever it is.
    for _ <- 1..8 do
      {again, _request} = run(ctx.tenant, %{"route" => "main", "definition" => definition})
      assert again.exchange.vars["answer"] == "Hello Ada!"
    end
  end

  test "a JSON answer comes back decoded", ctx do
    {result, _request} =
      run(ctx.tenant, %{
        "route" => "debug.echo",
        "inputs" => [%{"name" => "who", "value" => "${var.who}"}]
      })

    assert result.exchange.vars["answer"] == %{"who" => "Ada"}

    # The host did the work, which the step's reductions do not see: its
    # outcome says so, with the call's time.
    assert [%{outside: ["Camel host"], outside_us: us}] = result.outcomes
    assert us > 0
  end

  test "an unknown operation fails the step operation_failed", ctx do
    assert {%Result{status: :error, error: %Error{type: "operation_failed", message: message}}, _} =
             run(ctx.tenant, %{"route" => "nope"})

    assert message =~ "unknown_op"
  end

  test "a host the tenant may not call is refused before anything is sent" do
    other = create_tenant(%{})

    assert {%Result{status: :error, error: %Error{type: "unavailable"}}, _} = run(other, %{})
    assert rows(other, "greet", 10) == []
  end

  test "an Camel dial reaches loopback only on a port a ready member announced" do
    {:ok, members} = CamelHostRun.status(Camel, "camel-http")
    ports = Enum.map(members, & &1.http_port)
    port = hd(ports)
    # The members' ports are often adjacent: one neither listens on.
    unused = Enum.find(1024..65_535, &(&1 not in ports))
    dial = &SsrfProtection.resolve_upstream(&1, &2, :reserved, [])
    {tenant_id, _name} = CamelHostRun.key(Camel, "camel-http")

    assert dial.(Endpoint.host_name(Camel, tenant_id, "camel-http"), port) ==
             {:ok, [{127, 0, 0, 1}]}

    assert dial.(Endpoint.host_name(Camel, tenant_id, "camel-http"), unused) ==
             {:error, :not_listening}

    assert dial.(Endpoint.host_name(Camel, tenant_id, "no-such-host"), port) ==
             {:error, :not_listening}

    # The host's name is per tenant: another tenant's, or none, names no host.
    assert dial.(Endpoint.host_name(Camel, Ecto.UUID.generate(), "camel-http"), port) ==
             {:error, :not_listening}

    assert dial.("camel-http.camel.internal", port) == {:error, :not_listening}
    assert dial.(".camel.internal", port) == {:error, :not_listening}
  end

  ## A body

  # The step in the request body phase (its source is the request body),
  # over the exchange's own head and body.
  defp run_body(tenant, settings, body, headers) do
    step = %{
      "plugin" => "camel",
      "id" => "ext",
      "settings" =>
        Map.merge(
          %{
            "host" => "camel-http",
            "route" => "shout",
            "inputs" => [%{"name" => "label", "value" => "${var.who}"}],
            "source" => %{"in" => "request_body"},
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
          },
          settings
        )
    }

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: tenant.id},
        Runner.prepare(%{on_receive: [step]}, %{tenant_id: tenant.id})
      )

    request = %{
      id: Uniq.UUID.uuid7(),
      method: "POST",
      url: "http://h/upload",
      path: "/upload",
      headers: headers,
      pipeline_vars: %{"who" => "Åsa"},
      tenant_id: tenant.id
    }

    {Runner.run_body(
       [pipeline],
       :request_body,
       body,
       headers["content-type"],
       Runner.exchange(request)
     ), request}
  end

  defp call_row(tenant, op) do
    [%{id: id}] = rows(tenant, op)

    {:ok, %{rows: [[headers, body]]}} =
      TrafficRepo.query(
        "SELECT request_headers, request_text_body FROM http_exchanges WHERE id = $1",
        [Ecto.UUID.dump!(id)]
      )

    %{headers: headers, body: body}
  end

  test "a source is sent as it is, the inputs in Alternera-Headers and the route's headers",
       ctx do
    {result, _request} =
      run_body(ctx.tenant, %{}, "hello camel", %{"content-type" => "text/plain"})

    assert result.status == :cont, inspect(result.error)
    assert result.exchange.vars["answer"] == "Åsa: HELLO CAMEL"

    row = call_row(ctx.tenant, "shout")
    assert row.headers["content-type"] == "text/plain"
    assert row.headers["alternera-headers"] == ~S({"label":"\u00C5sa"})
    refute Map.has_key?(row.headers, "alternera-inputs")
    assert row.body == "hello camel"
  end

  test "bytes that are not text come back as they went, with the type the step names", ctx do
    bytes = <<0, 255, 1, 254, 128>>

    {result, _request} =
      run_body(
        ctx.tenant,
        %{
          "route" => "debug.body",
          "content_type" => "application/x-test",
          # Bytes are no variable's value (not JSON): the answer replaces
          # the request body.
          "targets" => [%{"output" => "body", "to" => %{"in" => "request_body"}}]
        },
        bytes,
        %{"content-type" => "application/octet-stream"}
      )

    assert result.status == :cont, inspect(result.error)
    assert Body.read(Body.wrap(result.body)) == bytes
  end

  test "a whole body without content_type keeps its own Content-Type", ctx do
    {result, _request} =
      run_body(ctx.tenant, %{"route" => "debug.body"}, "a,b\n1,2\n", %{
        "content-type" => "text/csv"
      })

    assert result.status == :cont, inspect(result.error)
    assert result.exchange.vars["answer"] == "a,b\n1,2\n"
    assert call_row(ctx.tenant, "debug.body").headers["content-type"] == "text/csv"
  end

  test "a pipeline sees no token on the call, and the step's record holds none", ctx do
    {result, _request} = run(ctx.tenant, %{})

    assert result.status == :cont
    refute inspect(summary(result)) =~ Endpoint.token_header()
  end

  test "only an Camel call dials a plugin host" do
    {:ok, [%{http_port: port} | _]} = CamelHostRun.status(Camel, "camel-http")
    {tenant_id, _name} = CamelHostRun.key(Camel, "camel-http")
    name = Endpoint.host_name(Camel, tenant_id, "camel-http")

    assert SsrfProtection.resolve_connection(name, port) == {:error, :reserved_upstream_name}

    assert SsrfProtection.resolve_reverse_upstream(name, port) ==
             {:error, :reserved_upstream_name}

    assert SsrfProtection.resolve_upstream("example.com", port, :reserved, []) ==
             {:error, :not_reserved_upstream}
  end

  test "inputs that fill the header reach the host; past it they are refused", ctx do
    source = %{"source" => %{"in" => "vars", "name" => "who"}, "route" => "debug.echo"}
    inputs = fn size -> [%{"name" => "text", "value" => String.duplicate("a", size)}] end

    {fits, _request} = run(ctx.tenant, Map.put(source, "inputs", inputs.(8_000)))
    assert fits.status == :cont, inspect(fits.error)

    {too_long, _request} = run(ctx.tenant, Map.put(source, "inputs", inputs.(9_000)))
    assert %Error{type: "invalid_input", message: message} = too_long.error
    assert message =~ "header"
  end

  test "a killed caller does not stay counted on its member", _ctx do
    caller =
      spawn(fn ->
        {:ok, _member} =
          Pool.checkout(CamelHostRun.key(Camel, "camel-http"),
            registry: PluginHosts.pool_registry(Camel)
          )

        Process.sleep(:infinity)
      end)

    assert wait_until(fn -> in_flight() == 1 end, 5_000)
    Process.exit(caller, :kill)
    assert wait_until(fn -> in_flight() == 0 end, 5_000)
  end

  defp in_flight do
    {:ok, members} = CamelHostRun.status(Camel, "camel-http")
    members |> Enum.map(& &1.in_flight) |> Enum.sum()
  end

  test "a request without the member's token is refused by the host" do
    {:ok, [%{http_port: port} | _]} = CamelHostRun.status(Camel, "camel-http")
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "POST /ops/greet HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n" <>
          "Alternera-Host-Token: guessed\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
      )

    {:ok, response} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    assert response =~ ~r{\AHTTP/1.1 401}
  end

  describe "answer_headers/3" do
    test "reads the JSON object, lower-cases names and joins a name sent in two cases" do
      headers = [{"alternera-answer-headers", ~s({"ETag":"v2","etag":"v3","n":1})}]

      assert HttpCall.answer_headers(headers, "h", "op") == %{"etag" => "v2, v3"}
    end

    test "none, or left out for their size, is no header" do
      assert HttpCall.answer_headers([], "h", "op") == %{}

      assert HttpCall.answer_headers([{"alternera-answer-headers-omitted", "9000"}], "h", "op") ==
               %{}
    end
  end

  # A step cannot save such an input (`PluginHosts.Step.reserved_input?/2`);
  # the host refuses it too, as the last word on what becomes a header.
  test "the host refuses an input that names a Camel control header" do
    {:ok, member} =
      Pool.checkout(CamelHostRun.key(Camel, "camel-http"),
        registry: PluginHosts.pool_registry(Camel)
      )

    try do
      for name <- ["CamelSqlQuery", "camelHttpUri", "org.apache.camel.Foo"] do
        response =
          raw_call(member, "shout", ~s({"#{name}":"DELETE FROM accounts","label":"x"}))

        assert response =~ ~r{\AHTTP/1.1 400}, response
        assert response =~ "invalid_input"
        assert response =~ name
      end

      assert raw_call(member, "shout", ~s({"label":"x"})) =~ ~r{\AHTTP/1.1 200}

      for header <- ["Alternera-Headers", "Alternera-Properties"] do
        response =
          raw_call(member, "shout", ~s({"label":"x"}), [{header, ~s({"CamelHttpUri":"x"})}])

        assert response =~ ~r{\AHTTP/1.1 400}, response
        assert response =~ "CamelHttpUri"
      end
    after
      Pool.checkin(member)
    end
  end

  defp raw_call(%{port: port, token: token}, op, inputs, more \\ []) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "POST /ops/#{op} HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n" <>
          "Alternera-Host-Token: #{token}\r\nAlternera-Inputs: #{inputs}\r\n" <>
          Enum.map_join(more, fn {name, value} -> "#{name}: #{value}\r\n" end) <>
          "Content-Length: 2\r\nConnection: close\r\n\r\nhi"
      )

    response = recv_all(socket, "")
    :gen_tcp.close(socket)
    response
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end
end
