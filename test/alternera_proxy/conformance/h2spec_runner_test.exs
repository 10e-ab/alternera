defmodule AlterneraProxy.Conformance.H2specRunnerTest do
  @moduledoc """
  The runner's decisions, without docker or a live proxy: the environment
  mapping, the two doors' arguments, the split horizon that makes the
  forward door reachable at all, and the preflight's translation of one
  h2c exchange into an operator's next action.

  `run/1` itself is covered by running it — see the baselines in
  `docs/CONFORMANCE_TESTING.md`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.H2specRunner, as: Runner
  alias AlterneraProxy.Conformance.Http11ProbeRunner

  @tenant "b2512db0-3bef-42ec-a13f-02925c297063"

  defp opts(extra \\ []) do
    Keyword.merge(
      [
        listener: :reverse,
        api_base_url: "http://127.0.0.1:4000",
        api_key: "key",
        tenant_id: @tenant,
        reverse_tls_port: 8443,
        proxy_host: "127.0.0.1",
        proxy_port: 8888,
        h2spec_port: 18_081,
        relay_bind: "",
        source_ip: "127.0.0.3",
        origin_ip: "127.0.0.5",
        sections: [],
        case_timeout_s: 3
      ],
      extra
    )
  end

  describe "the suite pair" do
    test "each door has its own registered suite" do
      assert Runner.suite_id(:reverse) == "h2spec-reverse"
      assert Runner.suite_id(:forward) == "h2spec-forward"
      assert Enum.sort(Runner.listeners()) == [:forward, :reverse]

      for listener <- Runner.listeners() do
        suite = AlterneraProxy.Conformance.suite(Runner.suite_id(listener))
        assert suite, "#{Runner.suite_id(listener)} is not registered"
        assert File.regular?(suite.script), "#{suite.script} does not exist"
      end
    end

    test "the forward suite declares docker, because it cannot use the native binary" do
      assert AlterneraProxy.Conformance.suite("h2spec-forward").requires == [:docker]
      # The reverse suite keeps both runners, so it declares nothing.
      assert AlterneraProxy.Conformance.suite("h2spec-reverse").requires == []
    end

    test "each door has its own port" do
      assert Runner.target_port(opts(listener: :reverse)) == 8443
      assert Runner.target_port(opts(listener: :forward)) == 18_081
    end

    test "the forward name is the probe suite's, so one /etc/hosts line serves both" do
      assert Runner.target_name() == "http11probe"

      assert Runner.target_name() ==
               Http11ProbeRunner.target_name()

      assert Runner.target_name(opts(target_name: "h2-alt")) == "h2-alt"
    end
  end

  describe "opts_from_env/2" do
    setup do
      vars = ~w(TEST_TENANT_ID TEST_API_KEY H2SPEC H2SPEC_PORT H2SPEC_SECTIONS
                H2SPEC_CASE_TIMEOUT CONFORMANCE_CASES CONFORMANCE_REVERSE_TLS_PORT)

      previous = Map.new(vars, &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(previous, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end)

      Enum.each(vars, &System.delete_env/1)
      System.put_env("TEST_API_KEY", "from-env")
      :ok
    end

    test "refuses without a tenant, because every fixture is created in one" do
      assert {:error, message} = Runner.opts_from_env(:reverse)
      assert message =~ "TEST_TENANT_ID not set"
    end

    test "maps the environment and defaults the rest" do
      System.put_env("TEST_TENANT_ID", @tenant)
      System.put_env("H2SPEC_PORT", "19999")
      System.put_env("CONFORMANCE_CASES", "http2/6.5 hpack")

      assert {:ok, opts} = Runner.opts_from_env(:forward)
      assert opts[:listener] == :forward
      assert opts[:tenant_id] == @tenant
      assert opts[:api_key] == "from-env"
      assert opts[:h2spec_port] == 19_999
      assert opts[:sections] == ["http2/6.5", "hpack"]
      assert opts[:source_ip] == "127.0.0.3"
      assert opts[:origin_ip] == "127.0.0.5"
      assert opts[:target_name] == "http11probe"
      assert opts[:proxy_port] == 8888
      assert opts[:reverse_tls_port] == 8443
      assert opts[:case_timeout_s] == 3
    end

    test "H2SPEC_SECTIONS still works, because it is what the shell runner has always set" do
      System.put_env("TEST_TENANT_ID", @tenant)
      System.put_env("H2SPEC_SECTIONS", "generic")

      assert {:ok, opts} = Runner.opts_from_env(:reverse)
      assert opts[:sections] == ["generic"]
    end

    test "CONFORMANCE_CASES wins when both are set" do
      System.put_env("TEST_TENANT_ID", @tenant)
      System.put_env("H2SPEC_SECTIONS", "generic")
      System.put_env("CONFORMANCE_CASES", "hpack")

      assert {:ok, opts} = Runner.opts_from_env(:reverse)
      assert opts[:sections] == ["hpack"]
    end

    test "a bare keyword list still means the reverse door" do
      System.put_env("TEST_TENANT_ID", @tenant)

      assert {:ok, opts} = Runner.opts_from_env(log: &IO.puts/1)
      assert opts[:listener] == :reverse
    end
  end

  describe "resolve_runner/2" do
    test "an explicit binary is taken at its word for the reverse door" do
      assert {:ok, {:binary, "/usr/local/bin/h2spec"}} =
               Runner.resolve_runner("/usr/local/bin/h2spec", :reverse)
    end

    # h2spec has ONE host flag, which is both the connect address and the
    # `:authority` it sends. The forward topology needs that name to
    # resolve to the relay for h2spec and to the origin for the proxy, so a
    # native binary would measure the ORIGIN and call it the proxy.
    test "the forward door refuses the native binary, and says why" do
      assert {:error, message} = Runner.resolve_runner("/usr/local/bin/h2spec", :forward)
      assert message =~ "native h2spec cannot target the forward door"
      assert message =~ ":authority"
      assert message =~ "docker"
      assert message =~ "Unset H2SPEC"
    end
  end

  describe "arguments" do
    test "the reverse door runs over TLS with -tk; the forward door does not" do
      reverse = Runner.h2spec_args(opts(listener: :reverse), "host.docker.internal", "/r/x.xml")
      assert "-tk" in reverse
      assert ["-h", "host.docker.internal", "-p", "8443"] -- reverse == []

      forward = Runner.h2spec_args(opts(listener: :forward), "http11probe", "/r/x.xml")
      refute "-tk" in forward
      assert ["-h", "http11probe", "-p", "18081"] -- forward == []
    end

    test "strict, the per-case timeout and the JUnit path are on both" do
      for listener <- [:reverse, :forward] do
        args = Runner.h2spec_args(opts(listener: listener, case_timeout_s: 7), "h", "/r/x.xml")
        assert "--strict" in args
        assert ["-o", "7"] -- args == []
        assert ["-j", "/r/x.xml"] -- args == []
      end
    end

    test "sections are positional and come last, which is how h2spec selects" do
      args =
        Runner.h2spec_args(
          opts(listener: :forward, sections: ["http2/6.5", "hpack"]),
          "http11probe",
          "/r/x.xml"
        )

      assert Enum.take(args, -2) == ["http2/6.5", "hpack"]
    end

    test "the container is told one name, and it points at the gateway" do
      args =
        Runner.docker_args(
          opts(listener: :forward),
          "summerwind/h2spec",
          "192.168.65.254",
          "/reports"
        )

      assert "--add-host" in args
      assert "http11probe:192.168.65.254" in args
      assert ["-v", "/reports:/reports"] -- args == []
      assert Enum.take(args, 2) == ["run", "--rm"]
      # The image is the last thing before h2spec's own arguments.
      assert List.last(args) == "summerwind/h2spec"
    end

    test "a renamed target reaches the container under the new name" do
      args =
        Runner.docker_args(
          opts(listener: :forward, target_name: "h2-alt"),
          "summerwind/h2spec",
          "192.168.65.254",
          "/reports"
        )

      assert "h2-alt:192.168.65.254" in args
      assert Runner.h2spec_args(opts(listener: :forward, target_name: "h2-alt"), "h2-alt", "/x")
    end

    test "the reverse door adds no --add-host off Linux" do
      args =
        Runner.docker_args(opts(listener: :reverse), "summerwind/h2spec", nil, "/reports")

      case :os.type() do
        {:unix, :linux} -> assert "--add-host=host.docker.internal:host-gateway" in args
        _ -> refute Enum.any?(args, &String.starts_with?(&1, "--add-host"))
      end
    end
  end

  describe "the split horizon" do
    test "the relay binds loopback off Linux and the gateway on it" do
      bind = Runner.relay_bind(opts(), "172.17.0.1")

      case :os.type() do
        {:unix, :linux} ->
          # A wildcard bind would collide with the origin, which holds the
          # SAME port on another address.
          assert bind == "172.17.0.1"

        _ ->
          assert bind == "127.0.0.1"
      end

      assert Runner.relay_bind(opts(relay_bind: "10.0.0.1"), "172.17.0.1") == "10.0.0.1"
    end

    test "the forward port is not the proxy port, so the relay cannot be the target" do
      {:ok, opts} =
        with_env(%{"TEST_API_KEY" => "k", "TEST_TENANT_ID" => @tenant}, fn ->
          Runner.opts_from_env(:forward)
        end)

      refute opts[:h2spec_port] == opts[:proxy_port]
      # One above the probe's 18080, so the two forward suites can run back
      # to back without waiting for each other's TIME_WAIT.
      assert opts[:h2spec_port] == 18_081
    end

    defp with_env(vars, fun) do
      previous = Map.new(Map.keys(vars), &{&1, System.get_env(&1)})
      Enum.each(vars, fn {k, v} -> System.put_env(k, v) end)

      try do
        fun.()
      after
        Enum.each(previous, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end
    end
  end

  describe "classify_preflight/4" do
    defp forward(extra \\ []), do: opts([listener: :forward] ++ extra)

    defp hint(outcome, answered \\ 1, extra \\ []) do
      {:error, message} = Runner.classify_preflight(forward(extra), outcome, answered)
      message
    end

    test "our own origin answering 200 is the only pass" do
      assert Runner.classify_preflight(forward(), {:ok, %{status: 200, headers: []}}, 1) == :ok
    end

    test "a 200 the origin never saw is called out, because it would grade an interceptor" do
      message = hint({:ok, %{status: 200, headers: []}}, 0)
      assert message =~ "something other than our origin"
      assert message =~ "http11probe"
      assert message =~ "intercepts"
    end

    test "a door that hangs up without a byte points at the IP-bound proxy user" do
      message = hint({:error, :closed_before_ack})
      assert message =~ "closed the connection without sending anything"
      assert message =~ "setup_tenants.exs"
      assert message =~ "127.0.0.3"
    end

    test "GOAWAY(HTTP_1_1_REQUIRED) points at the tenant's inbound protocols" do
      message = hint({:error, {:goaway_before_ack, 0x0B}})
      assert message =~ "HTTP_1_1_REQUIRED"
      assert message =~ "h2c"
      assert message =~ "allowed_inbound_protocols"
    end

    test "another GOAWAY before the handshake is reported by code, not guessed at" do
      message = hint({:error, {:goaway_before_ack, 0x01}})
      assert message =~ "GOAWAY(0x1)"
      assert message =~ "refused the connection rather than the request"
    end

    # The gate that stops F13 coming back: without the ACK h2spec sends no
    # HEADERS at all, and all 147 cases would be timeouts.
    test "a missing SETTINGS ACK is named as the finding it is" do
      message = hint({:error, :no_settings_ack})
      assert message =~ "never ACKed our SETTINGS"
      assert message =~ "F13"
      assert message =~ "H2SPEC_FORWARD_PLAN.md"
    end

    test "nothing listening blames the relay this run just started" do
      message = hint({:error, {:connect, :econnrefused}})
      assert message =~ "127.0.0.1:18081"
      assert message =~ "econnrefused"
      assert message =~ "relay"
    end

    test "a 407 points at the proxy user and the alias" do
      message = hint({:ok, %{status: 407, headers: []}})
      assert message =~ "407"
      assert message =~ "setup_tenants.exs"
      assert message =~ "ifconfig lo0 alias 127.0.0.3"
    end

    test "a 429 says to wait rather than to reconfigure" do
      message = hint({:ok, %{status: 429, headers: []}})
      assert message =~ "rate-limited"
      assert message =~ "wait 60s"
    end

    test "a stream reset and a late GOAWAY are told apart from a refused connection" do
      assert hint({:error, {:rst_stream, 0x02}}) =~ "reset the stream (0x2)"
      assert hint({:error, {:goaway, 0x01}}) =~ "GOAWAY(0x1) to a plain `GET /`"

      assert hint({:error, {:closed_before_response, :closed}}) =~
               "the break is between it and the origin"
    end

    # A routing failure has two possible causes, and naming both when only
    # one applies sends an operator to edit a file that is already right.
    # Pinned with names whose resolution is fixed everywhere: `localhost`
    # always resolves to 127.0.0.1, `.invalid` never resolves (RFC 2606).
    test "a 502 with the name resolving right blames the SSRF allowlist alone" do
      message =
        hint({:ok, %{status: 502, headers: []}}, 0,
          target_name: "localhost",
          origin_ip: "127.0.0.1"
        )

      assert message =~ "RESOLVES correctly"
      assert message =~ "SSRF allowlist"
      assert message =~ "/etc/hosts is fine"
      refute message =~ "to /etc/hosts"
    end

    test "a 502 with the name resolving elsewhere blames /etc/hosts and warns about the loop" do
      message =
        hint({:ok, %{status: 502, headers: []}}, 0,
          target_name: "localhost",
          origin_ip: "127.0.0.5"
        )

      assert message =~ "resolves to 127.0.0.1 here"
      assert message =~ "127.0.0.5 localhost"
      assert message =~ "RELAY"
    end

    test "a 502 with the name not resolving names both prerequisites" do
      message =
        hint({:ok, %{status: 502, headers: []}}, 0, target_name: "no-such-host-h2spec.invalid")

      assert message =~ "does not resolve here"
      assert message =~ "127.0.0.5 no-such-host-h2spec.invalid"
      assert message =~ "SSRF"
      assert message =~ "restart"
    end

    test "every failure names the suite it came from" do
      assert hint({:error, :no_settings_ack}) =~ "[h2spec-forward] preflight failed"
    end
  end

  describe "selection/1" do
    test "h2spec selects by section and has no exclusion flag" do
      assert Runner.selection(opts()) == %{"cases" => [], "exclude" => []}

      assert Runner.selection(opts(sections: ["http2/6.5"])) ==
               %{"cases" => ["http2/6.5"], "exclude" => []}
    end
  end

  describe "reverse_baseline/1" do
    setup do
      dir = Path.join(System.tmp_dir!(), "h2spec-baseline-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    defp write_report(dir, stamp, attrs, case_count \\ 1) do
      name = "conformance_h2spec-reverse_#{stamp}.json"

      cases = Enum.map(1..case_count, &%{"id" => "http2/6.5/#{&1}"})
      report = Map.merge(%{"status" => "completed", "cases" => cases}, attrs)

      File.write!(Path.join(dir, name), Jason.encode!(report))
      Path.join(dir, name)
    end

    test "nothing to compare against is not an error", %{dir: dir} do
      assert Runner.reverse_baseline(dir) == :none
      assert Runner.reverse_baseline(Path.join(dir, "missing")) == :none
    end

    test "a full run beats a newer section run", %{dir: dir} do
      full =
        write_report(dir, "20260823_090000", %{"selection" => %{"cases" => [], "exclude" => []}})

      write_report(
        dir,
        "20260823_100000",
        %{"selection" => %{"cases" => ["generic"], "exclude" => []}},
        44
      )

      assert {:ok, ^full, _report} = Runner.reverse_baseline(dir)
    end

    test "a run that could not execute is not a baseline", %{dir: dir} do
      write_report(dir, "20260823_100000", %{"status" => "error", "cases" => []})
      good = write_report(dir, "20260823_090000", %{})

      assert {:ok, ^good, _} = Runner.reverse_baseline(dir)
    end

    test "the forward suite's own reports are never mistaken for the baseline", %{dir: dir} do
      File.write!(
        Path.join(dir, "conformance_h2spec-forward_20260823_110000.json"),
        Jason.encode!(%{"status" => "completed", "cases" => [%{"id" => "http2/6.5/1"}]})
      )

      assert Runner.reverse_baseline(dir) == :none
    end

    test "the newest of two equal runs wins", %{dir: dir} do
      write_report(dir, "20260823_090000", %{})
      newer = write_report(dir, "20260823_100000", %{})

      assert {:ok, ^newer, _} = Runner.reverse_baseline(dir)
    end

    # Measured 2026-08-23: every h2spec report written before `selection`
    # existed claims nothing about what it ran, and the newest of them was a
    # TEN-case section run sitting next to a 147-case baseline.
    test "among reports that predate `selection`, the bigger run wins", %{dir: dir} do
      full = write_report(dir, "20260822_121402", %{}, 147)
      write_report(dir, "20260822_134104", %{}, 10)

      assert {:ok, ^full, _} = Runner.reverse_baseline(dir)
    end

    # F33, measured 2026-08-25: ranking on the basename made every
    # legacy-named report beat every current-named one whatever its date —
    # `conformance_h2spec_2…` and `conformance_h2spec-reverse_2…` share a
    # prefix and then differ on `_` (0x5F) against `-` (0x2D). The forward
    # suite diffed a green run against a pre-fix baseline from the previous
    # morning and reported 46 phantom differing cases.
    test "a newer current-name report beats an older legacy-name one", %{dir: dir} do
      File.write!(
        Path.join(dir, "conformance_h2spec_20260824_065622.json"),
        Jason.encode!(%{
          "status" => "completed",
          "selection" => %{"cases" => [], "exclude" => []},
          "cases" => Enum.map(1..147, &%{"id" => "http2/6.5/#{&1}"})
        })
      )

      newer =
        write_report(
          dir,
          "20260825_050201",
          %{"selection" => %{"cases" => [], "exclude" => []}},
          147
        )

      assert {:ok, ^newer, _} = Runner.reverse_baseline(dir)
    end

    test "an older legacy-name report is still a baseline when it is the newest", %{dir: dir} do
      legacy = Path.join(dir, "conformance_h2spec_20260824_065622.json")

      File.write!(
        legacy,
        Jason.encode!(%{
          "status" => "completed",
          "selection" => %{"cases" => [], "exclude" => []},
          "cases" => Enum.map(1..147, &%{"id" => "http2/6.5/#{&1}"})
        })
      )

      write_report(
        dir,
        "20260823_090000",
        %{"selection" => %{"cases" => [], "exclude" => []}},
        147
      )

      assert {:ok, ^legacy, _} = Runner.reverse_baseline(dir)
    end

    # The F33 comment says the newest full run is the baseline, and case
    # count must not quietly override that: h2spec's own case list moves
    # between versions, so a full run reporting one case fewer than an older
    # full run would otherwise pin the stale report forever.
    test "among declared full runs the newest wins, whatever its case count", %{dir: dir} do
      write_report(
        dir,
        "20260823_090000",
        %{"selection" => %{"cases" => [], "exclude" => []}},
        147
      )

      newer =
        write_report(
          dir,
          "20260825_050201",
          %{"selection" => %{"cases" => [], "exclude" => []}},
          146
        )

      assert {:ok, ^newer, _} = Runner.reverse_baseline(dir)
    end

    test "a declared full run beats a bigger undeclared one", %{dir: dir} do
      write_report(dir, "20260822_121402", %{}, 147)

      declared =
        write_report(
          dir,
          "20260823_090000",
          %{"selection" => %{"cases" => [], "exclude" => []}},
          140
        )

      assert {:ok, ^declared, _} = Runner.reverse_baseline(dir)
    end
  end
end
