defmodule Alternera.Plugins.InstallationSettingsTest do
  @moduledoc """
  `Plugins.InstallationSettings`: the YAML file, its references, the
  variables over it, the check against each package's schema, and the report
  the admin page reads.
  """
  use ExUnit.Case, async: true

  alias Alternera.InstallationTestPlugin
  alias Alternera.Plugins.InstallationSettings

  @packages %{
    alternera_test_package: [InstallationTestPlugin],
    alternera_bare_package: [Alternera.MigrationGuideTestPlugin]
  }

  setup do
    dir =
      Path.join(System.tmp_dir!(), "installation_settings_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp write(dir, yaml) do
    path = Path.join(dir, "plugins.yaml")
    File.write!(path, yaml)
    path
  end

  defp load(path, opts \\ []),
    do: InstallationSettings.load(opts ++ [path: path, packages: @packages, env: %{}])

  test "no file: every package on its defaults, a required setting reported missing" do
    assert {:ok, %{config: [], pins: pins, report: %{path: nil, packages: [report]}}} = load(nil)
    assert pins == %{}
    assert report.app == :alternera_test_package
    assert report.plugins == ["installation_test"]
    assert report.missing == ["root"]
    assert report.values[:protocol] == :frames
  end

  test "a section is cast into the package's environment, with its sources", %{dir: dir} do
    path =
      write(dir, """
      alternera_test_package:
        root: /opt/thing
        protocol: http2
      """)

    assert {:ok, loaded} = load(path)

    assert loaded.config == [
             alternera_test_package: [root: "/opt/thing", protocol: :http2, pool_max: 4]
           ]

    [report] = loaded.report.packages
    assert report.missing == []

    assert report.sources == %{"root" => :file, "protocol" => :file, "pool_max" => :default}
  end

  test "every problem at once, with its path", %{dir: dir} do
    path =
      write(dir, """
      alternera_test_package:
        protocol: carrier-pigeon
        pool_max: 100
        colour: blue
      alternera_bare_package:
        anything: 1
      alternera_unknown:
        x: 1
      """)

    assert {:error, problems} = load(path)

    assert Enum.sort(problems) == [
             "alternera_bare_package: takes no installation settings",
             "alternera_test_package.colour is not a setting",
             "alternera_test_package.pool_max must be a whole number from 1 to 64",
             "alternera_test_package.protocol must be frames or http2",
             "alternera_test_package.root is required",
             "alternera_unknown: no package of that name is built in"
           ]
  end

  test "a file that is not YAML, or not a map", %{dir: dir} do
    assert {:error, [message]} = load(write(dir, "a: [unclosed"))
    assert message =~ "is not valid YAML"

    assert {:error, [message]} = load(write(dir, "- a\n- b\n"))
    assert message =~ "must be a map of package names to sections"
  end

  test "references resolve; a literal secret is refused outside dev", %{dir: dir} do
    token = Path.join(dir, "token")
    File.write!(token, "s3cret\n")

    path =
      write(dir, """
      alternera_test_package:
        root: ${env:THING_ROOT}
        token: ${file:#{token}}
      """)

    assert {:ok, loaded} = load(path, env: %{"THING_ROOT" => "/from/env"})
    assert [alternera_test_package: values] = loaded.config
    assert values[:root] == "/from/env"
    assert values[:token] == "s3cret"
    [report] = loaded.report.packages
    assert report.values[:token] == "********"

    assert {:error, ["alternera_test_package.root: ${env:THING_ROOT} is not set"]} = load(path)

    literal = write(dir, "alternera_test_package:\n  root: /r\n  token: plain\n")

    assert {:error, [message]} = load(literal)
    assert message =~ "alternera_test_package.token is a secret: write it as ${env:NAME}"
    assert {:ok, _loaded} = load(literal, literal_secrets: true)
  end

  test "enabled pins a package's plugins; a package without settings takes only that",
       %{dir: dir} do
    path =
      write(dir, """
      alternera_bare_package:
        enabled: false
      alternera_test_package:
        enabled: true
        root: /r
      """)

    assert {:ok, loaded} = load(path)
    assert loaded.pins == %{"guide_test" => false, "installation_test" => true}

    assert {:error, ["alternera_bare_package.enabled must be true or false"]} =
             load(write(dir, "alternera_bare_package:\n  enabled: maybe\n"))
  end

  test "the variables are laid over the file", %{dir: dir} do
    packages = %{
      alternera_plugin_wasm_framework: [],
      alternera_plugin_wasm_module: [Alternera.Plugins.WasmModule]
    }

    layer = InstallationSettings.env_layer()
    assert Enum.all?(layer, fn {name, _app, _key, _kind} -> name =~ ~r/\AALTERNERA_WASM_/ end)

    path =
      write(dir, """
      alternera_plugin_wasm_framework:
        port_min: 1
        port_max: 4
      """)

    env = %{"ALTERNERA_WASM_PORT_MAX" => "9", "ALTERNERA_WASM_MODULE_UPLOADS_ENABLED" => "false"}

    assert {:ok, loaded} = InstallationSettings.load(path: path, packages: packages, env: env)

    assert loaded.config[:alternera_plugin_wasm_framework] |> Enum.sort() == [
             port_max: 9,
             port_min: 1
           ]

    assert loaded.config[:alternera_plugin_wasm_module] == [uploads_enabled: false]

    framework = Enum.find(loaded.report.packages, &(&1.app == :alternera_plugin_wasm_framework))

    assert framework.sources == %{
             "port_min" => :file,
             "port_max" => {:env, "ALTERNERA_WASM_PORT_MAX"}
           }

    # A variable is checked as the file is: a wrong one stops the boot.
    assert {:error, [problem]} =
             InstallationSettings.load(
               path: nil,
               packages: packages,
               env: %{"ALTERNERA_WASM_PORT_MAX" => "many"}
             )

    assert problem =~ "alternera_plugin_wasm_framework.port_max"

    assert {:ok, %{config: [alternera_plugin_wasm_framework: [port_min: 1, port_max: 4]]}} =
             InstallationSettings.load(path: path, packages: packages, env: env, env_layer: false)
  end

  test "packages/0 finds the built-in packages, a runtime with no plugin among them" do
    packages = InstallationSettings.packages()

    # The WebAssembly framework holds no plugin but declares a schema.
    assert packages[:alternera_plugin_wasm_framework] == []
    assert Alternera.Plugins.WasmModule in packages[:alternera_plugin_wasm_module]
    assert packages[:alternera_plugin_script] == [Alternera.Plugins.Script]
    assert Map.has_key?(packages, :alternera_plugin_camel)
    assert Map.has_key?(packages, :alternera_plugin_command)
    refute Map.has_key?(packages, :alternera)
  end

  test "the Script package takes the ceiling of its steps' Memory limit", %{dir: dir} do
    packages = Map.take(InstallationSettings.packages(), [:alternera_plugin_script])
    load = &InstallationSettings.load(path: &1, packages: packages, env: %{})

    path = write(dir, "alternera_plugin_script:\n  max_memory_mib: 1024\n")
    assert {:ok, %{config: [alternera_plugin_script: [max_memory_mib: 1024]]}} = load.(path)

    path = write(dir, "alternera_plugin_script:\n  max_memory_mib: 0\n")
    assert {:error, [problem]} = load.(path)
    assert problem =~ "alternera_plugin_script.max_memory_mib"
  end

  test "a section for a built-in application that takes nothing says so", %{dir: dir} do
    path = write(dir, "alternera_plugin_sdk:\n  anything: 1\n")
    assert {:error, [problem]} = load(path)
    assert problem =~ "alternera_plugin_sdk: takes no installation settings"
  end
end
