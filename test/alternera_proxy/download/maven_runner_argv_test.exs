defmodule AlterneraProxy.Download.MavenRunnerArgvTest do
  @moduledoc """
  Unit tests for the argv half of `AlterneraProxy.Download.MavenRunner` (037):
  the `docker run` invocation that executes Maven in a sidecar, built without
  executing it.

  Everything asserted here is a first-run failure mode discovered in
  specs/037-observatory-download-runs/research.md D2a–D2c: reaching the host's
  proxy from a sibling container, bind-mount sources under
  Docker-outside-of-Docker, and file ownership of the repository trees.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Download.MavenRunner

  describe "container_proxy_host/1" do
    test "a loopback proxy host becomes the docker host gateway" do
      # 127.0.0.1 inside a sibling container is that container, not the host,
      # so a run left un-rewritten dials nothing at all.
      assert MavenRunner.container_proxy_host("127.0.0.1") == "host.docker.internal"
      assert MavenRunner.container_proxy_host("localhost") == "host.docker.internal"
      assert MavenRunner.container_proxy_host("::1") == "host.docker.internal"
    end

    test "a routable proxy host is passed through untouched" do
      # A remote target (D4) is reachable from the container directly.
      assert MavenRunner.container_proxy_host("203.0.113.7") == "203.0.113.7"
      assert MavenRunner.container_proxy_host("proxy.example.com") == "proxy.example.com"
    end
  end

  describe "docker_args/1 — container hygiene" do
    setup do
      System.delete_env("HOST_PROJECT_DIR")
      :ok
    end

    test "runs the pinned image, removes the container, and drops root" do
      args = args(uid: "1000", gid: "1000")

      assert "run" in args
      assert "--rm" in args
      assert value_after(args, "--user") == "1000:1000"
      assert List.last(args) != nil
      assert Enum.any?(args, &String.starts_with?(&1, "maven:"))
    end

    test "gives Maven a writable home so a non-root user can run it" do
      # The official image writes to ~/.m2; with --user and no writable home
      # Maven aborts before it resolves anything.
      args = args([])

      assert Enum.any?(args, &(&1 == "MAVEN_CONFIG=/var/maven/.m2"))
      assert Enum.any?(args, &String.contains?(&1, "-Duser.home=/var/maven"))
      assert Enum.any?(args, &String.ends_with?(&1, ":/var/maven"))
    end

    test "mounts the repository, the work directory and points Maven at both" do
      args = args(repo_dir: "/app/download_test/tmp/direct-http1")

      assert Enum.any?(args, &String.ends_with?(&1, "direct-http1:/repo"))
      assert Enum.any?(args, &String.contains?(&1, "-Dmaven.repo.local=/repo"))
      assert value_after(args, "-s") == "/work/settings-direct-http1.xml"
      assert value_after(args, "-f") == "/work/pom.xml"
      assert "dependency:resolve" in args
    end

    test "runs quietly — a verbose Maven would print the proxy URL it uses" do
      assert "--quiet" in args([])
    end
  end

  describe "docker_args/1 — host gateway" do
    test "a loopback proxy on linux gets an explicit host-gateway mapping" do
      args = args(proxy_host: "127.0.0.1", os_type: {:unix, :linux})

      assert "--add-host=host.docker.internal:host-gateway" in args
    end

    test "a routable proxy host needs no gateway mapping" do
      args = args(proxy_host: "203.0.113.7", os_type: {:unix, :linux})

      refute Enum.any?(args, &String.starts_with?(&1, "--add-host"))
    end

    test "docker desktop resolves the gateway itself" do
      args = args(proxy_host: "127.0.0.1", os_type: {:unix, :darwin})

      refute Enum.any?(args, &String.starts_with?(&1, "--add-host"))
    end
  end

  describe "docker_args/1 — Docker-outside-of-Docker bind mounts" do
    test "mount sources are rewritten to the host's view of the project" do
      # Our /app is the host's checkout; a sibling container's daemon resolves
      # -v sources on the HOST filesystem, where /app does not exist and would
      # be silently created empty.
      System.put_env("HOST_PROJECT_DIR", "/home/deploy/alternera_proxy")
      on_exit(fn -> System.delete_env("HOST_PROJECT_DIR") end)

      args =
        args(repo_dir: "/app/download_test/tmp/proxy-http2", work_dir: "/app/download_test/tmp")

      assert "-v" in args

      assert Enum.any?(
               args,
               &(&1 == "/home/deploy/alternera_proxy/download_test/tmp/proxy-http2:/repo")
             )

      assert Enum.any?(args, &(&1 == "/home/deploy/alternera_proxy/download_test/tmp:/work:ro"))
      refute Enum.any?(args, &String.starts_with?(&1, "/app/"))
    end
  end

  describe "image/0 override" do
    test "MAVEN_IMAGE selects a different Maven image" do
      System.put_env("MAVEN_IMAGE", "maven:3.9-eclipse-temurin-17")
      on_exit(fn -> System.delete_env("MAVEN_IMAGE") end)

      assert "maven:3.9-eclipse-temurin-17" in args([])
    end
  end

  describe "docker_args/1 — trusting the interception CA" do
    setup do
      System.delete_env("HOST_PROJECT_DIR")
      :ok
    end

    test "without a CA the container runs Maven directly" do
      args = args(ca_file: nil)

      assert "mvn" in args
      refute Enum.any?(args, &String.contains?(&1, "keytool"))
      refute Enum.any?(args, &String.contains?(&1, "trustStore"))
    end

    test "with a CA the container trusts it before resolving anything" do
      # ⚠️ The proxy MITMs TLS, so every certificate Maven sees inside the
      # tunnel is minted by the tenant's CA. Without this the handshake dies
      # with certificate_unknown and Maven blames a missing plugin.
      args = args(ca_file: "proxy-ca-http1.pem")

      assert ["--entrypoint", "sh"] == Enum.take(args, -5) |> Enum.take(2)
      script = List.last(args)

      assert script =~ "keytool -importcert"
      assert script =~ "/work/proxy-ca-http1.pem"
      assert script =~ "-Djavax.net.ssl.trustStore=/tmp/truststore.p12"
      assert script =~ "exec mvn"
      assert script =~ "dependency:resolve"
    end

    test "the JDK's own trust store is extended, never replaced" do
      # A host the proxy passes through presents a REAL certificate; replacing
      # the trust store would break exactly those.
      script = List.last(args(ca_file: "ca.pem"))

      assert script =~ ~s(cp "$JAVA_HOME/lib/security/cacerts" /tmp/truststore.p12)
      assert script =~ "/tmp/truststore.p12"
    end

    test "the trust script still carries the run's own settings and repo" do
      script = List.last(args(ca_file: "ca.pem", settings_file: "settings-proxy-http2.xml"))

      assert script =~ "/work/settings-proxy-http2.xml"
      assert script =~ "-Dmaven.repo.local=/repo"
      assert script =~ "--quiet"
    end
  end

  defp args(overrides) do
    defaults = [
      repo_dir: "/tmp/download/direct-http1",
      work_dir: "/tmp/download",
      settings_file: "settings-direct-http1.xml",
      proxy_host: "127.0.0.1",
      uid: "1000",
      gid: "1000",
      os_type: {:unix, :linux}
    ]

    MavenRunner.docker_args(Keyword.merge(defaults, overrides))
  end

  defp value_after(args, flag) do
    case Enum.find_index(args, &(&1 == flag)) do
      nil -> nil
      index -> Enum.at(args, index + 1)
    end
  end
end
