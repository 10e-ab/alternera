defmodule AlterneraProxy.PluginWasmFramework.Language do
  @moduledoc """
  What every language step shares, the way `PluginHosts.Step` is shared by
  the plugin hosts' steps: a language plugin holds a `%Language{}` naming
  itself and its module, and delegates its callbacks here.

      def language do
        %Language{
          plugin: __MODULE__,
          name: "JavaScript",
          module_path: Application.app_dir(:alternera_plugin_javascript, "priv/javascript.wasm"),
          editor_mode: "javascript",
          starter: %{request: "return req.body", response: "return res.body"},
          editor: AlterneraProxy.Plugins.Javascript.Editor,
          help: &AlterneraProxy.Plugins.Javascript.Editor.help/1,
          format_worker: "/assets/js/js_format_worker.js",
          body_factor: 12
        }
      end

      def init(settings), do: Language.init(language(), settings)
      def load(settings), do: Language.load_step(language(), settings)
      def call(inputs, opts, context), do: Language.call(language(), inputs, opts, context)
      def editor, do: AlterneraProxy.Plugins.Javascript.Editor

  `language/0` builds the struct per call rather than holding it in a
  module attribute, so `module_path` is the installation's path, not the
  build machine's.

  The plugin declares `directional: true, stoppable: true, run_in_task:
  true, body_handles: true` and no `streams:`. It also implements
  `Plugin.Provisional.Editing`: `initial_settings(side)` from
  `initial_settings/2` here, so a step just added starts from the
  language's starter, and `configuration_toggle?/0` true, since the
  editor draws a Configuration toggle.

  Its editor is a LiveComponent of its own that hands the language and
  its callbacks to the shared `PluginWasmFramework.StepEditor`:

      defmodule AlterneraProxy.Plugins.Javascript.Editor do
        use Phoenix.LiveComponent

        alias AlterneraProxy.Plugins.Javascript
        alias AlterneraProxy.PluginWasmFramework.StepEditor

        @impl true
        def update(assigns, socket),
          do: StepEditor.update(Javascript.language(), assigns, socket)

        @impl true
        def handle_event(event, params, socket),
          do: StepEditor.handle_event(Javascript.language(), event, params, socket)

        @impl true
        def handle_async(name, result, socket),
          do: StepEditor.handle_async(Javascript.language(), name, result, socket)

        @impl true
        def render(assigns), do: StepEditor.render(Javascript.language(), assigns)

        # What the Help disclosure shows; `direction` and `prefix` given.
        def help(assigns), do: ~H"<p>The script reads req and, on the response, res.</p>"
      end

  ## Settings

  Close to Script's, so what a user knows carries over:

    * `direction`: `request` or `response` (`answer` in an Implementation
      of own steps, as Script);
    * `source`: the script, at most 64 KiB of UTF-8, checked on save by
      the module's `alternera_check` (a syntax error refuses the save with
      its line); blank, the step does nothing;
    * `target`, or the To list `targets` (`Plugin.Targets`): where the
      returned value goes (the direction's whole body when neither is
      given; a body target is a whole body, never a path in it), and
      `outputs` rows, each a name the script sets in `outputs`;
    * `reads_body`: whether the step holds its direction's body for the
      script. Script works this out from its Lua text; a language step
      declares it. On by default, since a body transform is the common
      case; off, the step runs on the head and holds no body (unless its
      target is its own whole body, which it then replaces without having
      read it);
    * `memory_limit`: `PluginWasmFramework.MemoryLimit`.

  A step's time limit is not a setting here, as it is not in Script: the
  call runs within the step's time left (`time_left_ms`).

  ## What the script gets

  The request frame's env (`PluginWasmFramework.Frame`): `req` (headers
  with lower-case names, query, content type, the request facts a
  template reads, `path_params`), in a response step `res` (headers,
  content type, status), `vars`, `steps`, `input`, `context`, `err` in a
  catch or On error, `own` (`req` or `res`), and `mode`: `string` when the
  target takes a string (a body, a header, a query parameter), `value`
  when it takes any JSON value (a variable). Each message has
  `body_size`, nil when the step holds no body of it; the script reads a
  held body through `body_read`. A response step does not hold the
  request body.

  ## Results, as `Plugins.Script` maps them

    * a returned value goes to the target: a string for a string target
      (any other JSON value there is `invalid_result`), any JSON value
      for a variable; returning the whole body unchanged writes nothing;
    * nothing returned leaves the target as it was (`{:skip,
      :no_result}`);
    * a content type with a whole body sets the message's
      `Content-Type`; with any other target it is ignored;
    * `outputs` are the step's `outputs` output, written by its To rows;
      what it returned is its `body` output;
    * `fail(type, message, status)` is that error, on purpose;
    * a script error is `script_error` with its line (`line N: …`);
    * a trap is `script_error`, `timeout` past the time left, and a
      refused allocation (whatever the script did with it) is
      `memory_limit`, naming the setting that applied;
    * an unusable result is `invalid_result`;
    * a host call's failure the script did not handle fails the step
      with its type (`store_*`, `unresolved_variable`, a called
      pipeline's).

  After a read from a store marked secret the step marks every place it
  wrote as secret and scrubs its failures (`HostCalls`, `Plugin.Provisional.SecretReads`),
  as Script does. The guest's memory at the end of the call is the
  step's summary `memory` ("3 of 4 MiB").

  ## A module uploaded into the step

  A language with `step_module?: true` runs no shipped interpreter: the
  user uploads a compiled module into the step (`PluginWasmFramework.Upload`,
  stored through `Plugin.Provisional.Files`), and the step's settings pin
  it by digest:

    * `module`: `%{"digest" => "sha256:<hex>", "name" => "transform.wasm"}`;
      the digest alone decides which file runs, the name is the step's
      label for it;
    * `bindings`: for each kind (`stores`, `pipelines`, `variables`,
      `secrets`), the module's declared parameter names to the tenant's
      real names (`PluginWasmFramework.Uses`); a save refuses a declared
      parameter left unbound;
    * `source` is the step's configuration text, handed to the module as
      the request frame's source and checked on save by its
      `alternera_check`; empty is an empty text, not "do nothing".

  A run checks first that the step's tenant stored the file
  (`Files.info/3`, remembered per node), so a step never runs a digest
  only another tenant uploaded, though the compiled module is shared by
  digest (`UploadedModules`). On a miss the module compiles before the
  call, one compile at a time on the node, waiting at most
  the step's time left less a margin, and at most
  `UploadedModules.compile_wait_ms/0` (then `module_not_ready`); the
  wait comes out of the time the run then has. Host calls go through the
  module's declaration and the step's bindings (`Uses.translate/3`).
  `init/1` has no tenant: it checks the configuration and the bindings
  against the file found by digest alone (`Files.any_bytes/2`); that the
  tenant stored it is checked by the application when the pipeline is
  saved (`pinned_files/1`).

  ## Memory and the held-bytes budget

  Before the call the step claims what it brings into the call against
  the application's held-bytes budget (`Plugin.Host.claim_held_bytes/2`,
  one byte per byte: the request frame and the body it holds) and gives
  it back after. The guest's own memory is not claimed: it is bounded per
  call by the memory limit and the node's ceiling, and claiming the whole
  limit for every call would refuse steps under load that use a fraction
  of it. A refused claim fails the step as the application's own refusals
  do (`Plugin.Host.claim_refusal/2`).
  """

  require Logger

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Error
  alias AlterneraProxy.Plugin.Host
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Analysis
  alias AlterneraProxy.Plugin.Provisional.Calls
  alias AlterneraProxy.Plugin.Provisional.Files
  alias AlterneraProxy.Plugin.Provisional.Reads
  alias AlterneraProxy.Plugin.Provisional.Reductions
  alias AlterneraProxy.Plugin.Provisional.SecretReads
  alias AlterneraProxy.Plugin.Provisional.Store
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Plugin.Variables
  alias AlterneraProxy.PluginWasmFramework.Frame
  alias AlterneraProxy.PluginWasmFramework.HostCalls
  alias AlterneraProxy.PluginWasmFramework.MemoryLimit
  alias AlterneraProxy.PluginWasmFramework.Modules
  alias AlterneraProxy.PluginWasmFramework.Runtime
  alias AlterneraProxy.PluginWasmFramework.UploadedModules
  alias AlterneraProxy.PluginWasmFramework.Uses

  @enforce_keys [:plugin, :name, :editor_mode, :starter, :editor]
  defstruct [
    :plugin,
    :name,
    :editor_mode,
    :starter,
    :editor,
    module_path: nil,
    step_module?: false,
    help: nil,
    format_worker: nil,
    body_factor: 8
  ]

  @typedoc """
  A language: its plugin module, the name a user sees ("JavaScript"),
  the path of its built `.wasm`, the starter source for each side and
  the step editor (its own LiveComponent over `StepEditor`). For that
  editor:

    * `editor_mode`: the `data-language` the proxy's code editor gets,
      a language the plugin registers in the code editor ("javascript");
      one it does not know is plain text;
    * `help`: a function component (`&Mod.help/1`) shown under the
      editor's Help disclosure, given the assigns `direction`
      (`"request"`, `"response"` or `"answer"`) and `prefix`; nil, no
      Help disclosure;
    * `format_worker`: the static path of the Web Worker the Format
      button formats the source with (`"/assets/js/js_format_worker.js"`);
      nil, no Format button;
    * `step_module?`: true for a step whose module the user uploads into
      the step (`module_path` nil): see "A module uploaded into the step";
    * `body_factor`: the multiple of the body a Body × memory limit
      starts at, and takes when a setting names none: about what the
      interpreter needs for a JSON body it decodes and encodes again
      (`MemoryLimit`); 8 unless the language says otherwise.
  """
  @type t :: %__MODULE__{
          plugin: module(),
          name: String.t(),
          module_path: Path.t() | nil,
          step_module?: boolean(),
          editor_mode: String.t(),
          starter: %{request: String.t(), response: String.t()},
          editor: AlterneraProxy.Plugin.editor(),
          help: (map() -> Phoenix.LiveView.Rendered.t()) | nil,
          format_worker: String.t() | nil,
          body_factor: pos_integer()
        }

  @keys ~w(direction source target targets reads_body memory_limit)
  @step_module_keys ~w(module bindings)
  @digest ~r/\Asha256:([0-9a-f]{64})\z/
  @max_name_bytes 255
  @max_source_bytes 64 * 1024
  # The runtime's deadline is the step's time left less this: a call
  # ends a little after its deadline (wasmex answers nothing at a
  # timeout and `Runtime.Wasmex` waits 50 ms past it; `Runtime.Port`
  # waits for the host's time-out answer), and the step must answer
  # before the runner stops it at its time left, with room for a loaded
  # node.
  @deadline_margin_ms 200
  @default_time_ms 10_000
  @check_time_ms 2_000

  ## Starting

  @doc """
  Compiles the language's module once on this node (`Modules.load/2`):
  call it from the plugin package's application `start/2`, so the first
  request does not wait 150 to 500 ms for it.
  """
  @spec load(t()) :: {:ok, Modules.t()} | {:error, String.t()}
  def load(%__MODULE__{module_path: path}) when is_binary(path), do: Modules.load(path)

  ## Settings

  @doc "What a step produces: the returned value (`body`) and the named `outputs`."
  @spec outputs() :: [AlterneraProxy.Plugin.output()]
  def outputs do
    [
      %{
        name: "body",
        label: "Returned value",
        description: "What the script returns, with the content type it sets",
        kind: :body,
        keyed?: false,
        default?: true
      },
      %{
        name: "outputs",
        label: "Named value",
        description: "A value the script sets in its outputs, by name",
        kind: :value,
        keyed?: true,
        default?: false
      }
    ]
  end

  @doc "The largest source a step takes, in bytes."
  @spec max_source_bytes() :: pos_integer()
  def max_source_bytes, do: @max_source_bytes

  @doc """
  Checks a step's settings and prepares them (`AlterneraProxy.Plugin.init/1`),
  the source compiled by the module's `alternera_check`.
  """
  @spec init(t(), term()) :: {:ok, map()} | {:error, [String.t()]}
  def init(lang, settings), do: init(lang, settings, true)

  @doc """
  Prepares saved settings for a run (`AlterneraProxy.Plugin.load/1`) as
  `init/2` does, without compiling the source again: it was checked when
  it was saved, and a load prepares every step of a tenant's pipelines.
  A source that no longer compiles fails its runs as a `script_error`.
  """
  @spec load_step(t(), term()) :: {:ok, map(), [String.t()]} | {:error, [String.t()]}
  def load_step(lang, settings) do
    with {:ok, opts} <- init(lang, settings, false), do: {:ok, opts, []}
  end

  defp init(%__MODULE__{} = lang, settings, check?) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    with :ok <- known_keys(lang, settings),
         {:ok, step_module} <- step_module(lang, settings, check?),
         {:ok, direction, access} <- direction(lang, settings["direction"]),
         {:ok, reads_body?} <- reads_body(lang, settings["reads_body"]),
         {:ok, memory} <-
           prefixed(
             MemoryLimit.parse(settings["memory_limit"], reads_body?, lang.body_factor),
             lang
           ),
         {:ok, target, rows} <- targets(lang, settings, direction, access),
         {:ok, source} <- source(lang, settings["source"], check?, step_module) do
      {:ok,
       %{
         step_module: step_module,
         direction: direction,
         answer?: access == :answer,
         source: source,
         target: target,
         target_row?:
           target != nil and
             (Map.has_key?(settings, "target") or Map.has_key?(settings, "targets")),
         outputs: rows,
         reads_body: reads_body?,
         memory: memory
       }}
    else
      {:error, messages} when is_list(messages) -> {:error, messages}
      {:error, message} -> {:error, [message]}
    end
  end

  defp init(%__MODULE__{name: name}, _settings, _check?),
    do: {:error, ["#{name} settings must be an object"]}

  defp known_keys(lang, settings) do
    keys = if lang.step_module?, do: @keys ++ @step_module_keys, else: @keys

    case Map.keys(settings) -- keys do
      [] ->
        :ok

      unknown ->
        {:error, "Unknown #{lang.name} setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp direction(_lang, "request"), do: {:ok, :request, :request}
  defp direction(_lang, "response"), do: {:ok, :response, :response}
  defp direction(_lang, "answer"), do: {:ok, :request, :answer}
  defp direction(lang, nil), do: {:error, "#{lang.name} needs a direction: request or response"}

  defp direction(lang, other),
    do: {:error, "#{lang.name} direction must be request or response, got #{inspect(other)}"}

  defp reads_body(_lang, nil), do: {:ok, true}
  defp reads_body(_lang, value) when is_boolean(value), do: {:ok, value}

  defp reads_body(lang, other),
    do: {:error, "#{lang.name}: reads_body is true or false, got #{inspect(other)}"}

  defp prefixed({:error, message}, lang), do: {:error, "#{lang.name} " <> message}
  defp prefixed(ok, _lang), do: ok

  # The To list: its body row is the target, the rest outputs rows; without
  # one, the single `target`, its direction's whole body by default.
  defp targets(lang, %{"targets" => _rows} = settings, direction, access) do
    case Targets.parse(settings, outputs(), access) do
      {:ok, rows} ->
        case Enum.split_with(rows, &(&1.output == "body")) do
          {[], output_rows} ->
            {:ok, nil, output_rows}

          {[row], output_rows} ->
            with {:ok, target} <- target(lang, Location.to_settings(row.to), direction, access),
                 do: {:ok, target, output_rows}

          {_several, _rows} ->
            {:error, "#{lang.name}: the returned value goes to one place: one Result row"}
        end

      {:error, message} ->
        {:error, "#{lang.name}: " <> message}
    end
  end

  defp targets(lang, settings, direction, access) do
    with {:ok, target} <- target(lang, settings["target"], direction, access),
         do: {:ok, target, []}
  end

  defp target(_lang, nil, _direction, :answer), do: {:ok, %{in: :response_body, path: nil}}
  defp target(_lang, nil, direction, _access), do: {:ok, own_location(direction)}

  defp target(lang, settings, _direction, access) do
    with {:ok, target} <- prefix_error(Location.parse(settings), "#{lang.name} target: "),
         :ok <- whole_body(lang, target),
         :ok <- prefix_error(Location.allowed(target, access, :write), "#{lang.name}: ") do
      {:ok, target}
    end
  end

  defp prefix_error({:error, message}, prefix), do: {:error, prefix <> message}
  defp prefix_error(ok, _prefix), do: ok

  defp whole_body(lang, %{in: kind, path: [_ | _]}) when kind in [:request_body, :response_body],
    do:
      {:error,
       "#{lang.name} target: a script writes a whole body; to change one field, decode and encode the body in the script"}

  defp whole_body(_lang, _target), do: :ok

  # The uploaded module a step pins and its bindings. With `check?` the
  # module is found by digest (compiled when this node has not yet) and
  # the bindings checked against what it declares; a load checks the
  # shape only, and the run checks the rest.
  defp step_module(%__MODULE__{step_module?: false}, _settings, _check?), do: {:ok, nil}

  defp step_module(lang, settings, check?) do
    with {:ok, digest, name} <- module_setting(lang, settings["module"]),
         {:ok, bindings} <- prefixed_bindings(lang, settings["bindings"]),
         {:ok, entry} <- if(check?, do: any_entry(lang, digest), else: {:ok, nil}),
         :ok <- if(entry, do: bound(lang, entry.uses, bindings), else: :ok) do
      {:ok, %{digest: digest, name: name, bindings: bindings, entry: entry}}
    end
  end

  defp module_setting(lang, nil),
    do: {:error, "#{lang.name} needs a module: upload a compiled .wasm file into the step"}

  defp module_setting(lang, %{} = module) do
    module = Map.new(module, fn {key, value} -> {to_string(key), value} end)

    with [] <- Map.keys(module) -- ~w(digest name),
         digest when is_binary(digest) <- module["digest"],
         [_all, hex] <- Regex.run(@digest, digest),
         name when is_binary(name) and name != "" and byte_size(name) <= @max_name_bytes <-
           module["name"] do
      {:ok, hex, name}
    else
      [_ | _] = unknown ->
        {:error, "#{lang.name} module: unknown key(s) #{Enum.join(Enum.sort(unknown), ", ")}"}

      _other ->
        {:error,
         ~s(#{lang.name} module must be {"digest": "sha256:<64 hex digits>", "name": "file.wasm"})}
    end
  end

  defp module_setting(lang, _other), do: module_setting(lang, :bad)

  defp prefixed_bindings(lang, bindings) do
    case Uses.bindings(bindings) do
      {:ok, bindings} -> {:ok, bindings}
      {:error, message} -> {:error, "#{lang.name} " <> message}
    end
  end

  defp bound(lang, uses, bindings) do
    case Uses.check_bindings(uses, bindings) do
      [] -> :ok
      problems -> {:error, Enum.map(problems, &"#{lang.name}: #{&1}")}
    end
  end

  # The module by digest alone, whichever tenant stored it: a save has no
  # tenant here (see the moduledoc).
  defp any_entry(lang, digest) do
    plugin_id = lang.plugin.__plugin__().id

    case UploadedModules.fetch(digest, fn -> any_bytes(plugin_id, digest) end) do
      {:ok, entry} ->
        {:ok, entry}

      :not_ready ->
        {:error,
         "#{lang.name}: the module is still being compiled on this node; save again shortly"}

      {:error, message} ->
        {:error, "#{lang.name} module sha256:#{digest}: #{message}"}
    end
  end

  defp any_bytes(plugin_id, digest) do
    case Files.any_bytes(plugin_id, digest) do
      {:ok, bytes} -> {:ok, bytes}
      :not_found -> {:error, "no such module is stored"}
      {:error, message} -> {:error, "it could not be read (#{message})"}
    end
  end

  # A module's configuration is checked by the module, empty or not.
  defp source(lang, nil, check?, %{} = step_module), do: source(lang, "", check?, step_module)
  defp source(_lang, nil, _check?, nil), do: {:ok, nil}

  defp source(lang, source, check?, step_module) when is_binary(source) do
    cond do
      step_module == nil and String.trim(source) == "" ->
        {:ok, nil}

      byte_size(source) > @max_source_bytes ->
        {:error,
         "#{lang.name} source is #{byte_size(source)} bytes; at most #{@max_source_bytes}"}

      not String.valid?(source) ->
        {:error, "#{lang.name} source is not valid UTF-8"}

      not check? ->
        {:ok, source}

      true ->
        checked(lang, source, step_module)
    end
  end

  defp source(lang, other, _check?, _step_module),
    do: {:error, "#{lang.name} source must be text, got #{inspect(other, limit: 3)}"}

  # A module's configuration is checked by the module, a source by the
  # language's.
  defp checked(lang, source, nil) do
    case check(lang, source) do
      :ok -> {:ok, source}
      {:error, problems} -> {:error, Enum.map(problems, &"#{lang.name} does not compile: #{&1}")}
    end
  end

  defp checked(lang, source, step_module) do
    case check_with(lang, step_module.entry.module, source) do
      :ok ->
        {:ok, source}

      {:error, problems} ->
        {:error, Enum.map(problems, &"#{lang.name} configuration is refused: #{&1}")}
    end
  end

  @doc """
  Compiles `source` without running it (the module's `alternera_check`):
  `:ok`, or the problems as `"line N: message"`.
  """
  @spec check(t(), String.t()) :: :ok | {:error, [String.t()]}
  def check(%__MODULE__{} = lang, source) do
    case load(lang) do
      {:ok, module} -> check_with(lang, module, source)
      {:error, message} -> {:error, ["the language module is not available: #{message}"]}
    end
  end

  @doc """
  As `check/2`, with the module given: a module uploaded into a step
  (`UploadedModules`) checks its configuration this way.
  """
  @spec check_with(t(), Modules.t(), String.t()) :: :ok | {:error, [String.t()]}
  def check_with(%__MODULE__{}, module, source) do
    limits = %{timeout_ms: @check_time_ms, memory_bytes: MemoryLimit.ceiling_mib() * 1_048_576}

    with {{:ok, json}, _stats, _state} <-
           module.runtime.call(module.prepared, "alternera_check", source, limits, no_host()),
         :ok <- Frame.decode_check(json) do
      :ok
    else
      {:error, problems} when is_list(problems) ->
        last = source_lines(source)

        {:error,
         Enum.map(problems, fn {line, message} -> at_line(within(line, last), message) end)}

      {other, _stats, _state} ->
        {:error, ["the source could not be checked: #{failure_text(other)}"]}
    end
  end

  defp no_host, do: Runtime.no_host()

  # A guest that wraps the source (JavaScript's `(function () {<source>\n})`)
  # puts an error at the end of input on the wrapper's closing line, one
  # past the source's last: that is the last line the editor can mark.
  defp within(line, last) when is_integer(line) and line > last, do: last
  defp within(line, _last), do: line

  defp source_lines(source), do: source |> String.split("\n") |> length()

  defp at_line(nil, message), do: message
  defp at_line(line, message), do: "line #{line}: #{message}"

  @doc "`Response: JavaScript, 12 lines`."
  @spec describe(t(), term()) :: String.t()
  def describe(%__MODULE__{name: name} = lang, settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    direction =
      case settings["direction"] do
        direction when direction in ~w(request response) -> String.capitalize(direction)
        "answer" -> "Answer"
        _other -> "No direction"
      end

    lines =
      case settings["source"] do
        source when is_binary(source) and source != "" ->
          count = source |> String.trim_trailing() |> String.split("\n") |> length()
          "#{count} line#{if count == 1, do: "", else: "s"}"

        _none ->
          "no source"
      end

    if lang.step_module?,
      do: "#{direction}: #{name}, #{module_label(settings["module"])}",
      else: "#{direction}: #{name}, #{lines}"
  end

  def describe(%__MODULE__{name: name}, _settings), do: "#{name}: none"

  defp module_label(%{"digest" => "sha256:" <> hex, "name" => file}) when is_binary(file),
    do: "#{file}, sha256:#{String.slice(hex, 0, 8)}…"

  defp module_label(_none), do: "no module"

  @doc "The settings a new step starts with on `side`: the language's starter."
  @spec initial_settings(t(), :request | :response) :: map()
  def initial_settings(%__MODULE__{starter: starter}, side),
    do: %{"source" => Map.fetch!(starter, side), "reads_body" => true}

  @doc """
  The stored files a step's settings pin
  (`Plugin.Provisional.Files.pinned_files/1`): its module's, with the
  step's name for it.
  """
  @spec pinned_files(map()) :: [AlterneraProxy.Plugin.Provisional.Files.pinned()]
  def pinned_files(settings) do
    case settings["module"] || settings[:module] do
      %{"digest" => "sha256:" <> hex} = module when is_binary(hex) ->
        name = module["name"]
        [%{digest: hex, name: if(is_binary(name), do: name)}]

      _none ->
        []
    end
  end

  @doc "The settings schema (`AlterneraProxy.Plugin.settings_schema/0`)."
  @spec settings_schema(t()) :: [AlterneraProxy.Plugin.schema_field()]
  def settings_schema(%__MODULE__{name: name} = lang) do
    [
      %{
        key: "direction",
        type: :enum,
        required: true,
        values: ~w(request response),
        description:
          "When the script runs: on the request, or on the response, where it reads the response too."
      },
      %{
        key: "source",
        configurable: false,
        type: :string,
        required: false,
        description:
          "The #{name} script, at most #{div(@max_source_bytes, 1024)} KiB; it must compile. It reads `req`, the request, and in a response step `res`, the response (headers with lower-case names, the content type, and the body through its reader when the step reads its body), `vars`, `steps`, `input` and `context`, and in a catch or On error `err`; it may set named values in `outputs`. What it returns goes to `target`: a string for a body, a header or a query parameter, any JSON value for a variable; nothing leaves the target as it was. Each call runs with the step's time left and the memory limit. Without a source the step does nothing."
      },
      %{
        key: "reads_body",
        configurable: false,
        type: :boolean,
        required: false,
        description:
          "Whether the step holds its direction's body for the script; on when absent. Off, the step runs on the message's head and holds no body."
      },
      %{
        key: "memory_limit",
        configurable: false,
        type: :map,
        required: false,
        description:
          ~s[The memory one call may use: {"mode": "flat", "mib": 4} (the default, enough for a JSON body up to about 300 KB), or {"mode": "body", "factor": #{lang.body_factor}}, a multiple of the body the step holds, never under #{MemoryLimit.floor_mib()} MiB. This node allows at most #{MemoryLimit.ceiling_mib()} MiB per call.]
      },
      Location.schema_field(
        "target",
        "Where the returned value goes. Defaults to the whole body of the step's direction.",
        false
      ),
      Targets.schema_field(
        outputs(),
        "The returned value goes to one place at most (a Result row); outputs rows each take a name the script sets in its outputs."
      )
    ]
  end

  @doc """
  The errors a step may fail with (`AlterneraProxy.Plugin.raises/1`): the
  limits', a script error, and `:others`, since the types a script's
  `fail` names cannot be read from a source the proxy does not parse.
  """
  @spec raises(t(), map()) :: [String.t() | :others]
  def raises(%__MODULE__{step_module?: true}, _settings),
    do: [
      "script_error",
      "timeout",
      "memory_limit",
      "invalid_result",
      "body_too_large",
      "module_not_found",
      "module_not_ready",
      "not_declared",
      "not_bound",
      :others
    ]

  def raises(_lang, _settings),
    do: ["script_error", "timeout", "memory_limit", "invalid_result", "body_too_large", :others]

  @doc "As Script: a step that names no place, or whose To rows write the response, makes one."
  @spec produces_response?(map()) :: boolean()
  def produces_response?(settings) do
    (not Map.has_key?(settings, "target") and not Map.has_key?(settings, "targets")) or
      Analysis.rows_write_response?(settings)
  end

  ## What the proxy reads of a step

  @doc """
  `[]`: a script may call any pipeline by a name built at run time, and
  the proxy cannot read the calls out of a source it does not parse. A
  list, even empty, says the step calls with inputs the proxy cannot see
  (`Plugin.Provisional.Analysis.pipelines_called/1`): no pipeline's input
  is reported as never passed, and no pipeline counts as uncalled because
  of it. Callees are found by name when the call runs, and a release
  holds every pipeline of the tenant, so nothing needs the names ahead.
  The cost: the flow draws no edge to a callee, and a renamed pipeline is
  not renamed in the source.
  """
  @spec pipelines_called(map()) :: [String.t()]
  def pipelines_called(_settings), do: []

  @doc """
  For a module uploaded into the step: the pipelines its bindings name,
  the only ones it can call, so the flow draws them and a cycle check
  sees them. A renamed pipeline is not renamed in the bindings: the
  binding then names a pipeline that no longer exists, and the call
  answers `not_found` until the step is bound again.
  """
  @spec bound_pipelines(map()) :: [String.t()]
  def bound_pipelines(settings), do: settings |> bound_names("pipelines") |> Enum.sort()

  @doc """
  For a module uploaded into the step: the named stores its bindings
  name, as `{reads, writes}` (`Plugin.Provisional.Analysis.stores/1`).
  The operations a module declares on a store are in the module, not in
  the settings, so every bound store counts as read and written.
  """
  @spec bound_stores(map()) :: {[String.t()], [String.t()]}
  def bound_stores(settings) do
    names = settings |> bound_names("stores") |> Enum.sort()
    {names, names}
  end

  @doc """
  For a module uploaded into the step: `settings` with every store
  binding that names `old` naming `new` (`Plugin.Provisional.Analysis.rename/4`).
  A store is the only name of the proxy's the bindings hold that
  `stores/1` reports, so any other kind is `:unknown`.
  """
  @spec rename_bound(map(), atom() | tuple(), String.t(), String.t()) :: {:ok, map()} | :unknown
  def rename_bound(settings, :store, old, new) do
    key = if Map.has_key?(settings, :bindings), do: :bindings, else: "bindings"

    case Map.get(settings, key) do
      %{} = bindings ->
        {:ok, Map.put(settings, key, rename_in_kind(bindings, "stores", old, new))}

      _none ->
        {:ok, settings}
    end
  end

  def rename_bound(_settings, _kind, _old, _new), do: :unknown

  defp rename_in_kind(bindings, kind, old, new) do
    key =
      if Map.has_key?(bindings, String.to_existing_atom(kind)),
        do: String.to_existing_atom(kind),
        else: kind

    case Map.get(bindings, key) do
      %{} = names ->
        Map.put(
          bindings,
          key,
          Map.new(names, fn {param, name} -> {param, if(name == old, do: new, else: name)} end)
        )

      _none ->
        bindings
    end
  end

  defp bound_names(settings, kind) do
    case settings["bindings"] || settings[:bindings] do
      %{} = bindings ->
        case Map.get(bindings, kind) || Map.get(bindings, String.to_existing_atom(kind)) do
          %{} = names -> names |> Map.values() |> Enum.filter(&is_binary/1) |> Enum.uniq()
          _none -> []
        end

      _none ->
        []
    end
  end

  @doc "True: a script may read a tenant variable by a name built at run time."
  @spec tenant_vars_unseen?(map()) :: boolean()
  def tenant_vars_unseen?(settings), do: source_of(settings) != nil

  defp source_of(settings) do
    case Map.get(settings, "source") || Map.get(settings, :source) do
      source when is_binary(source) -> if String.trim(source) == "", do: nil, else: source
      _none -> nil
    end
  end

  ## The signature

  @doc """
  The step's signature (`AlterneraProxy.Plugin.signature/2`). Nothing can
  be read from a source the proxy does not parse, so the step reads the
  whole exchange (`reads_any`: the variables and step outputs as parts),
  may read the tenant's variables by any name and hand on a secret's
  reference. Its own body is read when `reads_body` is on or its target
  is that whole body; with a whole-body target the step writes it and its
  `Content-Type`.
  """
  @spec signature(map(), Signature.t()) :: Signature.t()
  def signature(settings, derived), do: signature(nil, settings, derived)

  @doc """
  As `signature/2`, for `lang`: a module uploaded into the step reads the
  tenant variables and secrets its bindings name and no others, so they
  are its templates (a save checks them, a release lists them), and it
  reads the tenant's variables only when it binds one.
  """
  @spec signature(t() | nil, map(), Signature.t()) :: Signature.t()
  def signature(%__MODULE__{step_module?: true}, settings, derived) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    variables = bound_names(settings, "variables")
    secrets = bound_names(settings, "secrets")

    templates =
      Enum.map(variables, &template("{{#{&1}}}", "variables")) ++
        Enum.map(secrets, &template("{{secret.#{&1}}}", "secrets"))

    derived = %{
      derived
      | templates: derived.templates ++ templates,
        tenant_vars: variables != [] or secrets != [],
        secret_references: secrets != []
    }

    signature_of(settings, %{derived | reads_any: true})
  end

  def signature(_lang, settings, derived) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    derived = %{derived | reads_any: true, tenant_vars: true, secret_references: true}
    signature_of(settings, derived)
  end

  defp template(text, kind),
    do: %{text: text, at: ["bindings", kind], secrecy: :secret, label: nil}

  defp signature_of(settings, derived) do
    case place(settings) do
      {direction, access, target} ->
        own = own_location(direction)
        reads_body? = settings["reads_body"] != false
        body_reads = if reads_body? or target == own, do: [own], else: []

        default =
          if Map.has_key?(settings, "target") or Map.has_key?(settings, "targets"),
            do: [],
            else: Enum.reject([target], &is_nil/1)

        %{
          derived
          | reads:
              derived.reads ++
                entries(body_reads) ++ [Signature.part_entry(:vars), Signature.part_entry(:steps)],
            writes: derived.writes ++ entries(default) ++ entries(type_write(target, access))
        }

      :error ->
        derived
    end
  end

  # Where the returned value goes, from stored settings, without checking
  # the source.
  defp place(settings) do
    lang = %__MODULE__{
      plugin: nil,
      name: "",
      editor_mode: "",
      starter: %{},
      editor: nil
    }

    with {:ok, direction, access} <- direction(lang, settings["direction"]),
         {:ok, target, _rows} <- targets(lang, settings, direction, access) do
      {direction, access, target}
    else
      _refused -> :error
    end
  end

  defp entries(locations), do: Enum.map(locations, &%{location: &1, at: []})

  defp type_write(%{in: body, path: nil}, access)
       when body == :request_body or (body == :response_body and access != :request),
       do: [content_type_header(body)]

  defp type_write(_target, _access), do: []

  # A constant name: its lower-case form written out (`Location.header/2`),
  # so no call lower-cases it.
  defp content_type_header(:request_body),
    do: %{in: :request_headers, name: "Content-Type", lower: "content-type"}

  defp content_type_header(:response_body),
    do: %{in: :response_headers, name: "Content-Type", lower: "content-type"}

  defp own_location(:request), do: %{in: :request_body, path: nil}
  defp own_location(:response), do: %{in: :response_body, path: nil}

  defp own_phase(:request), do: :request_body
  defp own_phase(:response), do: :response_body

  ## A call

  @doc """
  Runs the step once (`AlterneraProxy.Plugin.call/3`). `context` may carry
  `:runtime_limits` (`%{timeout_ms:, memory_bytes:}`) to replace the
  call's limits, for a test.
  """
  @spec call(t(), Inputs.t(), map(), map()) :: term()
  def call(_lang, _inputs, %{source: nil}, _context), do: {:skip, :no_script}

  def call(%__MODULE__{} = lang, inputs, opts, context) do
    case own_body(inputs, opts, context) do
      {:ok, body} -> run(lang, inputs, opts, context, body)
      {:error, failure} -> failure
    end
  end

  # The step's own body, when it holds one: a binary or a `Plugin.Body`
  # handle (the plugin takes `body_handles:`), nil otherwise.
  defp own_body(inputs, %{direction: direction, reads_body: true}, context) do
    if Map.get(context, :phase) == own_phase(direction) do
      case Inputs.read(inputs, own_location(direction)) do
        {:ok, body} when is_binary(body) ->
          {:ok, body}

        {:ok, {_kind, _a} = body} ->
          {:ok, body}

        {:ok, {:file, _path, _size} = body} ->
          {:ok, body}

        {:ok, nil} ->
          {:ok, <<>>}

        :missing ->
          {:ok, <<>>}

        {:error, {:claim_refused, kind, message}} ->
          {:error, claim_refused(kind, message, context)}

        {:error, message} ->
          {:error, {:error, :script_error, "the body could not be read: #{message}"}}
      end
    else
      {:ok, nil}
    end
  end

  defp own_body(_inputs, _opts, _context), do: {:ok, nil}

  defp run(lang, inputs, opts, context, body) do
    view = Inputs.view(inputs)
    target = opts.target
    whole_body? = target == own_location(opts.direction)
    mode = if string_target?(target), do: :string, else: :value
    body_bytes = if body, do: Body.size(Body.wrap(body)), else: 0

    # A wait for an uploaded module compiled on a miss comes out of the
    # step's time left, so compile and run together answer in time.
    waited_from = System.monotonic_time(:millisecond)

    with {:ok, module, uses} <- module(lang, opts, context),
         context = less_time(context, System.monotonic_time(:millisecond) - waited_from),
         limits = limits(opts, context, body_bytes),
         {:ok, frame} <- frame(opts, context, view, body, mode) do
      case Host.claim_held_bytes(IO.iodata_length(frame) + body_bytes, 1) do
        {:ok, claim} ->
          try do
            started = System.monotonic_time(:microsecond)
            host = host(opts, context, body, limits, mode, uses)
            # An enclosing language step's host time so far (this step runs
            # inside one of its host calls) is its own: set aside and given
            # back after this run.
            outer_host_us = take_host_us()

            {result, stats, state} =
              module.runtime.call(module.prepared, "alternera_run", frame, limits, host)

            HostCalls.close(state)

            elapsed = System.monotonic_time(:microsecond) - started
            note_guest_time(stats, elapsed, take_host_us())
            put_host_us(outer_host_us)

            result
            |> settle(lang, opts, context, state, %{
              target: target,
              whole_body?: whole_body?,
              body: HostCalls.held_body(state, side(opts.direction)) || body,
              mode: mode,
              limits: limits,
              stats: stats,
              elapsed: elapsed
            })
            |> after_calls(state)
          after
            Host.release_held_bytes(claim)
          end

        {:error, kind, message} ->
          claim_refused(kind, message, context)
      end
    else
      {:failure, failure} ->
        failure

      {:error, message} when is_binary(message) ->
        warn(lang, context, "could not run: #{message}")
        {:error, :script_error, "the #{lang.name} module could not run the script: #{message}"}
    end
  end

  defp module(%__MODULE__{step_module?: true} = lang, %{step_module: step_module}, context) do
    tenant_id = Map.get(context, :tenant_id)
    plugin_id = lang.plugin.__plugin__().id
    digest = step_module.digest
    read = fn -> tenant_bytes(tenant_id, plugin_id, digest) end

    wait = compile_wait(context)

    with :ok <- owned(lang, tenant_id, plugin_id, digest, context) do
      case UploadedModules.fetch(digest, read, %{tenant_id: tenant_id, wait_ms: wait}) do
        {:ok, entry} ->
          {:ok, entry.module, {entry.uses, step_module.bindings}}

        :not_ready ->
          warn(lang, context, "module sha256:#{digest} was not compiled in time")

          {:failure,
           {:error, :module_not_ready,
            "the module was still being compiled after #{wait} ms; " <>
              "the next request runs it once it is ready"}}

        {:error, message} ->
          {:error, "the uploaded module sha256:#{digest} is not available (#{message})"}
      end
    end
  end

  defp module(lang, _opts, _context) do
    case load(lang) do
      {:ok, module} -> {:ok, module, nil}
      {:error, message} -> {:error, "the language module is not available (#{message})"}
    end
  end

  # Whether the step's tenant stored the file: asked once per node and
  # remembered, never answered by the compiled cache, which is shared.
  defp owned(lang, tenant_id, plugin_id, digest, context) do
    if UploadedModules.owned?(tenant_id, digest) do
      :ok
    else
      case is_binary(tenant_id) && Files.info(tenant_id, plugin_id, digest) do
        {:ok, _info} ->
          UploadedModules.own(tenant_id, digest)

        error ->
          if match?({:error, _message}, error),
            do: Logger.error("Could not look up module sha256:#{digest}: #{inspect(error)}")

          warn(lang, context, "module sha256:#{digest} is not stored for this tenant")

          {:failure,
           {:error, :module_not_found,
            "the module sha256:#{digest} is not stored for this tenant; upload it into the step again"}}
      end
    end
  end

  defp tenant_bytes(tenant_id, plugin_id, digest) do
    case Files.bytes(tenant_id, plugin_id, digest) do
      {:ok, bytes} -> {:ok, bytes}
      :not_found -> {:error, "no such module is stored"}
      {:error, message} -> {:error, "it could not be read (#{message})"}
    end
  end

  # How long a step waits for its module to compile: the step's time
  # left less the margin, so the step still answers in time, at most
  # `UploadedModules.compile_wait_ms/0`.
  defp compile_wait(context) do
    case Map.get(context, :time_left_ms) do
      ms when is_integer(ms) ->
        ms |> Kernel.-(@deadline_margin_ms) |> max(1) |> min(UploadedModules.compile_wait_ms())

      _none ->
        UploadedModules.compile_wait_ms()
    end
  end

  defp less_time(%{time_left_ms: ms} = context, spent) when is_integer(ms) and spent > 0,
    do: %{context | time_left_ms: max(ms - spent, 1)}

  defp less_time(context, _spent), do: context

  defp side(:request), do: :request
  defp side(:response), do: :response

  # The runtime's limits: the step's time left less the margin a
  # runtime's timeout needs, and the memory setting on this body.
  defp limits(opts, context, body_bytes) do
    time_left = Map.get(context, :time_left_ms) || @default_time_ms

    timeout =
      if time_left > 2 * @deadline_margin_ms,
        do: time_left - @deadline_margin_ms,
        else: max(div(time_left, 2), 1)

    Map.merge(
      %{
        timeout_ms: timeout,
        memory_bytes: MemoryLimit.bytes(opts.memory, body_bytes),
        tenant: Map.get(context, :tenant_id),
        # The guest's growth past a free floor is claimed against the
        # held-bytes budget, where the runtime sees it grow.
        claim: true
      },
      Map.get(context, :runtime_limits) || %{}
    )
  end

  defp frame(opts, context, view, body, mode) do
    Frame.request(opts.source, env(opts, context, view, body, mode))
  end

  defp host(opts, context, body, limits, mode, uses) do
    own = side(opts.direction)

    state =
      HostCalls.new(
        access: store_access(context),
        tenant_vars: Map.get(context, :tenant_vars),
        calls: Calls.start(context),
        after_call: &after_call(&1, opts, context, mode),
        bodies: %{request: nil, response: nil} |> Map.put(own, body),
        own: own,
        max_value_bytes: limits.memory_bytes,
        deadline: System.monotonic_time(:millisecond) + limits.timeout_ms,
        context: context,
        uses: uses
      )

    # Each host call is timed: it runs here, on the BEAM, so its work is in
    # the step's reductions and not in the guest's time outside them
    # (`note_guest_time/3`).
    %{
      state: state,
      call: fn op, arg, state -> host_timed(fn -> HostCalls.call(op, arg, state) end) end,
      body: fn which, offset, len, state ->
        host_timed(fn -> HostCalls.body(which, offset, len, state) end)
      end
    }
  end

  @host_us {__MODULE__, :host_us}

  defp host_timed(fun) do
    started = System.monotonic_time(:microsecond)
    result = fun.()
    spent = System.monotonic_time(:microsecond) - started
    Process.put(@host_us, (Process.get(@host_us) || 0) + spent)
    result
  end

  defp take_host_us, do: Process.delete(@host_us) || 0

  defp put_host_us(0), do: :ok
  defp put_host_us(us), do: Process.put(@host_us, us) && :ok

  # The guest ran on its runtime's threads or in a process of its own, not
  # on the BEAM's schedulers, so the step's reductions leave it out: its
  # time is noted beside them (`Plugin.Provisional.Reductions.add_outside/2`).
  # The runtime's own `guest_us` when it reports one (the time the guest
  # held a slot), else the whole call less its host calls.
  defp note_guest_time(stats, elapsed, host_us) do
    guest_us =
      case stats do
        %{guest_us: us} when is_integer(us) -> us
        _none -> max(elapsed - host_us, 0)
      end

    Reductions.add_outside("WebAssembly", guest_us)
  end

  # A pipeline test run's script uses the run's private store, and writes
  # to it; a preview or a dry run writes nothing.
  defp store_access(context) do
    scoped = Map.get(context, :store_tenant)

    case scoped || Map.get(context, :tenant_id) do
      tenant when is_binary(tenant) ->
        %{tenant_id: tenant, dry_run?: Map.get(context, :dry_run?) == true and is_nil(scoped)}

      _none ->
        nil
    end
  end

  # What the script reads from then on after a `pipeline.call`: the
  # exchange the call left, and the body the callee left in the step's own
  # phase.
  defp after_call(reply, opts, context, mode) do
    view = Map.get(reply, :view) || %{}
    current = Map.get(reply, :current)
    body = if is_binary(current), do: current

    context =
      if Map.has_key?(reply, :content_type),
        do: Map.put(context, :content_type, reply.content_type),
        else: context

    env = env(opts, context, view, body, mode)
    {Map.take(env, ["req", "res", "vars"]), body}
  end

  ## The env

  defp env(opts, context, view, body, mode) do
    {own, req, res} =
      case opts.direction do
        :request ->
          {"req", message(Map.get(view, :request), body, context, :request), nil}

        :response ->
          {"res", message(Map.get(view, :request), nil, %{}, :request),
           message(Map.get(view, :response), body, context, :response)}
      end

    %{
      "own" => own,
      "mode" => Atom.to_string(mode),
      "req" => with_facts(req, view),
      "res" => res,
      "vars" => Map.delete(Map.get(view, :vars) || %{}, Location.outer_key()),
      "steps" => Map.get(view, :steps) || %{},
      "input" => Map.get(view, :input) || %{},
      "context" => Map.get(view, :context) || %{},
      "err" => error_map(Map.get(context, :error))
    }
  end

  defp message(head, body, context, side) do
    headers = Location.headers(head)

    content_type =
      case Map.fetch(context, :content_type) do
        {:ok, value} when is_binary(value) -> value
        _none -> Map.get(headers, "content-type")
      end

    base = %{
      "headers" => headers,
      "content_type" => content_type,
      "body_size" => body && Body.size(Body.wrap(body))
    }

    case side do
      :request -> Map.put(base, "query", Location.query(head))
      :response -> Map.put(base, "status", head && Map.get(head, :status))
    end
  end

  defp with_facts(message, view) do
    request = Map.get(view, :request)

    Variables.request_facts()
    |> Enum.reduce(message, &Map.put(&2, Atom.to_string(&1), Variables.request_fact(&1, request)))
    |> Map.put("path_params", (request && Map.get(request, :path_params)) || %{})
  end

  defp error_map(nil), do: nil
  defp error_map(error), do: error |> Reads.error_map() |> Map.delete("pipeline_id")

  # A body, a header or a query parameter takes a string; a variable any
  # JSON value, the response status a number.
  defp string_target?(nil), do: false
  defp string_target?(%{in: kind}) when kind in [:vars, :outer, :context], do: false
  defp string_target?(%{in: :response_status}), do: false
  defp string_target?(_target), do: true

  ## The result

  defp settle({:ok, reply}, lang, opts, context, state, run) do
    case Frame.decode_reply(reply) do
      {:error, message} ->
        warn(lang, context, "answered what the proxy cannot read: #{message}")

        {:error, :script_error,
         "the #{lang.name} module answered what the proxy cannot read: #{message}"}

      decoded ->
        decoded
        |> replied(lang, opts, context, state, run)
        |> with_memory(run)
    end
  end

  defp settle({:error, {:trap, message}}, lang, _opts, context, state, run) do
    text = message |> String.split("\n", parts: 2) |> hd() |> trap_text()
    text = SecretReads.withhold(text, state.marks)
    warn(lang, context, "stopped: #{text}")
    {:error, :script_error, "the script stopped: #{text}"} |> with_memory(run)
  end

  # The guest grew past what the held-bytes budget had room for: refused
  # as the application refuses its own claims.
  defp settle({:error, {:claim_refused, kind, message}}, lang, _opts, context, _state, _run) do
    warn(lang, context, "grew past the room the node had: #{message}")
    claim_refused(kind, message, context)
  end

  defp settle(:timeout, lang, _opts, context, _state, run) do
    warn(lang, context, "ran past its #{run.limits.timeout_ms} ms limit and was stopped")

    {:error, :timeout,
     "the script ran past its #{run.limits.timeout_ms} ms limit and was stopped"}
  end

  defp settle(:memory_limit, lang, opts, context, _state, run),
    do: memory_failure(lang, opts, context, run)

  # A trap's message as the runtime words it, without its frame list.
  defp trap_text(text) do
    case Regex.run(~r/wasm trap: ([^)]*)\)?/, text) do
      [_whole, reason] -> reason
      nil -> text
    end
  end

  defp replied(:allocation_refused, lang, opts, context, _state, run),
    do: memory_failure(lang, opts, context, run)

  defp replied({:returned, value, content_type, outputs}, lang, opts, context, state, run) do
    case returned_value(value, run.mode) do
      {:ok, value} ->
        value
        |> written(content_type, opts, run)
        |> put_values(value, outputs)
        |> mark_secret(state.marks, opts)

      {:error, message} ->
        warn(lang, context, "returned an unusable value: #{message}")
        {:error, :invalid_result, SecretReads.scrub(message, state.marks)}
    end
  end

  defp replied({:nothing, outputs}, _lang, opts, _context, state, _run) do
    {:skip, :no_result}
    |> put_values(nil, outputs)
    |> mark_secret(state.marks, opts)
  end

  defp replied({:failed, type, message, status, _outputs}, _lang, _opts, _context, state, _run) do
    type = SecretReads.scrub_type(type, state.marks)
    type = if Error.valid_type?(type), do: type, else: "failed"
    message = SecretReads.scrub(message, state.marks)

    if is_integer(status) and status in 100..599,
      do: {:error, type, message, %{status: status, on_purpose: true}},
      else: {:error, type, message, %{on_purpose: true}}
  end

  defp replied({:script_error, message, line, _outputs}, lang, _opts, context, state, _run) do
    text = message |> SecretReads.withhold(state.marks) |> then(&at_line(line, &1))
    warn(lang, context, "failed: #{text}")
    {:error, :script_error, text}
  end

  defp replied({:invalid_result, message, _outputs}, lang, _opts, context, state, _run) do
    message = SecretReads.scrub(message, state.marks)
    warn(lang, context, "returned an unusable value: #{message}")
    {:error, :invalid_result, message}
  end

  # A host call's failure the script did not handle: its type, scrubbed
  # (`HostCalls` scrubbed its message when it failed).
  defp replied({:host_error, type, message, _outputs}, lang, _opts, context, state, _run) do
    type = SecretReads.scrub_type(type, state.marks)
    type = if Error.valid_type?(type), do: type, else: "failed"
    message = SecretReads.scrub(message, state.marks)
    warn(lang, context, "failed on a host call: #{type}: #{message}")
    {:error, type, message}
  end

  defp memory_failure(lang, opts, context, run) do
    used = MemoryLimit.usage(run.stats.memory_bytes, run.limits.memory_bytes)

    # Flat does not follow the body, so a body larger than it was set
    # for ends here; Body × is the setting for bodies that vary.
    {applied, advice} =
      case opts.memory do
        {:flat, _mib} = flat ->
          {MemoryLimit.describe(flat),
           "raise the step's Memory limit, or pick Body × so the limit grows with the body"}

        body ->
          {"#{MemoryLimit.describe(body)}, #{div(run.limits.memory_bytes + 1_048_575, 1_048_576)} MiB on this body",
           "raise the step's Memory limit"}
      end

    message =
      "the script went over its memory limit (#{applied}) and was stopped; #{advice}"

    warn(lang, context, "went over its memory limit (#{used}) and was stopped")
    {:error, :memory_limit, message}
  end

  # A string target takes a string: raw bytes, or a JSON string. A value
  # target takes any JSON value; raw bytes are a string.
  defp returned_value({:raw, bytes}, _mode), do: {:ok, bytes}
  defp returned_value({:json, value}, :value), do: {:ok, value}
  defp returned_value({:json, value}, :string) when is_binary(value), do: {:ok, value}

  defp returned_value({:json, value}, :string),
    do:
      {:error,
       "a body, a header or a query parameter takes a string; the script returned #{kind(value)}: encode it as JSON text first"}

  defp kind(value) when is_map(value) or is_struct(value, Jason.OrderedObject), do: "an object"
  defp kind(value) when is_list(value), do: "an array"
  defp kind(value) when is_number(value), do: "a number"
  defp kind(value) when is_boolean(value), do: "a boolean"
  defp kind(nil), do: "null"

  # The write of the value to its place (unless a To row writes it, or it
  # is the whole body unchanged), and beside a whole body its content type.
  defp written(value, content_type, opts, run) do
    type = written_type(content_type, opts, run)
    type_write = if type, do: [{content_type_header(run.target.in), type}], else: []
    {:ok, value_write(value, opts, run) ++ type_write, written_summary(type, run)}
  end

  defp value_write(_value, %{target_row?: true}, _run), do: []
  defp value_write(_value, _opts, %{target: nil}), do: []

  defp value_write(value, _opts, run) do
    if run.whole_body? and same_body?(value, run.body), do: [], else: [{run.target, value}]
  end

  # A content type counts beside a whole body (an answer's response body
  # included); with any other target it is ignored.
  defp written_type(type, opts, run) when is_binary(type) and type != "" do
    if run.whole_body? or (opts.answer? and run.target == %{in: :response_body, path: nil}),
      do: type
  end

  defp written_type(_type, _opts, _run), do: nil

  defp written_summary(type, run) do
    summary = %{time_us: run.elapsed}

    summary =
      if run.target && not run.whole_body?,
        do: Map.put(summary, :target, Location.describe(run.target)),
        else: summary

    if type, do: Map.put(summary, :content_type, type), else: summary
  end

  defp same_body?(value, body) when is_binary(body), do: value == body
  defp same_body?(value, {:inline, body}), do: value == body
  defp same_body?(_value, _body), do: false

  # What the script returned and set in `outputs` are the step's `body` and
  # `outputs` outputs.
  defp put_values(result, returned, outputs) do
    values =
      %{}
      |> then(&if(is_nil(returned), do: &1, else: Map.put(&1, "body", returned)))
      |> then(&if(outputs == %{}, do: &1, else: Map.put(&1, "outputs", outputs)))

    case result do
      _result when values == %{} -> result
      {:ok, writes, summary} -> {:ok, writes, summary, %{outputs: values}}
      {:skip, _reason} -> {:ok, [], %{}, %{outputs: values}}
      other -> other
    end
  end

  # After a read from a secret store every place the step wrote is marked:
  # the variables, context names and outer parameters its target and To
  # rows write, and its `body` and `outputs` outputs.
  defp mark_secret(result, marks, opts) do
    if SecretReads.read?(marks), do: marked(result, opts), else: result
  end

  defp marked({:ok, writes, summary}, opts), do: {:ok, writes, secret_summary(summary, opts)}

  defp marked({:ok, writes, summary, extra}, opts),
    do: {:ok, writes, secret_summary(summary, opts), extra}

  defp marked(result, _opts), do: result

  defp secret_summary(summary, opts) do
    mark = Store.secret_mark()

    vars =
      for %{in: kind} = to <- [opts.target | Enum.map(opts.outputs, & &1.to)],
          kind in [:vars, :context, :outer],
          into: %{},
          do: {Location.mark_key(to), mark}

    summary
    |> Map.put(:secret_outputs, true)
    |> Map.update(:header_vars, vars, &Map.merge(&1, vars))
    |> Map.put(:header_outputs, %{"body" => mark, "outputs" => mark})
  end

  defp with_memory({:ok, writes, summary}, run), do: {:ok, writes, memory_summary(summary, run)}

  defp with_memory({:ok, writes, summary, extra}, run),
    do: {:ok, writes, memory_summary(summary, run), extra}

  defp with_memory(result, _run), do: result

  defp memory_summary(summary, run),
    do:
      Map.put(
        summary,
        :memory,
        MemoryLimit.usage(run.stats.memory_bytes, run.limits.memory_bytes)
      )

  # What the calls left joins the result as `calls`: the runner goes on
  # from the exchange after them. A skip after a call that changed
  # nothing stays a skip.
  defp after_calls(result, %{called?: true, calls: calls}) do
    case result do
      {:error, _type, _message} = error -> error
      {:error, _type, _message, _extra} = error -> error
      {:skip, _reason} -> {:ok, [], %{}, %{calls: calls}}
      {:ok, writes, summary} -> {:ok, writes, summary, %{calls: calls}}
      {:ok, writes, summary, extra} -> {:ok, writes, summary, Map.put(extra, :calls, calls)}
    end
  end

  defp after_calls(result, _state), do: result

  # A refused claim answered as the application answers its own.
  defp claim_refused(kind, message, context) do
    {type, extras} = Map.pop!(Host.claim_refusal(kind, Map.get(context, :phase)), :type)
    {:error, type, message, extras}
  end

  defp failure_text({:error, {:trap, message}}), do: trap_text(message)
  defp failure_text(other), do: inspect(other)

  defp warn(lang, context, what) do
    Logger.warning(
      "#{lang.name} step #{Map.get(context, :step)} of pipeline #{inspect(Map.get(context, :pipeline_name))} " <>
        "(#{Map.get(context, :pipeline_id)}), tenant #{Map.get(context, :tenant_id)}, " <>
        "#{Map.get(context, :phase)}: the script #{what}"
    )
  end
end
