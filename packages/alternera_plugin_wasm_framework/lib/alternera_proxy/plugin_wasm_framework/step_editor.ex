defmodule AlterneraProxy.PluginWasmFramework.StepEditor do
  @moduledoc """
  The step editor every language step shares, laid out as Script's
  editor is, so what a user knows of it carries over. A language plugin's
  editor is a thin LiveComponent that hands its `%Language{}` and its
  callbacks here, as Camel's hands its `%PluginHosts.StepEditor{}` to the
  plugin hosts' editor:

      defmodule AlterneraProxy.Plugins.Javascript.Editor do
        use Phoenix.LiveComponent

        alias AlterneraProxy.PluginWasmFramework.StepEditor
        alias AlterneraProxy.Plugins.Javascript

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
      end

  ## What it shows

  Top to bottom, every DOM id and input name starting with `prefix`:

    * **Help** (`<prefix>-help-section`, `Plugin.Editor.disclosure/1`,
      its state remembered per plugin), the language's own `help`
      component, given `direction` and `prefix`; none when `help` is nil.
    * **Module** (`<prefix>-module`), only for a language with
      `step_module?: true`: see "A module uploaded into the step" below.
    * **Configuration** (`Plugin.Editor.section_toggle/1`, `<prefix>-code`),
      holding the rest.
    * **Body** (`<prefix>-reads-body`): Full body or Head only, the
      `reads_body` setting (`set_reads_body`), with a note under it on
      what each holds. Absent means Full body, so only `false` is stored.
    * **Memory limit** (`<prefix>-memory-mode`): Flat or Body ×
      (`set_memory_mode`), and its number beside it, MiB under Flat
      (`<prefix>-memory-mib`), a multiple of the body under Body ×
      (`<prefix>-memory-factor`), reported as `memory_value`. Body × is
      disabled while Head only; switching to Head only from Body × also
      goes back to Flat. The `memory_limit` setting is dropped while it is
      the default, Flat 4 MiB (`MemoryLimit.default/0`); a typed value
      that is no whole number is stored as typed, so the save refuses it
      by name. The node's ceiling and Body ×'s floor are in the note
      under it (`<prefix>-memory-note`), and a refusal about the setting
      under that (`<prefix>-memory-error`).
    * `<prefix>-language`: the language's name.
    * **To** (`to_section/1`), as Script's: **Returned value**, one place
      for what the script returns or none (**Don't write it**,
      **Write it**), and **Named values**, each copied to a variable by a
      row of its own (**Copy a value to a variable**), through the To
      list's events (`targets`, `add_target`, `add_result`, `add_named`,
      `remove_target`, `TargetList`). The list is stored in the shape a
      step had before when it fits: nothing for the default row, a single
      `target` for one Result row elsewhere, `targets` otherwise, an
      empty `targets` when no row is left.
    * **Source** (`<prefix>-source`): the textarea under the proxy's code
      editor (the `LuaEditor` hook, `data-language` the language's
      `editor_mode`), reported as typed (`change`, debounced 500 ms).
      **Format** is offered when the language names a `format_worker`.
      The check's messages that are neither the memory limit's nor the
      To list's stand under it (`<prefix>-check`) while the save has
      refused nothing.

  ## A module uploaded into the step

  For a step-module language (`Language`'s "A module uploaded into the
  step") the editor's `mount/2` allows one upload, `:module` (`.wasm`, at
  most the plugin's `upload_settings().max_bytes`, uploaded as soon as it
  is picked). The step editor renders inside the pipeline editor's form,
  and forms cannot nest, so the upload's own empty form
  (`<prefix>-module-upload-form`, `module_upload_validate`) is teleported
  to the end of the page (`Phoenix.Component.portal/1`) and the file
  input names it with its `form` attribute.

    * Without a module: a drop zone (`<prefix>-module-drop`) with a
      **Pick a module** button.
    * With one: its card (`<prefix>-module-card`): the file's name, its
      size, who uploaded it and when (`Files.info/3`, read once per digest
      and kept), the short digest with a copy button for the whole
      `sha256:…`, and **Replace**, which opens the picker again; a module
      the tenant does not store says so.
    * A finished upload is read and handed to `Upload.accept/5` off the
      LiveView (`start_async(:accept_module, …)`), the card saying
      **Checking…** meanwhile. An accepted module is written as `module`
      (`%{"digest" => "sha256:<hex>", "name" => <file name>}`), keeping
      the `bindings` of the parameters it still declares; a refusal is
      shown in its own words and changes nothing.
    * **Use a stored module** (`<prefix>-stored-modules-toggle`, beside
      **Pick a module** and beside **Replace**, `stored_modules_toggle`)
      opens a list of the modules the tenant stores for this plugin
      (`<prefix>-stored-modules`, read with `Files.list/2` as it opens,
      newest first), one row each (`<prefix>-stored-module-<12 hex>`): the
      name the file was first stored under, its size, the short digest
      with a copy button, what it declares, who uploaded it and when, and
      the pipelines that pin it now. **Use** (`…-pick`,
      `stored_module_pick`) pins that module as a finished upload does,
      keeping the bindings it still declares, with no upload, check or
      compile: the tenant stores it already. The module the step pins
      now is marked **Current** and cannot be picked.
    * **What it uses** (`<prefix>-bindings`): one row per parameter the
      module declares (`Uses.params/1`, from the compiled module on this
      node, else from the declaration stored with the file), each with a
      picker of the tenant's stores, pipelines, variables or secrets
      (`<prefix>-bind-<kind>-<name>`, reported as `bind`), written to
      `bindings` (a cleared picker drops its name, an empty kind is
      dropped). A save's refusal naming a parameter stands under its row.
    * The source is the module's **Configuration text**, compiled-checked
      with the module itself when this node has it compiled
      (`Language.check_with/3`).

  ## Checks

  Every change of the settings is checked at once with
  `Language.load_step/2`, which checks them all without compiling the
  source. A changed source is also compiled, off the LiveView
  (`start_async(:check_source, …)` running `Language.check/2`), and so is
  the source a step opens with and one the pipeline editor replaces
  (which reaches the code editor as the `"lua_editor:set"` event); a
  result for a source that is no longer the current one is dropped. The
  messages that name a line (`line N: …`), from the save's `errors` when
  there are any, else from both checks, go to the code editor as
  `data-diagnostics`, a JSON list of `%{line, message}`, each line marked.

  ## Assigns

  From the pipeline editor: `id`, `prefix`, `node_key`, `settings` (with
  the section's side in `direction`), `errors`, `read_only`,
  `json_paths`, `name_hints`, `step_id` and `notify`; it ignores the
  others; a step-module language also reads `tenant_id`,
  `current_user_id`, `store_names` and `pipelines`. New settings go back
  with `Plugin.Editor.notify_step_settings_changed/2`, only when they
  changed, holding the framework's keys alone (`direction`, `source`,
  `target` or `targets`, `reads_body`, `memory_limit`, `module`,
  `bindings`). A read-only editor refuses every event and logs it, and
  offers no upload.
  """
  use Phoenix.Component

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  require Logger
  require Phoenix.LiveView

  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugin.Provisional.Files
  alias AlterneraProxy.Plugin.Secret
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.PluginWasmFramework.Language
  alias AlterneraProxy.PluginWasmFramework.MemoryLimit
  alias AlterneraProxy.PluginWasmFramework.Upload
  alias AlterneraProxy.PluginWasmFramework.UploadedModules
  alias AlterneraProxy.PluginWasmFramework.Uses
  alias Phoenix.LiveView.JS
  alias Phoenix.LiveView.TagEngine

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"

  ## mount

  @doc """
  The LiveComponent's `mount/1`: allows the module upload for a
  step-module language, and leaves the socket as it is for any other.
  """
  def mount(%Language{step_module?: true} = lang, socket) do
    Phoenix.LiveView.allow_upload(socket, :module,
      accept: ~w(.wasm),
      max_entries: 1,
      max_file_size: lang.plugin.upload_settings().max_bytes,
      auto_upload: true,
      progress: fn :module, entry, socket -> module_progress(lang, entry, socket) end
    )
  end

  def mount(%Language{}, socket), do: socket

  ## update

  @doc "The LiveComponent's `update/2`."
  def update(%Language{} = lang, assigns, socket) do
    first? = not Map.has_key?(socket.assigns, :settings)

    # A source the pipeline editor replaced (an undo, another member of
    # the draft) is not the one the code editor holds.
    replaced? =
      Map.has_key?(assigns, :settings) and not first? and
        source_of(assigns.settings) != source_of(socket.assigns.settings)

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:settings, fn -> %{} end)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:json_paths, fn -> %{} end)
      |> assign_new(:name_hints, fn -> %{} end)
      |> assign_new(:step_id, fn -> nil end)
      |> assign_new(:check, fn -> nil end)
      |> assign_new(:checked_settings, fn -> nil end)
      |> assign_new(:compile, fn -> nil end)
      |> assign_new(:compiled_for, fn -> nil end)
      |> assign_new(:tenant_id, fn -> nil end)
      |> assign_new(:current_user_id, fn -> nil end)
      |> assign_new(:store_names, fn -> [] end)
      |> assign_new(:pipelines, fn -> [] end)
      |> assign_new(:module_checking, fn -> nil end)
      |> assign_new(:module_error, fn -> nil end)
      |> assign_new(:module_meta, fn -> %{} end)
      |> assign_new(:stored_modules, fn -> nil end)
      |> assign_new(:tenant_names, fn -> nil end)
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])
      |> assign_new(:editor_src, fn -> static_path(socket, "/assets/js/lua_editor.js") end)
      |> assign_new(:format_worker_src, fn ->
        lang.format_worker && static_path(socket, lang.format_worker)
      end)
      |> recheck(lang)
      |> module_meta(lang)
      |> tenant_names(lang)

    socket = if first? or replaced?, do: start_compile(lang, socket), else: socket

    # The code editor over the textarea takes a replaced source from this
    # event, whatever it holds (assets/js/hooks/lua_editor.js).
    if replaced? do
      {:ok,
       Phoenix.LiveView.push_event(socket, "lua_editor:set", %{
         id: "#{socket.assigns.prefix}-source",
         source: source_of(socket.assigns.settings)
       })}
    else
      {:ok, socket}
    end
  end

  defp static_path(socket, path), do: Phoenix.VerifiedRoutes.static_path(socket, path)

  ## Checks

  # The settings as they stand, checked without compiling the source
  # (`Language.load_step/2`), when they changed since the last check.
  defp recheck(socket, lang) do
    settings = settings(socket.assigns.settings)

    if settings == socket.assigns.checked_settings do
      socket
    else
      assign(socket, check: check(lang, settings), checked_settings: settings)
    end
  end

  @doc """
  What `Language.load_step/2` refuses in `settings`, nil for nothing:
  the editor's check of the settings as they are edited.
  """
  @spec check(Language.t(), map()) :: [String.t()] | nil
  def check(%Language{} = lang, settings) do
    case Language.load_step(lang, settings) do
      {:ok, _opts, _warnings} ->
        nil

      # Shown to the user under the field as they type; not a fault of
      # the system, so debug, not a warning per keystroke.
      {:error, messages} ->
        Logger.debug(
          "#{lang.name} editor: the settings as edited are refused: #{Enum.join(messages, "; ")}"
        )

        messages
    end
  end

  # Compiles the current source off the LiveView; a blank one has nothing
  # to compile. The result names the source it is for (`handle_async/4`).
  # A step module's configuration is checked by the module, blank or not,
  # when this node has it compiled; the save checks it otherwise.
  defp start_compile(%Language{step_module?: true} = lang, socket) do
    settings = settings(socket.assigns.settings)
    source = settings["source"]

    with hex when is_binary(hex) <- module_hex(settings),
         {:ok, entry} <- UploadedModules.lookup(hex) do
      key = {hex, source}

      socket
      |> assign(:compiled_for, key)
      |> Phoenix.LiveView.start_async(:check_source, fn ->
        {key, Language.check_with(lang, entry.module, source)}
      end)
    else
      _none -> assign(socket, compile: nil, compiled_for: nil)
    end
  end

  defp start_compile(lang, socket) do
    source = source_of(socket.assigns.settings)

    if String.trim(source) == "" do
      assign(socket, compile: nil, compiled_for: nil)
    else
      socket
      |> assign(:compiled_for, source)
      |> Phoenix.LiveView.start_async(:check_source, fn ->
        {source, Language.check(lang, source)}
      end)
    end
  end

  # What a compile result is for: the source, and for a step module the
  # module it was checked with.
  defp compile_key(%Language{step_module?: true}, settings) do
    settings = settings(settings)
    {module_hex(settings), settings["source"]}
  end

  defp compile_key(_lang, settings), do: source_of(settings)

  defp compile_words(%Language{step_module?: true} = lang, message),
    do: "#{lang.name} configuration is refused: #{message}"

  defp compile_words(lang, message), do: "#{lang.name} does not compile: #{message}"

  @doc "The LiveComponent's `handle_async/3`: a compile check's result."
  def handle_async(%Language{} = lang, :check_source, result, socket) do
    current = compile_key(lang, socket.assigns.settings)

    case result do
      {:ok, {^current, :ok}} ->
        {:noreply, assign(socket, :compile, nil)}

      {:ok, {^current, {:error, messages}}} ->
        {:noreply, assign(socket, :compile, Enum.map(messages, &compile_words(lang, &1)))}

      {:ok, {_older, _outcome}} ->
        {:noreply, socket}

      {:exit, reason} ->
        Logger.error("#{lang.name} editor: the source check crashed: #{inspect(reason)}")
        {:noreply, assign(socket, :compile, ["The source could not be checked."])}
    end
  end

  # An uploaded module checked, compiled and stored (`Upload.accept/5`),
  # or refused in words of its own.
  def handle_async(%Language{} = lang, :accept_module, result, socket) do
    socket = assign(socket, :module_checking, nil)

    case result do
      {:ok, {{:ok, accepted}, info}} ->
        accepted_module(lang, accepted, info, socket)

      {:ok, {{:error, sentence}, _info}} ->
        Logger.warning("#{lang.name} editor: an uploaded module was refused: #{sentence}")
        {:noreply, assign(socket, :module_error, sentence)}

      {:exit, reason} ->
        Logger.error(
          "#{lang.name} editor: checking an uploaded module crashed: #{inspect(reason)}"
        )

        {:noreply,
         assign(socket, :module_error, "The module could not be checked; try uploading it again.")}
    end
  end

  def handle_async(%Language{} = lang, name, _result, socket) do
    Logger.warning("#{lang.name} editor ignored the async result #{inspect(name)}")
    {:noreply, socket}
  end

  ## Events

  @doc "The LiveComponent's `handle_event/3`."
  def handle_event(%Language{} = lang, event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "#{lang.name} editor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # The source's change. The payload carries the whole pipeline form;
  # `_target` names the input that changed.
  def handle_event(%Language{} = lang, "change", params, socket) do
    prefix = socket.assigns.prefix
    name = "#{prefix}-source"

    case params do
      %{"_target" => [^name], ^name => value} when is_binary(value) ->
        settings = Map.put(settings(socket.assigns.settings), "source", value)
        {:noreply, socket} = put_settings(socket, lang, settings)
        {:noreply, start_compile(lang, socket)}

      _other ->
        Logger.warning("#{lang.name} editor ignored a field change: #{inspect(Map.keys(params))}")

        {:noreply, socket}
    end
  end

  # Full body or Head only. Head only takes Body × with it: a step that
  # holds no body has nothing to multiply.
  def handle_event(%Language{} = lang, "set_reads_body", %{"reads_body" => value}, socket)
      when value in ["true", "false"] do
    put_settings(socket, lang, put_reads_body(settings(socket.assigns.settings), value == "true"))
  end

  def handle_event(%Language{} = lang, "set_memory_mode", %{"mode" => mode}, socket)
      when mode in ["flat", "body"] do
    settings = settings(socket.assigns.settings)

    case put_memory_mode(settings, mode, lang.body_factor) do
      {:ok, settings} ->
        put_settings(socket, lang, settings)

      {:error, reason} ->
        Logger.warning("#{lang.name} editor set_memory_mode #{mode} refused: #{reason}")
        {:noreply, socket}
    end
  end

  # The number beside the memory mode, as typed.
  def handle_event(%Language{} = lang, "memory_value", params, socket) do
    prefix = socket.assigns.prefix
    settings = settings(socket.assigns.settings)

    with [name] <- Map.get(params, "_target"),
         {:ok, field} <- memory_field(name, prefix),
         value when is_binary(value) <- Map.get(params, name) do
      put_settings(socket, lang, put_memory_value(settings, field, value))
    else
      _other ->
        Logger.warning(
          "#{lang.name} editor ignored a memory limit change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  def handle_event(%Language{} = lang, event, params, socket)
      when event in ~w(targets add_target add_result add_named remove_target),
      do: target_event(lang, event, params, socket)

  # The upload's own form: its entries are validated by `allow_upload`,
  # and a finished one is taken in `module_progress/3`.
  def handle_event(%Language{step_module?: true}, "module_upload_validate", _params, socket),
    do: {:noreply, socket}

  # A refused entry dismissed, so another file can be picked.
  def handle_event(
        %Language{step_module?: true},
        "module_upload_cancel",
        %{"ref" => ref},
        socket
      ),
      do: {:noreply, Phoenix.LiveView.cancel_upload(socket, :module, ref)}

  def handle_event(%Language{step_module?: true}, "module_error_dismiss", _params, socket),
    do: {:noreply, assign(socket, :module_error, nil)}

  # **Use a stored module**: the tenant's stored modules, read as the list
  # opens; closed again by the same button.
  def handle_event(%Language{step_module?: true} = lang, "stored_modules_toggle", _params, socket) do
    if socket.assigns[:stored_modules] do
      {:noreply, assign(socket, :stored_modules, nil)}
    else
      {:noreply,
       assign(socket, :stored_modules, stored_modules(lang, socket.assigns[:tenant_id]))}
    end
  end

  # A stored module picked from the list: pinned as a finished upload is.
  def handle_event(
        %Language{step_module?: true} = lang,
        "stored_module_pick",
        %{"digest" => hex},
        socket
      ) do
    current = module_hex(settings(socket.assigns.settings))

    with {:ok, rows} <- socket.assigns[:stored_modules] || :closed,
         %{} = row <- Enum.find(rows, &(&1.hex == hex)),
         true <- hex != current do
      socket = assign(socket, :stored_modules, nil)
      pin_module(lang, hex, row.name, {:ok, row.info}, row.uses, socket)
    else
      _other ->
        Logger.warning(
          "#{lang.name} editor ignored stored_module_pick of sha256:#{hex}: not a pickable row of the open list"
        )

        {:noreply, socket}
    end
  end

  # A parameter's picker: `<prefix>-bind-<kind>-<name>`, a blank value
  # unbinding it.
  def handle_event(%Language{step_module?: true} = lang, "bind", params, socket) do
    bind = "#{socket.assigns.prefix}-bind-"

    with [name] <- Map.get(params, "_target"),
         ^bind <> rest <- name,
         [kind, param] <- String.split(rest, "-", parts: 2),
         true <- kind in Uses.kinds(),
         value when is_binary(value) <- Map.get(params, name) do
      settings = settings(socket.assigns.settings)
      put_settings(socket, lang, put_binding(settings, kind, param, value))
    else
      _other ->
        Logger.warning(
          "#{lang.name} editor ignored a binding change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  def handle_event(%Language{} = lang, event, params, socket) do
    Logger.warning("#{lang.name} editor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp memory_field(name, prefix) do
    cond do
      name == "#{prefix}-memory-mib" -> {:ok, "mib"}
      name == "#{prefix}-memory-factor" -> {:ok, "factor"}
      true -> :error
    end
  end

  # A To row's output, key or location (`TargetList`).
  defp target_event(lang, "targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(params, prefix, rows(settings), settings["direction"], outputs()) do
      {:ok, rows} ->
        put_settings(socket, lang, put_rows(settings, rows))

      :error ->
        Logger.warning(
          "#{lang.name} editor ignored a To row change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  defp target_event(lang, "add_target", _params, socket) do
    settings = settings(socket.assigns.settings)

    # From an empty list, the first row is the default Result row: the step
    # writes its body again.
    rows =
      case rows(settings) do
        [] -> [default_row(settings["direction"])]
        rows -> TargetList.add(rows, outputs())
      end

    put_settings(socket, lang, put_rows(settings, rows))
  end

  # The returned value written again: its row, to the side's whole body,
  # first in the list.
  defp target_event(lang, "add_result", _params, socket) do
    settings = settings(socket.assigns.settings)
    rows = rows(settings)

    if Enum.any?(rows, &result_row?/1),
      do: {:noreply, socket},
      else:
        put_settings(
          socket,
          lang,
          put_rows(settings, [default_row(settings["direction"]) | rows])
        )
  end

  # A named value copied to a variable: an `outputs` row with nothing
  # filled in (an empty name copies them all).
  defp target_event(lang, "add_named", _params, socket) do
    settings = settings(socket.assigns.settings)
    row = %{"output" => "outputs", "to" => %{"in" => "vars", "name" => ""}}
    put_settings(socket, lang, put_rows(settings, rows(settings) ++ [row]))
  end

  defp target_event(lang, "remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, lang, put_rows(settings, rows))

      :error ->
        Logger.warning("#{lang.name} editor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  defp target_event(lang, event, params, socket) do
    Logger.warning("#{lang.name} editor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The pipeline editor hears of a change only when the settings changed,
  # and every change is checked at once.
  defp put_settings(socket, lang, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)
      {:noreply, socket |> assign(:settings, settings) |> recheck(lang)}
    end
  end

  ## The uploaded module

  # A finished upload: read and handed to `Upload.accept/5` off the
  # LiveView, with what is known of the stored file once it is stored.
  defp module_progress(lang, entry, socket) do
    cond do
      not entry.done? ->
        {:noreply, socket}

      socket.assigns[:read_only] == true ->
        Logger.warning("#{lang.name} editor refused an upload: the pipeline editor is read-only")
        {:noreply, Phoenix.LiveView.cancel_upload(socket, :module, entry.ref)}

      true ->
        read =
          Phoenix.LiveView.consume_uploaded_entry(socket, entry, fn %{path: path} ->
            {:ok, File.read(path)}
          end)

        case read do
          {:ok, bytes} ->
            {:noreply, accept_module(lang, socket, entry.client_name, bytes)}

          {:error, reason} ->
            Logger.error(
              "#{lang.name} editor could not read the uploaded #{inspect(entry.client_name)}: #{inspect(reason)}"
            )

            {:noreply,
             assign(socket, :module_error, "The uploaded file could not be read; try again.")}
        end
    end
  end

  @doc false
  # Checks, compiles and stores `bytes` uploaded as `name`, off the
  # LiveView (`handle_async(:accept_module, …)`).
  def accept_module(%Language{} = lang, socket, name, bytes) do
    %{tenant_id: tenant_id, current_user_id: user_id} = socket.assigns

    if is_binary(tenant_id) do
      plugin_id = plugin_id(lang)

      socket
      |> assign(module_checking: name, module_error: nil)
      |> Phoenix.LiveView.start_async(:accept_module, fn ->
        case Upload.accept(lang, tenant_id, user_id, name, bytes) do
          {:ok, accepted} = ok -> {ok, Files.info(tenant_id, plugin_id, accepted.digest)}
          {:error, _sentence} = error -> {error, nil}
        end
      end)
    else
      Logger.warning("#{lang.name} editor refused an upload of #{inspect(name)}: no tenant")

      assign(
        socket,
        :module_error,
        "The step's tenant is not known, so the module cannot be stored."
      )
    end
  end

  # The accepted module pinned by digest under its file name, keeping the
  # bindings of the parameters it still declares.
  defp accepted_module(lang, accepted, info, socket),
    do: pin_module(lang, accepted.digest, accepted.name, info, accepted.uses, socket)

  # A module the tenant stores pinned by digest under `name`, keeping the
  # bindings of the parameters it still declares (none when what it
  # declares is not known), with what is known of it for the card: a
  # finished upload and a module picked from the stored ones alike.
  defp pin_module(lang, hex, name, info, uses, socket) do
    settings = settings(socket.assigns.settings)
    kept = if uses, do: kept_bindings(settings["bindings"], uses), else: %{}

    settings =
      settings
      |> Map.put("module", %{"digest" => "sha256:" <> hex, "name" => name})
      |> put_bindings(kept)

    meta = %{info: info_result(lang, hex, info), uses: uses}

    socket =
      socket
      |> assign(:module_error, nil)
      |> assign(:module_meta, Map.put(socket.assigns.module_meta, hex, meta))

    {:noreply, socket} = put_settings(socket, lang, settings)
    {:noreply, start_compile(lang, socket)}
  end

  defp info_result(_lang, _hex, {:ok, info}), do: {:ok, info}
  defp info_result(_lang, _hex, :not_found), do: :not_found

  defp info_result(lang, hex, other) do
    Logger.error(
      "#{lang.name} editor could not read stored module sha256:#{hex}: #{inspect(other)}"
    )

    {:error, "unreadable"}
  end

  defp plugin_id(lang), do: lang.plugin.__plugin__().id

  # What is known of the pinned module, read once per digest: the stored
  # file (`Files.info/3`) and what it declares, from the compiled module
  # on this node or else from the declaration stored with the file.
  defp module_meta(socket, %Language{step_module?: true} = lang) do
    hex = module_hex(settings(socket.assigns.settings))

    if is_binary(hex) and not Map.has_key?(socket.assigns.module_meta, hex) do
      info = stored_info(lang, socket.assigns.tenant_id, hex)
      uses = known_uses(lang, hex, info)

      assign(
        socket,
        :module_meta,
        Map.put(socket.assigns.module_meta, hex, %{info: info, uses: uses})
      )
    else
      socket
    end
  end

  defp module_meta(socket, _lang), do: socket

  # What a stored module declares: from the compiled module on this node,
  # else from the declaration stored with the file.
  defp known_uses(lang, hex, info) do
    case UploadedModules.lookup(hex) do
      {:ok, entry} -> entry.uses
      :miss -> stored_uses(lang, hex, info)
    end
  end

  # The tenant's stored modules of this plugin, newest first, each as the
  # list shows it and as a pick pins it; `{:error, sentence}` when they
  # cannot be read.
  defp stored_modules(lang, tenant_id) when is_binary(tenant_id) do
    case Files.list(tenant_id, plugin_id(lang)) do
      {:ok, files} ->
        {:ok, Enum.map(files, &stored_module_row(lang, &1))}

      {:error, message} ->
        Logger.error(
          "#{lang.name} editor could not list tenant #{tenant_id}'s stored modules: #{message}"
        )

        {:error, "The stored modules could not be read."}
    end
  end

  defp stored_modules(lang, _tenant_id) do
    Logger.warning("#{lang.name} editor cannot list stored modules: no tenant")
    {:error, "The step's tenant is not known, so its stored modules cannot be listed."}
  end

  defp stored_module_row(lang, file) do
    info = Map.delete(file, :used_in)
    meta = if is_map(file[:meta]), do: file.meta, else: %{}
    uses = known_uses(lang, file.digest, {:ok, info})

    %{
      hex: file.digest,
      name: stored_name(meta),
      size: file[:size],
      uploaded_by: file[:uploaded_by],
      inserted_at: file[:inserted_at],
      used_in: file[:used_in] || [],
      uses: uses,
      uses_words: uses && Enum.map(Uses.params(uses), &param_words/1),
      info: info
    }
  end

  defp stored_name(meta) do
    case Map.get(meta, "name") || Map.get(meta, :name) do
      name when is_binary(name) and name != "" -> name
      _none -> "unnamed module"
    end
  end

  defp param_words({kind, name, nil}), do: Uses.label(kind) <> " " <> name
  defp param_words({kind, name, ops}), do: "#{Uses.label(kind)} #{name} (#{Enum.join(ops, ", ")})"

  defp stored_info(_lang, nil, _hex), do: {:error, "no tenant"}

  defp stored_info(lang, tenant_id, hex) do
    case Files.info(tenant_id, plugin_id(lang), hex) do
      {:ok, info} ->
        {:ok, info}

      :not_found ->
        Logger.warning("#{lang.name} editor: tenant #{tenant_id} does not store sha256:#{hex}")
        :not_found

      {:error, message} ->
        Logger.error("#{lang.name} editor could not read stored module sha256:#{hex}: #{message}")
        {:error, message}
    end
  end

  # The declaration kept with the stored file (`Uses.to_map/1`), read as
  # the module's own section is.
  defp stored_uses(lang, hex, {:ok, %{meta: %{} = meta}}) do
    case Map.get(meta, "uses") || Map.get(meta, :uses) do
      %{} = map ->
        case Uses.parse([Jason.encode!(map)]) do
          {:ok, uses} ->
            uses

          {:error, message} ->
            Logger.error("#{lang.name} editor: sha256:#{hex}'s stored declaration: #{message}")
            nil
        end

      nil ->
        nil
    end
  end

  defp stored_uses(_lang, _hex, _info), do: nil

  # The tenant's variable and secret names, read once.
  defp tenant_names(socket, %Language{step_module?: true}) do
    case socket.assigns do
      %{tenant_names: nil, tenant_id: tenant_id} when is_binary(tenant_id) ->
        assign(socket, :tenant_names, Secret.names(tenant_id))

      _known ->
        socket
    end
  end

  defp tenant_names(socket, _lang), do: socket

  defp module_hex(%{"module" => %{"digest" => "sha256:" <> hex}}) when is_binary(hex), do: hex
  defp module_hex(_settings), do: nil

  @doc """
  The bindings in `bindings` of the parameters `uses` declares, the
  others dropped, and any kind left empty.
  """
  @spec kept_bindings(term(), Uses.t()) :: map()
  def kept_bindings(bindings, %Uses{} = uses) when is_map(bindings) do
    for {kind, names} <- bindings,
        kind = to_string(kind),
        kind in Uses.kinds(),
        is_map(names),
        kept = Map.filter(names, fn {param, _real} -> declared?(uses, kind, to_string(param)) end),
        kept != %{},
        into: %{},
        do: {kind, kept}
  end

  def kept_bindings(_bindings, %Uses{}), do: %{}

  defp declared?(uses, "stores", param), do: Map.has_key?(uses.stores, param)
  defp declared?(uses, kind, param), do: param in Map.fetch!(uses, String.to_existing_atom(kind))

  defp put_bindings(settings, bindings) when bindings == %{}, do: Map.delete(settings, "bindings")
  defp put_bindings(settings, bindings), do: Map.put(settings, "bindings", bindings)

  @doc """
  `settings` with `param` of `kind` bound to `value`, trimmed; a blank
  value unbinds it, and a kind left empty is dropped.
  """
  @spec put_binding(map(), String.t(), String.t(), String.t()) :: map()
  def put_binding(settings, kind, param, value) do
    bindings = if is_map(settings["bindings"]), do: settings["bindings"], else: %{}
    names = if is_map(bindings[kind]), do: bindings[kind], else: %{}

    names =
      case String.trim(value) do
        "" -> Map.delete(names, param)
        real -> Map.put(names, param, real)
      end

    bindings =
      if names == %{}, do: Map.delete(bindings, kind), else: Map.put(bindings, kind, names)

    put_bindings(settings, bindings)
  end

  ## Settings

  @doc """
  The settings the editor keeps and sends: string keys, the framework's
  keys only (`direction`, `source`, `target` or `targets`, `reads_body`,
  `memory_limit`, and a step module's `module` and `bindings`), the
  direction as given.
  """
  @spec settings(term()) :: map()
  def settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    base = %{
      "direction" => Map.get(settings, "direction", "request"),
      "source" => Map.get(settings, "source") || ""
    }

    base =
      Map.merge(base, Map.take(settings, ["reads_body", "memory_limit", "module", "bindings"]))

    case settings do
      %{"targets" => rows} when is_list(rows) -> Map.put(base, "targets", rows)
      %{"target" => %{} = target} -> Map.put(base, "target", target)
      _none -> base
    end
  end

  def settings(_settings), do: settings(%{})

  @doc """
  `settings` with Full body (`true`: the key dropped, its default) or
  Head only (`false`); Head only from Body × goes back to Flat 4 MiB too.
  """
  @spec put_reads_body(map(), boolean()) :: map()
  def put_reads_body(settings, true), do: Map.delete(settings, "reads_body")

  def put_reads_body(settings, false) do
    settings = Map.put(settings, "reads_body", false)

    if memory_mode(settings) == "body",
      do: Map.delete(settings, "memory_limit"),
      else: settings
  end

  @doc """
  `settings` with the memory mode `"flat"` (back to Flat 4 MiB, the key
  dropped) or `"body"` (Body × at `factor`, the language's
  `body_factor`). The mode already set stays as it is; Body × is refused
  while Head only.
  """
  @spec put_memory_mode(map(), String.t(), pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def put_memory_mode(settings, mode, factor \\ MemoryLimit.default_factor()) do
    cond do
      memory_mode(settings) == mode ->
        {:ok, settings}

      mode == "flat" ->
        {:ok, Map.delete(settings, "memory_limit")}

      not reads_body?(settings) ->
        {:error, "Body × needs the step to hold its body"}

      true ->
        {:ok,
         Map.put(settings, "memory_limit", %{
           "mode" => "body",
           "factor" => factor
         })}
    end
  end

  @doc """
  `settings` with the memory limit's number (`"mib"` under Flat,
  `"factor"` under Body ×) as typed (`Plugin.Editor.put_number/3`): a
  whole number, else the text as typed, so the save refuses it by name.
  Flat at its default, 4 MiB or blank, drops the setting.
  """
  @spec put_memory_value(map(), String.t(), String.t()) :: map()
  def put_memory_value(settings, field, value) do
    mode = if field == "factor", do: "body", else: "flat"
    limit = put_number(%{"mode" => mode}, field, value)

    if limit == %{"mode" => "flat"} or
         MemoryLimit.parse(limit, true) == {:ok, MemoryLimit.default()},
       do: Map.delete(settings, "memory_limit"),
       else: Map.put(settings, "memory_limit", limit)
  end

  defp default_mib(limit) do
    {:flat, mib} = MemoryLimit.default()
    if is_map(limit), do: Map.get(limit, "mib", mib), else: mib
  end

  defp memory_mode(settings) do
    case settings["memory_limit"] do
      %{"mode" => "body"} -> "body"
      _flat -> "flat"
    end
  end

  defp reads_body?(settings), do: settings["reads_body"] != false

  defp source_of(settings), do: settings(settings)["source"]

  defp outputs, do: Language.outputs()

  # The To rows: the stored ones (a `target` as one Result row), an
  # explicit empty list as none, or, without either key, the one Result
  # row the step writes by default.
  defp rows(%{"targets" => []}), do: []

  defp rows(settings) do
    case TargetList.rows(settings, outputs()) do
      [] -> [default_row(settings["direction"])]
      rows -> rows
    end
  end

  defp default_row(side),
    do: %{"output" => "body", "to" => %{"in" => LocationPicker.default_body("target", side)}}

  # The rows stored in the shape the step had before when they fit one:
  # nothing for the default Result row, a single `target` for one Result
  # row elsewhere, the list otherwise; no row at all is an explicit empty
  # list (the step writes nothing).
  defp put_rows(settings, rows) do
    settings = Map.drop(settings, ["target", "targets"])
    default = default_row(settings["direction"])

    case rows do
      [] ->
        Map.put(settings, "targets", [])

      [^default] ->
        settings

      [%{"output" => "body", "to" => %{} = to} = row] when map_size(row) == 2 ->
        Map.put(settings, "target", to)

      rows ->
        Map.put(settings, "targets", rows)
    end
  end

  defp result_row?(row), do: row["output"] == "body"

  # A named value's row offers the places a value is handed on through; a
  # row stored with another place keeps it, shown and marked.
  @handed_on ["vars", "outer", "context", "response_status"]

  defp named_kinds(row, side, outputs) do
    all = TargetList.kinds(row, side, outputs)
    current = get_in(row, ["to", "in"])
    Enum.filter(all, fn {kind, _label} -> kind in @handed_on or kind == current end)
  end

  defp handed_on?(row), do: get_in(row, ["to", "in"]) in [nil | @handed_on]

  ## Messages

  # A message about the memory limit: "<Name> Memory limit: …" as the
  # framework words it, or with a colon after the name, or bare.
  defp memory_message?(lang, message),
    do: Regex.match?(~r/^(?:#{Regex.escape(lang.name)}:? )?Memory limit:/, to_string(message))

  defp memory_words(lang, message),
    do: Regex.replace(~r/^#{Regex.escape(lang.name)}:? (?=Memory limit:)/, to_string(message), "")

  # A message about the step's module: none set, its shape, or the file
  # it pins. Only a step-module language has any.
  defp module_message?(%Language{step_module?: true} = lang, message) do
    name = Regex.escape(lang.name)

    Regex.match?(
      ~r/^#{name}(?: needs a module| module\b|: the module is still being compiled)/,
      to_string(message)
    )
  end

  defp module_message?(_lang, _message), do: false

  # A message about the bindings: their shape, or a parameter's.
  defp binding_message?(%Language{step_module?: true} = lang, message) do
    name = Regex.escape(lang.name)

    Regex.match?(
      ~r/^#{name}:? (?:bindings\b|(?:Store|Pipeline|Variable|Secret) parameter )/,
      to_string(message)
    )
  end

  defp binding_message?(_lang, _message), do: false

  # A binding message in the section's words, and the parameter it names
  # (`{kind, name}`), nil for none.
  defp binding_words(lang, message) do
    text = Regex.replace(~r/^#{Regex.escape(lang.name)}:? /, to_string(message), "")

    param =
      case Regex.run(~r/^(Store|Pipeline|Variable|Secret) parameter (\S+) /, text) do
        [_all, label, name] -> {kind_of_label(label), name}
        nil -> nil
      end

    {param, text}
  end

  defp kind_of_label("Store"), do: "stores"
  defp kind_of_label("Pipeline"), do: "pipelines"
  defp kind_of_label("Variable"), do: "variables"
  defp kind_of_label("Secret"), do: "secrets"

  # The To list's own messages: a row's (`Targets.row_error/1`), the
  # single target's, the one Result row's, or one about the quoted
  # `"targets"` / `"target"` keys.
  defp to_message?(lang, message) do
    name = Regex.escape(lang.name)

    Targets.row_error(message) != nil or
      Regex.match?(
        ~r/^(?:#{name} target: |#{name}: the returned value goes|(?:#{name}: )?.*"targets?")/,
        to_string(message)
      )
  end

  defp to_words(lang, message, rows) do
    message
    |> to_string()
    |> String.replace_prefix("#{lang.name}: ", "")
    |> then(
      &Regex.replace(~r/^To row (\d+)(?: \([^)]*\))?: /, &1, fn _all, at ->
        row_label(rows, at) <> ": "
      end)
    )
    |> then(
      &Regex.replace(~r/\brow (\d+)\b/, &1, fn _all, at ->
        <<first::utf8, rest::binary>> = row_label(rows, at)
        String.downcase(<<first::utf8>>) <> rest
      end)
    )
  end

  defp row_label(rows, at) do
    case Enum.at(rows, String.to_integer(at) - 1) do
      %{"output" => "body"} -> "The returned value"
      %{"key" => key} when is_binary(key) and key != "" -> "Named value #{key}"
      %{"output" => "outputs"} -> "All named values"
      _other -> "Row #{at}"
    end
  end

  @doc """
  The code editor's marks: every message naming a line (`line 3:
  Unexpected token`), as JSON `[{"line": 3, "message": "Unexpected
  token"}]`, `"[]"` without any.
  """
  @spec diagnostics([String.t()]) :: String.t()
  def diagnostics(messages) do
    messages
    |> Enum.flat_map(fn message ->
      case Regex.run(~r/line (\d+): (.*)/s, to_string(message)) do
        [_all, line, text] -> [%{line: String.to_integer(line), message: text}]
        nil -> []
      end
    end)
    |> Jason.encode!()
  end

  ## render

  @doc "The LiveComponent's `render/1`."
  def render(%Language{} = lang, assigns) do
    settings = settings(assigns.settings)
    rows = rows(settings)

    {messages, {memory_messages, module_messages, binding_messages, to_messages, source_messages}} =
      split_messages(lang, assigns)

    # A row's own messages go to its picker; the rest stay under the list.
    {row_errors, to_messages} =
      TargetList.row_errors(to_messages, length(rows), &to_words(lang, &1, rows))

    reads_body? = reads_body?(settings)
    memory_mode = memory_mode(settings)
    limit = settings["memory_limit"]

    assigns =
      assign(assigns,
        lang: lang,
        plugin_id: lang.plugin.__plugin__().id,
        direction: settings["direction"],
        source: settings["source"],
        input_class: @input_class,
        select_class: @select_class,
        rows: rows,
        result_at: Enum.find_index(rows, &result_row?/1),
        named: for({row, at} <- Enum.with_index(rows), not result_row?(row), do: {row, at}),
        to_messages: Enum.map(to_messages, &to_words(lang, &1, rows)),
        row_errors: row_errors,
        step_messages: messages,
        memory_messages: Enum.map(memory_messages, &memory_words(lang, &1)),
        source_messages: source_messages,
        outputs: outputs(),
        max_kib: div(Language.max_source_bytes(), 1024),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        reads_body?: reads_body?,
        memory_mode: memory_mode,
        memory_mib: default_mib(limit),
        memory_factor: if(is_map(limit), do: Map.get(limit, "factor"), else: lang.body_factor),
        # The note's multiple: the one set, or the default while what is
        # typed is no whole number (the save names that).
        note_factor:
          case limit do
            %{"factor" => factor} when is_integer(factor) -> factor
            _default -> lang.body_factor
          end,
        ceiling_mib: MemoryLimit.ceiling_mib(),
        floor_mib: MemoryLimit.floor_mib(),
        diagnostics: diagnostics(messages),
        noun: if(lang.step_module?, do: "module", else: "script")
      )
      |> assign_module(lang, settings, module_messages, binding_messages)

    ~H"""
    <div id={@id} data-step-editor="language" class="space-y-2">
      <.disclosure
        :if={@lang.help}
        id={"#{@prefix}-help-section"}
        label="Help"
        remember={"pipelineEditor.help.#{@plugin_id}"}
      >
        {TagEngine.component(
          @lang.help,
          [direction: @direction, prefix: @prefix],
          {__MODULE__, __ENV__.function, __ENV__.file, __ENV__.line}
        )}
      </.disclosure>

      <.module_section :if={@lang.step_module?} {@module} />

      <div id={"#{@prefix}-code"} class="group/code">
        <.section_toggle id={"#{@prefix}-code"}>Configuration</.section_toggle>
        <div id={"#{@prefix}-code-content"} class="mt-2 space-y-4 group-data-[collapsed]/code:hidden">
          <div id={"#{@prefix}-reads-body"} role="radiogroup" aria-label="Body" class="space-y-1">
            <div class="alternera-segmented">
              <button
                :for={{value, label} <- [{true, "Full body"}, {false, "Head only"}]}
                type="button"
                id={"#{@prefix}-reads-body-#{value}"}
                role="radio"
                aria-checked={to_string(@reads_body? == value)}
                phx-click="set_reads_body"
                phx-value-reads_body={to_string(value)}
                phx-target={@myself}
                class="alternera-segment px-3"
              >
                {label}
              </button>
            </div>
            <p id={"#{@prefix}-reads-body-note"} class="text-xs text-gray-600 dark:text-gray-300">
              <%= if @reads_body? do %>
                <span class="font-medium">Holds the body:</span>
                the whole body is read first, up to the tenant's limit, and the {@noun} runs once with it.
              <% else %>
                <span class="font-medium">Head only:</span>
                runs on the head and holds no body, so the {@noun} cannot read it. A returned value that goes to the whole body replaces it unread.
              <% end %>
            </p>
          </div>

          <div id={"#{@prefix}-memory"} class="space-y-1">
            <span
              id={"#{@prefix}-memory-label"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              Memory limit
            </span>
            <div class="flex flex-wrap items-center gap-2">
              <div
                id={"#{@prefix}-memory-mode"}
                role="radiogroup"
                aria-label="Memory limit"
                class="alternera-segmented"
              >
                <button
                  type="button"
                  id={"#{@prefix}-memory-mode-flat"}
                  role="radio"
                  aria-checked={to_string(@memory_mode == "flat")}
                  phx-click="set_memory_mode"
                  phx-value-mode="flat"
                  phx-target={@myself}
                  class="alternera-segment px-3"
                >
                  Flat
                </button>
                <button
                  type="button"
                  id={"#{@prefix}-memory-mode-body"}
                  role="radio"
                  aria-checked={to_string(@memory_mode == "body")}
                  phx-click="set_memory_mode"
                  phx-value-mode="body"
                  phx-target={@myself}
                  disabled={not @reads_body?}
                  title={!@reads_body? && "Body × needs the step to hold its body"}
                  class="alternera-segment px-3"
                >
                  Body ×
                </button>
              </div>
              <span
                :if={@memory_mode == "flat"}
                class="inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
              >
                <input
                  type="number"
                  id={"#{@prefix}-memory-mib"}
                  name={"#{@prefix}-memory-mib"}
                  value={@memory_mib}
                  min="1"
                  max={@ceiling_mib}
                  step="1"
                  aria-label="Memory limit in MiB"
                  aria-invalid={@memory_messages != [] && "true"}
                  phx-change="memory_value"
                  phx-debounce="500"
                  phx-target={@myself}
                  class={[
                    "alternera-input-sm w-20",
                    @memory_messages != [] && "alternera-input-error"
                  ]}
                /> MiB
              </span>
              <span
                :if={@memory_mode == "body"}
                class="inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
              >
                <input
                  type="number"
                  id={"#{@prefix}-memory-factor"}
                  name={"#{@prefix}-memory-factor"}
                  value={@memory_factor}
                  min="1"
                  step="1"
                  aria-label="Memory limit as a multiple of the body"
                  aria-invalid={@memory_messages != [] && "true"}
                  phx-change="memory_value"
                  phx-debounce="500"
                  phx-target={@myself}
                  class={[
                    "alternera-input-sm w-20",
                    @memory_messages != [] && "alternera-input-error"
                  ]}
                /> × the body
              </span>
            </div>
            <p id={"#{@prefix}-memory-note"} class="text-xs text-gray-600 dark:text-gray-300">
              <%= if @memory_mode == "body" do %>
                {@note_factor} × the body this step holds, at least {@floor_mib} MiB and at most {@ceiling_mib} MiB per call on this node.
              <% else %>
                At most {@ceiling_mib} MiB per call on this node.
              <% end %>
            </p>
            <ul
              :if={@memory_messages != []}
              id={"#{@prefix}-memory-error"}
              class="text-xs text-red-600 dark:text-red-400 space-y-1"
            >
              <li :for={message <- @memory_messages}>{message}</li>
            </ul>
          </div>

          <span id={"#{@prefix}-language"} class="block text-xs text-gray-600 dark:text-gray-300">
            Language: <span class="font-mono">{@lang.name}</span>
          </span>

          <.to_section
            prefix={@prefix}
            rows={@rows}
            result_at={@result_at}
            named={@named}
            messages={@to_messages}
            row_errors={@row_errors}
            step_errors={@step_messages}
            outputs={@outputs}
            direction={@direction}
            hints={@location_hints}
            input_class={@input_class}
            step_id={@step_id}
            noun={@noun}
            myself={@myself}
          />

          <div>
            <div class="flex items-center justify-between mb-1">
              <label
                id={"#{@prefix}-source-label"}
                for={"#{@prefix}-source"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                {if @lang.step_module?, do: "Configuration text", else: "Source"} (at most {@max_kib} KiB)
              </label>
              <div class="flex items-center gap-1">
                <%!-- Marks every match in the source (the proxy's EditorFind
                  hook); Ctrl/Cmd+F in the editor comes here. --%>
                <.editor_find
                  id={"#{@prefix}-source-find"}
                  target_id={"#{@prefix}-source"}
                  placeholder={
                    if @lang.step_module?, do: "Find in configuration", else: "Find in script"
                  }
                  input_class="w-40"
                />
                <%!-- Formats the source in a Web Worker (the language's
                  `format_worker`); a line says so when it does not parse. --%>
                <button
                  :if={@format_worker_src && not @read_only}
                  type="button"
                  id={"#{@prefix}-source-format"}
                  phx-click={JS.dispatch("code-editor:format", to: "##{@prefix}-source")}
                  title={"Format the #{@lang.name} source"}
                  class="text-xs px-2 py-0.5 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
                >
                  <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
                </button>
                <%!-- Copies the source as it stands in the field, typed but not
                  yet sent included (`CopyContent` reads a field's value). --%>
                <.copy_button
                  id={"#{@prefix}-source-copy"}
                  selector={"##{@prefix}-source"}
                  title={"Copy the #{if @lang.step_module?, do: "configuration", else: "script"}"}
                />
              </div>
            </div>
            <%!-- The code editor (the LuaEditor hook) draws into this element
              and hides the textarea, which stays the form's field: the hook
              writes every edit into it. Its data-* attributes reach the
              editor on each patch; data-diagnostics carries the marks. --%>
            <%!-- Resizable by its bottom edge (`alternera-code-resize`). --%>
            <div
              id={"#{@prefix}-source-cm"}
              phx-update="ignore"
              data-lua-editor
              class="alternera-code-resize"
            >
            </div>
            <textarea
              id={"#{@prefix}-source"}
              name={"#{@prefix}-source"}
              phx-change="change"
              phx-debounce="500"
              phx-target={@myself}
              phx-hook="LuaEditor"
              data-language={@lang.editor_mode}
              data-editor-parent={"#{@prefix}-source-cm"}
              data-editor-src={@editor_src}
              data-format-worker-src={@format_worker_src}
              data-format-error={"#{@prefix}-source-format-error"}
              data-format-failed={"#{@prefix}-source-format-failed"}
              data-labelled-by={"#{@prefix}-source-label"}
              data-read-only={to_string(@read_only)}
              data-diagnostics={@diagnostics}
              data-find="true"
              rows="12"
              spellcheck="false"
              autocomplete="off"
              class={[@input_class, "font-mono text-xs leading-5"]}
            >{@source}</textarea>
            <p
              id={"#{@prefix}-source-format-error"}
              hidden
              class="mt-1 text-xs text-amber-700 dark:text-amber-300"
            >
              Not valid {@lang.name}, so it was left as it is.
            </p>
            <p
              id={"#{@prefix}-source-format-failed"}
              hidden
              class="mt-1 text-xs text-amber-700 dark:text-amber-300"
            >
              The formatter could not run, so the {@noun} was left as it is.
            </p>
            <ul
              :if={@errors == [] and @source_messages != []}
              id={"#{@prefix}-check"}
              class="mt-1 text-xs text-red-600 dark:text-red-400 space-y-1"
            >
              <li :for={message <- @source_messages}>{message}</li>
            </ul>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # The messages by where they stand: the memory limit, the module, its
  # bindings, the To rows and the source.
  defp split_messages(lang, assigns) do
    checked = (assigns.check || []) ++ (assigns.compile || [])
    messages = if assigns.errors != [], do: assigns.errors, else: checked
    {memory_messages, rest} = Enum.split_with(messages, &memory_message?(lang, &1))
    {module_messages, rest} = Enum.split_with(rest, &module_message?(lang, &1))
    {binding_messages, rest} = Enum.split_with(rest, &binding_message?(lang, &1))
    {to_messages, source_messages} = Enum.split_with(rest, &to_message?(lang, &1))

    # Before a save, a step without a module shows the drop zone, not the
    # check's "needs a module".
    module_messages =
      if assigns.errors == [],
        do: Enum.reject(module_messages, &String.starts_with?(&1, "#{lang.name} needs a module")),
        else: module_messages

    {messages, {memory_messages, module_messages, binding_messages, to_messages, source_messages}}
  end

  # What the module section shows: the upload, the pinned module's card
  # and its parameters with their pickers.
  defp assign_module(assigns, %Language{step_module?: true} = lang, settings, messages, bindings) do
    hex = module_hex(settings)
    meta = hex && Map.get(assigns.module_meta || %{}, hex)
    uses = meta && meta.uses
    bound = if is_map(settings["bindings"]), do: settings["bindings"], else: %{}

    declared =
      for {kind, name, _ops} <- if(uses, do: Uses.params(uses), else: []),
          do: {Atom.to_string(kind), name}

    # A message naming a parameter with a row stands under it; the rest
    # (one the module does not declare, the bindings' shape) under the list.
    {row_messages, other_messages} =
      bindings
      |> Enum.map(&binding_words(lang, &1))
      |> Enum.split_with(fn {param, _text} -> param in declared end)

    row_messages = Enum.group_by(row_messages, &elem(&1, 0), &elem(&1, 1))
    params = binding_rows(uses, bound, row_messages, assigns)

    assign(assigns, :module, %{
      id: "#{assigns.prefix}-module",
      prefix: assigns.prefix,
      lang: lang,
      upload: assigns[:uploads][:module],
      read_only: assigns.read_only,
      module: settings["module"],
      hex: hex,
      info: meta && meta.info,
      uses_known?: uses != nil,
      params: params,
      checking: assigns.module_checking,
      error: assigns.module_error,
      stored: assigns[:stored_modules],
      messages: messages,
      binding_messages: Enum.map(other_messages, &elem(&1, 1)),
      max_bytes: lang.plugin.upload_settings().max_bytes,
      myself: assigns.myself
    })
  end

  defp assign_module(assigns, _lang, _settings, _messages, _bindings),
    do: assign(assigns, :module, %{})

  # One picker row per declared parameter.
  defp binding_rows(nil, _bound, _row_messages, _assigns), do: []

  defp binding_rows(uses, bound, row_messages, assigns) do
    names = assigns.tenant_names || %{plain: [], secret: []}

    for {kind, name, ops} <- Uses.params(uses) do
      kind = Atom.to_string(kind)

      %{
        kind: kind,
        name: name,
        label: Uses.label(String.to_existing_atom(kind)) <> " " <> name,
        ops: ops,
        value: get_in(bound, [kind, name]) || "",
        choices: choices(kind, assigns, names),
        messages: Map.get(row_messages, {kind, name}, [])
      }
    end
  end

  defp choices("stores", assigns, _names), do: assigns.store_names || []

  defp choices("pipelines", assigns, _names) do
    (assigns.pipelines || [])
    |> Enum.map(&(Map.get(&1, :name) || Map.get(&1, "name")))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp choices("variables", _assigns, names), do: names.plain
  defp choices("secrets", _assigns, names), do: names.secret

  defp picker_noun("stores"), do: "store"
  defp picker_noun("pipelines"), do: "pipeline"
  defp picker_noun("variables"), do: "tenant variable"
  defp picker_noun("secrets"), do: "tenant secret"

  defp short_digest(hex), do: "sha256:" <> String.slice(hex, 0, 8) <> "…"

  defp uploaded_at(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  defp uploaded_at(%NaiveDateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  defp uploaded_at(_none), do: nil

  defp upload_error_words(:too_large, max),
    do: "The file is larger than #{Upload.format_bytes(max)}, the most a module may be."

  defp upload_error_words(:not_accepted, _max),
    do: "Only a compiled WebAssembly module, a .wasm file, can be uploaded."

  defp upload_error_words(:too_many_files, _max), do: "Upload one module at a time."

  defp upload_error_words(:external_client_failure, _max), do: "The upload failed; try again."
  defp upload_error_words(other, _max), do: "The upload was refused (#{inspect(other)})."

  # The module: its upload (a drop zone without one, Replace on its card)
  # and its parameters' pickers. The upload's empty form is teleported out
  # of the pipeline editor's form, since forms cannot nest; the file input
  # names it (`form`).
  defp module_section(assigns) do
    assigns =
      assign(assigns,
        form_id: "#{assigns.prefix}-module-upload-form",
        uploading?: assigns.upload != nil and not assigns.read_only,
        entries: if(assigns.upload, do: assigns.upload.entries, else: [])
      )

    ~H"""
    <div id={@id} class="space-y-2">
      <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">Module</span>

      <.portal :if={@uploading?} id={"#{@prefix}-module-upload-portal"} target="body">
        <form id={@form_id} phx-change="module_upload_validate" phx-target={@myself} class="hidden">
        </form>
      </.portal>
      <.live_file_input :if={@uploading?} upload={@upload} form={@form_id} class="hidden" />

      <div
        :if={is_nil(@module) and is_nil(@checking)}
        id={"#{@prefix}-module-drop"}
        phx-drop-target={@uploading? && @upload.ref}
        class="rounded border-2 border-dashed border-gray-300 dark:border-gray-600 p-4 text-center space-y-2"
      >
        <.icon name="hero-cube" class="w-6 h-6 text-gray-400 dark:text-gray-500" />
        <%= if @uploading? do %>
          <p class="text-xs text-gray-600 dark:text-gray-300">
            Drop a compiled .wasm module here, or pick one.
          </p>
          <div class="flex flex-wrap items-center justify-center gap-2">
            <label
              id={"#{@prefix}-module-pick"}
              for={@upload.ref}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm cursor-pointer"
            >
              Pick a module
            </label>
            <.stored_modules_toggle prefix={@prefix} open={@stored != nil} myself={@myself} />
          </div>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            At most {Upload.format_bytes(@max_bytes)}.
          </p>
        <% else %>
          <p class="text-xs text-gray-600 dark:text-gray-300">No module uploaded.</p>
        <% end %>
      </div>

      <div
        :if={@checking}
        id={"#{@prefix}-module-checking"}
        class="flex items-center gap-2 rounded border border-gray-200 dark:border-gray-700 p-2 text-xs text-gray-700 dark:text-gray-300"
      >
        <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" />
        <span>Checking <span class="font-mono">{@checking}</span>…</span>
      </div>

      <div
        :if={@module && is_nil(@checking)}
        id={"#{@prefix}-module-card"}
        phx-drop-target={@uploading? && @upload.ref}
        class="rounded border border-gray-200 dark:border-gray-700 p-2 space-y-1"
      >
        <div class="flex items-start justify-between gap-2">
          <div class="min-w-0 space-y-0.5">
            <p
              id={"#{@prefix}-module-name"}
              class="text-sm font-medium text-gray-900 dark:text-gray-100 break-all"
            >
              <.icon
                name="hero-cube"
                class="w-4 h-4 inline -mt-0.5 mr-1 text-gray-500 dark:text-gray-400"
              />{@module["name"]}
            </p>
            <p class="flex flex-wrap items-center gap-x-2 text-xs text-gray-600 dark:text-gray-300">
              <span :if={match?({:ok, _info}, @info)} id={"#{@prefix}-module-size"}>
                {Upload.format_bytes(elem(@info, 1).size)}
              </span>
              <span :if={@hex} class="inline-flex items-center gap-1">
                <code id={"#{@prefix}-module-digest"} class="font-mono" title={"sha256:#{@hex}"}>
                  {short_digest(@hex)}
                </code>
                <.copy_button
                  id={"#{@prefix}-module-digest-copy"}
                  text={"sha256:#{@hex}"}
                  title="Copy the module's digest"
                />
              </span>
            </p>
            <p
              :if={match?({:ok, _info}, @info)}
              id={"#{@prefix}-module-uploaded"}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              <span :if={elem(@info, 1)[:uploaded_by]}>Uploaded by {elem(@info, 1).uploaded_by}</span>
              <span :if={uploaded_at(elem(@info, 1)[:inserted_at])}>
                {if elem(@info, 1)[:uploaded_by], do: "on", else: "Uploaded"} {uploaded_at(
                  elem(@info, 1)[:inserted_at]
                )}
              </span>
            </p>
          </div>
          <div :if={not @read_only} class="flex flex-wrap items-center justify-end gap-2 shrink-0">
            <.stored_modules_toggle prefix={@prefix} open={@stored != nil} myself={@myself} />
            <label
              :if={@uploading?}
              id={"#{@prefix}-module-replace"}
              for={@upload.ref}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm cursor-pointer"
            >
              Replace
            </label>
          </div>
        </div>
        <.callout
          :if={@info == :not_found}
          kind={:warning}
          size={:sm}
          id={"#{@prefix}-module-missing"}
        >
          This module is not stored for this tenant; upload it again.
        </.callout>
        <p
          :if={match?({:error, _message}, @info)}
          id={"#{@prefix}-module-unreadable"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          What is stored of this module could not be read.
        </p>
      </div>

      <.stored_modules_list
        :if={@stored != nil and not @read_only}
        prefix={@prefix}
        stored={@stored}
        current={@hex}
        myself={@myself}
      />

      <div
        :for={entry <- @entries}
        :if={not entry.valid?}
        id={"#{@prefix}-module-entry-#{entry.ref}"}
        class="flex items-start justify-between gap-2"
      >
        <.callout kind={:error} size={:sm} class="flex-1">
          <p :for={error <- upload_errors(@upload, entry)}>
            <span class="font-mono">{entry.client_name}</span>: {upload_error_words(error, @max_bytes)}
          </p>
        </.callout>
        <button
          type="button"
          id={"#{@prefix}-module-entry-#{entry.ref}-dismiss"}
          phx-click="module_upload_cancel"
          phx-value-ref={entry.ref}
          phx-target={@myself}
          class="alternera-icon-btn"
          aria-label="Dismiss"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <.callout
        :for={error <- if(@upload, do: upload_errors(@upload), else: [])}
        kind={:error}
        size={:sm}
      >
        {upload_error_words(error, @max_bytes)}
      </.callout>

      <div :if={@error} id={"#{@prefix}-module-error"} class="flex items-start justify-between gap-2">
        <.callout kind={:error} size={:sm} class="flex-1">{@error}</.callout>
        <button
          type="button"
          id={"#{@prefix}-module-error-dismiss"}
          phx-click="module_error_dismiss"
          phx-target={@myself}
          class="alternera-icon-btn"
          aria-label="Dismiss"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>

      <ul
        :if={@messages != []}
        id={"#{@prefix}-module-messages"}
        role="alert"
        class="text-xs text-red-600 dark:text-red-400 space-y-1"
      >
        <li :for={message <- @messages}>{message}</li>
      </ul>

      <div :if={@module} id={"#{@prefix}-bindings"} class="space-y-1.5">
        <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">What it uses</span>
        <p
          :if={@uses_known? and @params == []}
          id={"#{@prefix}-bindings-none"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          The module declares no stores, pipelines, variables or secrets; it can only log.
        </p>
        <p
          :if={not @uses_known?}
          id={"#{@prefix}-bindings-unknown"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          What the module declares is not known here; upload it again to bind its parameters.
        </p>
        <div
          :for={param <- @params}
          id={"#{@prefix}-bind-row-#{param.kind}-#{param.name}"}
          class="space-y-0.5"
        >
          <div class="flex flex-wrap items-center gap-2">
            <label
              for={"#{@prefix}-bind-#{param.kind}-#{param.name}"}
              class="text-xs text-gray-700 dark:text-gray-300 min-w-[10rem]"
            >
              {param.label}<span
                :if={param.ops}
                class="text-gray-500 dark:text-gray-300"
              > ({Enum.join(param.ops, ", ")})</span>
            </label>
            <select
              :if={param.choices != []}
              id={"#{@prefix}-bind-#{param.kind}-#{param.name}"}
              name={"#{@prefix}-bind-#{param.kind}-#{param.name}"}
              phx-change="bind"
              phx-target={@myself}
              disabled={@read_only}
              aria-invalid={param.messages != [] && "true"}
              class={["alternera-input-sm", param.messages != [] && "alternera-input-error"]}
            >
              <option value="">— choose —</option>
              <option
                :if={param.value != "" and param.value not in param.choices}
                value={param.value}
                selected
              >
                {param.value} (not found)
              </option>
              <option :for={choice <- param.choices} value={choice} selected={choice == param.value}>
                {choice}
              </option>
            </select>
            <input
              :if={param.choices == []}
              type="text"
              id={"#{@prefix}-bind-#{param.kind}-#{param.name}"}
              name={"#{@prefix}-bind-#{param.kind}-#{param.name}"}
              value={param.value}
              placeholder={"a #{picker_noun(param.kind)} name"}
              phx-change="bind"
              phx-debounce="500"
              phx-target={@myself}
              disabled={@read_only}
              autocomplete="off"
              aria-invalid={param.messages != [] && "true"}
              class={[
                "alternera-input-sm w-48 font-mono",
                param.messages != [] && "alternera-input-error"
              ]}
            />
          </div>
          <p
            :for={message <- param.messages}
            class="text-xs text-red-600 dark:text-red-400"
          >
            {message}
          </p>
        </div>
        <ul
          :if={@binding_messages != []}
          id={"#{@prefix}-bindings-errors"}
          role="alert"
          class="text-xs text-red-600 dark:text-red-400 space-y-1"
        >
          <li :for={message <- @binding_messages}>{message}</li>
        </ul>
      </div>
    </div>
    """
  end

  attr(:prefix, :string, required: true)
  attr(:open, :boolean, required: true)
  attr(:myself, :any, required: true)

  # Opens and closes the list of the tenant's stored modules.
  defp stored_modules_toggle(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@prefix}-stored-modules-toggle"}
      phx-click="stored_modules_toggle"
      phx-target={@myself}
      aria-expanded={to_string(@open)}
      aria-controls={"#{@prefix}-stored-modules"}
      class="alternera-btn alternera-btn-outline alternera-btn-sm"
    >
      <.icon name="hero-archive-box" class="w-4 h-4" /> Use a stored module
    </button>
    """
  end

  attr(:prefix, :string, required: true)
  attr(:stored, :any, required: true)
  attr(:current, :string, default: nil)
  attr(:myself, :any, required: true)

  # The tenant's stored modules, each as the module's card shows it, with
  # **Use** to pin it; the pinned one marked Current.
  defp stored_modules_list(assigns) do
    ~H"""
    <div
      id={"#{@prefix}-stored-modules"}
      class="rounded border border-gray-200 dark:border-gray-700 p-2 space-y-2"
    >
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-medium text-gray-700 dark:text-gray-300">Stored modules</span>
        <button
          type="button"
          id={"#{@prefix}-stored-modules-close"}
          phx-click="stored_modules_toggle"
          phx-target={@myself}
          class="alternera-icon-btn"
          aria-label="Close the stored modules"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <%= case @stored do %>
        <% {:error, sentence} -> %>
          <p id={"#{@prefix}-stored-modules-error"} class="text-xs text-red-600 dark:text-red-400">
            {sentence}
          </p>
        <% {:ok, []} -> %>
          <p id={"#{@prefix}-stored-modules-empty"} class="text-xs text-gray-500 dark:text-gray-300">
            No modules are stored for this tenant yet.
          </p>
        <% {:ok, rows} -> %>
          <ul class="divide-y divide-gray-200 dark:divide-gray-700">
            <li
              :for={row <- rows}
              id={"#{@prefix}-stored-module-#{String.slice(row.hex, 0, 12)}"}
              data-current={row.hex == @current && "true"}
              class="flex items-start justify-between gap-2 py-2 first:pt-0 last:pb-0"
            >
              <div class="min-w-0 space-y-0.5">
                <p class="text-sm font-medium text-gray-900 dark:text-gray-100 break-all">
                  <.icon
                    name="hero-cube"
                    class="w-4 h-4 inline -mt-0.5 mr-1 text-gray-500 dark:text-gray-400"
                  />{row.name}
                </p>
                <p class="flex flex-wrap items-center gap-x-2 text-xs text-gray-600 dark:text-gray-300">
                  <span :if={is_integer(row.size)}>{Upload.format_bytes(row.size)}</span>
                  <span class="inline-flex items-center gap-1">
                    <code class="font-mono" title={"sha256:#{row.hex}"}>{short_digest(row.hex)}</code>
                    <.copy_button
                      id={"#{@prefix}-stored-module-#{String.slice(row.hex, 0, 12)}-copy"}
                      text={"sha256:#{row.hex}"}
                      title="Copy the module's digest"
                    />
                  </span>
                </p>
                <p class="text-xs text-gray-600 dark:text-gray-300">
                  <span class="font-medium">What it uses:</span>
                  <%= cond do %>
                    <% row.uses_words == nil -> %>
                      not known here.
                    <% row.uses_words == [] -> %>
                      no stores, pipelines, variables or secrets; it can only log.
                    <% true -> %>
                      {Enum.join(row.uses_words, ", ")}
                  <% end %>
                </p>
                <p
                  :if={row.uploaded_by || uploaded_at(row.inserted_at)}
                  class="text-xs text-gray-500 dark:text-gray-300"
                >
                  <span :if={row.uploaded_by}>Uploaded by {row.uploaded_by}</span>
                  <span :if={uploaded_at(row.inserted_at)}>
                    {if row.uploaded_by, do: "on", else: "Uploaded"} {uploaded_at(row.inserted_at)}
                  </span>
                </p>
                <p :if={row.used_in != []} class="text-xs text-gray-600 dark:text-gray-300">
                  Used in: {Enum.join(row.used_in, ", ")}
                </p>
                <p :if={row.used_in == []} class="text-xs text-gray-500 dark:text-gray-400 italic">
                  Not used by any pipeline
                </p>
              </div>
              <%= if row.hex == @current do %>
                <.badge
                  id={"#{@prefix}-stored-module-#{String.slice(row.hex, 0, 12)}-current"}
                  color="gray"
                  class="shrink-0"
                >
                  Current
                </.badge>
              <% else %>
                <button
                  type="button"
                  id={"#{@prefix}-stored-module-#{String.slice(row.hex, 0, 12)}-pick"}
                  phx-click="stored_module_pick"
                  phx-value-digest={row.hex}
                  phx-target={@myself}
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm shrink-0"
                >
                  Use
                </button>
              <% end %>
            </li>
          </ul>
      <% end %>
    </div>
    """
  end

  # **To**, in two parts, as Script's. The returned value: one place, or
  # none (then later steps read it as `steps.<id>.body`). The named values
  # the script sets in `outputs`: handed to later steps as they are
  # (`steps.<id>.outputs.<name>`), and copied to a variable by a row of
  # their own. Every input keeps the To list's names
  # (`<prefix>-to-<row>-…`, rows counted in the stored list), so
  # `TargetList.changed/5` reads them as it reads the list's own rows.
  attr(:prefix, :string, required: true)
  attr(:rows, :list, required: true)
  attr(:result_at, :any, required: true)
  attr(:named, :list, required: true)
  attr(:messages, :list, required: true)

  attr(:row_errors, :map,
    default: %{},
    doc: "a row's save error by its place, shown at its picker"
  )

  attr(:step_errors, :list,
    default: [],
    doc: "the step's messages, for a picker to find its place in"
  )

  attr(:outputs, :list, required: true)
  attr(:direction, :string, required: true)
  attr(:hints, :map, required: true)
  attr(:input_class, :string, required: true)
  attr(:step_id, :any, default: nil, doc: "the step's id, for the names later steps read")
  attr(:noun, :string, default: "script", doc: "what runs: the script, or the module")
  attr(:myself, :any, required: true)

  defp to_section(assigns) do
    id =
      if is_binary(assigns.step_id) and assigns.step_id != "", do: assigns.step_id, else: "<id>"

    assigns =
      assign(assigns,
        result_row: assigns.result_at && Enum.at(assigns.rows, assigns.result_at),
        ref: "steps.#{id}"
      )

    ~H"""
    <div id={"#{@prefix}-to"} class="space-y-3">
      <div id={"#{@prefix}-returned"} class="space-y-1">
        <div class="flex items-center justify-between gap-2">
          <span class="text-xs font-medium text-gray-700 dark:text-gray-300">Returned value</span>
          <button
            :if={@result_at}
            type="button"
            id={"#{@prefix}-returned-off"}
            phx-click="remove_target"
            phx-value-row={@result_at}
            phx-target={@myself}
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            Don't write it
          </button>
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          What the {@noun} returns. For a body, the content type it sets goes with it.
        </p>
        <div :if={@result_at} id={"#{@prefix}-to-#{@result_at}"} data-output="body">
          <LocationPicker.grid id={"#{@prefix}-to-#{@result_at}-locations"}>
            <LocationPicker.picker
              prefix={"#{@prefix}-to-#{@result_at}"}
              role="target"
              label="Goes to"
              event="targets"
              kinds={TargetList.kinds(@result_row, @direction, @outputs)}
              side={@direction}
              settings={%{"target" => @result_row["to"]}}
              error={@row_errors[@result_at]}
              errors={@step_errors}
              paths={false}
              hints={@hints}
              target={@myself}
              input_class={@input_class}
            />
          </LocationPicker.grid>
        </div>
        <div :if={is_nil(@result_at)} class="flex flex-wrap items-center gap-2">
          <p id={"#{@prefix}-returned-none"} class="text-xs text-gray-700 dark:text-gray-200">
            Not written: later steps can read it as <code class="font-mono">{@ref}.body</code>.
          </p>
          <button
            type="button"
            id={"#{@prefix}-returned-on"}
            phx-click="add_result"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
          >
            <.icon name="hero-plus" class="w-3 h-3" /> Write it
          </button>
        </div>
      </div>

      <div id={"#{@prefix}-named"} class="space-y-1.5">
        <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">Named values</span>
        <p id={"#{@prefix}-named-help"} class="text-xs text-gray-500 dark:text-gray-300">
          None listed: the {@noun} sets named values in its <code class="font-mono">outputs</code>
          (<code class="font-mono">outputs.order_id = 42</code>), and the steps after it read <code class="font-mono">{"#{@ref}.outputs.<name>"}</code>.
        </p>
        <div
          :for={{row, at} <- @named}
          id={"#{@prefix}-to-#{at}"}
          data-output={row["output"]}
          class="rounded border border-gray-200 dark:border-gray-700 p-2 space-y-1.5"
        >
          <div class="flex items-center gap-2">
            <span class="text-xs text-gray-700 dark:text-gray-300 shrink-0">Copy</span>
            <.suggest_input
              id={"#{@prefix}-to-#{at}-key"}
              name={"#{@prefix}-to-#{at}-key"}
              value={row["key"] || ""}
              suggestions={nil}
              placeholder="a named value (empty: all, as one object)"
              aria-label={"Named value #{at + 1}: name"}
              phx-change="targets"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "w-full font-mono"]}
              wrapper_class="flex-1 min-w-0"
            />
            <button
              type="button"
              id={"#{@prefix}-to-#{at}-remove"}
              phx-click="remove_target"
              phx-value-row={at}
              phx-target={@myself}
              aria-label={"Stop copying #{row["key"] || "the named values"}"}
              class="alternera-icon-btn p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            >
              <.icon name="hero-trash" class="h-3 w-3" />
            </button>
          </div>
          <LocationPicker.grid id={"#{@prefix}-to-#{at}-locations"}>
            <LocationPicker.picker
              prefix={"#{@prefix}-to-#{at}"}
              role="target"
              label="To"
              event="targets"
              kinds={named_kinds(row, @direction, @outputs)}
              side={@direction}
              settings={%{"target" => row["to"]}}
              error={@row_errors[at]}
              errors={@step_errors}
              hints={@hints}
              target={@myself}
              input_class={@input_class}
            />
          </LocationPicker.grid>
          <p
            :if={not handed_on?(row)}
            id={"#{@prefix}-to-#{at}-into-message"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            This writes into the message. Changing the message is usually the returned value's job.
          </p>
        </div>
        <button
          type="button"
          id={"#{@prefix}-to-add-named"}
          phx-click="add_named"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
        >
          <.icon name="hero-plus" class="w-3 h-3" /> Copy a value to a variable
        </button>
      </div>

      <ul
        :if={@messages != []}
        id={"#{@prefix}-to-errors"}
        role="alert"
        class="space-y-1 text-xs font-medium text-red-700 dark:text-red-300"
      >
        <li :for={message <- @messages} class="flex items-start gap-1">
          <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
          {message}
        </li>
      </ul>
    </div>
    """
  end
end
