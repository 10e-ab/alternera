defmodule AlterneraProxy.PluginWasmFramework.MemoryLimit do
  @moduledoc """
  A language step's "Memory limit" setting: how much memory the script's
  guest may use in one call. Guest memory is outside every BEAM limit, so
  the step says it, where whoever edits the pipeline sees it, and it
  travels with the step in exports and releases.

      %{"mode" => "flat", "mib" => 4}       # Flat: a number of MiB
      %{"mode" => "body", "factor" => 8}    # Body ×: a multiple of the body

    * **Flat** (`"flat"`), the default at 4 MiB: a field-for-field JSON
      transform measured about 2 MiB on a 100 KB body and 6 MiB on a
      500 KB one, so the default holds bodies up to about 300 KB; a step
      with larger ones raises it or takes Body ×.
    * **Body ×** (`"body"`): a multiple of the size of the body the step
      holds in its direction (the body only, not variables or inputs),
      from the language's starting multiple when someone switches to it
      (`%Language{body_factor: …}`, 8 unless the language says
      otherwise: Lua measured about seven times a decoded JSON body,
      JavaScript about ten, so it starts at 12), never under a floor of
      8 MiB: a multiple of an empty body is nothing, and an interpreter
      needs a few MiB to start. A step that holds no body (`reads_body`
      off) offers Flat only.

  Over both sits the node's ceiling per call, `max_memory_mib` in the
  framework's config (default 128): a save over it is refused with a
  message that names it, and a Body × limit that grows past it on a large
  body is held to it.

      config :alternera_plugin_wasm_framework, max_memory_mib: 128

  The ceiling protects the node, so it is not a tenant or step setting.
  """

  @mib 1_048_576
  @default_mib 4
  @default_factor 8
  @floor_mib 8
  @default_ceiling_mib 128
  @max_factor 1_000

  @typedoc "A checked setting."
  @type t :: {:flat, pos_integer()} | {:body, pos_integer()}

  @doc "The setting a step without one has: Flat, 4 MiB."
  @spec default() :: t()
  def default, do: {:flat, @default_mib}

  @doc "The multiple Body × starts at for a language that names none."
  @spec default_factor() :: pos_integer()
  def default_factor, do: @default_factor

  @doc "The least a Body × limit gives, in MiB."
  @spec floor_mib() :: pos_integer()
  def floor_mib, do: @floor_mib

  @doc "The node's ceiling per call, in MiB (`max_memory_mib`)."
  @spec ceiling_mib() :: pos_integer()
  def ceiling_mib do
    case Application.get_env(:alternera_plugin_wasm_framework, :max_memory_mib) do
      mib when is_integer(mib) and mib > 0 -> mib
      _unset -> @default_ceiling_mib
    end
  end

  @doc """
  Checks a stored setting (nil is the default). `reads_body?` says whether
  the step holds a body, without which Body × means nothing;
  `default_factor` is the multiple a Body × setting without one takes,
  the language's.
  """
  @spec parse(term(), boolean(), pos_integer()) :: {:ok, t()} | {:error, String.t()}
  def parse(setting, reads_body?, default_factor \\ @default_factor)

  def parse(nil, _reads_body?, _default_factor), do: {:ok, default()}

  def parse(%{"mode" => "flat"} = setting, _reads_body?, _default_factor) do
    with :ok <- known_keys(setting, ~w(mode mib)) do
      case Map.get(setting, "mib", @default_mib) do
        mib when is_integer(mib) and mib >= 1 ->
          if mib > ceiling_mib(),
            do: {:error, over_ceiling("#{mib} MiB")},
            else: {:ok, {:flat, mib}}

        other ->
          {:error, "Memory limit: a Flat limit is a whole number of MiB, got #{inspect(other)}"}
      end
    end
  end

  def parse(%{"mode" => "body"}, false, _default_factor),
    do:
      {:error,
       "Memory limit: Body × needs the step to hold its body (Reads body); use a Flat limit"}

  def parse(%{"mode" => "body"} = setting, true, default_factor) do
    with :ok <- known_keys(setting, ~w(mode factor)) do
      case Map.get(setting, "factor", default_factor) do
        factor when is_integer(factor) and factor >= 1 and factor <= @max_factor ->
          {:ok, {:body, factor}}

        other ->
          {:error,
           "Memory limit: Body × is a whole multiple from 1 to #{@max_factor}, got #{inspect(other)}"}
      end
    end
  end

  def parse(%{"mode" => other}, _reads_body?, _default_factor),
    do: {:error, "Memory limit: the mode is flat or body, got #{inspect(other)}"}

  def parse(other, _reads_body?, default_factor),
    do:
      {:error,
       ~s(Memory limit: an object with a mode, {"mode": "flat", "mib": 4} or {"mode": "body", "factor": #{default_factor}}; got #{inspect(other, limit: 5)})}

  defp known_keys(setting, keys) do
    case Map.keys(setting) -- keys do
      [] -> :ok
      unknown -> {:error, "Memory limit: unknown key(s) #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp over_ceiling(what),
    do:
      "Memory limit: #{what} is over this node's ceiling of #{ceiling_mib()} MiB per call " <>
        "(max_memory_mib in the configuration)"

  @doc """
  The bytes one call may use under `limit` with a body of `body_bytes`:
  the setting, the Body × floor under it and the node's ceiling over it.
  """
  @spec bytes(t(), non_neg_integer()) :: pos_integer()
  def bytes({:flat, mib}, _body_bytes), do: min(mib, ceiling_mib()) * @mib

  def bytes({:body, factor}, body_bytes),
    do: (factor * body_bytes) |> max(@floor_mib * @mib) |> min(ceiling_mib() * @mib)

  @doc ~S(The setting in words, for a failure and the step's list: "Flat 4 MiB", "Body × 8".)
  @spec describe(t()) :: String.t()
  def describe({:flat, mib}), do: "Flat #{mib} MiB"
  def describe({:body, factor}), do: "Body × #{factor}"

  @doc ~S(Used of limit for the step's summary: "21 of 32 MiB", rounded up to whole MiB.)
  @spec usage(non_neg_integer(), pos_integer()) :: String.t()
  def usage(used_bytes, limit_bytes), do: "#{mib_up(used_bytes)} of #{mib_up(limit_bytes)} MiB"

  defp mib_up(bytes), do: div(bytes + @mib - 1, @mib)

  @doc "The setting stored back: what a step's settings hold."
  @spec to_settings(t()) :: map()
  def to_settings({:flat, mib}), do: %{"mode" => "flat", "mib" => mib}
  def to_settings({:body, factor}), do: %{"mode" => "body", "factor" => factor}
end
