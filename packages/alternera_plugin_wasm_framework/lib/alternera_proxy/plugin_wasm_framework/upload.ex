defmodule AlterneraProxy.PluginWasmFramework.Upload do
  @moduledoc """
  Takes a compiled module a user uploads into a step: checks it, compiles
  it and stores it (`Plugin.Provisional.Files`), so a broken module is
  refused in the editor, never on the first request.

  The checks, in order, each refused with a text of its own (the
  runtime's own reasons go to the log only):

    1. uploads are on for this node (the plugin's `upload_settings/0`),
       and a user is signed in to store the file as;
    2. the file is at most `max_bytes`;
    3. it is a well-formed core module (`ModuleFile`), not a component;
    4. it imports only `alternera.host_call`, `alternera.body_read` and
       functions of WASI preview 1, which the runtime serves with nothing
       granted; anything else is refused, never stubbed;
    5. it has no start function: a start function runs while the module
       is instantiated, before any time limit applies, and one that loops
       keeps a processor busy for good (`_initialize` is the way to
       initialise, and runs within the call's time);
    6. it defines one memory, not shared and not 64-bit, whose minimum is
       within the node's ceiling (`MemoryLimit.ceiling_mib/0`);
    7. it exports `memory`, `alternera_abi`, `alternera_alloc`,
       `alternera_run` and `alternera_check`;
    8. its `alternera.uses` section is well formed (`Uses`);
    9. it fits the tenant's share of storage (`max_tenant_bytes`), read
       before it compiles so a tenant at its quota costs no compile, and
       checked again as it is stored; a file that does not fit first has
       the tenant's unreferenced files removed (`Files.reclaim/1`) and is
       measured again;
   10. the tenant has not compiled more than `per_minute` new modules on
       this node in the last minute (a file the tenant stored before is
       taken as it is: it neither compiles here nor counts, and a step
       compiles it when it first runs on a node that lacks it);
   11. it compiles and answers interface version 0, within 5 s, one
       compile at a time on the node (`UploadedModules`);
   12. it is stored (`Files.put/5`).

  The rate and the cache are per node.

  An import that carries a module (`Plugin.Provisional.Files`) runs the
  same: `check_file/2` (1 to 8 without a user) for its preview,
  `accept/5` as it lands.
  """

  require Logger

  alias AlterneraProxy.Plugin.Provisional.Files
  alias AlterneraProxy.PluginWasmFramework.Language
  alias AlterneraProxy.PluginWasmFramework.MemoryLimit
  alias AlterneraProxy.PluginWasmFramework.ModuleFile
  alias AlterneraProxy.PluginWasmFramework.Modules
  alias AlterneraProxy.PluginWasmFramework.UploadedModules
  alias AlterneraProxy.PluginWasmFramework.Uses

  @wasi "wasi_snapshot_preview1"
  @host_imports ~w(host_call body_read)
  @required_functions ~w(alternera_abi alternera_alloc alternera_run alternera_check)
  @rate_table __MODULE__.Rate
  @window_ms 60_000

  @typedoc """
  The guards an uploading plugin sets: whether uploads are on, the
  largest file, new modules a tenant may compile a minute, and the most
  a tenant's files may hold together.
  """
  @type settings :: %{
          enabled?: boolean(),
          max_bytes: pos_integer(),
          per_minute: pos_integer(),
          max_tenant_bytes: pos_integer()
        }

  @typedoc "An accepted module, as the step editor shows it."
  @type accepted :: %{
          digest: String.t(),
          name: String.t(),
          size: non_neg_integer(),
          uses: Uses.t(),
          new?: boolean()
        }

  @doc """
  Checks, compiles and stores `bytes`, uploaded as `name` by `user_id`
  for `tenant_id` into a step of `lang`.
  """
  @spec accept(Language.t(), String.t(), String.t() | nil, String.t(), binary()) ::
          {:ok, accepted()} | {:error, String.t()}
  def accept(%Language{} = lang, tenant_id, user_id, name, bytes) when is_binary(bytes) do
    settings = lang.plugin.upload_settings()
    plugin_id = lang.plugin.__plugin__().id
    digest = Modules.digest(bytes)

    with :ok <- enabled(settings),
         :ok <- uploader(user_id),
         :ok <- size(settings, bytes),
         {:ok, file} <- check(bytes),
         {:ok, uses} <- uses(file),
         {:ok, new?} <- stored?(tenant_id, plugin_id, digest),
         :ok <- if(new?, do: room(tenant_id, plugin_id, bytes, settings), else: :ok),
         :ok <- if(new?, do: rate(tenant_id, settings), else: :ok),
         :ok <- if(new?, do: compiled(bytes, digest, tenant_id), else: :ok),
         {:ok, stored} <-
           store(tenant_id, plugin_id, user_id, {name, bytes}, file, uses, settings) do
      {:ok, %{digest: digest, name: name, size: stored.size, uses: uses, new?: stored.new?}}
    end
  end

  @doc """
  The checks on `bytes` that cost nothing, for an import's preview: the
  switch, the size, the outline and the `alternera.uses` section (1 to 8
  above, without the user). `:ok` or the refusal `accept/5` would give.
  """
  @spec check_file(Language.t(), binary()) :: :ok | {:error, String.t()}
  def check_file(%Language{} = lang, bytes) when is_binary(bytes) do
    settings = lang.plugin.upload_settings()

    with :ok <- enabled(settings),
         :ok <- size(settings, bytes),
         {:ok, file} <- check(bytes),
         {:ok, _uses} <- uses(file),
         do: :ok
  end

  defp enabled(%{enabled?: true}), do: :ok

  defp enabled(_settings),
    do: {:error, "Uploads of WebAssembly modules are turned off on this node."}

  # A file is stored as the user who uploads it, whose rights decide.
  defp uploader(user_id) when is_binary(user_id), do: :ok

  defp uploader(_none),
    do: {:error, "No user is signed in, so the module cannot be stored; sign in again."}

  defp size(%{max_bytes: max}, bytes) when byte_size(bytes) <= max, do: :ok

  defp size(%{max_bytes: max}, bytes),
    do:
      {:error,
       "The file is #{format_bytes(byte_size(bytes))}; a module may be at most #{format_bytes(max)}."}

  @doc """
  The checks on the file's outline (3 to 7 in the moduledoc), without
  compiling it: its outline, or the first refusal.
  """
  @spec check(binary()) :: {:ok, ModuleFile.t()} | {:error, String.t()}
  def check(bytes) do
    with {:ok, file} <- read(bytes),
         :ok <- imports(file),
         :ok <- start(file),
         :ok <- memories(file),
         :ok <- exports(file) do
      {:ok, file}
    end
  end

  defp read(bytes) do
    case ModuleFile.read(bytes) do
      {:ok, file} -> {:ok, file}
      {:error, message} -> {:error, sentence(message)}
    end
  end

  defp imports(file) do
    case Enum.reject(file.imports, &allowed_import?/1) do
      [] ->
        :ok

      [import | _rest] ->
        {:error,
         "The module imports #{import.module}.#{import.name} (#{import.kind}), which this proxy " <>
           "does not provide: a module may import only alternera.host_call, alternera.body_read " <>
           "and WASI preview 1 functions."}
    end
  end

  defp allowed_import?(%{module: "alternera", name: name, kind: :function}),
    do: name in @host_imports

  defp allowed_import?(%{module: @wasi, kind: :function}), do: true
  defp allowed_import?(_import), do: false

  defp start(%{start?: false}), do: :ok

  defp start(_file),
    do:
      {:error,
       "The module has a start function, which would run before any time limit applies. " <>
         "Build it as a reactor, initialised through _initialize."}

  defp memories(%{memories: [memory]}) do
    ceiling = MemoryLimit.ceiling_mib()

    cond do
      memory.shared? ->
        {:error, "The module's memory is shared; a module may not use shared memory."}

      memory.memory64? ->
        {:error, "The module's memory is 64-bit; a module needs a 32-bit memory."}

      memory.min * ModuleFile.page_bytes() > ceiling * 1_048_576 ->
        {:error,
         "The module's memory starts at #{div(memory.min * ModuleFile.page_bytes(), 1_048_576)} MiB, " <>
           "more than this node's ceiling of #{ceiling} MiB."}

      true ->
        :ok
    end
  end

  defp memories(%{memories: []}),
    do: {:error, "The module defines no memory; it must define and export one."}

  defp memories(_file),
    do: {:error, "The module defines more than one memory; a module may have one."}

  defp exports(file) do
    functions = for %{kind: :function, name: name} <- file.exports, do: name
    memory? = Enum.any?(file.exports, &(&1 == %{name: "memory", kind: :memory}))

    missing =
      Enum.reject(@required_functions, &(&1 in functions)) ++
        if(memory?, do: [], else: ["memory"])

    case missing do
      [] ->
        :ok

      missing ->
        {:error,
         "The module does not export #{Enum.join(missing, ", ")}. " <>
           "Build it on the guest interface (the C header or the Rust crate), which defines them."}
    end
  end

  defp uses(file) do
    case Uses.parse(ModuleFile.custom(file, Uses.section())) do
      {:ok, uses} -> {:ok, uses}
      {:error, message} -> {:error, "The module cannot be used: " <> message <> "."}
    end
  end

  # Whether the tenant stores the file already: nothing then compiles or
  # counts against the rate.
  defp stored?(tenant_id, plugin_id, digest) do
    case Files.info(tenant_id, plugin_id, digest) do
      {:ok, _info} ->
        {:ok, false}

      :not_found ->
        {:ok, true}

      {:error, message} ->
        Logger.error("Could not look up a stored module #{digest}: #{message}")
        {:error, "The proxy could not look up its stored modules; try again."}
    end
  end

  defp compiled(bytes, digest, tenant_id) do
    case UploadedModules.lookup(digest) do
      {:ok, _entry} ->
        :ok

      :miss ->
        case UploadedModules.compile(bytes, %{tenant_id: tenant_id, reason: :upload}) do
          {:ok, _entry} -> :ok
          {:error, message} -> {:error, compile_refusal(message)}
          :not_ready -> {:error, "The proxy is busy compiling other modules; try again shortly."}
        end
    end
  end

  # The runtime's texts, in ours: what names its internals stays in the
  # log (`UploadedModules` logged it).
  defp compile_refusal("the module is built for interface version " <> _rest = message),
    do: sentence(message)

  defp compile_refusal("the module does not export " <> _rest = message), do: sentence(message)
  defp compile_refusal("the module does not compile"), do: "The module does not compile."

  defp compile_refusal(message) do
    if String.contains?(message, "timeout"),
      do: "The module did not report its interface version within 5 s.",
      else: "The module could not be checked; the proxy's log has the reason."
  end

  # `meta` keeps the name the file was first stored under, for the list
  # of stored modules a step picks from; each step names it as it likes.
  defp store(tenant_id, plugin_id, user_id, {name, bytes}, file, uses, settings) do
    meta =
      %{
        "imports" => Enum.map(file.imports, &"#{&1.module}.#{&1.name}"),
        "exports" => Enum.map(file.exports, & &1.name),
        "uses" => Uses.to_map(uses)
      }
      |> then(&if is_binary(name) and name != "", do: Map.put(&1, "name", name), else: &1)

    case Files.put(tenant_id, plugin_id, bytes, meta,
           uploaded_by: user_id,
           max_tenant_bytes: settings.max_tenant_bytes
         ) do
      {:ok, stored} ->
        {:ok, stored}

      {:error, :quota, %{used: used, limit: limit}} ->
        {:error, no_room(used, limit, bytes)}

      {:error, message} ->
        Logger.error("Could not store an uploaded module for tenant #{tenant_id}: #{message}")
        {:error, "The module could not be stored; try again."}
    end
  end

  # The quota read before the compile; `store/7` checks it again under
  # the host's lock.

  defp room(tenant_id, plugin_id, bytes, settings, reclaim? \\ true)
  defp room(_tenant_id, _plugin_id, _bytes, %{max_tenant_bytes: nil}, _reclaim?), do: :ok

  defp room(tenant_id, plugin_id, bytes, %{max_tenant_bytes: limit} = settings, reclaim?) do
    case Files.used_bytes(tenant_id, plugin_id) do
      {:ok, used} when used + byte_size(bytes) > limit and reclaim? ->
        reclaim(tenant_id)
        room(tenant_id, plugin_id, bytes, settings, false)

      {:ok, used} when used + byte_size(bytes) > limit ->
        {:error, no_room(used, limit, bytes)}

      {:ok, _used} ->
        :ok

      {:error, message} ->
        Logger.error("Could not count tenant #{tenant_id}'s stored modules: #{message}")
        {:error, "The module could not be stored; try again."}
    end
  end

  # Files nothing refers to make room before the quota refuses; a failed
  # removal leaves the quota's refusal as it is.
  defp reclaim(tenant_id) do
    case Files.reclaim(tenant_id) do
      {:ok, _removed} ->
        :ok

      {:error, message} ->
        Logger.error("Could not reclaim tenant #{tenant_id}'s files: #{message}")
    end
  end

  defp no_room(used, limit, bytes) do
    "The tenant's modules hold #{format_bytes(used)} of #{format_bytes(limit)}; " <>
      "this file (#{format_bytes(byte_size(bytes))}) does not fit."
  end

  # At most `per_minute` new modules a tenant compiles on this node in a
  # sliding minute. An attempt counts before it compiles, so a module that
  # does not compile still counts. The read and the write run under a
  # lock per tenant on this node, so two uploads at once cannot both take
  # the last place.
  defp rate(tenant_id, settings) do
    :global.trans({{__MODULE__, tenant_id}, self()}, fn -> count(tenant_id, settings) end, [
      node()
    ])
  end

  defp count(tenant_id, %{per_minute: limit}) do
    now = System.monotonic_time(:millisecond)

    recent =
      case :ets.lookup(@rate_table, tenant_id) do
        [{_tenant, times}] -> Enum.filter(times, &(&1 > now - @window_ms))
        [] -> []
      end

    if length(recent) >= limit do
      wait = div(Enum.min(recent) + @window_ms - now + 999, 1000)

      {:error,
       "This tenant compiled #{limit} new modules in the last minute; try again in #{wait} s."}
    else
      :ets.insert(@rate_table, {tenant_id, [now | recent]})
      # Tenants whose newest compile left the window lose their row, so
      # the table holds only tenants that compiled in the last minute.
      :ets.select_delete(@rate_table, [
        {{:_, [:"$1" | :_]}, [{:<, :"$1", now - @window_ms}], [true]}
      ])

      :ok
    end
  end

  @doc "A byte count as people read it (`176 KB`, `8 MB`)."
  @spec format_bytes(non_neg_integer()) :: String.t()
  def format_bytes(bytes) when bytes < 1024, do: "#{bytes} bytes"
  def format_bytes(bytes) when bytes < 1_048_576, do: "#{round(bytes / 1024)} KB"

  def format_bytes(bytes) do
    mb = bytes / 1_048_576
    if mb == Float.round(mb), do: "#{trunc(mb)} MB", else: "#{Float.round(mb, 1)} MB"
  end

  defp sentence(<<first::utf8, rest::binary>>) do
    text = String.upcase(<<first::utf8>>) <> rest
    if String.ends_with?(text, "."), do: text, else: text <> "."
  end
end
