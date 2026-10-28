defmodule AlterneraProxy.Conformance.HttpGardenRunnerTest do
  @moduledoc """
  The runner's pure surface: the environment contract with
  `TestWorker.build_runner_env/3` and the shell runner, and the docker
  invocation — which carries two flags that are not cosmetic and which a
  refactor would happily drop.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Conformance.HttpGardenRunner, as: Runner

  @env ~w(
    TEST_API_KEY TEST_TENANT_ID API_BASE_URL PHOENIX_HOST PHOENIX_PORT
    CONFORMANCE_REVERSE_HTTP_PORT CONFORMANCE_REPORTS_DIR CONFORMANCE_CASES
    CONFORMANCE_EXCLUDE_CASES HTTP_GARDEN_DIR HTTP_GARDEN_REFS
    HTTP_GARDEN_ECHO_PORT HTTP_GARDEN_IMAGE HTTP_GARDEN_TIMEOUT_MS
    HTTP_GARDEN_SKIP_QUIRKS PROXY_HOST PROXY_PORT HTTP_GARDEN_RELAY_PORT
    HTTP_GARDEN_RELAY_BIND HTTP_GARDEN_SOURCE_IP
  )

  setup do
    saved = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    System.put_env("TEST_API_KEY", "apikey_test")
    System.put_env("TEST_TENANT_ID", "11111111-1111-1111-1111-111111111111")
    :ok
  end

  describe "opts_from_env/1" do
    test "defaults are the documented ones" do
      {:ok, opts} = Runner.opts_from_env()

      assert opts[:api_base_url] == "http://127.0.0.1:4000"
      assert opts[:reverse_http_port] == 8080
      assert opts[:refs] == Runner.default_refs()
      assert opts[:echo_port] == 56_062
      assert opts[:driver_image] == "garden-tools"
      assert opts[:garden_dir] == Runner.default_garden_dir()
      assert opts[:cases] == []
      assert opts[:exclude_cases] == []
      assert opts[:skip_quirks] == false
      assert opts[:timeout_ms] == 20 * 60 * 1_000
    end

    test "a missing tenant id is an actionable error, not a crash" do
      System.delete_env("TEST_TENANT_ID")

      assert {:error, message} = Runner.opts_from_env()
      assert message =~ "TEST_TENANT_ID"
      assert message =~ "reverse site"
    end

    test "a missing api key falls back to the key file, or explains itself" do
      System.delete_env("TEST_API_KEY")

      case Runner.opts_from_env() do
        {:ok, opts} -> assert is_binary(opts[:api_key])
        {:error, message} -> assert message =~ ".system_test_api_key"
      end
    end

    test "references accept comma or space separation" do
      System.put_env("HTTP_GARDEN_REFS", "haproxy,squid")
      assert {:ok, opts} = Runner.opts_from_env()
      assert opts[:refs] == ["haproxy", "squid"]

      System.put_env("HTTP_GARDEN_REFS", "haproxy squid")
      assert {:ok, opts} = Runner.opts_from_env()
      assert opts[:refs] == ["haproxy", "squid"]
    end

    test "an empty reference list falls back to the default rather than running with none" do
      System.put_env("HTTP_GARDEN_REFS", "")
      assert {:ok, opts} = Runner.opts_from_env()
      assert opts[:refs] == Runner.default_refs()
    end

    test "case patterns split on space and comma" do
      System.put_env("CONFORMANCE_CASES", "trophy ours/*chunk*")
      System.put_env("CONFORMANCE_EXCLUDE_CASES", "trophy/12-nul-in-host")

      {:ok, opts} = Runner.opts_from_env()

      assert opts[:cases] == ["trophy", "ours/*chunk*"]
      assert opts[:exclude_cases] == ["trophy/12-nul-in-host"]
    end

    test "API_BASE_URL wins over host/port and loses its trailing slash" do
      System.put_env("API_BASE_URL", "https://staging.example/")
      {:ok, opts} = Runner.opts_from_env()
      assert opts[:api_base_url] == "https://staging.example"
    end

    test "a non-numeric timeout falls back to the default rather than to zero" do
      System.put_env("HTTP_GARDEN_TIMEOUT_MS", "soon")
      {:ok, opts} = Runner.opts_from_env()
      assert opts[:timeout_ms] == 20 * 60 * 1_000
    end

    test "skip_quirks accepts the usual truthy spellings" do
      for value <- ~w(1 true yes) do
        System.put_env("HTTP_GARDEN_SKIP_QUIRKS", value)
        assert {:ok, opts} = Runner.opts_from_env()
        assert opts[:skip_quirks], value
      end

      System.put_env("HTTP_GARDEN_SKIP_QUIRKS", "no")
      assert {:ok, opts} = Runner.opts_from_env()
      refute opts[:skip_quirks]
    end

    test "extra options override the environment" do
      {:ok, opts} = Runner.opts_from_env(reverse_http_port: 9999)
      assert opts[:reverse_http_port] == 9999
    end
  end

  describe "docker_run_args/3" do
    setup do
      {:ok, opts} = Runner.opts_from_env()
      paths = %{work: "/tmp/work"}
      {:ok, args: Runner.docker_run_args(opts, "/garden/checkout", paths), opts: opts}
    end

    test "joins the garden's network so bridge IPs resolve", %{args: args} do
      assert "--network" in args
      assert "http-garden_default" in args
    end

    test "carries the compose-service label, without which targets.py KeyErrors", %{args: args} do
      # `_make_container_dict` reads com.docker.compose.service off EVERY
      # container on the network, including the driver's own. Measured
      # 2026-08-22: without this the run dies before the first payload.
      assert "--label" in args
      assert Enum.any?(args, &String.starts_with?(&1, "com.docker.compose.service="))
    end

    test "mounts the docker socket, the checkout and the work directory", %{args: args} do
      mounts = mount_args(args)

      assert "/var/run/docker.sock:/var/run/docker.sock" in mounts
      assert "/garden/checkout:/garden" in mounts
      assert Enum.any?(mounts, &String.ends_with?(&1, ":/work"))
    end

    test "passes the corpus, output path, our name, refs and the pinned sha", %{args: args} do
      assert "--corpus" in args
      assert "/work/corpus.json" in args
      assert "--out" in args
      assert "/work/results.json" in args
      assert "alternera_proxy" in args
      assert "haproxy,nginx_proxy,pound" in args
      assert Runner.garden_sha() in args
    end

    test "is unbuffered, so a long run does not look wedged", %{args: args} do
      assert "PYTHONUNBUFFERED=1" in args
    end

    test "is named and --rm, so a timeout can kill it and nothing leaks", %{args: args} do
      assert "--rm" in args
      assert "--name" in args
    end

    test "adds the host-gateway alias only on Linux", %{args: args} do
      gateway? = Enum.any?(args, &String.starts_with?(&1, "--add-host=host.docker.internal"))

      case :os.type() do
        {:unix, :linux} -> assert gateway?
        _other -> refute gateway?
      end
    end

    test "--skip-quirks is passed through only when asked" do
      {:ok, base} = Runner.opts_from_env()
      refute "--skip-quirks" in Runner.docker_run_args(base, "/g", %{work: "/w"})

      {:ok, skipping} = Runner.opts_from_env(skip_quirks: true)
      assert "--skip-quirks" in Runner.docker_run_args(skipping, "/g", %{work: "/w"})
    end

    defp mount_args(args) do
      args
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(fn [flag, _value] -> flag == "-v" end)
      |> Enum.map(fn [_flag, value] -> value end)
    end
  end

  describe "external_services_yaml/1" do
    test "registers us as a transducer at the docker host alias" do
      {:ok, opts} = Runner.opts_from_env(reverse_http_port: 8081)
      yaml = Runner.external_services_yaml(opts)

      assert yaml =~ "alternera_proxy:"
      assert yaml =~ "role: transducer"
      assert yaml =~ "address: host.docker.internal"
      assert yaml =~ "port: 8081"
    end

    test "gives our hop a longer silence window than the garden's default" do
      # The garden's transducer default is 0.5s; ours is a real hop through
      # the docker VM in both directions.
      {:ok, opts} = Runner.opts_from_env()
      assert Runner.external_services_yaml(opts) =~ "timeout: 1.0"
    end

    test "is pure ASCII, because targets.py reads it as latin1" do
      # A UTF-8 em dash in a comment decodes to 0x80 under latin1 and PyYAML
      # refuses the whole document ("special characters are not allowed"),
      # killing the run before the first payload. Measured 2026-08-22.
      {:ok, opts} = Runner.opts_from_env()
      yaml = Runner.external_services_yaml(opts)

      for <<byte <- yaml>> do
        assert byte < 128, "non-ASCII byte #{byte} in external-services.yml"
      end
    end

    test "is valid YAML shaped the way targets.py reads it" do
      {:ok, opts} = Runner.opts_from_env()
      yaml = Runner.external_services_yaml(opts)

      # x-props must be nested under the service name, or the service is
      # skipped as address-less.
      assert yaml =~ ~r/alternera_proxy:\n\s+x-props:\n\s+role: transducer/
    end
  end

  describe "selection/1" do
    test "is sorted, so two equal selections compare equal for the diff" do
      {:ok, opts} = Runner.opts_from_env(cases: ["ours", "trophy"], exclude_cases: ["b", "a"])

      assert Runner.selection(opts) == %{"cases" => ["ours", "trophy"], "exclude" => ["a", "b"]}
    end

    test "an empty selection means the whole suite" do
      {:ok, opts} = Runner.opts_from_env()
      assert Runner.selection(opts) == %{"cases" => [], "exclude" => []}
    end
  end

  describe "split_lines/1" do
    test "keeps a partial trailing line in the buffer" do
      assert Runner.split_lines("a\nb\nc") == {["a", "b"], "c"}
      assert Runner.split_lines("a\n") == {["a"], ""}
      assert Runner.split_lines("") == {[], ""}
    end
  end

  describe "the registry entry" do
    test "declares docker and points at a script that exists" do
      suite = AlterneraProxy.Conformance.suite("http-garden-reverse")

      assert suite.requires == [:docker]
      assert suite.script == "conformance/suites/http-garden-reverse.exs"
      assert File.regular?(suite.script)
      assert suite.target =~ "reverse"
    end

    test "the prepare script exists and is executable — the suite refuses without it" do
      assert File.regular?("conformance/http_garden_prepare.sh")
      %{mode: mode} = File.stat!("conformance/http_garden_prepare.sh")
      assert Bitwise.band(mode, 0o100) != 0, "prepare script is not executable"
    end

    test "the driver and its image definition ship with the runner tree" do
      assert File.regular?("conformance/http_garden/driver.py")
      assert File.regular?("conformance/http_garden/Dockerfile")
    end

    test "the prepare script pins the same garden sha as the runner" do
      script = File.read!("conformance/http_garden_prepare.sh")

      assert script =~ Runner.garden_sha(),
             "prepare script and HttpGardenRunner disagree about the pinned garden commit"
    end
  end

  describe "the forward listener" do
    test "suite ids are per listener and the bare call is the reverse suite" do
      assert Runner.suite_id() == "http-garden-reverse"
      assert Runner.suite_id(:reverse) == "http-garden-reverse"
      assert Runner.suite_id(:forward) == "http-garden-forward"
      assert Enum.sort(Runner.listeners()) == [:forward, :reverse]
    end

    test "opts_from_env/1 without a listener is the reverse suite, unchanged" do
      {:ok, opts} = Runner.opts_from_env()
      assert opts[:listener] == :reverse
    end

    test "forward defaults: the proxy port, the relay, and the system-test source address" do
      {:ok, opts} = Runner.opts_from_env(:forward)
      assert opts[:listener] == :forward
      assert opts[:proxy_host] == "127.0.0.1"
      assert opts[:proxy_port] == 8888
      assert opts[:relay_port] == 18_888
      assert opts[:source_ip] == "127.0.0.3"
      assert opts[:relay_bind] == Runner.default_relay_bind()
    end

    test "forward knobs come from the environment" do
      System.put_env("PROXY_HOST", "10.1.2.3")
      System.put_env("PROXY_PORT", "9999")
      System.put_env("HTTP_GARDEN_RELAY_PORT", "28888")
      System.put_env("HTTP_GARDEN_RELAY_BIND", "0.0.0.0")
      System.put_env("HTTP_GARDEN_SOURCE_IP", "127.0.0.5")
      {:ok, opts} = Runner.opts_from_env(:forward)
      assert opts[:proxy_host] == "10.1.2.3"
      assert opts[:proxy_port] == 9999
      assert opts[:relay_port] == 28_888
      assert opts[:relay_bind] == "0.0.0.0"
      assert opts[:source_ip] == "127.0.0.5"
    end

    test "the relay binds loopback except on Linux, where the driver arrives on the bridge" do
      case :os.type() do
        {:unix, :linux} -> assert Runner.default_relay_bind() == "0.0.0.0"
        _other -> assert Runner.default_relay_bind() == "127.0.0.1"
      end
    end

    test "the driver reaches us on the relay port, not the proxy port" do
      {:ok, opts} = Runner.opts_from_env(:forward, relay_port: 18_999, proxy_port: 8888)
      assert Runner.our_port(opts) == 18_999
      assert Runner.external_services_yaml(opts) =~ "port: 18999"
      refute Runner.external_services_yaml(opts) =~ "8888"
    end

    test "the forward echo answers on port 80 at its own address, because Host: a names no port" do
      {:ok, forward} = Runner.opts_from_env(:forward)
      assert {ip, 80} = Runner.echo_endpoint(forward)
      refute ip == "127.0.0.1", "the forward echo must not depend on a host port"

      {:ok, reverse} = Runner.opts_from_env(echo_port: 56_062)
      assert Runner.echo_endpoint(reverse) == {"127.0.0.1", 56_062}
    end

    test "the driver invocation is identical for both listeners" do
      {:ok, reverse} = Runner.opts_from_env()
      {:ok, forward} = Runner.opts_from_env(:forward)
      paths = %{work: "/tmp/work"}

      assert Runner.docker_run_args(reverse, "/g", paths) ==
               Runner.docker_run_args(forward, "/g", paths)
    end
  end

  describe "classify_preflight/2" do
    @canary "GET / HTTP/1.1\r\nHost: a\r\n\r\n"

    test "the echo answering with our request is the only ok" do
      response =
        "HTTP/1.1 200 OK\r\nServer: echo-python\r\nContent-Length: 27\r\n\r\n" <> @canary

      assert :ok = Runner.classify_preflight(response, @canary)
    end

    test "a 200 that is not the echo is a mock, and says so" do
      assert {:error, message} =
               Runner.classify_preflight(
                 "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
                 @canary
               )

      assert message =~ "mock"
    end

    test "407 points at the proxy-user binding" do
      assert {:error, message} =
               Runner.classify_preflight(
                 "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n",
                 @canary
               )

      assert message =~ "setup_tenants"
      assert message =~ "ifconfig"
    end

    test "429 says wait" do
      assert {:error, message} =
               Runner.classify_preflight("HTTP/1.1 429 Too Many Requests\r\n\r\n", @canary)

      assert message =~ "60s"
    end

    test "any other proxy answer points at DNS and the SSRF allowlist" do
      assert {:error, message} =
               Runner.classify_preflight("HTTP/1.1 502 Bad Gateway\r\n\r\n", @canary)

      assert message =~ "/etc/hosts"
      assert message =~ "SSRF"
      assert message =~ "502"
    end

    test "garbage is reported, not crashed on" do
      assert {:error, message} = Runner.classify_preflight(<<0, 1, 2>>, @canary)
      assert message =~ "unexpected"
    end
  end

  describe "reverse_baseline/1" do
    setup do
      dir =
        Path.join(
          System.tmp_dir!(),
          "garden-baseline-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    defp write_report(dir, suite, stamp, attrs) do
      report =
        Map.merge(
          %{
            "suite" => suite,
            "status" => "completed",
            "cases" => [%{"id" => "x", "status" => "pass"}]
          },
          attrs
        )

      path = Path.join(dir, "conformance_#{suite}_#{stamp}.json")
      File.write!(path, Jason.encode!(report))
      path
    end

    test "picks the newest COMPLETED reverse report, ignoring errors and other suites", %{
      dir: dir
    } do
      write_report(dir, "http-garden-reverse", "20260822_100000", %{"marker" => "old"})
      newest = write_report(dir, "http-garden-reverse", "20260822_120000", %{"marker" => "new"})

      write_report(dir, "http-garden-reverse", "20260822_130000", %{
        "status" => "error",
        "cases" => []
      })

      write_report(dir, "http-garden-forward", "20260822_140000", %{"marker" => "forward"})

      assert {:ok, ^newest, %{"marker" => "new"}} = Runner.reverse_baseline(dir)
    end

    test "a full run beats a newer subset run, and the legacy suite id counts", %{dir: dir} do
      full =
        write_report(dir, "http-garden", "20260822_100000", %{
          "selection" => %{"cases" => [], "exclude" => []}
        })

      write_report(dir, "http-garden-reverse", "20260822_120000", %{
        "selection" => %{"cases" => ["trophy/03"], "exclude" => []}
      })

      assert {:ok, ^full, _} = Runner.reverse_baseline(dir)
    end

    test "newest is by timestamp, so a new-id full run beats an older legacy-id full run", %{
      dir: dir
    } do
      write_report(dir, "http-garden", "20260822_185611", %{
        "selection" => %{"cases" => [], "exclude" => []}
      })

      newer =
        write_report(dir, "http-garden-reverse", "20260822_200800", %{
          "selection" => %{"cases" => [], "exclude" => []}
        })

      assert {:ok, ^newer, _} = Runner.reverse_baseline(dir)
    end

    test "with only subset runs, the newest subset is used", %{dir: dir} do
      write_report(dir, "http-garden-reverse", "20260822_100000", %{
        "selection" => %{"cases" => ["a"], "exclude" => []}
      })

      newest =
        write_report(dir, "http-garden-reverse", "20260822_110000", %{
          "selection" => %{"cases" => ["b"], "exclude" => []}
        })

      assert {:ok, ^newest, _} = Runner.reverse_baseline(dir)
    end

    test "no reverse report is :none, as is a missing directory", %{dir: dir} do
      assert :none = Runner.reverse_baseline(dir)
      assert :none = Runner.reverse_baseline(Path.join(dir, "nope"))
    end

    test "an unreadable report is skipped rather than raised on", %{dir: dir} do
      File.write!(
        Path.join(dir, "conformance_http-garden-reverse_20260822_150000.json"),
        "{not json"
      )

      good = write_report(dir, "http-garden-reverse", "20260822_100000", %{})
      assert {:ok, ^good, _} = Runner.reverse_baseline(dir)
    end
  end
end
