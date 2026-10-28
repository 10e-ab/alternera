# Maven download verification (037) — entry script for
# download_test/run_download_test.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start download_test/run_download.exs --protocol http1
#
# Everything interesting lives in AlterneraProxy.Download.MavenRunner
# (compiled, unit-tested); this file only maps the runner environment
# (TestWorker.build_runner_env/3 contract) onto its options.
#
# Environment:
#   PROXY_HOST / PROXY_PORT      the proxy the proxied resolution goes through
#   API_BASE_URL / PHOENIX_*     target dashboard, for the test API
#   TEST_API_KEY                 the target's LOAD API key
#   LOAD_TEST_TENANT_ID          the tenant the run is attributed to
#   MAVEN_IMAGE                  override the Maven sidecar image (optional)
#   DOWNLOAD_RUN_ID              the Observatory run, for logs (optional)
#
# Exit code: 0 = every compared artifact matched, 1 = some differed,
# 3 = the comparison could not be performed. The report carries the detail;
# see specs/037-observatory-download-runs/contracts/runner_contract.md.

{:ok, _} = Application.ensure_all_started(:ssl)
{:ok, _} = Application.ensure_all_started(:req)

alias AlterneraProxy.Download.MavenRunner

protocol =
  case System.argv() do
    ["--protocol", protocol | _] -> protocol
    [protocol | _] -> protocol
    [] -> System.get_env("DOWNLOAD_PROTOCOL", "http1")
  end

unless AlterneraProxy.Download.protocol?(protocol) do
  IO.puts("ERROR: --protocol must be one of #{Enum.join(AlterneraProxy.Download.protocols(), ", ")}")
  System.halt(2)
end

case MavenRunner.run(protocol, project_root: File.cwd!()) do
  {:ok, %{"result" => "pass"}} ->
    IO.puts("PASSED: #{protocol}")
    System.halt(0)

  {:ok, _report} ->
    IO.puts("FAILED: #{protocol}")
    System.halt(1)

  {:error, message} ->
    IO.puts("ERROR: #{protocol} — #{message}")
    System.halt(3)
end
