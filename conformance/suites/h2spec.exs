# h2spec conformance suite — entry script for conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/h2spec.exs
#
# Everything interesting lives in ReactiveProxy.Conformance.H2specRunner
# (compiled, unit-tested); this file only maps the runner environment
# (TestWorker.build_runner_env/3 contract) onto its options.
#
# Environment:
#   API_BASE_URL / PHOENIX_HOST / PHOENIX_PORT   target dashboard (JSON:API)
#   TEST_API_KEY                                 system-test API key (tenant_admin)
#   TEST_TENANT_ID                               tenant the fixtures are created in
#   CONFORMANCE_REVERSE_TLS_PORT                 reverse TLS listener (default 8443)
#   CONFORMANCE_REPORTS_DIR                      default conformance/reports
#   H2SPEC                                       explicit h2spec binary (optional)
#   H2SPEC_SECTIONS                              e.g. "http2/6.5 hpack" (optional)
#   H2SPEC_CASE_TIMEOUT                          per-case seconds (default 3)
#
# Exit code: 0 when h2spec executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:ssl)
{:ok, _} = Application.ensure_all_started(:req)
{:ok, _} = Application.ensure_all_started(:bandit)

env = fn name, default -> System.get_env(name) || default end

api_key =
  case System.get_env("TEST_API_KEY") do
    key when is_binary(key) and key != "" ->
      key

    _ ->
      case File.read(".system_test_api_key") do
        {:ok, content} ->
          String.trim(content)

        {:error, _} ->
          IO.puts("ERROR: TEST_API_KEY not set and .system_test_api_key not found")
          System.halt(2)
      end
  end

tenant_id =
  case System.get_env("TEST_TENANT_ID") do
    id when is_binary(id) and id != "" ->
      id

    _ ->
      IO.puts("ERROR: TEST_TENANT_ID not set (the tenant the fixtures are created in)")
      System.halt(2)
  end

api_base_url =
  env.(
    "API_BASE_URL",
    "http://#{env.("PHOENIX_HOST", "127.0.0.1")}:#{env.("PHOENIX_PORT", "4000")}"
  )

opts = [
  api_base_url: api_base_url,
  api_key: api_key,
  tenant_id: tenant_id,
  reverse_tls_port: String.to_integer(env.("CONFORMANCE_REVERSE_TLS_PORT", "8443")),
  reports_dir: env.("CONFORMANCE_REPORTS_DIR", "conformance/reports"),
  h2spec: System.get_env("H2SPEC"),
  sections: env.("H2SPEC_SECTIONS", "") |> String.split(~r/[\s,]+/, trim: true),
  case_timeout_s: String.to_integer(env.("H2SPEC_CASE_TIMEOUT", "3")),
  log: &IO.puts/1
]

case ReactiveProxy.Conformance.H2specRunner.run(opts) do
  {:ok, report} ->
    IO.puts(
      "Result: #{report["passed"]}/#{report["total"]} passed, " <>
        "#{report["failed"]} failed, #{report["skipped"]} skipped"
    )

    System.halt(0)

  {:error, message} ->
    IO.puts("Result: h2spec could not run — #{message}")
    System.halt(2)
end
