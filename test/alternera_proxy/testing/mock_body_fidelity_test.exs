defmodule AlterneraProxy.Testing.MockBodyFidelityTest do
  @moduledoc """
  A mock replays its stored body as a real response, so anything that
  silently shortens or loses that body corrupts a consumer rather than
  erroring. Three such holes are covered here:

    * a mock must never be built from a TRUNCATED capture (it would replay a
      prefix as a complete 200);
    * a file-backed body must survive COMPILATION (the compiled module used
      to bake only the inline fields, so the mock answered 200 with nothing);
    * a mock's body file must be OWNED by the mock, not borrowed from the
      http_exchange that seeded it — exchange body files are deleted on the
      retention schedule.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Testing.AutoMockCreator
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecutor
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.Testing.TestsCompiler

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/big",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "truncated captures are refused" do
    test "create is refused and no mock is written", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          response_text_body: ~s({"value":[{"a":1},{"b":),
          response_body_size: 802_145,
          response_is_truncated: true
        })

      assert {:error, :truncated_response_body} =
               AutoMockCreator.create_test(exchange.id, "session-trunc", tenant.id)

      assert [] = Ash.read!(Test, authorize?: false, tenant: tenant.id)
    end

    test "update is refused and leaves the existing mock body intact", %{tenant: tenant} do
      good = create_exchange(tenant, %{response_text_body: ~s({"complete":true})})
      assert {:ok, mock} = AutoMockCreator.create_test(good.id, "session-upd", tenant.id)

      truncated =
        create_exchange(tenant, %{
          response_text_body: ~s({"complete":),
          response_body_size: 802_145,
          response_is_truncated: true
        })

      assert {:error, _} =
               AutoMockCreator.update_mock(truncated.id, "session-upd", tenant.id)

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({"complete":true})
    end

    test "a complete capture is still accepted", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          response_text_body: ~s({"complete":true}),
          response_is_truncated: false
        })

      assert {:ok, mock} = AutoMockCreator.create_test(exchange.id, "session-ok", tenant.id)
      assert mock.response_text_body == ~s({"complete":true})
    end
  end

  describe "file-backed mock bodies" do
    # Comfortably over BodyStorage.inline_threshold/0 so the Test resource
    # spills it to disk.
    defp large_body, do: String.duplicate(~s({"row":"payload"},), 8_000)

    test "an over-threshold body is spilled and served from the file", %{tenant: tenant} do
      body = large_body()
      assert byte_size(body) > BodyStorage.inline_threshold()

      mock = create_mock(tenant, %{response_text_body: body})

      assert mock.response_storage_type == :file
      assert is_binary(mock.response_body_file_path)
      assert File.read!(mock.response_body_file_path) == body
      assert mock.response_text_body == nil

      assert {:ok, {:stream_file, path, size}} = retrieve_body(mock)
      assert path == mock.response_body_file_path
      assert size == byte_size(body)
    end

    test "compiled mock data carries the storage fields so the file still serves",
         %{tenant: tenant} do
      body = large_body()
      mock = create_mock(tenant, %{response_text_body: body})

      compiled = compiled_mock_data(mock)

      # Without these the compiled path falls through to the inline
      # fallback and answers 200 with an empty body.
      assert compiled.response_storage_type == :file
      assert compiled.response_body_file_path == mock.response_body_file_path
      assert compiled.response_body_size == byte_size(body)

      assert TestMatcher.servable_from_compiled_data?(compiled)
      assert {:ok, {:stream_file, _, _}} = retrieve_body(compiled)
    end

    test "a mock module compiled before the storage fields existed is not served inline" do
      # Modules baked by an older compiler lack the KEY entirely — serving
      # them inline is what dropped file-backed bodies.
      stale = %{id: Ecto.UUID.generate(), type: :mock, status_code: 200}
      refute TestMatcher.servable_from_compiled_data?(stale)

      # A current module bakes the storage KEY, the response script KEY and
      # the assertions KEY; any one missing means an older compiler wrote it.
      fresh =
        stale
        |> Map.put(:response_storage_type, nil)
        |> Map.put(:response_script, nil)
        |> Map.put(:concurrency_limit, nil)
        |> Map.put(:path_template, nil)
        |> Map.put(:assertions, %{})

      assert TestMatcher.servable_from_compiled_data?(fresh)
    end
  end

  describe "mock body files are owned by the mock" do
    test "a foreign body file is copied into the mock's own storage", %{tenant: tenant} do
      body = large_body()

      # Stand in for an http_exchange body file: inside the storage root, but
      # under the partitioned tree that retention deletes.
      foreign =
        Path.join([
          BodyStorage.storage_root(),
          "tenants",
          tenant.id,
          "body_storage",
          "2026",
          "08",
          "21",
          "exchange_body.json"
        ])

      File.mkdir_p!(Path.dirname(foreign))
      File.write!(foreign, body)
      on_exit(fn -> File.rm_rf(Path.dirname(foreign)) end)

      mock = create_mock(tenant, %{response_body_file_path: foreign})

      refute mock.response_body_file_path == foreign
      assert mock.response_storage_type == :file
      assert mock.response_body_size == byte_size(body)
      assert File.read!(mock.response_body_file_path) == body

      # Retention wiping the exchange tree must not empty the mock.
      File.rm_rf!(Path.dirname(foreign))
      assert File.read!(mock.response_body_file_path) == body
    end

    test "a path already inside the mock's directory is left alone", %{tenant: tenant} do
      body = large_body()
      mock = create_mock(tenant, %{response_text_body: body})
      owned = mock.response_body_file_path

      {:ok, updated} =
        mock
        |> Ash.Changeset.for_update(:update, %{response_body_file_path: owned})
        |> Ash.update(authorize?: false, tenant: tenant.id)

      assert updated.response_body_file_path == owned
    end
  end

  defp create_mock(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      name: "mock #{System.unique_integer([:positive])}",
      type: :mock,
      status_code: 200,
      response_content_type: "application/json",
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    }

    Test
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp retrieve_body(test), do: TestExecutor.retrieve_response_body(test)

  defp compiled_mock_data(mock), do: TestsCompiler.build_inline_test_data(mock, :mock)
end
