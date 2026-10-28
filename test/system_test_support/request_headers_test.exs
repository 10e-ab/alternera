defmodule AlterneraProxy.SystemTest.RequestHeadersTest do
  @moduledoc """
  Unit tests for the shared system-test request-header helper. The module
  itself lives under `system_test/support/` and is normally loaded at
  system-test startup via `Code.require_file`; we load it here so the
  regular `mix test` suite can exercise its logic in isolation.

  Focus: the `test_context_headers/0` path that reads ExUnit's per-test
  `Process.set_label/1` value — this is the mechanism that would silently
  regress if ExUnit changed how it labels test processes, so pinning the
  expected shape with a test is valuable.
  """

  use ExUnit.Case, async: true

  # The module under test is loaded dynamically in setup_all via
  # Code.require_file, so the compiler won't find it at compile time.
  @compile {:no_warn_undefined, AlterneraProxy.SystemTest.RequestHeaders}

  alias AlterneraProxy.SystemTest.RequestHeaders

  @headers_file "system_test/support/test_request_headers.ex"

  setup_all do
    # Load the module from its source since it lives outside the normal
    # compilation path. Code.require_file is idempotent per file.
    Code.require_file(@headers_file)
    :ok
  end

  describe "headers/0 — test context from ExUnit process label" do
    test "emits x-test-name, x-test-module and x-test-file from the current test" do
      headers = RequestHeaders.headers() |> Map.new()

      # Name is ExUnit's test atom, stringified. Test names are the
      # function atoms ExUnit generates, which contain the description.
      assert is_binary(headers["x-test-name"])

      assert headers["x-test-name"] =~
               "emits x-test-name, x-test-module and x-test-file"

      # Module is the inspected form of the test module.
      assert headers["x-test-module"] ==
               "AlterneraProxy.SystemTest.RequestHeadersTest"

      # File is resolved from module_info(:compile)[:source].
      assert is_binary(headers["x-test-file"])
      assert String.ends_with?(headers["x-test-file"], "request_headers_test.exs")
    end

    test "does NOT emit x-test-run-id when SYSTEM_TEST_RUN_ID is unset" do
      System.delete_env("SYSTEM_TEST_RUN_ID")
      headers = RequestHeaders.headers() |> Map.new()
      refute Map.has_key?(headers, "x-test-run-id")
    end

    test "emits x-test-run-id when SYSTEM_TEST_RUN_ID is set" do
      System.put_env("SYSTEM_TEST_RUN_ID", "abc-123")

      on_exit(fn -> System.delete_env("SYSTEM_TEST_RUN_ID") end)

      headers = RequestHeaders.headers() |> Map.new()
      assert headers["x-test-run-id"] == "abc-123"
    end
  end

  describe "headers/0 — falls back gracefully outside a test process" do
    test "returns [] when the caller process has no ExUnit label" do
      # Spawn a bare process with no ExUnit label. It should produce no
      # test-context headers — env-var driven ones still come through,
      # but the three test-identity headers should be absent.
      parent = self()
      ref = make_ref()

      spawn(fn ->
        send(parent, {ref, RequestHeaders.headers()})
      end)

      headers =
        receive do
          {^ref, h} -> Map.new(h)
        after
          1_000 -> flunk("spawned process did not respond")
        end

      refute Map.has_key?(headers, "x-test-name")
      refute Map.has_key?(headers, "x-test-module")
      refute Map.has_key?(headers, "x-test-file")
    end
  end
end
