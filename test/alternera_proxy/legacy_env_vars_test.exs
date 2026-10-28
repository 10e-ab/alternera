defmodule AlterneraProxy.LegacyEnvVarsTest do
  # async: false — sets real OS environment variables, which every test in the VM shares.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  require Logger

  alias AlterneraProxy.LegacyEnvVars

  # rename:keep (the old names under test)
  @legacy_prefix "REACTIVE_PROXY_"
  @old_port @legacy_prefix <> "PORT"
  @old_body_timeout @legacy_prefix <> "INBOUND_BODY_TIMEOUT_MS"

  @vars [
    @old_port,
    @old_body_timeout,
    "ALTERNERA_PROXY_PORT",
    "ALTERNERA_PROXY_INBOUND_BODY_TIMEOUT_MS"
  ]

  # Every old name in this VM's environment is set aside too, so the lists
  # below are exactly what each test set.
  setup do
    legacy =
      System.get_env() |> Map.keys() |> Enum.filter(&String.starts_with?(&1, @legacy_prefix))

    names = Enum.uniq(@vars ++ legacy)
    saved = Map.new(names, &{&1, System.get_env(&1)})
    Enum.each(names, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  defp runtime_config do
    Config.Reader.read!("config/runtime.exs", env: :test, target: :host)[:alternera_proxy]
  end

  describe "config/runtime.exs" do
    test "reads an unset ALTERNERA_PROXY_* variable from its old name and lists the old name" do
      System.put_env(@old_port, "9999")

      config = runtime_config()

      assert config[:proxy][:port] == 9999
      assert config[:legacy_env_vars] == [@old_port]
    end

    test "the new name wins when both are set, and the old one is still listed" do
      System.put_env(@old_body_timeout, "5")
      System.put_env("ALTERNERA_PROXY_INBOUND_BODY_TIMEOUT_MS", "7")

      config = runtime_config()

      assert config[:inbound][:body_timeout_ms] == 7
      assert config[:legacy_env_vars] == [@old_body_timeout]
    end

    test "lists nothing when no old name is set" do
      System.put_env("ALTERNERA_PROXY_PORT", "9998")

      config = runtime_config()

      assert config[:proxy][:port] == 9998
      assert config[:legacy_env_vars] == []
    end
  end

  describe "warn/1" do
    # The test env runs with `config :logger, level: :none`; raise it for
    # this one module so the warnings reach the capture handler.
    setup do
      Logger.put_module_level(LegacyEnvVars, :warning)
      on_exit(fn -> Logger.delete_module_level(LegacyEnvVars) end)
    end

    test "logs one warning per old name, naming its replacement" do
      log = capture_log(fn -> LegacyEnvVars.warn([@old_port, @old_body_timeout]) end)

      assert log =~
               "Environment variable #{@old_port} is deprecated: set ALTERNERA_PROXY_PORT instead"

      assert log =~
               "#{@old_body_timeout} is deprecated: set ALTERNERA_PROXY_INBOUND_BODY_TIMEOUT_MS instead"

      assert length(String.split(log, "is deprecated")) == 3
    end

    test "logs nothing for an empty list" do
      assert capture_log(fn -> LegacyEnvVars.warn([]) end) == ""
    end
  end
end
