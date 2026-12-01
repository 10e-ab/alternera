defmodule AlterneraProxy.Conformance.Http11ProbeRunnerTest do
  @moduledoc """
  The runner's decisions, without docker or a live proxy: the environment
  mapping, the selection the probe can and cannot express, the split
  horizon that makes the forward door reachable, and the preflight's
  translation of one canary into an operator's next action.

  `run/1` itself is covered by running it — see the baselines in
  `docs/CONFORMANCE_TESTING.md`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.Http11ProbeRunner, as: Runner
  alias AlterneraProxy.Conformance.ProbeUpstream

  @tenant "b2512db0-3bef-42ec-a13f-02925c297063"

  defp opts(extra \\ []) do
    Keyword.merge(
      [
        listener: :reverse,
        api_base_url: "http://127.0.0.1:4000",
        api_key: "key",
        tenant_id: @tenant,
        reverse_http_port: 8080,
        proxy_host: "127.0.0.1",
        proxy_port: 8888,
        probe_port: 18_080,
        relay_bind: "",
        source_ip: "127.0.0.3",
        origin_ip: "127.0.0.5",
        image: "http11probe:test",
        case_timeout_s: 5,
        cases: [],
        exclude_cases: []
      ],
      extra
    )
  end

  defp kase(id, overrides \\ %{}) do
    Map.merge(
      %{
        id: id,
        section: id |> String.split("/") |> hd(),
        title: id,
        status: :pass,
        detail: nil,
        duration_ms: 1,
        tags: []
      },
      overrides
    )
  end

  describe "the suite pair" do
    test "each listener has its own registered suite" do
      assert Runner.suite_id(:reverse) == "http11probe-reverse"
      assert Runner.suite_id(:forward) == "http11probe-forward"
      assert Enum.sort(Runner.listeners()) == [:forward, :reverse]

      for listener <- Runner.listeners() do
        assert AlterneraProxy.Conformance.valid_suite?(Runner.suite_id(listener))
      end
    end

    test "the image tag is the pinned commit, so a bump is a re-baseline" do
      assert Runner.image_tag() == String.slice(Runner.probe_sha(), 0, 8)
      assert String.length(Runner.probe_sha()) == 40

      # The prepare script builds the tag this runner then demands; a
      # silent drift between them is a suite that can never run.
      script = File.read!("conformance/http11probe_prepare.sh")
      assert script =~ ~s(PROBE_SHA="#{Runner.probe_sha()}")
      assert script =~ Runner.probe_repo()
    end

    test "each listener probes its own port" do
      assert Runner.probe_target_port(opts(listener: :reverse)) == 8080
      assert Runner.probe_target_port(opts(listener: :forward)) == 18_080
    end
  end

  describe "opts_from_env/2" do
    setup do
      # `opts_from_env` reads the ambient environment; keep the vars this
      # test sets from leaking into the rest of the suite.
      vars = ~w(TEST_TENANT_ID TEST_API_KEY HTTP11PROBE_PORT HTTP11PROBE_RETRY
                CONFORMANCE_CASES CONFORMANCE_REVERSE_HTTP_PORT)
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
      System.put_env("HTTP11PROBE_PORT", "19999")
      System.put_env("CONFORMANCE_CASES", "Smuggling")

      assert {:ok, opts} = Runner.opts_from_env(:forward)
      assert opts[:listener] == :forward
      assert opts[:tenant_id] == @tenant
      assert opts[:api_key] == "from-env"
      assert opts[:probe_port] == 19_999
      assert opts[:cases] == ["Smuggling"]
      assert opts[:source_ip] == "127.0.0.3"
      assert opts[:origin_ip] == "127.0.0.5"
      assert opts[:reverse_http_port] == 8080
      assert opts[:image] == "http11probe:#{Runner.image_tag()}"
      assert opts[:retry_errors] == true
    end

    test "the retry can be switched off" do
      System.put_env("TEST_TENANT_ID", @tenant)
      System.put_env("HTTP11PROBE_RETRY", "0")

      assert {:ok, opts} = Runner.opts_from_env(:reverse)
      assert opts[:retry_errors] == false
    end

    test "a bare keyword list still means the reverse listener" do
      System.put_env("TEST_TENANT_ID", @tenant)

      assert {:ok, opts} = Runner.opts_from_env(log: &IO.puts/1)
      assert opts[:listener] == :reverse
    end
  end

  describe "selection" do
    test "no selection runs everything" do
      assert Runner.selection_args(opts()) == []
      assert Runner.selection_args(opts(cases: ["*"])) == []
    end

    test "one category becomes --category" do
      assert Runner.selection_args(opts(cases: ["Smuggling"])) == ["--category", "Smuggling"]
      # The operator should not have to remember the tool's casing.
      assert Runner.selection_args(opts(cases: ["smuggling"])) == ["--category", "Smuggling"]
    end

    test "ids become repeated --test, with the report's section prefix stripped" do
      args =
        Runner.selection_args(opts(cases: ["smuggling/SMUG-CHUNK-NEGATIVE", "COMP-BASELINE"]))

      assert args == ["--test", "SMUG-CHUNK-NEGATIVE", "--test", "COMP-BASELINE"]
    end

    test "a selection the probe cannot express is refused before the run" do
      assert {:error, message} = Runner.check_selection(opts(cases: ["Smuggling", "Cookies"]))
      assert message =~ "at most ONE category"

      assert {:error, message} =
               Runner.check_selection(opts(cases: ["Smuggling", "COMP-BASELINE"]))

      assert message =~ "not something the probe can express"

      assert Runner.check_selection(opts(cases: ["Smuggling"])) == :ok
      assert Runner.check_selection(opts(cases: ~w(COMP-BASELINE SMUG-TE-CL))) == :ok
      assert Runner.check_selection(opts()) == :ok
    end

    test "exclusions are a post-filter over ids, sections and globs" do
      cases = [
        kase("smuggling/SMUG-CHUNK-NEGATIVE"),
        kase("smuggling/SMUG-CHUNK-SIZE-PLUS"),
        kase("compliance/COMP-BASELINE")
      ]

      assert Runner.exclude(cases, []) == cases

      assert Runner.exclude(cases, ["smuggling"]) |> Enum.map(& &1.id) == [
               "compliance/COMP-BASELINE"
             ]

      assert Runner.exclude(cases, ["SMUG-CHUNK-NEGATIVE"]) |> Enum.map(& &1.id) == [
               "smuggling/SMUG-CHUNK-SIZE-PLUS",
               "compliance/COMP-BASELINE"
             ]

      assert Runner.exclude(cases, ["*CHUNK*"]) |> Enum.map(& &1.id) == [
               "compliance/COMP-BASELINE"
             ]

      assert Runner.exclude(cases, ["smuggling/SMUG-CHUNK-NEGATIVE"]) |> length() == 2
    end

    test "a selection that executed nothing is an error, not a clean run" do
      # A typo'd id makes the probe skip all 213 cases and exit 0. Without
      # this the Observatory would record a wall of skips as a pass.
      skipped = [kase("smuggling/SMUG-TYPO", %{status: :skip})]

      assert {:error, message} = Runner.check_executed(opts(cases: ["SMUG-TYPO"]), skipped)
      assert message =~ "executed no cases"
      assert message =~ "Smuggling"

      # No selection: the run is simply empty, which other checks cover.
      assert Runner.check_executed(opts(), skipped) == :ok
      assert Runner.check_executed(opts(cases: ["Smuggling"]), [kase("smuggling/X")]) == :ok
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

    test "the container is told one name, and it points at the gateway" do
      paths = %{work: "/tmp/work", stamp: "20260823_101010"}
      args = Runner.docker_args(opts(listener: :forward), "192.168.65.254", paths, [], "out.json")

      assert "--add-host" in args
      assert "#{Runner.target_name()}:192.168.65.254" in args
      assert ["--host", Runner.target_name(), "--port", "18080"] -- args == []
      assert ["--output", "/work/out.json"] -- args == []
      assert ["--timeout", "5"] -- args == []
      assert "http11probe:test" in args
      assert Enum.take(args, 2) == ["run", "--rm"]
    end

    test "the target name is configurable at both ends at once" do
      # It is the reverse site's hostname (globally unique across tenants)
      # AND the name the forward path needs in /etc/hosts and on the SSRF
      # allowlist, so an operator has to be able to pick one they control.
      paths = %{work: "/tmp/work", stamp: "20260823_101010"}
      custom = opts(listener: :forward, target_name: "probe-alt")

      assert Runner.target_name(custom) == "probe-alt"
      assert Runner.target_name(opts()) == Runner.target_name()

      # Names the suite that owns the /etc/hosts entry, and matches the
      # `.local` convention already used on the development hosts.
      assert Runner.target_name() == "http11probe"

      args = Runner.docker_args(custom, "192.168.65.254", paths, [], "out.json")
      assert "probe-alt:192.168.65.254" in args
      assert ["--host", "probe-alt"] -- args == []

      assert {:error, message} = Runner.classify_preflight(custom, canary(%{"statusCode" => 502}))
      assert message =~ "probe-alt"
    end

    test "the reverse variant points the same name at its own port" do
      paths = %{work: "/tmp/work", stamp: "20260823_101010"}
      args = Runner.docker_args(opts(listener: :reverse), "192.168.65.254", paths, [], "out.json")

      assert ["--host", Runner.target_name(), "--port", "8080"] -- args == []
    end
  end

  describe "classify_preflight/3" do
    defp canary(overrides) do
      Map.merge(
        %{
          "id" => "COMP-BASELINE",
          "verdict" => "Pass",
          "statusCode" => 200,
          "connectionState" => "Open",
          "rawResponse" => "HTTP/1.1 200 OK\r\nServer: #{ProbeUpstream.server_header()}\r\n\r\nOK"
        },
        overrides
      )
    end

    test "our own origin answering 200 is the only pass" do
      assert Runner.classify_preflight(opts(), canary(%{})) == :ok
    end

    test "somebody else's 200 is called out, because it would grade them" do
      other = canary(%{"rawResponse" => "HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\nOK"})

      assert {:error, message} = Runner.classify_preflight(opts(), other)
      assert message =~ "something other than our origin"
      assert message =~ "intercepts"
    end

    test "an unreachable target names the listener, not the case" do
      assert {:error, message} =
               Runner.classify_preflight(opts(), canary(%{"verdict" => "Error"}))

      assert message =~ "reverse listener"

      assert {:error, message} =
               Runner.classify_preflight(
                 opts(listener: :forward),
                 canary(%{"verdict" => "Error"})
               )

      assert message =~ "through the relay"
    end

    test "a 421 on the reverse door points at the site, not the network" do
      assert {:error, message} =
               Runner.classify_preflight(opts(), canary(%{"statusCode" => 421}))

      assert message =~ "no site for"
      assert message =~ "globally unique"
    end

    test "a 407 points at the IP-bound proxy user and the alias" do
      assert {:error, message} =
               Runner.classify_preflight(opts(listener: :forward), canary(%{"statusCode" => 407}))

      assert message =~ "setup_tenants.exs"
      assert message =~ "127.0.0.3"
    end

    test "a 429 says to wait rather than to reconfigure" do
      assert {:error, message} =
               Runner.classify_preflight(opts(listener: :forward), canary(%{"statusCode" => 429}))

      assert message =~ "rate-limited"
      assert message =~ "wait 60s"
    end

    # A `502` has two possible causes, and naming both when only one
    # applies sends an operator to edit a file that is already correct.
    # The three branches are pinned with names whose resolution is fixed
    # everywhere: `localhost` always resolves to 127.0.0.1, and
    # `.invalid` never resolves at all (RFC 2606).
    test "a 502 with the name resolving right blames the SSRF allowlist alone" do
      message = forward_502(target_name: "localhost", origin_ip: "127.0.0.1")

      assert message =~ "RESOLVES correctly"
      assert message =~ "SSRF allowlist"
      assert message =~ "SSRF_CONNECT_ALLOWLIST=localhost@both,127.0.0.1@both,localhost@both"
      assert message =~ "restart"
      # It should SAY the other half is already fine, and must not send
      # the operator off to edit it.
      assert message =~ "/etc/hosts is fine"
      refute message =~ "to /etc/hosts"
    end

    test "a 502 with the name resolving elsewhere blames /etc/hosts and warns about the loop" do
      message = forward_502(target_name: "localhost", origin_ip: "127.0.0.5")

      assert message =~ "resolves to 127.0.0.1 here"
      assert message =~ "127.0.0.5 localhost"
      assert message =~ "/etc/hosts"
      # Pointing the name at the relay is the mistake that loops.
      assert message =~ "RELAY"
    end

    test "a 502 with the name not resolving names both prerequisites" do
      message = forward_502(target_name: "no-such-host-http11probe.invalid")

      assert message =~ "does not resolve here"
      assert message =~ "127.0.0.5 no-such-host-http11probe.invalid"
      assert message =~ "SSRF"
      assert message =~ "restart"
    end

    defp forward_502(extra) do
      {:error, message} =
        Runner.classify_preflight(
          opts([listener: :forward] ++ extra),
          canary(%{"statusCode" => 502})
        )

      message
    end
  end

  describe "reverse_baseline/1" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "http11probe-baseline-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    defp write_report(dir, stamp, attrs) do
      name = "conformance_http11probe-reverse_#{stamp}.json"

      report =
        Map.merge(
          %{"status" => "completed", "cases" => [%{"id" => "compliance/COMP-BASELINE"}]},
          attrs
        )

      File.write!(Path.join(dir, name), Jason.encode!(report))
      Path.join(dir, name)
    end

    test "nothing to compare against is not an error", %{dir: dir} do
      assert Runner.reverse_baseline(dir) == :none
      assert Runner.reverse_baseline(Path.join(dir, "missing")) == :none
    end

    test "a full run beats a newer subset run", %{dir: dir} do
      full =
        write_report(dir, "20260823_090000", %{"selection" => %{"cases" => [], "exclude" => []}})

      write_report(dir, "20260823_100000", %{
        "selection" => %{"cases" => ["Smuggling"], "exclude" => []}
      })

      assert {:ok, ^full, _report} = Runner.reverse_baseline(dir)
    end

    test "a run that could not execute is not a baseline", %{dir: dir} do
      write_report(dir, "20260823_100000", %{"status" => "error", "cases" => []})
      good = write_report(dir, "20260823_090000", %{})

      assert {:ok, ^good, _} = Runner.reverse_baseline(dir)
    end

    test "the newest of two full runs wins", %{dir: dir} do
      write_report(dir, "20260823_090000", %{})
      newer = write_report(dir, "20260823_100000", %{})

      assert {:ok, ^newer, _} = Runner.reverse_baseline(dir)
    end
  end

  describe "split_lines/1" do
    test "holds back a partial line so streamed output is not torn" do
      assert Runner.split_lines("a\nb\nc") == {["a", "b"], "c"}
      assert Runner.split_lines("a\n") == {["a"], ""}
      assert Runner.split_lines("") == {[], ""}
    end
  end
end
