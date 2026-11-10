defmodule AlterneraProxy.Plugin.Inputs do
  @moduledoc """
  What a `call/3` step may read.

  It wraps the exchange's view (`Plugin.Location`) with the step's
  `Plugin.Signature`. `read/2` reads a location, `resolve/2` a template, and
  `with_write/3` gives back inputs whose later reads see a value the step is
  about to write, so a step whose rows build on each other (Set) sees its own
  earlier rows. That is the step's scratch: what the exchange gets is only
  what `call/3` returns, written by the runner, which holds it to the tenant's
  limits. The scratch holds no variable to a size for that reason.

  In strict mode (`config :alternera_plugin_sdk, :strict_inputs, true`, which
  the proxy's test suite sets) a read, a template or a scratch write the
  signature does not declare raises: a plugin's own tests then show a
  signature that under-declares, which the recording's secret masking relies
  on. Outside it the check costs nothing.
  """

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Template

  # Above any real limit: only the runner's write holds a variable to one.
  @unchecked 1_152_921_504_606_846_976

  @enforce_keys [:view, :signature, :strict?]
  defstruct [:view, :signature, :strict?]

  @type t :: %__MODULE__{view: map(), signature: Signature.t(), strict?: boolean()}

  @doc "Inputs over `view` (nil reads as an empty exchange)."
  @spec new(map() | nil, Signature.t()) :: t()
  def new(view, %Signature{} = signature) do
    view = (view || Location.empty_view()) |> Map.put(:limits, %{var_bytes: @unchecked})
    strict? = Application.get_env(:alternera_plugin_sdk, :strict_inputs, false) == true
    %__MODULE__{view: view, signature: signature, strict?: strict?}
  end

  @doc "Reads `location` (`Location.read/2`)."
  @spec read(t(), Location.t()) :: {:ok, term()} | :missing | {:error, String.t()}
  def read(%__MODULE__{} = inputs, location) do
    declared!(inputs, :reads, location)
    Location.read(location, inputs.view)
  end

  @doc "Resolves template `text` against the exchange (`Template.resolve/2`)."
  @spec resolve(t(), String.t()) :: term()
  def resolve(%__MODULE__{} = inputs, text) do
    if inputs.strict? and not Enum.any?(inputs.signature.templates, &(&1.text == text)) do
      raise ArgumentError, "Inputs.resolve/2: the template is not in the step's signature"
    end

    Template.resolve(text, inputs.view)
  end

  @doc """
  Inputs whose reads see `value` at `location`; `{:error, reason}` when the
  view refuses the write.
  """
  @spec with_write(t(), Location.t(), term()) :: {:ok, t()} | {:error, term()}
  def with_write(%__MODULE__{} = inputs, location, value) do
    declared!(inputs, :writes, location)

    case Location.write(location, value, inputs.view) do
      {:ok, view} -> {:ok, %{inputs | view: view}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Checks writes a step returned against its signature (strict mode only)."
  @spec check_writes!(t(), [{Location.t(), term()}]) :: :ok
  def check_writes!(%__MODULE__{strict?: false}, _writes), do: :ok

  def check_writes!(%__MODULE__{} = inputs, writes) do
    Enum.each(writes, fn {location, _value} -> declared!(inputs, :writes, location) end)
  end

  defp declared!(%__MODULE__{strict?: false}, _kind, _location), do: :ok

  defp declared!(%__MODULE__{signature: signature}, kind, location) do
    unless Enum.any?(Map.fetch!(signature, kind), &(&1.location == location)) do
      raise ArgumentError,
            "Inputs: the #{Location.describe(location)} is not in the step's signature (#{kind})"
    end

    :ok
  end
end
