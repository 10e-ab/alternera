defmodule Alternera.Plugins.InstallationSettings do
  @moduledoc """
  The plugin packages' installation settings: what a package needs to
  start, or what is a fact about the machine (a Camel host's root and
  pool, the WebAssembly runtime's limits and cache), as opposed to a
  step's settings, which a pipeline holds.

  They come from a YAML file outside the image, named by
  `ALTERNERA_PLUGINS_CONFIG` (in dev, `config/plugins.yaml` when it exists;
  it is git-ignored), one section per package, keyed by its application
  name:

      alternera_plugin_camel:
        hosts:
          - name: erp-routes
            pool: { min: 1, max: 4 }
            tenant: acme
      alternera_plugin_wasm_framework:
        port_max: 16
      alternera_plugin_sqs:
        enabled: false

  `config/runtime.exs` calls `load/1` before any application starts:

    1. reads the file; a reference `${env:NAME}` or `${file:/path}` in place
       of a value is resolved as it is read;
    2. lays the environment variables that set a package's settings
       (`env_layer/0`, the `ALTERNERA_WASM_*` ones) over the file, so a
       variable wins;
    3. checks each section against its package's schema
       (`Alternera.Plugin.Installation`, the package's
       `installation_schema/0`), with every error collected;
    4. refuses, outside dev, a literal value in a field the schema marks
       `secret: true`: it is written as a reference.

  Anything wrong stops the boot, every problem in one message: a file that
  is not YAML or not a map of sections, a section for a package that is
  not built in or that declares no installation settings, a value its
  schema refuses (with its path, `alternera_plugin_camel.hosts[0].pool.max`),
  a reference that does not resolve, a literal secret. A section's values,
  as the schema casts them, go into the package's application environment
  (`config/runtime.exs`), where the package reads them as before.

  `enabled: true | false` at the top of a plugin package's section pins its
  plugins on or off for every tenant (`pins/0`): the switches in the admin
  pages show it as set by configuration and cannot change it.

  The outcome, with secrets masked, is kept under `:alternera,
  :installation_settings` for the admin page (`report/0`): each package that
  declares settings, its values, where each top-level value came from
  (the file, an environment variable, the schema's default), and the
  required settings a package without a section lacks ("needs setup"). A
  package that needs setup still starts; its steps fail with what is
  missing until it is configured.
  """

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Plugin.Installation

  @reference ~r/\A\$\{(env|file):([^}]+)\}\z/

  # The environment variables that set a package's installation settings,
  # laid over the file: {variable, package, key, kind}. `:boolean` is true
  # for anything but "false".
  @env_layer [
    {"ALTERNERA_WASM_MODULE_UPLOADS_ENABLED", :alternera_plugin_wasm_module, "uploads_enabled",
     :boolean},
    {"ALTERNERA_WASM_MODULE_MAX_BYTES", :alternera_plugin_wasm_module, "max_module_bytes", :text},
    {"ALTERNERA_WASM_MODULE_UPLOADS_PER_MINUTE", :alternera_plugin_wasm_module,
     "uploads_per_minute", :text},
    {"ALTERNERA_WASM_MODULE_TENANT_BYTES", :alternera_plugin_wasm_module, "max_tenant_bytes",
     :text},
    {"ALTERNERA_WASM_UPLOADED_CACHE_BYTES", :alternera_plugin_wasm_framework,
     "uploaded_cache_bytes", :text},
    {"ALTERNERA_WASM_PORT_MIN", :alternera_plugin_wasm_framework, "port_min", :text},
    {"ALTERNERA_WASM_PORT_MAX", :alternera_plugin_wasm_framework, "port_max", :text},
    {"ALTERNERA_WASM_PORT_IDLE_MS", :alternera_plugin_wasm_framework, "port_idle_ms", :text},
    {"ALTERNERA_WASM_RUNTIME", :alternera_plugin_wasm_framework, "runtime", :text},
    {"ALTERNERA_WASM_HOST_PATH", :alternera_plugin_wasm_framework, "host_path", :text},
    {"ALTERNERA_WASM_CACHE_DIR", :alternera_plugin_wasm_framework, "cache_dir", :text}
  ]

  @typedoc "Where a top-level value came from."
  @type source :: :file | {:env, String.t()} | :default

  @typedoc "What the admin page shows of one package."
  @type package_report :: %{
          app: atom(),
          plugins: [String.t()],
          schema: [map()],
          values: keyword(),
          sources: %{String.t() => source()},
          missing: [String.t()]
        }

  @typedoc "What `load/1` answers: the application environment to set, and the report."
  @type loaded :: %{
          config: [{atom(), keyword()}],
          pins: %{String.t() => boolean()},
          report: %{path: String.t() | nil, packages: [package_report()]}
        }

  @doc "The environment variables laid over the file: `{variable, package, key, kind}`."
  @spec env_layer() :: [{String.t(), atom(), String.t(), :boolean | :text}]
  def env_layer, do: @env_layer

  @doc """
  The file `ALTERNERA_PLUGINS_CONFIG` names, else in dev `dev_default`
  when it exists, else nil (no file: every package on its defaults).
  Always nil under test, where a dev shell's file must not bring its pins
  and hosts in; a test that wants a file passes `:path` to `load/1`.
  """
  @spec path(atom(), String.t()) :: String.t() | nil
  def path(:test, _dev_default), do: nil

  def path(config_env, dev_default) do
    case System.get_env("ALTERNERA_PLUGINS_CONFIG") do
      unset when unset in [nil, ""] ->
        if config_env == :dev and File.exists?(dev_default), do: dev_default

      path ->
        path
    end
  end

  @doc """
  Reads, resolves, layers and checks the settings. `opts`:

    * `:path` — the file, or nil for none;
    * `:env` — the environment variables, `System.get_env/0` by default;
    * `:env_layer` — whether the variables of `env_layer/0` apply (default
      true; `config/runtime.exs` leaves them out under test);
    * `:literal_secrets` — whether a secret may be written as a literal
      (default false; dev allows it);
    * `:packages` — the built-in packages as `%{app => [plugin module]}`,
      `packages/0` by default.

  `{:ok, loaded}` or `{:error, problems}`, every problem a line.
  """
  @spec load(keyword()) :: {:ok, loaded()} | {:error, [String.t()]}
  def load(opts \\ []) do
    path = Keyword.get(opts, :path)
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    packages = Keyword.get_lazy(opts, :packages, &packages/0)

    with {:ok, file} <- read(path),
         {sections, refs, problems} <- resolve(file, env),
         {sections, sources} <- layer(sections, env, Keyword.get(opts, :env_layer, true)) do
      check(sections, sources, refs, problems, packages, path, opts)
    end
  end

  @doc """
  The built-in packages, as `%{app => [plugin module]}`: every plugin's
  package, and the packages those depend on that declare installation
  settings without holding a plugin (the plugin hosts' runtime, the
  WebAssembly framework).
  """
  @spec packages() :: %{atom() => [module()]}
  def packages do
    plugin_apps =
      PluginRegistry.known()
      |> Enum.group_by(&app_of/1)
      |> Map.delete(nil)

    runtimes =
      for app <- Map.keys(plugin_apps),
          dep <- app_dependencies(app),
          dep not in Map.keys(plugin_apps),
          Installation.schema_for_app(dep, []) != nil,
          into: %{},
          do: {dep, []}

    # The core's own plugins take no section: they are no package.
    runtimes |> Map.merge(plugin_apps) |> Map.delete(:alternera)
  end

  @doc "What the admin page shows: the report `load/1` gave at boot."
  @spec report() :: %{path: String.t() | nil, packages: [package_report()]}
  def report,
    do: Application.get_env(:alternera, :installation_settings, %{path: nil, packages: []})

  @doc "The plugins pinned on or off in the file, by plugin id."
  @spec pins() :: %{String.t() => boolean()}
  def pins, do: Application.get_env(:alternera, :plugin_pins, %{})

  ## Reading

  defp read(nil), do: {:ok, %{}}

  defp read(path) do
    case YamlElixir.read_from_file(path) do
      {:ok, nil} -> {:ok, %{}}
      {:ok, %{} = sections} -> {:ok, sections}
      {:ok, _other} -> {:error, ["#{path} must be a map of package names to sections"]}
      {:error, %{message: message}} -> {:error, ["#{path} is not valid YAML: #{message}"]}
      {:error, reason} -> {:error, ["#{path} could not be read: #{inspect(reason)}"]}
    end
  end

  # Each reference replaced by its value; `refs` holds the paths (with the
  # package first) of values that came from one.
  defp resolve(file, env) do
    {sections, {refs, problems}} =
      Enum.map_reduce(file, {MapSet.new(), []}, fn {app, section}, acc ->
        {section, acc} = resolve_value(section, [to_string(app)], env, acc)
        {{to_string(app), section}, acc}
      end)

    {Map.new(sections), refs, Enum.reverse(problems)}
  end

  defp resolve_value(%{} = map, at, env, acc) do
    {pairs, acc} =
      Enum.map_reduce(map, acc, fn {key, value}, acc ->
        {value, acc} = resolve_value(value, at ++ [to_string(key)], env, acc)
        {{to_string(key), value}, acc}
      end)

    {Map.new(pairs), acc}
  end

  defp resolve_value(list, at, env, acc) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.map_reduce(acc, fn {value, index}, acc ->
      resolve_value(value, at ++ [index], env, acc)
    end)
  end

  defp resolve_value(text, at, env, {refs, problems} = acc) when is_binary(text) do
    case Regex.run(@reference, text) do
      [_whole, "env", name] ->
        case Map.get(env, name) do
          nil -> {text, {refs, ["#{where(at)}: ${env:#{name}} is not set" | problems]}}
          value -> {value, {MapSet.put(refs, at), problems}}
        end

      [_whole, "file", file] ->
        case File.read(file) do
          {:ok, value} ->
            {String.trim_trailing(value, "\n"), {MapSet.put(refs, at), problems}}

          {:error, reason} ->
            {text,
             {refs, ["#{where(at)}: ${file:#{file}} cannot be read (#{reason})" | problems]}}
        end

      nil ->
        {text, acc}
    end
  end

  defp resolve_value(value, _at, _env, acc), do: {value, acc}

  ## The environment variables

  defp layer(sections, _env, false), do: {sections, %{}}

  defp layer(sections, env, true) do
    Enum.reduce(@env_layer, {sections, %{}}, fn {name, app, key, kind}, {sections, sources} ->
      case Map.get(env, name) do
        unset when unset in [nil, ""] ->
          {sections, sources}

        value ->
          value = if kind == :boolean, do: value != "false", else: value
          section = sections |> Map.get(to_string(app)) |> as_map() |> Map.put(key, value)

          {Map.put(sections, to_string(app), section),
           Map.put(sources, {to_string(app), key}, {:env, name})}
      end
    end)
  end

  defp as_map(%{} = map), do: map
  defp as_map(_other), do: %{}

  ## Checking

  defp check(sections, env_sources, refs, problems, packages, path, opts) do
    by_name = Map.new(packages, fn {app, modules} -> {Atom.to_string(app), {app, modules}} end)
    literal_secrets? = Keyword.get(opts, :literal_secrets, false)

    {results, problems} =
      Enum.reduce(Enum.sort(sections), {[], problems}, fn {name, section}, {results, problems} ->
        case Map.fetch(by_name, name) do
          :error ->
            {results, problems ++ ["#{name}: #{unknown_section(name)}"]}

          {:ok, {app, modules}} ->
            case check_section(app, modules, section, env_sources, refs, literal_secrets?) do
              {:ok, result} -> {[result | results], problems}
              {:error, more} -> {results, problems ++ more}
            end
        end
      end)

    case problems do
      [] -> {:ok, loaded(Enum.reverse(results), packages, path)}
      problems -> {:error, problems}
    end
  end

  defp check_section(app, modules, section, env_sources, refs, literal_secrets?) do
    name = Atom.to_string(app)

    with {:ok, section, pin} <- take_pin(name, modules, section),
         {:ok, schema} <- schema(app, modules, section),
         {:ok, values} <- cast(name, schema, section),
         :ok <- literal_secrets(name, schema, section, refs, env_sources, literal_secrets?) do
      sources =
        for {key, _value} <- values, into: %{} do
          key = Atom.to_string(key)

          source =
            cond do
              Map.has_key?(env_sources, {name, key}) -> Map.fetch!(env_sources, {name, key})
              Map.has_key?(section, key) -> :file
              true -> :default
            end

          {key, source}
        end

      {:ok,
       %{app: app, modules: modules, schema: schema, values: values, sources: sources, pin: pin}}
    end
  end

  defp take_pin(name, modules, section) when is_map(section) do
    case Map.pop(section, "enabled") do
      {nil, section} ->
        {:ok, section, nil}

      {pin, section} when is_boolean(pin) and modules != [] ->
        {:ok, section, pin}

      {_pin, _section} when modules == [] ->
        {:error, ["#{name}.enabled: #{name} holds no plugin to turn on or off"]}

      {_pin, _section} ->
        {:error, ["#{name}.enabled must be true or false"]}
    end
  end

  defp take_pin(_name, _modules, nil), do: {:ok, %{}, nil}
  defp take_pin(name, _modules, _section), do: {:error, ["#{name} must be a map of settings"]}

  # A section that holds only `enabled` needs no schema.
  defp schema(app, modules, section) do
    case Installation.schema_for_app(app, modules) do
      nil when section == %{} -> {:ok, []}
      nil -> {:error, ["#{app}: takes no installation settings"]}
      schema -> {:ok, schema}
    end
  end

  defp cast(_name, [], _section), do: {:ok, []}

  defp cast(name, schema, section) do
    case Installation.check(schema, section) do
      {:ok, values} -> {:ok, values}
      {:error, errors} -> {:error, Enum.map(errors, &Installation.error_text(name, &1))}
    end
  end

  defp literal_secrets(_name, _schema, _section, _refs, _env_sources, true), do: :ok

  defp literal_secrets(name, schema, section, refs, env_sources, false) do
    literal =
      for path <- Installation.secret_paths(schema, section),
          not MapSet.member?(refs, [name | path]),
          not Map.has_key?(env_sources, {name, hd(path)}),
          do:
            "#{name}.#{Installation.path_text(path)} is a secret: write it as " <>
              "${env:NAME} or ${file:/path}, not as its value"

    if literal == [], do: :ok, else: {:error, literal}
  end

  ## The outcome

  defp loaded(results, packages, path) do
    checked = Map.new(results, &{&1.app, &1})

    reports =
      for {app, modules} <- Enum.sort(packages),
          schema = Installation.schema_for_app(app, modules),
          schema != nil do
        case Map.fetch(checked, app) do
          {:ok, result} ->
            report(app, modules, schema, result.values, result.sources, [])

          :error ->
            report(app, modules, schema, defaults(schema), %{}, missing(schema))
        end
      end

    %{
      config: for(%{values: [_ | _] = values, app: app} <- results, do: {app, values}),
      pins:
        for(
          %{pin: pin, modules: modules} <- results,
          is_boolean(pin),
          module <- modules,
          into: %{},
          do: {module.__plugin__().id, pin}
        ),
      report: %{path: path, packages: reports}
    }
  end

  defp report(app, modules, schema, values, sources, missing) do
    sources =
      for {key, _value} <- values,
          into: %{},
          do: {Atom.to_string(key), Map.get(sources, Atom.to_string(key), :default)}

    %{
      app: app,
      plugins: Enum.map(modules, & &1.__plugin__().id),
      schema: schema,
      values: Installation.mask(schema, values),
      sources: sources,
      missing: missing
    }
  end

  defp defaults(schema) do
    case Installation.check(schema, %{}) do
      {:ok, values} ->
        values

      {:error, _errors} ->
        for %{key: key, default: default} <- schema, do: {String.to_atom(key), default}
    end
  end

  defp missing(schema) do
    case Installation.check(schema, %{}) do
      {:ok, _values} -> []
      {:error, errors} -> Enum.map(errors, &Installation.path_text(&1.path))
    end
  end

  ## Words

  defp where([app | path]),
    do: Installation.error_text(app, %{path: path, message: ""}) |> String.trim()

  defp app_of(module) do
    Code.ensure_loaded(module)

    case :application.get_application(module) do
      {:ok, app} -> app
      :undefined -> nil
    end
  end

  defp app_dependencies(app) do
    _loaded = Application.load(app)
    Application.spec(app, :applications) || []
  end

  # A loaded application that holds no plugin and declares no schema (a
  # resource package) is built in, but takes nothing from the file.
  defp unknown_section(name) do
    loaded? =
      Enum.any?(:application.loaded_applications(), fn {app, _d, _v} ->
        Atom.to_string(app) == name
      end)

    if loaded?,
      do: "takes no installation settings",
      else: "no package of that name is built in"
  end
end
