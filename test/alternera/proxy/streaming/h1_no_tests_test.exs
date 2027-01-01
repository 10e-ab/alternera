defmodule Alternera.Proxy.Streaming.H1NoTestsTest do
  @moduledoc """
  A request of a tenant with no enabled mock or spy is not built for the
  matcher (`TestHook.skip_matching?/2`). What that must not cost: a mock takes
  effect on the very next request, also on a connection already open, and
  whatever could still match is asked for.
  """
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  alias Alternera.Proxy.Interceptors.{PipelineHook, TestHook}
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Testing.{Test, TestMatcher, TestsStorage}

  setup do
    tenant = create_tenant()
    on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
    {:ok, tenant: tenant}
  end

  defp create_test(tenant, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "GET /mocked",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "1" => %{
              "type" => "path",
              "pattern" => "/mocked",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: "mocked"
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp update_test(test, tenant, attrs) do
    test
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update!(authorize?: false, tenant: tenant.id)
  end

  # Loads the tenant's test list, as a first request does.
  defp warm(tenant) do
    TestHook.find_match_measured(
      %{method: "GET", host: "h.test", path: "/", url: "http://h.test/", headers: []},
      tenant.id
    )
  end

  describe "skip_matching?/2" do
    test "is false until the list is known, then true for a tenant without tests", %{
      tenant: tenant
    } do
      refute TestHook.skip_matching?(nil, tenant.id)
      warm(tenant)
      assert TestHook.skip_matching?(nil, tenant.id)
      assert TestHook.skip_matching?(%{client_id: Ecto.UUID.generate()}, tenant.id)
    end

    test "every write of a test is seen at once", %{tenant: tenant} do
      warm(tenant)
      assert TestHook.skip_matching?(nil, tenant.id)

      test = create_test(tenant)
      refute TestHook.skip_matching?(nil, tenant.id)
      warm(tenant)
      refute TestHook.skip_matching?(nil, tenant.id)

      test = update_test(test, tenant, %{enabled: false})
      warm(tenant)
      assert TestHook.skip_matching?(nil, tenant.id)

      test = update_test(test, tenant, %{enabled: true})
      refute TestHook.skip_matching?(nil, tenant.id)
      warm(tenant)
      refute TestHook.skip_matching?(nil, tenant.id)

      Ash.destroy!(test, authorize?: false, tenant: tenant.id)
      warm(tenant)
      assert TestHook.skip_matching?(nil, tenant.id)
    end

    test "a spy counts as a mock does", %{tenant: tenant} do
      create_test(tenant, %{type: :spy, name: "spy"})
      warm(tenant)
      refute TestHook.skip_matching?(nil, tenant.id)
    end

    test "an active compiled version is asked, from the moment it is activated", %{
      tenant: tenant
    } do
      warm(tenant)
      assert TestHook.skip_matching?(nil, tenant.id)

      for type <- [:mock, :spy] do
        {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, type, 1)
        refute TestHook.skip_matching?(nil, tenant.id)
        {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, type, nil)
        # An activation drops the list as well; the next request loads it.
        warm(tenant)
        assert TestHook.skip_matching?(nil, tenant.id)
      end
    end

    test "a pinned version, a simulated request and one with credentials are asked", %{
      tenant: tenant
    } do
      warm(tenant)

      for auth_info <- [
            %{mock_version: 3},
            %{spy_version: 3},
            %{simulation: %{run_id: "r"}},
            %{redact_credentials: true}
          ] do
        refute TestHook.skip_matching?(auth_info, tenant.id), inspect(auth_info)
      end
    end

    test "is reported as the matcher reports a miss", %{tenant: tenant} do
      warm(tenant)
      parent = self()
      id = {__MODULE__, tenant.id}

      :telemetry.attach(
        id,
        [:alternera, :hot_path, :test_matching],
        fn _event, measurements, metadata, tenant_id ->
          if metadata.tenant_id == tenant_id,
            do: send(parent, {:matching, measurements, metadata})
        end,
        tenant.id
      )

      on_exit(fn -> :telemetry.detach(id) end)

      warm(tenant)
      assert_receive {:matching, asked, asked_metadata}
      assert TestHook.skip_matching?(nil, tenant.id)
      assert_receive {:matching, skipped, ^asked_metadata}
      assert Map.keys(skipped) == Map.keys(asked)
    end
  end

  test "a mock made between two requests of one connection answers the second", %{tenant: tenant} do
    {port, _upstream} = start_upstream()
    {client, _task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    # The first request loads the list; the second finds it empty.
    for _ <- 1..2, do: assert(get(client, port) =~ "upstream")
    assert TestHook.skip_matching?(nil, tenant.id)

    test = create_test(tenant)
    assert get(client, port) =~ "mocked"

    update_test(test, tenant, %{enabled: false})
    assert get(client, port) =~ "upstream"
    :gen_tcp.close(client)
  end

  test "an exchange that decided nothing has no fill to abandon" do
    assert PipelineHook.abandon_response_fills(nil) == :ok
    assert PipelineHook.abandon_response_fills(%{decisions: %{}}) == :ok

    # One that did goes on to the runner.
    assert PipelineHook.abandon_response_fills(%{decisions: %{{:choice, "a"} => 1}}) == :ok
  end

  defp get(client, port) do
    :ok =
      :gen_tcp.send(
        client,
        "GET http://127.0.0.1:#{port}/mocked HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
      )

    recv(client, "")
  end

  defp recv(client, acc) do
    {:ok, bytes} = :gen_tcp.recv(client, 0, 5_000)
    acc = acc <> bytes

    if String.ends_with?(acc, "\r\n\r\nupstream") or String.ends_with?(acc, "\r\n\r\nmocked"),
      do: acc,
      else: recv(client, acc)
  end

  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {port, spawn_link_in_tree(fn -> accept(listener) end)}
  end

  defp accept(listener) do
    case :gen_tcp.accept(listener, 10_000) do
      {:ok, socket} ->
        spawn_link_in_tree(fn -> answer(socket, "") end)
        accept(listener)

      _closed ->
        :ok
    end
  end

  defp answer(socket, acc) do
    if String.ends_with?(acc, "\r\n\r\n") do
      case :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nupstream") do
        :ok -> answer(socket, "")
        _closed -> :ok
      end
    else
      case :gen_tcp.recv(socket, 0, 10_000) do
        {:ok, bytes} -> answer(socket, acc <> bytes)
        _closed -> :ok
      end
    end
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 5_000)
    :gen_tcp.close(listener)
    {client, Task.async(fn -> H1PoolForwarder.handle_connection(inbound, opts) end)}
  end
end
