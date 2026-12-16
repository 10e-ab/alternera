defmodule Alternera.DeployDefaultsTest do
  @moduledoc """
  The files `docker-compose.prod.yml` ships with, read as the operator gets
  them. They are configuration, not code, so nothing else fails when one of
  them stops saying what the application relies on.
  """
  use ExUnit.Case, async: true

  alias Alternera.TrustedProxies

  @root Path.expand("../..", __DIR__)

  defp app_env do
    @root
    |> Path.join("deploy/app.env")
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&(String.starts_with?(&1, "#") or String.trim(&1) == ""))
    |> Map.new(fn line ->
      [key, value] = String.split(line, "=", parts: 2)
      {key, value}
    end)
  end

  defp caddyfile, do: File.read!(Path.join(@root, "deploy/Caddyfile"))

  describe "deploy/app.env behind the shipped Caddy" do
    # Caddy dials 127.0.0.1:4000 on the host's network, so it is the socket
    # peer of every web request. With no trusted proxy every visitor was
    # 127.0.0.1 to the sign-in throttle: twenty wrong passwords from anyone
    # blocked sign-in for everyone.
    test "the web port is on loopback and Caddy dials it there" do
      assert app_env()["WEB_BIND_ADDRESS"] == "127.0.0.1"
      assert caddyfile() =~ "reverse_proxy 127.0.0.1:4000"
    end

    test "Caddy is a trusted proxy, so each visitor keeps an address of their own" do
      trusted = TrustedProxies.parse_trusted_proxies(app_env()["WEB_TRUSTED_PROXIES"])
      caddy = {127, 0, 0, 1}

      assert TrustedProxies.resolve(caddy, ["203.0.113.7"], trusted) == {203, 0, 113, 7}
      assert TrustedProxies.resolve(caddy, ["198.51.100.9"], trusted) == {198, 51, 100, 9}
    end

    test "nothing but this host is trusted to report an address" do
      trusted = TrustedProxies.parse_trusted_proxies(app_env()["WEB_TRUSTED_PROXIES"])

      assert trusted != []

      for {address, _prefix} = block <- trusted do
        assert address in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}],
               "#{inspect(block)} is not this host"
      end

      # A caller that is not Caddy has its header ignored.
      assert TrustedProxies.resolve({198, 51, 100, 9}, ["203.0.113.7"], trusted) ==
               {198, 51, 100, 9}
    end
  end

  describe "deploy/Caddyfile" do
    # `tls internal { on_demand }` with nothing to ask issued and stored a
    # certificate for every name any client sent.
    test "asks the app before it issues a certificate during a handshake" do
      file = caddyfile()

      assert file =~ "on_demand\n"
      assert file =~ ~r/on_demand_tls \{\s+ask http:\/\/127\.0\.0\.1:4000\/on-demand-tls\s/

      assert Enum.any?(
               Phoenix.Router.routes(AlterneraWeb.Router),
               &(&1.verb == :get and &1.path == "/on-demand-tls")
             )
    end

    test "the global options come before everything else" do
      [first | _] =
        caddyfile()
        |> String.split("\n")
        |> Enum.reject(&(String.starts_with?(&1, "#") or String.trim(&1) == ""))

      assert first == "{"
    end
  end

  describe "third-party build inputs" do
    # The release workflow pushes the image operators run, with a registry
    # write token; a tag such as @v6 can be moved to other code. GitHub's
    # own actions/* are left on their tags.
    test "every third-party action is pinned to a commit" do
      for path <- Path.wildcard(Path.join(@root, ".github/workflows/*.yml")),
          line <- path |> File.read!() |> String.split("\n"),
          [_, action, ref] <- [Regex.run(~r/^\s*(?:-\s+)?uses:\s+([^@\s]+)@(\S+)/, line)],
          not String.starts_with?(action, ["actions/", "./"]) do
        assert ref =~ ~r/\A[0-9a-f]{40}\z/,
               "#{Path.basename(path)}: #{action}@#{ref} is not pinned to a commit"
      end
    end

    test "the Dockerfile checks the commit of each tool it clones by tag" do
      dockerfile = File.read!(Path.join(@root, "Dockerfile"))
      clones = Regex.scan(~r/git clone [^\n]*--branch/, dockerfile)

      assert length(clones) == 2
      assert dockerfile =~ ~r/ARG H2SPEC_COMMIT=[0-9a-f]{40}\n/
      assert dockerfile =~ ~r/ARG TESTSSL_COMMIT=[0-9a-f]{40}\n/
      assert dockerfile =~ ~S(test "$(git rev-parse HEAD\)" = "${H2SPEC_COMMIT}")
      assert dockerfile =~ ~S(test "$(git -C /src/testssl rev-parse HEAD\)" = "${TESTSSL_COMMIT}")
    end
  end
end
