defmodule AlterneraProxy.Proxy.ForwardCallAuthRenewalTest do
  @moduledoc """
  A Request step's call (`Proxy.ForwardCall`) through a forward-side
  pipeline whose Authorize step adds the called service's token: a 401 is
  renewed for at the forward door (`Proxy.AuthRenewal`), the call's body
  goes again with the new token, the response says so (`auth_renewal`), and
  the call's exchange records it.

  async: false — the token endpoint is stubbed globally
  (`StubInternalHttpClient`), the token cache is a named process, and the
  rows are written by the application's recorder in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.ForwardCall
  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache
  alias AlterneraProxy.TrafficRepo

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    Stub.install()
    {:ok, tokens} = Agent.start_link(fn -> 0 end)

    Stub.stub(fn _req ->
      n = Agent.get_and_update(tokens, &{&1 + 1, &1 + 1})
      Stub.json(%{"access_token" => "tok-#{n}", "expires_in" => 3600})
    end)

    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    port = start_upstream(["Bearer tok-2"])

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "backend",
          host_pattern: "127.0.0.1",
          port: port,
          allow_http: true,
          grant_type: :oauth2_client_credentials,
          token_url: "https://idp.example.test/token",
          client_id: "demo",
          client_secret: "s3cret"
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "backend · auth",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      before: [%{"id" => "auth", "plugin" => "authorize", "settings" => %{}}],
      implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    AuthHostMatcher.invalidate(tenant.id)

    on_exit(fn ->
      AuthTokenCache.invalidate_profile(profile.id)
      AuthHostMatcher.invalidate(tenant.id)
    end)

    %{tenant: tenant, user: user, port: port}
  end

  # Answers 200 with `ok` and the request body to an accepted token and 401
  # to the rest, telling the test each Authorization and body it got.
  defp start_upstream(accept) do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    pid = spawn_link(fn -> accept_loop(listener, test, accept) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  defp accept_loop(listener, test, accept) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        spawn(fn -> serve(sock, test, accept, <<>>) end)
        accept_loop(listener, test, accept)

      _ ->
        :ok
    end
  end

  defp serve(sock, test, accept, buffer) do
    with {:ok, head, rest} <- read_head(sock, buffer),
         {:ok, body, rest} <- read_body(sock, head, rest) do
      authorization = header(head, "authorization")
      send(test, {:upstream_got, authorization, body})

      response =
        if authorization in accept,
          do: "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body) + 2}\r\n\r\nok" <> body,
          else: "HTTP/1.1 401 Unauthorized\r\nContent-Length: 7\r\n\r\nexpired"

      :ok = :gen_tcp.send(sock, response)
      serve(sock, test, accept, rest)
    end
  end

  defp read_head(sock, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_partial] ->
        case :gen_tcp.recv(sock, 0, 10_000) do
          {:ok, bytes} -> read_head(sock, buffer <> bytes)
          error -> error
        end
    end
  end

  defp read_body(sock, head, rest) do
    case header(head, "content-length") do
      nil -> {:ok, <<>>, rest}
      length -> read_exactly(sock, String.to_integer(length), rest)
    end
  end

  defp read_exactly(_sock, n, buffer) when byte_size(buffer) >= n,
    do: {:ok, binary_part(buffer, 0, n), binary_part(buffer, n, byte_size(buffer) - n)}

  defp read_exactly(sock, n, buffer) do
    case :gen_tcp.recv(sock, 0, 10_000) do
      {:ok, bytes} -> read_exactly(sock, n, buffer <> bytes)
      error -> error
    end
  end

  defp header(head, name) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [key, value] -> if String.downcase(key) == name, do: String.trim(value)
        _ -> nil
      end
    end)
  end

  defp call(ctx, method, path, body \\ nil) do
    ForwardCall.request(
      %{
        method: method,
        url: "http://127.0.0.1:#{ctx.port}#{path}",
        headers: if(body, do: [{"content-type", "application/json"}], else: []),
        tenant_id: ctx.tenant.id,
        proxy_user_id: ctx.user.id,
        parent_exchange_id: Uniq.UUID.uuid7(),
        depth: 1,
        timeout_ms: 5_000
      }
      |> then(&if(body, do: Map.put(&1, :body, body), else: &1))
    )
  end

  defp recorded_renewal(tenant_id, path, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT status_code, metadata->>'auth_renewal' FROM http_exchanges " <>
             "WHERE tenant_id = $1 AND url LIKE $2",
           [Ecto.UUID.dump!(tenant_id), "%" <> path]
         ) do
      {:ok, %{rows: [[status, renewal]]}} ->
        {status, renewal}

      _ when attempts > 0 ->
        Process.sleep(20)
        recorded_renewal(tenant_id, path, attempts - 1)

      other ->
        flunk("no recorded exchange for #{path}: #{inspect(other)}")
    end
  end

  test "a 401 is renewed for at the forward door; the response and the row say so", ctx do
    assert {:ok, response} = call(ctx, "GET", "/parts")
    assert response.status == 200
    assert response.body == "ok"
    assert response.auth_renewal == :renewed

    assert_received {:upstream_got, "Bearer tok-1", ""}
    assert_received {:upstream_got, "Bearer tok-2", ""}

    assert recorded_renewal(ctx.tenant.id, "/parts") == {200, "renewed"}
  end

  test "the call's body goes again with the renewed token", ctx do
    body = ~s({"part":"P1"})

    assert {:ok, response} = call(ctx, "POST", "/orders", body)
    assert response.status == 200
    assert response.body == "ok" <> body

    assert_received {:upstream_got, "Bearer tok-1", ^body}
    assert_received {:upstream_got, "Bearer tok-2", ^body}
  end
end
