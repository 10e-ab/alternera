defmodule AlterneraProxy.SystemTest.RequestHeaders do
  @moduledoc """
  Shared HTTP header generation for system-test request helpers.

  Centralises the headers attached to every outgoing test request:

    * `x-test-tenant-id` — when the `TEST_TENANT_ID` env var is set (used by
      remote test runs).
    * `x-test-run-id` — when the `SYSTEM_TEST_RUN_ID` env var is set
      (Observatory's system-test runner injects its `TestRun.id` here).
    * `x-test-name` / `x-test-module` / `x-test-file` — derived from
      ExUnit's per-test process label (set inside the test process by
      `ExUnit.Runner` as `Process.set_label({test.case, test.name})`) plus
      `module_info(:compile)[:source]`. Works for every test with no
      per-file wiring required.

  Both `system_test_helper.ex` and `protocol_request_helper.ex` delegate
  to `headers/0` so the set stays consistent across helpers.
  """

  @test_tenant_id System.get_env("TEST_TENANT_ID")

  @spec headers() :: [{String.t(), String.t()}]
  def headers do
    tenant_headers() ++ run_id_headers() ++ test_context_headers()
  end

  defp tenant_headers do
    if @test_tenant_id, do: [{"x-test-tenant-id", @test_tenant_id}], else: []
  end

  defp run_id_headers do
    case System.get_env("SYSTEM_TEST_RUN_ID") do
      v when is_binary(v) and v != "" -> [{"x-test-run-id", v}]
      _ -> []
    end
  end

  defp test_context_headers do
    case :proc_lib.get_label(self()) do
      {module, name} when is_atom(module) and is_atom(name) ->
        [
          {"x-test-name", sanitize_header_value(to_string(name))},
          {"x-test-module", sanitize_header_value(inspect(module))},
          {"x-test-file", sanitize_header_value(module_source(module))}
        ]
        |> Enum.reject(fn {_k, v} -> v == "" end)

      _ ->
        []
    end
  end

  # HTTP header values must be VCHAR / SP / HTAB (RFC 7230 §3.2). ExUnit
  # test descriptions often contain Unicode (e.g. `→`), which Mint rejects.
  # Translate common arrows to ASCII and drop anything else outside the
  # permitted range.
  defp sanitize_header_value(value) do
    value
    |> String.replace("→", "->")
    |> String.replace("←", "<-")
    |> String.replace("⇒", "=>")
    |> String.replace("⇐", "<=")
    |> String.replace("…", "...")
    |> :binary.bin_to_list()
    |> Enum.filter(fn b -> b == 0x09 or (b >= 0x20 and b <= 0x7E) end)
    |> List.to_string()
  end

  # Cache the source path of each test module per BEAM run. Uses one
  # persistent_term entry per module (rather than a shared map) so concurrent
  # writes for different modules can never clobber each other's entries.
  # Two writers for the same module just produce identical values.
  defp module_source(module) do
    key = {__MODULE__, :source, module}

    case :persistent_term.get(key, :undefined) do
      :undefined ->
        source = lookup_module_source(module)
        :persistent_term.put(key, source)
        source

      source ->
        source
    end
  end

  defp lookup_module_source(module) do
    module.module_info(:compile)[:source] |> to_string()
  rescue
    _ -> ""
  end
end
