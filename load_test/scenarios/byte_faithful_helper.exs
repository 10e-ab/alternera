# Shared helper for byte-faithful load-test scenarios (6–9).
# Loaded via Code.require_file/1 from each scenario script.

defmodule LoadTest.Scenarios.ByteFaithfulHelper do
  @moduledoc """
  Helpers for the byte-faithful load-test scenarios:

    - parse `--mode byte_faithful|parse_reserialize` from argv
    - `set_path_mode/1` (no-op since feature 024 retired the legacy path)
    - print Observatory-friendly run banner

  Tenant ID comes from `LOAD_TEST_TENANT_ID` (same convention as the other
  load-test scripts).
  """

  @doc """
  Parse argv. Returns `%{mode: :byte_faithful | :parse_reserialize, opts: keyword}`.
  """
  def parse_args(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        strict: [mode: :string, requests: :integer, concurrency: :integer, duration: :integer],
        aliases: [m: :mode, n: :requests, c: :concurrency, d: :duration]
      )

    mode =
      case opts[:mode] do
        "byte_faithful" -> :byte_faithful
        "parse_reserialize" -> :parse_reserialize
        nil -> raise "Missing --mode (byte_faithful | parse_reserialize)"
        other -> raise "Unknown --mode #{inspect(other)}"
      end

    %{mode: mode, opts: opts}
  end

  @doc """
  No-op since feature 024.

  The legacy parse-and-reserialize path and the `force_parse_reserialize`
  tenant column were retired (migration `20260515182154`). There is now a
  single streaming path, so "path mode" no longer means anything. This is
  kept as a logging no-op so existing scenario scripts that call it don't
  crash on the removed Ash attribute.
  """
  def set_path_mode(mode) do
    IO.puts("  Path mode requested: #{mode} (no-op — single streaming path since feature 024)")
    :ok
  end

  @doc """
  Banner line for Observatory log correlation.
  """
  def banner(scenario_id, scenario_name, mode) do
    run_id =
      System.get_env("LOAD_TEST_RUN_ID") ||
        ("lt_" <> (:crypto.strong_rand_bytes(6) |> Base.hex_encode32(case: :lower, padding: false)))

    IO.puts(String.duplicate("=", 70))
    IO.puts("Scenario #{scenario_id}: #{scenario_name}")
    IO.puts("Mode:      #{mode}")
    IO.puts("Run ID:    #{run_id}")
    IO.puts("Tenant:    #{System.get_env("LOAD_TEST_TENANT_ID") || "<unset>"}")
    IO.puts(String.duplicate("=", 70))
    run_id
  end

  @doc """
  Run a transfer under the proxy sampler and halt with the verdict.

  `fun` returns the transfer's own exit code. The proxy's memory is sampled
  every 250 ms while it runs and read once more a second after it ends. The
  run fails when the transfer failed, or when the proxy's binary memory grew
  past `LOAD_TEST_MAX_BINARY_GROWTH_MB` (default 32): the body in these
  scenarios is a hundred megabytes, so a proxy that held it instead of pushing
  back on the fast side lands far over that. When the proxy node cannot be
  sampled the transfer's code stands and the bound is reported as not judged.
  """
  def run_sampled(fun) do
    ceiling_mb = String.to_integer(System.get_env("LOAD_TEST_MAX_BINARY_GROWTH_MB", "32"))

    {code, summary} = LoadTest.ProxySampler.measure(fun, interval_ms: 250)
    Process.sleep(1_000)
    summary = LoadTest.ProxySampler.settle(summary)

    LoadTest.ProxySampler.print(summary)

    verdict =
      case summary && LoadTest.ProxySampler.violations(summary, max_binary_growth_mb: ceiling_mb) do
        nil ->
          IO.puts("Backpressure bound: NOT JUDGED (proxy node could not be sampled)")
          code

        [] ->
          IO.puts("Backpressure bound: PASS (binary growth ≤ #{ceiling_mb} MB)")
          code

        violations ->
          Enum.each(violations, &IO.puts("Backpressure bound: FAIL — #{&1}"))
          1
      end

    System.halt(verdict)
  end

  @doc """
  Standard `x-load-test-*` headers for proxy-side correlation.
  """
  def correlation_headers(run_id, scenario_id) do
    [
      {"x-load-test-run-id", run_id},
      {"x-load-test-scenario", to_string(scenario_id)}
    ]
  end

end
