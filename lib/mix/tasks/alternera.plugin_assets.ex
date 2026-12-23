defmodule Mix.Tasks.Alternera.PluginAssets do
  @shortdoc "Writes the asset files that bring the plugin packages' JS hooks and CSS into the bundle"

  @moduledoc """
  A plugin package brings its step editor's JavaScript as colocated hooks
  (`<script :type={Phoenix.LiveView.ColocatedHook} name=".MyHook">` inside
  the editor's HEEx), which the LiveView compiler writes under
  `_build/<env>/phoenix-colocated/<app>/`, and its Tailwind classes in its
  `lib`. Neither reaches the bundle on its own: `assets/js/app.js` imports
  one `phoenix-colocated/<app>` module per application it knows, and
  `assets/css/app.css` scans the paths its `@source` lines name.

  A resource package brings its own UI the same way (spec 069,
  `Alternera.Resource.UI`).

  This task writes the two files that name the packages, from
  `Alternera.Pipelines.PluginRegistry.package_apps/0`, the applications
  of the resource packages `Alternera.Resources.Registry.domains/0`
  lists, the UI contract packages (the step editor contract, the resource UI
  contract and the UI kit under both), and any package a plugin's package
  depends on that is built on the editor contract itself (the plugin hosts'
  runtime, whose step editor the Camel and Command plugins render):

    * `assets/js/plugin_hooks.js` imports the hooks of every package
      application whose colocated directory exists and exports them merged
      as `pluginHooks`, which `app.js` spreads into the LiveSocket's hooks;
    * `assets/css/plugin_sources.css` holds an `@source` for each package's
      `lib` (wherever the dependency lives: `packages/`, `deps/`) and for its
      colocated output, and one for the proxy's own colocated output,
      imported by `app.css`. The colocated paths name this build's
      directory (`Mix.Project.build_path/0`, `_build/dev`), never a
      `_build/*` glob: Tailwind 4 walks the whole project to expand a
      wildcard there (`priv/`, `deps/`, `node_modules`, every env's
      `_build`), about 15 s a build, which a watcher woken by `mix test`'s
      writes under `_build/test` never caught up with. Each env's build
      writes its own, so a prod build in a tree that also holds a dev
      build still scans its own output.

  Both files are git-ignored, since a build with `config/plugins.exs` writes
  other content, and `mix assets.build` and `mix assets.deploy` run the task
  first, so a build never bundles a stale pair.

      mix alternera.plugin_assets
  """

  use Mix.Task
  # Classified with the registry it reads.
  use Boundary, classify_to: Alternera.Plugins

  alias Alternera.Pipelines.PluginRegistry

  @js_path "assets/js/plugin_hooks.js"
  @css_path "assets/css/plugin_sources.css"

  # The editor contract package: its components (`icon/1`) render inside
  # every package editor, so its lib is scanned too.
  @editor_app :alternera_plugin_editor

  # The UI contract packages besides it: the look both contracts draw with
  # (and the chart's hook), and a resource package's UI contract.
  @contract_apps [:alternera_ui_kit, :alternera_resource_ui]

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("compile")
    {js, css} = render()
    write(@js_path, js)
    write(@css_path, css)
    :ok
  end

  @doc "The generated JS and CSS for this build, as `{js, css}`."
  @spec render() :: {String.t(), String.t()}
  def render do
    plugins = PluginRegistry.package_apps()

    apps =
      Enum.uniq(
        [@editor_app | @contract_apps] ++
          plugins ++ Enum.flat_map(plugins, &editor_dependencies/1) ++ resource_apps()
      )

    {render_js(with_hooks(apps)),
     render_css(apps, relative(Path.expand("assets/css"), Mix.Project.build_path()))}
  end

  # The applications of the resource packages this build hosts: a package's
  # own UI (`Alternera.Resource.UI`) is in its lib.
  defp resource_apps do
    for domain <- Alternera.Resources.Registry.domains(),
        app = Application.get_application(domain),
        app != :alternera,
        uniq: true,
        do: app
  end

  # The packages a plugin's package is built on that are built on the editor
  # contract themselves, so hold markup of their own: the plugin hosts'
  # runtime, whose step editor the Camel and Command plugins render.
  defp editor_dependencies(app) do
    for dep <- applications(app),
        dep != @editor_app,
        @editor_app in applications(dep),
        do: dep
  end

  defp applications(app) do
    case Application.load(app) do
      :ok -> :ok
      {:error, {:already_loaded, ^app}} -> :ok
      {:error, reason} -> Mix.raise("Cannot load #{app}: #{inspect(reason)}")
    end

    Application.spec(app, :applications) || []
  end

  @doc "The path of the generated JS file, from the project root."
  def js_path, do: @js_path

  @doc "The path of the generated CSS file, from the project root."
  def css_path, do: @css_path

  # A `phoenix-colocated/<app>` import resolves only once the LiveView
  # compiler wrote that application's directory, which it does for an
  # application with a colocated hook or stylesheet.
  defp with_hooks(apps) do
    Enum.filter(apps, fn app ->
      File.exists?(
        Path.join([Mix.Project.build_path(), "phoenix-colocated", to_string(app), "index.js"])
      )
    end)
  end

  @doc false
  def render_js(apps) do
    imports =
      Enum.map_join(apps, "", fn app ->
        ~s|import { hooks as #{app} } from "phoenix-colocated/#{app}";\n|
      end)

    spread = Enum.map_join(apps, "", &" ...#{&1},")

    """
    // Generated by `mix alternera.plugin_assets`; do not edit. The colocated
    // hooks of the plugin packages, merged for app.js.
    #{imports}
    export const pluginHooks = {#{String.trim_trailing(spread, ",")}#{if spread == "", do: "", else: " "}};
    """
  end

  @doc false
  # `build` is this build's directory relative to `assets/css`
  # (`../../_build/dev`).
  def render_css(apps, build) do
    sources =
      Enum.map_join(apps, "", fn app ->
        lib = Path.join(relative_dep_path(app), "lib/**/*.ex")

        ~s|@source "#{lib}";\n| <>
          ~s|@source "#{build}/phoenix-colocated/#{app}/*/";\n|
      end)

    """
    /* Generated by `mix alternera.plugin_assets`; do not edit. The plugin
       packages' lib and colocated output, so a class named only in a
       package is generated, and the proxy's own colocated output. The
       build directory is this build's own: a `_build/*` glob makes
       Tailwind walk the whole project. */
    @source "#{build}/phoenix-colocated/alternera/*/";
    #{sources}\
    """
  end

  # The dependency's directory relative to `assets/css`, where the
  # generated file sits: `../../packages/alternera_plugin_map`, or
  # `../../deps/<app>` for one from Hex. `Path.relative_to/2` only strips a
  # prefix, so the `..` segments are counted here.
  defp relative_dep_path(app) do
    case Map.fetch(Mix.Project.deps_paths(), app) do
      {:ok, path} -> relative(Path.expand("assets/css"), Path.expand(path))
      :error -> Mix.raise("#{app} is not a dependency of this project")
    end
  end

  defp relative(from, to) do
    {from_rest, to_rest} = drop_common(Path.split(from), Path.split(to))
    Path.join(Enum.map(from_rest, fn _segment -> ".." end) ++ to_rest)
  end

  defp drop_common([same | from], [same | to]), do: drop_common(from, to)
  defp drop_common(from, to), do: {from, to}

  defp write(path, content) do
    if File.exists?(path) and File.read!(path) == content do
      Mix.shell().info("#{path} is up to date")
    else
      File.write!(path, content)
      Mix.shell().info("wrote #{path}")
    end
  end
end
