defmodule AlterneraProxy.Proxy.RewrittenBodiesTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.RewrittenBodies

  @tenant_id "9b0a6c1e-6f2e-4a52-9c39-7d4f3a1b2c3d"

  defp exchange(bodies), do: %{tenant_id: @tenant_id, rewritten_bodies: bodies}

  test "an inline body" do
    ex =
      exchange(%{
        "request" => %{"storage_type" => "inline_text", "text" => "after", "size" => 5}
      })

    assert RewrittenBodies.rewritten?(ex, :request)
    assert RewrittenBodies.read(ex, :request) == {:ok, "after", nil}
    assert RewrittenBodies.size(ex, :request) == 5
    assert RewrittenBodies.read(ex, :response) == :none
  end

  test "an exchange no pipeline rewrote" do
    refute RewrittenBodies.rewritten?(exchange(nil), :response)
    assert RewrittenBodies.read(exchange(nil), :response) == :none
  end

  test "a file inside the tenant's storage is read" do
    path =
      BodyStorage.generate_file_path(
        "rewritten-test-#{System.unique_integer([:positive])}",
        @tenant_id,
        "http://example.com/x",
        "application/json"
      )

    File.write!(path, ~s({"a":1}))
    on_exit(fn -> File.rm(path) end)

    ex =
      exchange(%{
        "response" => %{
          "storage_type" => "file",
          "file_path" => path,
          "content_type" => "application/json"
        }
      })

    assert RewrittenBodies.read(ex, :response) == {:ok, ~s({"a":1}), "application/json"}
  end

  test "a path outside the tenant's storage is refused" do
    ex = exchange(%{"request" => %{"storage_type" => "file", "file_path" => "/etc/hosts"}})
    assert RewrittenBodies.read(ex, :request) == {:error, :outside_storage}
  end

  test "a body that could not be stored says so" do
    ex = exchange(%{"request" => %{"storage_type" => "capture_failed", "size" => 3}})
    assert RewrittenBodies.read(ex, :request) == {:error, :capture_failed}
  end
end
