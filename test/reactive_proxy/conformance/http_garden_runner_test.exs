defmodule ReactiveProxy.Conformance.HttpGardenRunnerTest do
  @moduledoc """
  The runner's pure surface: the environment contract with
  `TestWorker.build_runner_env/3` and the shell runner, and the docker
  invocation — which carries two flags that are not cosmetic and which a
  refactor would happily drop.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Conformance.HttpGardenRunner, as: Runner

  @env ~w(
    TEST_API_KEY TEST_TENANT_ID API_BASE_URL PHOENIX_HOST PHOENIX_PORT
    CONFORMANCE_REVERSE_HTTP_PORT CONFORMANCE_REPORTS_DIR CONFORMANCE_CASES
    CONFORMANCE_EXCLUDE_CASES HTTP_GARDEN_DIR HTTP_GARDEN_REFS
    HTTP_GARDEN_ECHO_PORT HTTP_GARDEN_IMAGE HTTP_GARDEN_TIMEOUT_MS
    HTTP_GARDEN_SKIP_QUIRKS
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
      assert "reactive_proxy" in args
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

      assert yaml =~ "reactive_proxy:"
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
      assert yaml =~ ~r/reactive_proxy:\n\s+x-props:\n\s+role: transducer/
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
      suite = ReactiveProxy.Conformance.suite("http-garden-reverse")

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
end
