defmodule AlterneraProxy.Integration.ForwardProxyCallerLimitsTest do
  @moduledoc """
  Usage plans at the plain forward-proxy port (`Proxy.CallerLimits`, scope
  `:forward`, bucket `forward`): a proxy user over its plan's rate is
  answered 429 with `Retry-After` before the origin is dialled, and only the
  proxy user's own plan applies there.
  """

  # async: false — starts the forward listener (its bound port is a global
  # :persistent_term) and writes the named plan table.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Proxy.CallerLimits
  alias AlterneraProxy.Proxy.CallerLimits.Plans

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  setup do
    put_client_auth_feature()
    tenant = set_tenant!(create_tenant(), %{allowed_outbound_protocols: [:http1, :https1]})
    proxy_user = create_proxy_user(tenant)
    %{port: port} = start_forward_proxy!()

    on_exit(fn ->
      :ets.match_delete(Plans.table(), {{tenant.id, :_}, :_})
      :ets.match_delete(Plans.table(), {{tenant.id, :_, :_}, :_})
      CallerLimits.forget(tenant.id, "user:" <> proxy_user.id)
    end)

    %{
      port: port,
      tenant: tenant,
      proxy_user: proxy_user,
      origin: start_counting_origin!(),
      auth: basic(proxy_user.username, proxy_user.__metadata__[:plaintext_password])
    }
  end

  test "a proxy user over its rate is refused 429 and the origin is not called", ctx do
    plan =
      UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: ctx.tenant.id, name: "forward", rate_requests: 1, rate_per_seconds: 60},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

    ctx.proxy_user
    |> Ash.Changeset.for_update(:update, %{usage_plan_id: plan.id}, tenant: ctx.tenant.id)
    |> Ash.update!(authorize?: false)

    :ok = Plans.load(Plans.table(), ctx.tenant.id)

    first = request(ctx)
    assert first =~ ~r/\AHTTP\/1\.1 200 /
    assert :counters.get(ctx.origin.hits, 1) == 1

    second = request(ctx)
    assert second =~ ~r/\AHTTP\/1\.1 429 /
    assert second =~ ~r/\r\nretry-after: \d+\r\n/i
    assert :counters.get(ctx.origin.hits, 1) == 1
  end

  test "a proxy user with no plan is never limited", ctx do
    for _ <- 1..3, do: assert(request(ctx) =~ ~r/\AHTTP\/1\.1 200 /)
    assert :counters.get(ctx.origin.hits, 1) == 3
  end

  defp request(ctx) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, ctx.port, [:binary, active: false])
    target = "127.0.0.1:#{ctx.origin.port}"

    :ok =
      :gen_tcp.send(
        sock,
        "GET http://#{target}/limits-#{System.unique_integer([:positive])} HTTP/1.1\r\n" <>
          "Host: #{target}\r\nProxy-Authorization: #{ctx.auth}\r\nConnection: close\r\n\r\n"
      )

    response = read_all(sock, <<>>)
    :gen_tcp.close(sock)
    response
  end

  defp read_all(sock, buf) do
    case :gen_tcp.recv(sock, 0, 10_000) do
      {:ok, bytes} -> read_all(sock, buf <> bytes)
      {:error, _closed} -> buf
    end
  end

  defp basic(username, password), do: "Basic " <> Base.encode64("#{username}:#{password}")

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

  defp start_counting_origin! do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])
    spawn(fn -> accept_loop(listener, hits) end)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{port: port, hits: hits}
  end

  defp accept_loop(listener, hits) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        handler = spawn(fn -> serve(sock, hits) end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> :ok
          {:error, _} -> :gen_tcp.close(sock)
        end

        accept_loop(listener, hits)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(sock, hits) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, _head} ->
        :counters.add(hits, 1, 1)
        body = "limits-origin"

        _ =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <> body
          )

        :gen_tcp.close(sock)

      {:error, _} ->
        :gen_tcp.close(sock)
    end
  end
end
