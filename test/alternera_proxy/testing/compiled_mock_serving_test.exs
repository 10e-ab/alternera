defmodule AlterneraProxy.Testing.CompiledMockServingTest do
  @moduledoc """
  A COMPILED mock with inline response data is served straight from the
  module's baked map — `TestMatcher.find_matching_test/2` returns it without
  loading the Ash record (that is the point of inlining). That map has only
  the response fields the compiler bakes in: no :conditions, no
  :inserted_at, no :created_from_request_id.

  `:response_storage_type` IS baked (with its file path and size): a mock
  whose body spilled to disk has no inline body at all, so a module without
  those fields served an empty 200. Its presence doubles as the version
  marker `TestMatcher.servable_from_compiled_data?/1` keys on.

  Serving code must therefore not use dot access on those keys. It did, and
  a compiled mock crashed the forwarder with

      ** (KeyError) key :response_storage_type not found in: %{...}

  These tests drive the real compiler output rather than a hand-written map,
  so the fixture cannot drift from what modules actually bake.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.{TestExecutor, TestsCompiler}

  # A fresh tenant per test: the compiled module name is derived from
  # tenant + version, so a shared id would make these async tests redefine
  # each other's module mid-run (an intermittent failure, not a real one).
  setup do
    {:ok, tenant: Ecto.UUID.generate()}
  end

  # The inline data a compiled module returns for a matching request.
  defp compiled_mock_data(tenant, attrs \\ %{}) do
    test =
      Map.merge(
        %{
          "id" => Ecto.UUID.generate(),
          "name" => "GET https://translation.googleapis.com/language/translate/v2/languages",
          "type" => "mock",
          "enabled" => true,
          "priority" => 100,
          "conditions" => [
            %{"type" => "path", "operator" => "equals", "pattern" => "/languages"}
          ],
          "status_code" => 200,
          "response_headers" => %{"content-type" => "application/json; charset=UTF-8"},
          "response_text_body" => ~s({"data":{"languages":[]}}),
          "response_content_type" => "application/json; charset=UTF-8"
        },
        attrs
      )

    {:ok, result} =
      TestsCompiler.compile_tests(tenant, [test], version: 1, test_type: :mock)

    {:match, data, _info} =
      result.module_name.match_mock("GET", "/languages", "example.com", %{}, %{}, nil, "https")

    data
  end

  test "the baked map really lacks the keys the serving code used to demand", %{tenant: tenant} do
    data = compiled_mock_data(tenant)

    refute Map.has_key?(data, :conditions)
    refute Map.has_key?(data, :inserted_at)
    refute Map.has_key?(data, :created_from_request_id)
  end

  test "the baked map carries the body-storage fields", %{tenant: tenant} do
    data = compiled_mock_data(tenant)

    # Present even for an inline mock (value nil here) — the KEY is what
    # tells a module compiled after this fix from one compiled before.
    assert Map.has_key?(data, :response_storage_type)
    assert Map.has_key?(data, :response_body_file_path)
    assert Map.has_key?(data, :response_body_size)
  end

  test "the baked map carries the serve-time coding and serves it when accepted", %{
    tenant: tenant
  } do
    data = compiled_mock_data(tenant, %{"response_content_encoding" => "gzip"})

    assert data.response_content_encoding == "gzip"

    request = %{headers: %{"accept-encoding" => "gzip"}}
    assert {:ok, response} = TestExecutor.execute_mock(data, request, tenant)
    assert response.headers["content-encoding"] == "gzip"
    assert :zlib.gunzip(response.body) == ~s({"data":{"languages":[]}})

    # A module compiled without the field serves as stored.
    plain = compiled_mock_data(tenant)
    assert plain.response_content_encoding == nil
    assert {:ok, response} = TestExecutor.execute_mock(plain, request, tenant)
    assert response.body == ~s({"data":{"languages":[]}})
  end

  test "a compiled mock serves its inline body without raising", %{tenant: tenant} do
    data = compiled_mock_data(tenant)

    assert {:ok, response} = TestExecutor.execute_mock(data, %{}, tenant)

    assert response.status_code == 200
    assert response.body == ~s({"data":{"languages":[]}})
    assert response.headers["content-type"] == "application/json; charset=UTF-8"
    assert response.metadata.test_id == data.id
    assert response.metadata.test_name == data.name
  end

  test "a compiled mock with a response delay serves and reports the slept time",
       %{tenant: tenant} do
    data = compiled_mock_data(tenant, %{"response_delay_ms" => 5})

    assert data.response_delay_ms == 5

    assert {:ok, response} = TestExecutor.execute_mock(data, %{}, tenant)
    assert response.body == ~s({"data":{"languages":[]}})

    # The sleep is measured so it can be excluded from execution time
    assert response.metadata.response_delay_us >= 5_000
  end

  test "a binary-bodied compiled mock falls back to the binary body", %{tenant: tenant} do
    data =
      compiled_mock_data(tenant, %{
        "response_text_body" => nil,
        "response_binary_body" => "binary-payload"
      })

    assert {:ok, response} = TestExecutor.execute_mock(data, %{}, tenant)
    assert response.body == "binary-payload"
  end

  test "an empty-bodied compiled mock serves an empty body rather than raising",
       %{tenant: tenant} do
    data = compiled_mock_data(tenant, %{"response_text_body" => nil})

    assert {:ok, response} = TestExecutor.execute_mock(data, %{}, tenant)
    assert response.body == ""
  end
end
