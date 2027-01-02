defmodule Alternera.Plugins.Script.MemoryLimit do
  @moduledoc """
  A Script step's "Memory limit" setting: the most memory one call of the
  step's script may use, heap and strings together.

      %{"mode" => "flat", "mib" => 64}      # Flat: a number of MiB
      %{"mode" => "body", "factor" => 64}   # Body ×: a multiple of the body

  Without the setting the limit is **Automatic** (`automatic_words/1`):
  128 MiB, or 128 bytes per byte the call takes in when that is more
  (`Plugin.Provisional.StepHeap`).

    * **Flat** (`"flat"`): that many MiB whatever the body, 128 when the
      number is absent.
    * **Body ×** (`"body"`): a multiple of the bodies the script gets (the
      request's and the response's when it reads both; not variables or
      inputs), 64 when the number is absent, never under 8 MiB: a multiple
      of an empty body is nothing. A Stream step holds no body, so it
      takes Flat only.

  Either may be above Automatic, up to the node's ceiling per call,
  `max_memory_mib` of the package's installation settings (default 512):
  it is the top of the Flat field's range, and a Body × limit that grows
  past it, or a Flat one saved before the ceiling was lowered, is held to
  it. Automatic is not held to the ceiling and gives a large body more, so
  a Body × limit stops at the ceiling or at Automatic, whichever is
  higher: a multiple set to give more never gives less than both. What a
  call may use above Automatic is
  reserved from the application's memory before it runs
  (`Script.Sandbox`), so many such calls at once wait for room rather
  than take the node down.

  The shape and the words are the WebAssembly language steps'
  (`PluginWasmFramework.MemoryLimit`), which have no Automatic.
  """

  alias Alternera.Plugin.Provisional.StepHeap

  @mib 1_048_576
  @default_mib 128
  @default_factor 64
  @floor_mib 8
  @default_ceiling_mib 512
  @max_factor 1_000

  @typedoc "A checked setting; nil is Automatic."
  @type t :: {:flat, pos_integer()} | {:body, pos_integer()} | nil

  @doc "The MiB Flat starts at."
  @spec default_mib() :: pos_integer()
  def default_mib, do: @default_mib

  @doc "The multiple Body × starts at."
  @spec default_factor() :: pos_integer()
  def default_factor, do: @default_factor

  @doc "The least a Body × limit gives, in MiB."
  @spec floor_mib() :: pos_integer()
  def floor_mib, do: @floor_mib

  @doc "The node's ceiling per call, in MiB (`max_memory_mib`)."
  @spec ceiling_mib() :: pos_integer()
  def ceiling_mib do
    case Application.get_env(:alternera_plugin_script, :max_memory_mib) do
      mib when is_integer(mib) and mib > 0 -> mib
      _unset -> @default_ceiling_mib
    end
  end

  @doc "The ceiling's field in the package's installation settings."
  @spec installation_field() :: Alternera.Plugin.schema_field()
  def installation_field do
    %{
      key: "max_memory_mib",
      type: :integer,
      required: false,
      range: {1, 65_536},
      description:
        "The most MiB a step's Memory limit may give one call of its script " <>
          "(default #{@default_ceiling_mib})."
    }
  end

  @doc "Automatic, in words, for a call that takes in `input_bytes`."
  @spec automatic_words(non_neg_integer()) :: pos_integer()
  def automatic_words(input_bytes), do: StepHeap.max_words(input_bytes)

  @doc """
  The setting's field in `Plugins.Script.settings_schema/0`: the shape and
  the bounds; `parse/2` checks what it cannot say.
  """
  @spec schema_field() :: Alternera.Plugin.schema_field()
  def schema_field do
    %{
      key: "memory_limit",
      configurable: false,
      type: :map,
      required: false,
      fields: [
        %{
          key: "mode",
          type: :enum,
          required: true,
          values: ~w(flat body),
          description: "Flat or Body ×."
        },
        %{
          key: "mib",
          type: :integer,
          required: false,
          range: {1, ceiling_mib()},
          description: "Flat: the MiB one call may use (#{@default_mib} when absent)."
        },
        %{
          key: "factor",
          type: :integer,
          required: false,
          range: {1, @max_factor},
          description: "Body ×: the multiple of the body (#{@default_factor} when absent)."
        }
      ],
      description:
        ~s[The most memory one call of the script may use: {"mode": "flat", "mib": #{@default_mib}}, or {"mode": "body", "factor": #{@default_factor}}, a multiple of the bodies the script gets, at least #{@floor_mib} MiB (not in Stream mode). Absent: 128 MiB, or 128 times what the script takes in when that is more. At most #{ceiling_mib()} MiB on this node (Body ×: or the automatic limit when that is more); what is above the automatic limit is reserved from the proxy's memory before the script runs.]
    }
  end

  @doc """
  Reads a setting that passed `schema_field/0`'s checks, nil for none:
  the number the mode takes, its default when absent. A Stream step
  (`mode`) takes Flat only. An error names the key under the setting.
  """
  @spec parse(map() | nil, :stream | :full_body) ::
          {:ok, t()} | {:error, [String.t()], String.t()}
  def parse(nil, _mode), do: {:ok, nil}

  def parse(%{"mode" => "flat"} = setting, _mode) do
    if Map.has_key?(setting, "factor"),
      do: {:error, ["factor"], "memory_limit.factor is for a Body × limit only"},
      else: {:ok, {:flat, Map.get(setting, "mib", @default_mib)}}
  end

  def parse(%{"mode" => "body"}, :stream),
    do:
      {:error, ["mode"],
       "memory_limit.mode body needs the step to hold its body, which Stream mode does not; use a Flat limit"}

  def parse(%{"mode" => "body"} = setting, :full_body) do
    if Map.has_key?(setting, "mib"),
      do: {:error, ["mib"], "memory_limit.mib is for a Flat limit only"},
      else: {:ok, {:body, Map.get(setting, "factor", @default_factor)}}
  end

  @doc """
  The bytes one call may use under a set `limit` with bodies of
  `body_bytes`, where the automatic limit would be `automatic_bytes`: the
  setting, the Body × floor under it and the node's ceiling over it, which
  for Body × is the automatic limit when that is higher.
  """
  @spec bytes({:flat | :body, pos_integer()}, non_neg_integer(), non_neg_integer()) ::
          pos_integer()
  def bytes(limit, body_bytes, automatic_bytes \\ 0)

  def bytes({:flat, mib}, _body_bytes, _automatic_bytes), do: min(mib, ceiling_mib()) * @mib

  def bytes({:body, factor}, body_bytes, automatic_bytes) do
    (factor * body_bytes)
    |> max(@floor_mib * @mib)
    |> min(max(ceiling_mib() * @mib, automatic_bytes))
  end

  @doc ~S(The setting in words: "Automatic", "Flat 64 MiB", "Body × 64".)
  @spec describe(t()) :: String.t()
  def describe(nil), do: "Automatic"
  def describe({:flat, mib}), do: "Flat #{mib} MiB"
  def describe({:body, factor}), do: "Body × #{factor}"

  @doc """
  What a script stopped at `limit_bytes` under `limit` says: the setting,
  the limit it gave and what to do about it. `mode` as in `parse/2`;
  `automatic_bytes` is what Automatic would have given the call.
  """
  @spec stopped(t(), pos_integer(), :stream | :full_body, non_neg_integer()) :: String.t()
  def stopped(limit, limit_bytes, mode, automatic_bytes \\ 0) do
    "the script went over its memory limit (#{applied(limit, mib_up(limit_bytes))}) " <>
      "and was stopped; #{advice(limit, limit_bytes, mode, automatic_bytes)}"
  end

  defp applied({:flat, mib} = limit, mib), do: describe(limit)
  defp applied({:flat, _mib} = limit, held), do: "#{describe(limit)}, #{held} MiB on this node"
  defp applied({:body, _factor} = limit, mib), do: "#{describe(limit)}, #{mib} MiB on this body"
  defp applied(nil, mib), do: "#{describe(nil)}, #{mib} MiB"

  defp advice(limit, limit_bytes, mode, automatic_bytes) do
    cond do
      limit_bytes >= ceiling_mib() * @mib and automatic_bytes > limit_bytes ->
        "set the step's Memory limit to Automatic, which gives #{mib_up(automatic_bytes)} MiB here"

      limit_bytes >= ceiling_mib() * @mib ->
        "the step's Memory limit cannot give it more on this node"

      # Flat does not follow the body; Body × is the setting for bodies
      # that vary.
      match?({:flat, _mib}, limit) and mode == :full_body ->
        "raise the step's Memory limit, or pick Body × so the limit grows with the body"

      true ->
        "raise the step's Memory limit"
    end
  end

  @doc "`bytes` in whole MiB, rounded up."
  @spec mib_up(non_neg_integer()) :: non_neg_integer()
  def mib_up(bytes), do: div(bytes + @mib - 1, @mib)
end
