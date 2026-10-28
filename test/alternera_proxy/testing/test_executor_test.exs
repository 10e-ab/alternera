defmodule AlterneraProxy.Testing.TestExecutorTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{Test, TestExecutor}

  setup do
    {:ok, tenant: create_tenant()}
  end

  describe "get_test_response/2 — serving a mock whose storage type is unstamped" do
    test "serves the inline body even when response_storage_type is nil", %{tenant: tenant} do
      body = ~s({"name":"Alice","age":30})

      {:ok, mock} =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "GET https://api.example.com/x",
          type: :mock,
          status_code: 200,
          response_text_body: body,
          response_headers: %{"content-type" => "application/json"}
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      # Reproduce a streaming/bridge-recorded mock: body stored inline, but the
      # storage type left unstamped. The :create action defaults it to
      # :inline_text, so force it nil exactly as an auto-mock UPDATE from a
      # nil-storage exchange did (the :update action keeps an explicit nil
      # instead of re-deriving it from the body).
      {:ok, mock} =
        mock
        |> Ash.Changeset.for_update(:update, %{response_storage_type: nil})
        |> Ash.update(authorize?: false, tenant: tenant.id)

      assert is_nil(mock.response_storage_type)
      assert mock.response_text_body == body

      # Regression: previously returned an EMPTY body because retrieve_response_body/1
      # keyed only on the (nil) storage type and ignored response_text_body.
      assert {:ok, response} = TestExecutor.get_test_response(mock.id, tenant.id)
      assert response.body == body
    end

    test "still serves a normally-stamped :inline_text mock", %{tenant: tenant} do
      body = ~s({"ok":true})

      {:ok, mock} =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "GET https://api.example.com/y",
          type: :mock,
          status_code: 200,
          response_text_body: body,
          response_headers: %{"content-type" => "application/json"}
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      assert mock.response_storage_type == :inline_text
      assert {:ok, response} = TestExecutor.get_test_response(mock.id, tenant.id)
      assert response.body == body
    end
  end

  describe "execute_mock/4 — serve-time re-compression" do
    @plain ~s({"name":"Alice","age":30})

    defp create_encoded_mock(tenant, encoding, attrs \\ %{}) do
      Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "GET https://api.example.com/compressed",
            type: :mock,
            status_code: 200,
            response_text_body: @plain,
            response_headers: %{"content-type" => "application/json"},
            response_content_encoding: encoding
          },
          attrs
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp request_accepting(value), do: %{headers: %{"Accept-Encoding" => value}}

    test "compresses with the remembered coding when the client accepts it", %{tenant: tenant} do
      mock = create_encoded_mock(tenant, "gzip")

      assert {:ok, response} =
               TestExecutor.execute_mock(mock, request_accepting("gzip, deflate, br"), tenant.id)

      assert response.headers["content-encoding"] == "gzip"
      assert :zlib.gunzip(response.body) == @plain
      assert response.headers["content-type"] == "application/json"
    end

    test "every serve-time coding round-trips", %{tenant: tenant} do
      # The vocabulary itself, not a copy of it — a coding added to
      # `Compression.serve_time_encodings/0` is covered here without an edit.
      for encoding <- AlterneraProxy.Compression.serve_time_encodings() do
        mock = create_encoded_mock(tenant, encoding)

        assert {:ok, response} =
                 TestExecutor.execute_mock(mock, request_accepting(encoding), tenant.id)

        assert response.headers["content-encoding"] == encoding

        assert {:ok, @plain} =
                 AlterneraProxy.Compression.decompress_capped(response.body, encoding, 1_000_000)
      end
    end

    test "serves identity when the client accepts a different coding only", %{tenant: tenant} do
      mock = create_encoded_mock(tenant, "gzip")

      assert {:ok, response} = TestExecutor.execute_mock(mock, request_accepting("br"), tenant.id)

      assert response.body == @plain
      refute Map.has_key?(response.headers, "content-encoding")
    end

    test "serves identity when the request carries no Accept-Encoding", %{tenant: tenant} do
      mock = create_encoded_mock(tenant, "gzip")

      assert {:ok, response} = TestExecutor.execute_mock(mock, %{headers: %{}}, tenant.id)
      assert response.body == @plain
      refute Map.has_key?(response.headers, "content-encoding")

      # The by-id path (no request at all) is identity too.
      assert {:ok, response} = TestExecutor.get_test_response(mock.id, tenant.id)
      assert response.body == @plain
    end

    test "a mock without a remembered coding is served as stored", %{tenant: tenant} do
      mock = create_encoded_mock(tenant, nil)

      assert {:ok, response} =
               TestExecutor.execute_mock(mock, request_accepting("gzip"), tenant.id)

      assert response.body == @plain
      refute Map.has_key?(response.headers, "content-encoding")
    end

    test "a stale content-encoding header on the mock is replaced, not duplicated", %{
      tenant: tenant
    } do
      mock =
        create_encoded_mock(tenant, "gzip", %{
          response_headers: %{"Content-Encoding" => "identity", "content-type" => "text/plain"}
        })

      assert {:ok, response} =
               TestExecutor.execute_mock(mock, request_accepting("gzip"), tenant.id)

      encoding_headers =
        Enum.filter(response.headers, fn {k, _} -> String.downcase(k) == "content-encoding" end)

      assert encoding_headers == [{"content-encoding", "gzip"}]
    end

    test "negotiate picks the client's preferred coding", %{tenant: tenant} do
      mock = create_encoded_mock(tenant, "negotiate")

      assert {:ok, response} =
               TestExecutor.execute_mock(mock, request_accepting("br"), tenant.id)

      assert response.headers["content-encoding"] == "br"

      assert {:ok, @plain} =
               AlterneraProxy.Compression.decompress_capped(response.body, "br", 1_000_000)

      assert {:ok, response} =
               TestExecutor.execute_mock(mock, request_accepting("gzip;q=0.5, zstd"), tenant.id)

      assert response.headers["content-encoding"] == "zstd"

      assert {:ok, @plain} =
               AlterneraProxy.Compression.decompress_capped(response.body, "zstd", 1_000_000)
    end

    test "negotiate ties go to gzip, and no acceptable coding means identity", %{tenant: tenant} do
      mock = create_encoded_mock(tenant, "negotiate")

      assert {:ok, response} =
               TestExecutor.execute_mock(
                 mock,
                 request_accepting("br, zstd, gzip, deflate"),
                 tenant.id
               )

      assert response.headers["content-encoding"] == "gzip"

      for request <- [request_accepting("identity"), %{headers: %{}}, %{}] do
        assert {:ok, response} = TestExecutor.execute_mock(mock, request, tenant.id)
        assert response.body == @plain
        refute Map.has_key?(response.headers, "content-encoding")
      end
    end

    test "the resource refuses a coding the executor cannot produce", %{tenant: tenant} do
      assert_raise Ash.Error.Invalid, fn -> create_encoded_mock(tenant, "compress") end
    end

    test "a stored content-length describes the plaintext and is dropped with the body it framed",
         %{tenant: tenant} do
      # The H1 door re-synthesizes framing, but the H2 door forwards mock
      # headers as authored — a plaintext length on a compressed body is a
      # malformed H2 response.
      mock =
        create_encoded_mock(tenant, "gzip", %{
          response_headers: %{
            "Content-Length" => Integer.to_string(byte_size(@plain)),
            "content-type" => "application/json"
          }
        })

      assert {:ok, response} =
               TestExecutor.execute_mock(mock, request_accepting("gzip"), tenant.id)

      assert response.headers["content-encoding"] == "gzip"
      refute Enum.any?(response.headers, fn {k, _} -> String.downcase(k) == "content-length" end)
      assert response.headers["content-type"] == "application/json"
    end

    test "the compressed body is computed once per test version and coding", %{tenant: tenant} do
      alias AlterneraProxy.Testing.MockCompressionCache

      mock = create_encoded_mock(tenant, "gzip")
      key = MockCompressionCache.key(mock, "gzip")
      assert :miss = MockCompressionCache.fetch(key)

      assert {:ok, first} = TestExecutor.execute_mock(mock, request_accepting("gzip"), tenant.id)
      assert {:hit, cached} = MockCompressionCache.fetch(key)
      assert cached == first.body

      assert {:ok, second} = TestExecutor.execute_mock(mock, request_accepting("gzip"), tenant.id)
      assert second.body == first.body

      # An edit moves `updated_at`, so the stale bytes are never served again.
      {:ok, edited} =
        Ash.update(mock, %{response_text_body: ~s({"name":"Bob"})}, authorize?: false)

      assert MockCompressionCache.key(edited, "gzip") != key

      assert {:ok, response} =
               TestExecutor.execute_mock(edited, request_accepting("gzip"), tenant.id)

      assert :zlib.gunzip(response.body) == ~s({"name":"Bob"})
    end

    test "get_test_response/3 negotiates on the request the caller passes", %{tenant: tenant} do
      # The mocked-CONNECT island resolves the mock by id and used to pass no
      # request at all, so a remembered coding was silently ignored there.
      mock = create_encoded_mock(tenant, "gzip")

      assert {:ok, response} =
               TestExecutor.get_test_response(mock.id, tenant.id, request_accepting("gzip"))

      assert response.headers["content-encoding"] == "gzip"
      assert :zlib.gunzip(response.body) == @plain
    end
  end
end
