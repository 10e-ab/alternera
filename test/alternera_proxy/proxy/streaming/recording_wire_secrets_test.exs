defmodule AlterneraProxy.Proxy.Streaming.RecordingWireSecretsTest do
  @moduledoc """
  The HTTP/1.1 door: a secret reference a pipeline step puts in the head
  or the body (`{{secret.NAME}}`) reaches the upstream as the value, put
  in where the request is written to the socket (`Pipelines.WireSecrets`),
  and the recorded exchange shows the reference where it went: the header,
  the query parameter in `query_params` and `forwarded_url`, the rewritten
  body, with the tenant's redaction switched off, never stamped with the
  exchange's token. A reference the client writes itself, as written or
  with a token it guessed, reaches the upstream as the text it wrote. A
  value a client sends that equals a secret is recorded as sent.

  async: false: the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.TrafficRepo

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant(%{body_transformations_enabled: true})
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    create_variable(tenant.id, "ENV", "staging")
    %{tenant: tenant}
  end

  defp pipeline(tenant, steps) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "secrets #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      conditions: [],
      on_receive: steps
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  # An upstream that hands the test the request it received, head and body.
  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    test = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          send(test, {:upstream_received, read_request(sock, <<>>)})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  # The whole request: the head, then as many body bytes as it declares.
  defp read_request(sock, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, body] ->
        declared =
          case Regex.run(~r/content-length:\s*(\d+)/i, head) do
            [_, n] -> String.to_integer(n)
            nil -> 0
          end

        if byte_size(body) >= declared do
          acc
        else
          {:ok, more} = :gen_tcp.recv(sock, 0, 2_000)
          read_request(sock, acc <> more)
        end

      [_partial] ->
        {:ok, more} = :gen_tcp.recv(sock, 0, 2_000)
        read_request(sock, acc <> more)
    end
  end

  defp exchange(tenant, port, request_line_and_headers, body \\ <<>>) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, front} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, front, [:binary, active: false])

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

    framing =
      if body == <<>>,
        do: "",
        else: "Content-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n"

    :ok =
      :gen_tcp.send(
        client,
        request_line_and_headers <>
          "Host: 127.0.0.1:#{port}\r\nConnection: close\r\n" <> framing <> "\r\n" <> body
      )

    response = recv_all(client)
    Task.await(task, 5_000)
    response
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp await_row(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT url, forwarded_url, request_headers, query_params, request_text_body, " <>
          "rewritten_bodies FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[url, forwarded_url, headers, query, body, rewritten]]}} ->
        %{
          url: url,
          forwarded_url: forwarded_url,
          headers: headers,
          query: query,
          body: body,
          rewritten: rewritten
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        await_row(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  test "a secret header and query value reach the upstream and are recorded as references",
       %{tenant: tenant} do
    refute tenant.redaction_enabled

    pipeline(tenant, [
      %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [
            %{
              "type" => "headers",
              "set" => %{"Authorization" => "Bearer {{secret.TOKEN}}", "X-Env" => "{{ENV}}"}
            },
            %{"type" => "query", "add" => %{"key" => "{{secret.TOKEN}}"}}
          ]
        }
      }
    ])

    port = start_upstream()
    assert exchange(tenant, port, "GET /orders?page=2 HTTP/1.1\r\n") =~ "200 OK"

    assert_receive {:upstream_received, head}, 2_000
    assert head =~ "Bearer s3cr3t-value"
    assert head =~ "key=s3cr3t-value"

    row = await_row(tenant.id)
    serialized = Jason.encode!(row)
    refute serialized =~ "s3cr3t", "the secret was recorded: #{serialized}"

    authorization =
      Enum.find_value(row.headers, fn {name, value} ->
        if String.downcase(name) == "authorization", do: value
      end)

    assert authorization == "Bearer {{secret.TOKEN}}"
    assert Enum.any?(row.headers, fn {_name, value} -> value == "staging" end)
    assert URI.decode_www_form(row.forwarded_url) =~ "key={{secret.TOKEN}}"
    assert row.forwarded_url =~ "page=2"
    refute serialized =~ ~r/secret\.TOKEN\.[A-Za-z0-9_-]{22}/, "a token was recorded"
  end

  test "a reference the client writes reaches the upstream as the text it wrote",
       %{tenant: tenant} do
    pipeline(tenant, [
      %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [
            %{"type" => "headers", "set" => %{"Authorization" => "Bearer {{secret.TOKEN}}"}}
          ]
        }
      },
      %{
        "plugin" => "transform",
        "settings" => %{
          "actions" => [
            %{"action" => "json_set", "field" => "step", "value" => "{{secret.TOKEN}}"}
          ]
        }
      }
    ])

    port = start_upstream()
    guessed = "{{secret.TOKEN.AAAAAAAAAAAAAAAAAAAAAA}}"

    assert exchange(
             tenant,
             port,
             "POST /x?k=%7B%7Bsecret.TOKEN%7D%7D HTTP/1.1\r\n" <>
               "X-Leak: {{secret.TOKEN}}\r\nX-Guess: #{guessed}\r\n",
             ~s({"client":"{{secret.TOKEN}}"})
           ) =~ "200 OK"

    assert_receive {:upstream_received, request}, 2_000
    [head, body] = :binary.split(request, "\r\n\r\n")

    # The step's own references carry the value...
    assert head =~ "Bearer s3cr3t-value"
    assert Jason.decode!(body) == %{"client" => "{{secret.TOKEN}}", "step" => "s3cr3t-value"}

    # ...the client's go as it wrote them.
    assert head =~ "?k=%7B%7Bsecret.TOKEN%7D%7D"
    assert head =~ ~r/x-leak: \{\{secret\.TOKEN\}\}\r\n/i
    assert head =~ "X-Guess: #{guessed}\r\n"
  end

  test "a secret a body step writes reaches the upstream; the recorded bodies keep the reference",
       %{tenant: tenant} do
    pipeline(tenant, [
      %{
        "plugin" => "transform",
        "settings" => %{
          "actions" => [
            %{"action" => "json_set", "field" => "token", "value" => "{{secret.TOKEN}}"}
          ]
        }
      }
    ])

    port = start_upstream()

    assert exchange(tenant, port, "POST /orders HTTP/1.1\r\n", ~s({"id":1})) =~ "200 OK"

    assert_receive {:upstream_received, request}, 2_000
    [head, body] = :binary.split(request, "\r\n\r\n")
    assert Jason.decode!(body) == %{"id" => 1, "token" => "s3cr3t-value"}
    assert head =~ ~r/content-length:\s*#{byte_size(body)}/i

    row = await_row(tenant.id)
    serialized = Jason.encode!(row)
    refute serialized =~ "s3cr3t", "the secret was recorded: #{serialized}"
    assert row.body == ~s({"id":1})
    assert serialized =~ "{{secret.TOKEN}}"
  end

  test "a client's value equal to a secret is recorded as sent", %{tenant: tenant} do
    pipeline(tenant, [
      %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [
            %{"type" => "headers", "set" => %{"Authorization" => "Bearer {{secret.TOKEN}}"}}
          ]
        }
      }
    ])

    port = start_upstream()

    assert exchange(tenant, port, "GET /x HTTP/1.1\r\nX-Guess: s3cr3t-value\r\n") =~ "200 OK"

    row = await_row(tenant.id)

    guess =
      Enum.find_value(row.headers, fn {name, value} ->
        if String.downcase(name) == "x-guess", do: value
      end)

    assert guess == "s3cr3t-value"
  end
end
