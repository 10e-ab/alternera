defmodule AlterneraProxy.Proxy.Streaming.H1ResponseWireSecretsTest do
  # The HTTP/1.1 door toward the client: a secret reference a step writes
  # into a response header, a held response body or an answer reaches the
  # client as the setting writes it, `{{secret.NAME}}`, never stamped with
  # the exchange's token and never the value (`Pipelines.WireSecrets`).
  #
  # async: false — the forwarder runs in a process of its own and reads the
  # tenant's settings from the global cache.
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.SettingsCache

  @stamped ~r/secret\.TOKEN\.[A-Za-z0-9_-]{22}/

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    {:ok, tenant: tenant}
  end

  defp create_pipeline(tenant, sections) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "secrets #{System.unique_integer([:positive])}",
          host_pattern: "127.0.0.1",
          enabled: true,
          priority: 10,
          continue: true,
          conditions: []
        },
        Map.new(sections)
      )
    )

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

  # An upstream that answers `response` to the first request it gets.
  defp start_upstream(response) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          _ = :gen_tcp.recv(sock, 0, 2_000)
          :gen_tcp.send(sock, response)
          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  # A GET through the H1 codec; the response head and body the client got.
  defp get(tenant, upstream_response) do
    upstream_port = start_upstream(upstream_response)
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

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    assert Task.await(task, 5_000) == :ok
    [head, body] = :binary.split(response, "\r\n\r\n")
    {head, body}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp ok_response(body) do
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
      "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
  end

  defp refute_secret(text) do
    refute text =~ "s3cr3t", "the secret went out: #{text}"
    refute text =~ @stamped, "a token went out: #{text}"
  end

  test "a response header and a held response body carry the reference", %{tenant: tenant} do
    create_pipeline(tenant,
      on_send: [
        step("script", %{
          "source" => ~s|return "Bearer " .. tenant.secret("TOKEN")|,
          "target" => %{"in" => "response_headers", "name" => "X-Script"}
        }),
        step("transform", %{
          "actions" => [
            %{"action" => "json_set", "field" => "token", "value" => "{{secret.TOKEN}}"}
          ]
        })
      ]
    )

    {head, body} = get(tenant, ok_response(~s({"id":1})))
    assert head =~ ~r/\r\nx-script: Bearer \{\{secret\.TOKEN\}\}\r?/i
    assert Jason.decode!(body) == %{"id" => 1, "token" => "{{secret.TOKEN}}"}
    refute_secret(head <> body)
  end

  test "an answer carries the reference", %{tenant: tenant} do
    create_pipeline(tenant,
      on_receive: [
        step("script", %{
          "source" => ~s|return tenant.secret("TOKEN")|,
          "target" => %{"in" => "vars", "name" => "tok"}
        }),
        step("respond", %{"status" => 200, "body" => "got ${var.tok}"})
      ]
    )

    {head, body} = get(tenant, ok_response("{}"))
    assert head =~ "200"
    assert body == "got {{secret.TOKEN}}"
    refute_secret(head <> body)
  end
end
