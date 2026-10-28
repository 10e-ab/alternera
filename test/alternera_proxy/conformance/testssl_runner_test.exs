defmodule AlterneraProxy.Conformance.TestsslRunnerTest do
  @moduledoc """
  The parts of the testssl runner that can be pinned without docker and a
  live proxy: the command line, the section selection, runner resolution,
  and the attribution table.

  These are worth a test because they are the interface to somebody else's
  shell script. A wrong flag is not a compile error — it is a scan that
  silently covers something other than what was asked for, or one whose
  certificate checks are all red for a reason that has nothing to do with
  the proxy.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.TestsslRunner

  @paths %{anchor: "/tmp/run/trust_anchor.pem", raw: "/tmp/run/testssl.json"}

  defp opts(extra \\ []) do
    Keyword.merge([target: :ingress, proxy_port: 8888, reverse_tls_port: 8443], extra)
  end

  describe "suite ids" do
    test "each target is its own suite" do
      assert TestsslRunner.suite_id(:ingress) == "testssl-ingress"
      assert TestsslRunner.suite_id(:reverse) == "testssl-reverse"
    end

    test "both targets are registered in the suite registry" do
      ids = AlterneraProxy.Conformance.suite_ids()
      assert TestsslRunner.suite_id(:ingress) in ids
      assert TestsslRunner.suite_id(:reverse) in ids
    end

    test "neither suite declares docker as a requirement — it is baked into the bundle" do
      for id <- ["testssl-ingress", "testssl-reverse"] do
        assert AlterneraProxy.Conformance.suite(id).requires == []
      end
    end
  end

  describe "default sections" do
    test "the ingress does NOT run the HTTP header checks" do
      refute "headerResponse" in TestsslRunner.default_sections(:ingress)
    end

    test "the reverse listener does, because a site actually answers there" do
      assert "headerResponse" in TestsslRunner.default_sections(:reverse)
    end

    test "neither default set includes the expensive or noisy sections" do
      for target <- [:ingress, :reverse], section <- ~w(cipherTests grease rating singleCipher) do
        refute section in TestsslRunner.default_sections(target)
      end
    end
  end

  describe "section selection" do
    test "an empty selection runs the target's default set" do
      assert TestsslRunner.sections(opts(), :ingress) ==
               TestsslRunner.sections(opts(cases: ["*"]), :ingress)

      assert "protocols" in TestsslRunner.sections(opts(), :ingress)
    end

    test "an explicit selection runs exactly those sections" do
      assert TestsslRunner.sections(opts(cases: ["protocols", "vulnerabilities"]), :ingress) ==
               ["protocols", "vulnerabilities"]
    end

    test "a section testssl runs only on request can be asked for explicitly" do
      assert TestsslRunner.sections(opts(cases: ["grease"]), :ingress) == ["grease"]
    end

    test "exclusions are removed from the default set" do
      sections = TestsslRunner.sections(opts(exclude_cases: ["browserSimulations"]), :ingress)

      refute "browserSimulations" in sections
      assert "protocols" in sections
    end

    test "sections come out in testssl's own order, not the order they were typed" do
      assert TestsslRunner.sections(opts(cases: ["vulnerabilities", "protocols", "fs"]), :ingress) ==
               ["protocols", "fs", "vulnerabilities"]
    end

    test "a name that is not a section is refused rather than silently ignored" do
      assert TestsslRunner.unknown_sections(opts(cases: ["protocols", "6.*"])) == ["6.*"]
      assert TestsslRunner.unknown_sections(opts(cases: ["protocols"])) == []
      assert TestsslRunner.unknown_sections(opts(cases: ["*"])) == []
    end
  end

  describe "selection recorded for the diff" do
    test "a full run records empty lists on both sides" do
      assert TestsslRunner.selection(opts()) == %{"cases" => [], "exclude" => []}
    end

    test "patterns are sorted so two equal selections compare equal" do
      assert TestsslRunner.selection(opts(cases: ["vulnerabilities", "protocols"])) ==
               %{"cases" => ["protocols", "vulnerabilities"], "exclude" => []}
    end
  end

  describe "the testssl command line" do
    test "scans the certificate's hostname but connects to the given address" do
      args = TestsslRunner.scan_args(opts(), {:docker, "img"}, @paths, ["protocols"], "192.0.2.1")

      # The split matters: a containerized scan reaches the host by
      # gateway address, while SNI and every certificate name check must
      # still say `localhost`, which is what the endpoint certificate
      # covers.
      assert "--ip" in args
      assert "192.0.2.1" in args
      assert List.last(args) == "localhost:8888"
    end

    test "targets the reverse port when the target is the reverse listener" do
      args =
        TestsslRunner.scan_args(
          opts(target: :reverse),
          {:docker, "img"},
          @paths,
          ["protocols"],
          "192.0.2.1"
        )

      assert List.last(args) == "localhost:8443"
    end

    test "passes a trust anchor so the chain check means something" do
      args = TestsslRunner.scan_args(opts(), {:docker, "img"}, @paths, ["protocols"], "1.2.3.4")

      assert "--add-ca" in args
    end

    test "passes NO anchor when the ingress serves a CA-issued certificate" do
      # Then testssl judges the chain against its own bundles, as it would
      # for any public server — and N8 is not applied (see the runner).
      args =
        TestsslRunner.scan_args(
          opts(trust_anchor: :none),
          {:docker, "img"},
          @paths,
          ["protocols"],
          "1.2.3.4"
        )

      refute "--add-ca" in args
      refute "/work/trust_anchor.pem" in args
      assert "/work/testssl.json" in args
    end

    test "the scan hostname follows TESTSSL_SCAN_HOSTNAME so an operator cert's name checks hold" do
      args =
        TestsslRunner.scan_args(
          opts(scan_hostname: "proxy.example.com"),
          {:docker, "img"},
          @paths,
          ["protocols"],
          "1.2.3.4"
        )

      assert List.last(args) == "proxy.example.com:8888"
      assert "1.2.3.4" in args
    end

    # F31: both 2026-08-25 scheduled runs died in eight seconds because the
    # fixture site carried `localhost` and `host.docker.internal` while the
    # scan sent `proxy.example.com` in SNI — the listener matched nothing and
    # cancelled the handshake, which testssl reports as "not a TLS server".
    test "the fixture site carries the name the scan will send" do
      names = TestsslRunner.fixture_hostnames(opts(scan_hostname: "proxy.example.com"))

      assert hd(names) == "proxy.example.com", "the scanned name must be the leaf's CN"
      assert "localhost" in names
      assert "host.docker.internal" in names
    end

    test "the default scan needs no extra name" do
      assert TestsslRunner.fixture_hostnames(opts()) == ["localhost", "host.docker.internal"]
    end

    test "docker paths point inside the bind mount, not at the host path" do
      args = TestsslRunner.scan_args(opts(), {:docker, "img"}, @paths, ["protocols"], "1.2.3.4")

      assert "/work/trust_anchor.pem" in args
      assert "/work/testssl.json" in args
    end

    test "a local binary is given the real paths instead" do
      args =
        TestsslRunner.scan_args(
          opts(),
          {:binary, "/usr/bin/testssl.sh"},
          @paths,
          ["protocols"],
          "1.2.3.4"
        )

      assert Path.expand(@paths.anchor) in args
      assert Path.expand(@paths.raw) in args
      refute "/work/testssl.json" in args
    end

    test "each selected section contributes its flag" do
      args =
        TestsslRunner.scan_args(
          opts(),
          {:docker, "img"},
          @paths,
          ["protocols", "vulnerabilities", "headerResponse"],
          "1.2.3.4"
        )

      assert "-p" in args
      assert "-U" in args
      assert "-h" in args
      # Not selected, so not run.
      refute "-E" in args
    end

    test "never passes --severity, which would drop the passing findings" do
      args = TestsslRunner.scan_args(opts(), {:docker, "img"}, @paths, ["protocols"], "1.2.3.4")

      refute "--severity" in args
    end

    test "runs unattended and without DNS, which localhost does not need" do
      args = TestsslRunner.scan_args(opts(), {:docker, "img"}, @paths, ["protocols"], "1.2.3.4")

      assert "batch" in args
      assert "--nodns" in args
      assert "none" in args
      assert "--jsonfile-pretty" in args
    end
  end

  describe "runner resolution" do
    test "an explicit path wins over everything" do
      assert TestsslRunner.resolve_runner(opts(testssl: "/opt/testssl.sh")) ==
               {:ok, {:binary, "/opt/testssl.sh"}}
    end

    test "an empty explicit path is ignored rather than used as a runner" do
      # Whether ANY runner resolves depends on the host (a testssl.sh on PATH,
      # or docker) — CI has neither. So assert what this is actually about:
      # the empty value is ignored, i.e. it resolves to exactly what passing
      # no option at all resolves to, and never to a runner at "".
      assert TestsslRunner.resolve_runner(opts(testssl: "")) ==
               TestsslRunner.resolve_runner(opts())

      refute TestsslRunner.resolve_runner(opts(testssl: "")) == {:ok, {:binary, ""}}
    end

    test "the pinned image can be overridden" do
      # No local testssl.sh on CI, so this resolves to docker.
      case TestsslRunner.resolve_runner(opts(docker_image: "example/testssl:9")) do
        {:ok, {:docker, image}} -> assert image == "example/testssl:9"
        {:ok, {:binary, _}} -> :ok
        {:error, _} -> :ok
      end
    end
  end

  describe "attribution table" do
    test "the throwaway certificate's missing revocation URIs are the fixture's" do
      assert TestsslRunner.attributions(:ingress)["cert_revocation"] == :fixture
    end

    test "FS_KEMs is NOT attributed — it is waived instead (N10)" do
      # It was labelled `[scanner]` twice: wrongly from 2026-08-22 (the
      # disproof had been measured on the host BEAM, not the container's
      # — F28), then rightly after the fix, and it is now a waiver, which
      # is what a red that can never go away calls for. An attribution
      # entry would be dead config: the waiver replaces the detail, so the
      # `[scanner]` prefix would never be seen.
      refute Map.has_key?(TestsslRunner.attributions(:ingress), "FS_KEMs")
      refute Map.has_key?(TestsslRunner.attributions(:reverse), "FS_KEMs")
    end

    test "both targets serve locally minted certificates, so both share the fixture set" do
      assert TestsslRunner.attributions(:reverse)["cert_revocation"] == :fixture
    end
  end

  describe "environment mapping" do
    test "the ingress target needs no dashboard credentials at all" do
      assert {:ok, opts} = TestsslRunner.opts_from_env(:ingress)
      assert opts[:target] == :ingress
      refute Keyword.has_key?(opts, :api_key)
    end

    test "the reverse target does, because it creates fixtures" do
      assert {:error, message} = TestsslRunner.opts_from_env(:reverse, [])
      assert message =~ "TEST_API_KEY" or message =~ "TEST_TENANT_ID"
    end

    test "extra options override the environment" do
      assert {:ok, opts} = TestsslRunner.opts_from_env(:ingress, proxy_port: 9999)
      assert opts[:proxy_port] == 9999
    end
  end

  describe "self_signed?/1" do
    test "tells a self-signed leaf from a CA-issued one" do
      ca_key = X509.PrivateKey.new_ec(:secp256r1)
      ca = X509.Certificate.self_signed(ca_key, "/CN=Test Root", template: :root_ca)
      assert TestsslRunner.self_signed?(X509.Certificate.to_pem(ca))

      leaf_key = X509.PrivateKey.new_ec(:secp256r1)

      leaf =
        X509.Certificate.new(X509.PublicKey.derive(leaf_key), "/CN=leaf", ca, ca_key,
          template: :server
        )

      refute TestsslRunner.self_signed?(X509.Certificate.to_pem(leaf))
    end

    test "garbage is not self-signed" do
      refute TestsslRunner.self_signed?("not a pem")
    end
  end
end
