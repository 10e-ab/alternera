defmodule Alternera.Telemetry.BodyMatchPassTwoTelemetryTest do
  @moduledoc """
  `Testing.BodyMatch.decide/3` matches a request with a body twice, on its
  head: once with body conditions assumed to match and once with them
  failing. The second lookup emits the
  `[:alternera, :hot_path, :test_matching]` event too, marked
  `pass: 2`, so the overhead it adds is counted and a double count per
  request is visible. Both lookups add up in the returned `lookup_us`,
  which the codecs record as `test_matching_time_us`.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.SettingsCache
  alias Alternera.Testing.{BodyMatch, Test, TestMatcher}

  @event [:alternera, :hot_path, :test_matching]

  setup do
    test_pid = self()
    handler_id = {:body_match_pass_two, System.unique_integer()}

    # The handler is global: it passes on only the events this test's own
    # processes emit, so the async tests running beside it do not reach it.
    :telemetry.attach(
      handler_id,
      @event,
      fn _event, measurements, metadata, _config ->
        if test_pid in Alternera.ScopedEnv.caller_chain(),
          do: send(test_pid, {:test_matching, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_matching_enabled: true}, authorize?: false)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp create_mock(tenant, name, conditions, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: conditions,
          status_code: 200,
          response_text_body: "mocked"
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  defp request(tenant, path) do
    %{
      method: "POST",
      url: "http://api.example.test#{path}",
      host: "api.example.test",
      path: path,
      port: 80,
      scheme: "http",
      headers: %{"host" => "api.example.test"},
      query_params: %{},
      client_ip: "127.0.0.1",
      tenant_id: tenant.id,
      body: <<>>
    }
  end

  defp events(acc \\ []) do
    receive do
      {:test_matching, measurements, metadata} -> events([{measurements, metadata} | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  test "the second pass emits the event with pass: 2", %{tenant: tenant} do
    create_mock(tenant, "body decides", %{
      "1" => %{
        "type" => "path",
        "pattern" => "/orders",
        "operator" => "equals",
        "enabled" => true
      },
      "2" => %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => "needle",
        "enabled" => true
      }
    })

    assert {:read_body, lookup_us, mode} =
             BodyMatch.decide(request(tenant, "/orders"), tenant.id, true)

    assert is_integer(lookup_us) and lookup_us >= 0
    assert mode in [:compiled, :interpreted]

    assert [{measurements, %{pass: 2, matched: false} = metadata}] = events()
    assert metadata.tenant_id == tenant.id
    assert is_integer(measurements.duration)
  end

  test "a head that misses on the first pass runs no second pass", %{tenant: tenant} do
    create_mock(tenant, "elsewhere", %{
      "1" => %{"type" => "path", "pattern" => "/other", "operator" => "equals", "enabled" => true}
    })

    assert {:head, _request, {:error, _miss}, lookup_us, mode} =
             BodyMatch.decide(request(tenant, "/orders"), tenant.id, true)

    assert is_integer(lookup_us)
    assert mode in [:compiled, :interpreted, :no_host_tests]

    assert [{_measurements, metadata}] = events()
    refute Map.has_key?(metadata, :pass)
  end

  test "a host no test names answers :no_host_tests", %{tenant: tenant} do
    create_mock(
      tenant,
      "other host",
      %{
        "1" => %{
          "type" => "path",
          "pattern" => "/orders",
          "operator" => "equals",
          "enabled" => true
        }
      },
      %{host_pattern: "elsewhere.test"}
    )

    assert {:head, _request, {:error, _miss}, _lookup_us, :no_host_tests} =
             BodyMatch.decide(request(tenant, "/orders"), tenant.id, false)

    # The second time the host no-match cache answers.
    assert {:head, _request, {:error, _miss}, _lookup_us, :no_host_tests} =
             BodyMatch.decide(request(tenant, "/orders"), tenant.id, false)
  end
end
