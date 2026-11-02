defmodule AlterneraProxy.Testing.CompiledSpyInlineTest do
  @moduledoc """
  A compiled SPY match used to fall through to `fetch_test_by_id/3` — a full
  `Ash.read!` on every request — because the "can we serve this inline?" gate
  only accepted mocks. That single DB round trip was the whole cost of spy
  matching in compiled mode (~5.6ms against ~90µs for mocks).

  The spy path consumes only id/name/assertions/environment_id (see
  `Streaming.SpyInjection`, which rebuilds exactly that map from spy_info),
  and the compiler already baked all but environment_id.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.{TestMatcher, TestsCompiler}

  setup do
    {:ok, tenant: Ecto.UUID.generate()}
  end

  defp compiled_spy_data(tenant, attrs \\ %{}) do
    test =
      Map.merge(
        %{
          "id" => Ecto.UUID.generate(),
          "name" => "GET https://erp.local/supported-languages",
          "type" => "spy",
          "enabled" => true,
          "priority" => 100,
          "conditions" => [
            %{"type" => "path", "operator" => "equals", "pattern" => "/supported-languages"}
          ],
          "assertions" => %{"response" => %{"status_code" => 200}}
        },
        attrs
      )

    {:ok, result} = TestsCompiler.compile_tests(tenant, [test], version: 1, test_type: :spy)

    {:match, data, _info} =
      result.module_name.match_spy(
        "GET",
        "/supported-languages",
        "erp.local",
        %{},
        %{},
        nil,
        "https"
      )

    data
  end

  test "compiled spy data carries everything the spy path needs", %{tenant: tenant} do
    environment_id = Ecto.UUID.generate()
    data = compiled_spy_data(tenant, %{"environment_id" => environment_id})

    assert data.id
    assert data.name
    assert data.assertions == %{"response" => %{"status_code" => 200}}
    assert data.environment_id == environment_id
  end

  test "environment_id is baked as a KEY even when the test has none", %{tenant: tenant} do
    data = compiled_spy_data(tenant)

    # Presence of the key is what distinguishes a new module from an old one,
    # so it must be baked even when the value is nil.
    assert Map.has_key?(data, :environment_id)
    assert data.environment_id == nil
  end

  describe "servable_from_compiled_data?/1" do
    test "a compiled spy is served inline, skipping the DB fetch", %{tenant: tenant} do
      assert TestMatcher.servable_from_compiled_data?(compiled_spy_data(tenant))
    end

    test "a spy from a module compiled BEFORE environment_id was baked still fetches" do
      # Serving these inline would silently drop variable substitution in
      # their assertions, so they must keep taking the slow path.
      legacy = %{id: Ecto.UUID.generate(), type: :spy, assertions: %{}}

      refute TestMatcher.servable_from_compiled_data?(legacy)
    end

    test "a mock is served inline when it has an inline response" do
      assert TestMatcher.servable_from_compiled_data?(%{
               type: :mock,
               status_code: 200,
               response_storage_type: :inline_text,
               response_script: nil,
               concurrency_limit: nil,
               path_template: nil,
               assertions: %{}
             })

      refute TestMatcher.servable_from_compiled_data?(%{type: :mock})
    end

    test "a mock from a module compiled BEFORE the storage fields were baked still fetches" do
      # These modules bake only the inline body, so a file-backed mock would
      # be served as an empty 200. Missing KEY ⇒ take the slow path.
      refute TestMatcher.servable_from_compiled_data?(%{type: :mock, status_code: 200})
    end

    test "a mock from a module compiled BEFORE assertions were baked still fetches" do
      # Those modules carry no request assertions, so serving them inline
      # evaluated none — no failure recorded, and the tenant's global ignore
      # paths had nothing to apply to. Missing KEY ⇒ take the slow path.
      refute TestMatcher.servable_from_compiled_data?(%{
               type: :mock,
               status_code: 200,
               response_storage_type: :inline_text
             })
    end

    test "an unknown type is never served inline" do
      refute TestMatcher.servable_from_compiled_data?(%{type: :probe, assertions: %{}})
      refute TestMatcher.servable_from_compiled_data?(%{})
    end
  end
end
