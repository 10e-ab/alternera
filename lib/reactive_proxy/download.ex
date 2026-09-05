defmodule ReactiveProxy.Download do
  @moduledoc """
  Maven large-file download verification (037) — the Observatory's fourth run
  type.

  A download run resolves a large, real dependency tree twice: once straight
  from Maven Central, once through the proxy, then SHA-256 compares every
  artifact. A perfect match is evidence the proxy forwarded every byte of a
  large transfer faithfully; a mismatch names the artifact.

  It is deliberately NOT a conformance suite. A conformance case is somebody
  else's assertion about a protocol and a red one is a finding to triage; a
  hash mismatch here is a defect in our forwarding, full stop. Hence the
  separate run type, the per-artifact failure rows, and a verdict rather than
  a matrix.

  ## Layout

    * `download_test/run_download_test.sh` — the runner entry point the
      Observatory `TestWorker` spawns and an operator can run by hand (same
      contract as the system-test and conformance runners: streams output,
      writes a JSON report, ends with the exit sentinel).
    * `download_test/run_download.exs` — thin `mix run` shim.
    * `ReactiveProxy.Download.MavenRunner` — orchestration: mint the run's
      credential, configure the tenant, run Maven twice in a sidecar, verify,
      write the report, restore the tenant.
    * `ReactiveProxy.Download.Settings` — pure: the two `settings.xml`
      documents.
    * `ReactiveProxy.Download.Verifier` — pure: hashing, exclusions, the
      comparison and the report shape.

  ## Prerequisites

  Maven runs in a docker sidecar rather than on the host: the proxy's own
  image carries neither `mvn` nor a JDK, and baking them in costs ~300 MB for
  a suite that runs occasionally. `docker` is therefore a hard prerequisite,
  checked before a run touches any tenant setting.
  """

  alias ReactiveProxy.Download.Verifier
  alias ReactiveProxy.Observatory.TestRun

  @protocols ["http1", "http2"]

  # The image both halves of the comparison run in. Both halves use the SAME
  # image so the direct and proxied baselines differ only by the proxy.
  @default_image "maven:3-eclipse-temurin-21"

  @suite_dir "download_test"

  @artifact_set "org.jruby:jruby-complete:9.4.5.0"

  @doc "The protocols a download run can exercise, in display order."
  @spec protocols() :: [String.t()]
  def protocols, do: @protocols

  @doc "True when `protocol` names a leg this suite runs."
  @spec protocol?(term()) :: boolean()
  def protocol?(protocol), do: protocol in @protocols

  @doc """
  The tenant protocol setting a run's leg needs.

  `http1` maps to `https`, not `http`: Maven Central is HTTPS-only, so the
  HTTP/1.1 leg is HTTP/1.1 *over TLS*. A cleartext-only tenant refuses the TLS
  inbound, records zero exchanges and fails the run — a bug this mapping
  exists to prevent.
  """
  @spec tenant_protocol(String.t()) :: String.t()
  def tenant_protocol("http1"), do: "https"
  def tenant_protocol("http2"), do: "http2"

  @doc "The docker image Maven runs in; `MAVEN_IMAGE` overrides it."
  @spec image() :: String.t()
  def image, do: System.get_env("MAVEN_IMAGE") || @default_image

  @doc "The dependency set under test, for the report."
  @spec artifact_set() :: String.t()
  def artifact_set, do: @artifact_set

  @doc "Where the suite lives under `project_root`."
  @spec suite_dir(Path.t()) :: Path.t()
  def suite_dir(project_root), do: Path.join(project_root, @suite_dir)

  @doc "Where reports are written and where the worker looks for them."
  @spec reports_dir(Path.t()) :: Path.t()
  def reports_dir(project_root), do: Path.join([project_root, @suite_dir, "reports"])

  @doc """
  Filename prefix for a protocol's reports.

  The worker finds a run's report by directory + this prefix + an mtime after
  the run started, so the prefix must stay stable and must not collide between
  protocols.
  """
  @spec report_prefix(String.t()) :: String.t()
  def report_prefix(protocol), do: "download_#{protocol}_"

  @doc "Report filename for a protocol at a given time."
  @spec report_filename(String.t(), DateTime.t()) :: String.t()
  def report_filename(protocol, %DateTime{} = at) do
    report_prefix(protocol) <> Calendar.strftime(at, "%Y%m%d_%H%M%S") <> ".json"
  end

  @doc "Excluded Maven bookkeeping files, for docs and the report."
  @spec excluded_patterns() :: [String.t()]
  def excluded_patterns, do: Verifier.excluded_patterns()

  @doc "True when this deployment has a `docker` CLI to run the sidecar with."
  @spec docker_available?() :: boolean()
  def docker_available?, do: System.find_executable("docker") != nil

  @doc "True when the runner bundle at `project_root` carries the suite."
  @spec suite_available?(Path.t()) :: boolean()
  def suite_available?(project_root) do
    File.regular?(Path.join([project_root, @suite_dir, "run_download_test.sh"]))
  end

  @doc "True when a download run can execute here at all."
  @spec prerequisites_met?(Path.t()) :: boolean()
  def prerequisites_met?(project_root) do
    docker_available?() and suite_available?(project_root)
  end

  @doc """
  Why a download run cannot execute here, or `nil` when it can.

  Named separately from the boolean so the refusal an operator sees points at
  the thing to fix rather than "unavailable".
  """
  @spec unavailable_reason(Path.t()) :: String.t() | nil
  def unavailable_reason(project_root) do
    cond do
      not suite_available?(project_root) ->
        "Download suite (#{@suite_dir}/run_download_test.sh) not present in the runner bundle"

      not docker_available?() ->
        "Download runs need docker: Maven runs in the #{@default_image} sidecar"

      true ->
        nil
    end
  end

  @doc """
  Why a download run must not start right now, or `nil` when it may.

  Two runs are in the way, for different reasons:

    * another download run — the suite owns ~600 MB of scratch per protocol
      and one tenant's protocol settings;
    * a live LOAD run — it drives the same tenant, and this run's credential
      mint ROTATES that tenant's minted identities, pulling the credential out
      from under a load run mid-flight.

  There is deliberately no reciprocal guard on the load side: changing when a
  load run may start would change load-run behaviour. The residual race — a
  load run starting mid-download — costs one re-runnable download run.
  """
  @spec start_refusal() :: String.t() | nil
  def start_refusal do
    cond do
      TestRun.has_active_run?(:download) ->
        "A download run is already running"

      TestRun.has_active_run?(:load) ->
        "A load test is running: a download run resets the same tenant's settings " <>
          "and rotates its minted credential"

      true ->
        nil
    end
  end
end
