defmodule ReactiveProxy.Observatory do
  @moduledoc """
  Ash domain for the Test Observatory - continuous test monitoring and benchmarking.

  Also exposes the runner-bundle helpers (027): where the system/load test
  suites live (`runner_root/0`), whether a runnable bundle is present
  (`runner_available?/0`), and the bundle's build metadata
  (`runner_manifest/0`). In a dev checkout the source tree itself is the
  runner; in a release the Dockerfile bakes a pre-built bundle (default
  `/app/runner`) whose `RUNNER_MANIFEST` file marks it usable.
  """
  use Ash.Domain,
    otp_app: :reactive_proxy,
    extensions: [AshJsonApi.Domain]

  resources do
    resource ReactiveProxy.Observatory.TestRun
    resource ReactiveProxy.Observatory.TestResult
    resource ReactiveProxy.Observatory.PerformanceMetric
    resource ReactiveProxy.Observatory.Target
    resource ReactiveProxy.Observatory.Schedule
  end

  @manifest_file "RUNNER_MANIFEST"

  # Single source of truth for the load-test protocol list (027) — consumed
  # by TestWorker, the Observatory LiveView, and the MCP tools, which had
  # drifted apart when each kept its own copy.
  @default_load_test_protocols ~w(http https http2 http2c http1_http2 http2_http1 https1_https2 https2_https1 websocket websocket_tls http_passthrough https_passthrough)

  # Secure forward-proxy ingress variants (029): the same traffic as `http`,
  # reached over TLS / TLS + client certificate on the proxy port. They are
  # selectable but NOT part of the default sweep, because they only run
  # against a target whose proxy port actually terminates TLS — including
  # them by default would fail every run on a target without secure ingress
  # configured. Pick them explicitly (`protocols:` arg, OBSERVATORY_PROTOCOLS,
  # or the LiveView's protocol picker) when comparing ingress cost.
  @secure_ingress_protocols ~w(tls_proxy_http mtls_proxy_http mtls_proxy_https_passthrough mtls_proxy_https mtls_proxy_https2)

  @doc """
  All selectable load-test protocols, in display order.

  This is the *validation* list: `TestWorker` filters any explicitly
  requested protocol against it, so a protocol missing here cannot be run
  even when named directly.
  """
  def protocols, do: @default_load_test_protocols ++ @secure_ingress_protocols

  @doc """
  Protocols a run uses when it does not name any — i.e. the default sweep.

  Deliberately narrower than `protocols/0`: see `@secure_ingress_protocols`.
  """
  def default_protocols, do: @default_load_test_protocols

  @doc """
  Root directory the runner scripts are spawned from.

  Configured via `:observatory_runner_root` (set in `config/runtime.exs` for
  releases, or `OBSERVATORY_RUNNER_ROOT`); falls back to the current working
  directory, which is correct for a dev checkout.
  """
  def runner_root do
    Application.get_env(:reactive_proxy, :observatory_runner_root) || File.cwd!()
  end

  @doc """
  True when test runs can actually execute on this deployment.

  A bundled runner advertises itself with a `RUNNER_MANIFEST` file; a dev
  checkout counts as available when the `system_test/` tree is present.
  """
  def runner_available? do
    root = runner_root()

    File.regular?(Path.join(root, @manifest_file)) or
      File.dir?(Path.join(root, "system_test"))
  end

  @doc """
  Parsed `RUNNER_MANIFEST` metadata, or `nil` when no manifest exists (dev
  checkout or slim image). Keys: `"runner_version"`, `"git_sha"`,
  `"git_branch"`, `"built_at"`, `"mix_env"` — all strings.
  """
  def runner_manifest do
    path = Path.join(runner_root(), @manifest_file)

    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case String.split(line, "=", parts: 2) do
            [key, value] -> [{String.trim(key), String.trim(value)}]
            _ -> []
          end
        end)
        |> Map.new()

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        require Logger
        Logger.error("Observatory: failed to read runner manifest #{path}: #{inspect(reason)}")
        nil
    end
  end

  @doc """
  MIX_ENV the runner bundle was built with (`"dev"` unless a manifest says
  otherwise) — passed to the runner scripts instead of a hardcoded value.
  """
  def runner_mix_env do
    case runner_manifest() do
      %{"mix_env" => env} when env != "" -> env
      _ -> "dev"
    end
  end
end
