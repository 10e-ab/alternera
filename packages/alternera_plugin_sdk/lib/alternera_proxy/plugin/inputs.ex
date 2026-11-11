defmodule AlterneraProxy.Plugin.Inputs do
  @moduledoc """
  What a `call/3` step may read.

  It wraps the exchange's view (`Plugin.Location`) with the step's
  `Plugin.Signature`. `read/2` reads a location, `resolve/2` the template at
  a settings path (`resolve_each/2` each of its references on its own), and `with_write/3` gives back inputs whose later reads see
  a value the step is about to write, so a step whose rows build on each
  other (Set) sees its own earlier rows. That is the step's scratch: what
  the exchange gets is only what `call/3` returns, written by the runner,
  which holds it to the tenant's limits. The scratch holds no variable to a
  size for that reason. The type is opaque: a plugin reads and writes its
  inputs through these functions only.

  `resolve/2` takes the template's settings path (`at`), not its text: the
  signature holds the text and its `secrecy`, and a `:plain` template
  refuses a secret reference (`Plugin.Template`'s `allow_secret?: false`).
  An `at` the signature does not hold raises, in every mode: nothing
  resolves that the signature has not declared, so a secret cannot reach a
  template that was never marked.

  `check_writes/2` is the boundary for what `call/3` returns, run on every
  result in every mode (`Plugin.CallAdapter`): each write's kind must be
  one the signature writes, and its location a real one (a part entry,
  `%{in: :vars, name: :any}`, is a declaration, never a target). The
  recording's secret masking relies on the parts a step declares, so a
  write outside them fails the step.

  In strict mode (`config :alternera_plugin_sdk, :strict_inputs, true`, which
  the proxy's test suite sets) a read, a scratch write or a returned write
  the signature does not declare by its exact location (or within a part
  entry of its kind) raises: a plugin's own tests then show a signature that
  under-declares. Outside it the exact check costs nothing.
  """

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Template

  # A `${…}` reference or a tenant variable (`{{NAME}}`, `{{secret.NAME}}`).
  @reference ~r/\$\{[^}]*\}|\{\{(?:secret\.)?[A-Z0-9_]+\}\}/
  @whole_reference ~r/\A(?:\$\{[^}]*\}|\{\{(?:secret\.)?[A-Z0-9_]+\}\})\z/

  # Above any real limit: only the runner's write holds a variable to one.
  @unchecked 1_152_921_504_606_846_976

  @enforce_keys [:view, :signature, :strict?]
  defstruct [:view, :signature, :strict?]

  @opaque t :: %__MODULE__{view: map(), signature: Signature.t(), strict?: boolean()}

  @doc "Inputs over `view` (nil reads as an empty exchange)."
  @spec new(map() | nil, Signature.t()) :: t()
  def new(view, %Signature{} = signature) do
    view = (view || Location.empty_view()) |> Map.put(:limits, %{var_bytes: @unchecked})
    %__MODULE__{view: view, signature: signature, strict?: strict?()}
  end

  @doc false
  # Whether strict mode is on (`config :alternera_plugin_sdk, :strict_inputs`).
  def strict?, do: Application.get_env(:alternera_plugin_sdk, :strict_inputs, false) == true

  @doc "Reads `location` (`Location.read/2`)."
  @spec read(t(), Location.t()) :: {:ok, term()} | :missing | {:error, String.t()}
  def read(%__MODULE__{} = inputs, location) do
    declared!(inputs, :reads, location)
    Location.read(location, inputs.view)
  end

  @doc """
  The exchange's view as a whole, for a step whose signature `reads_any`
  (`Plugin.Signature`): a script whose text reaches the exchange as
  tables. Raises `ArgumentError` for any other step, in every mode: a step
  that names its reads reads them with `read/2`.
  """
  @spec view(t()) :: map()
  def view(%__MODULE__{signature: %Signature{reads_any: true}, view: view}),
    do: Map.delete(view, :limits)

  def view(%__MODULE__{}),
    do:
      raise(
        ArgumentError,
        "Inputs.view/1: only a step whose signature reads_any reads the whole exchange"
      )

  @doc """
  Resolves the template the step's settings hold at `at` (`["values", 0,
  "value"]`, as `Plugin.Signature` records it) against the exchange
  (`Template.resolve/3`), refusing a secret reference when the template is
  `:plain`. Raises `ArgumentError` for an `at` that holds no template.
  """
  @spec resolve(t(), [String.t() | non_neg_integer()]) :: String.t()
  def resolve(%__MODULE__{signature: signature} = inputs, at) when is_list(at) do
    case Enum.find(signature.templates, &(&1.at == at)) do
      %{text: text, secrecy: secrecy} ->
        Template.resolve(text, inputs.view, allow_secret?: secrecy != :plain)

      nil ->
        raise ArgumentError,
              "Inputs.resolve/2: the settings hold no template at #{inspect(at)} " <>
                "in the step's signature"
    end
  end

  @doc """
  The template at `at`, as `resolve/2` finds it, with each reference
  resolved on its own: a list of `{:text, text}` for the text around them
  and `{:reference, reference, value}` for each `${…}` and tenant variable
  (`{{NAME}}`, `{{secret.NAME}}`), in order. A step that writes the values
  into something with a grammar of its own encodes each one (Request's URL,
  whose values are percent-encoded so they stay data). Joining the texts
  and values gives what `resolve/2` gives when no value holds a reference
  of its own.
  """
  @spec resolve_each(t(), [String.t() | non_neg_integer()]) ::
          [{:text, String.t()} | {:reference, String.t(), String.t()}]
  def resolve_each(%__MODULE__{signature: signature} = inputs, at) when is_list(at) do
    case Enum.find(signature.templates, &(&1.at == at)) do
      %{text: text, secrecy: secrecy} ->
        @reference
        |> Regex.split(text, include_captures: true, trim: true)
        |> Enum.map(fn part ->
          if Regex.match?(@whole_reference, part),
            do:
              {:reference, part,
               Template.resolve(part, inputs.view, allow_secret?: secrecy != :plain)},
            else: {:text, part}
        end)

      nil ->
        raise ArgumentError,
              "Inputs.resolve_each/2: the settings hold no template at #{inspect(at)} " <>
                "in the step's signature"
    end
  end

  @doc """
  Inputs whose reads see `value` at `location`; `{:error, reason}` when the
  view refuses the write.
  """
  @spec with_write(t(), Location.t(), term()) :: {:ok, t()} | {:error, term()}
  def with_write(_inputs, %{in: kind, name: :any}, _value),
    do: {:error, "#{kind} with name :any is a declaration, not a place to write"}

  def with_write(%__MODULE__{} = inputs, location, value) do
    declared!(inputs, :writes, location)

    case Location.write(location, value, inputs.view) do
      {:ok, view} -> {:ok, %{inputs | view: view}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Checks the writes a step returned against its signature, in every mode:
  `:ok`, or `{:error, message}` for a list that is not `{location, value}`
  pairs, a location that is not one (a part entry), or a write of a kind the
  signature does not write. Strict mode raises besides for a location the
  signature does not declare exactly or within a part entry.
  """
  @spec check_writes(t() | Signature.t(), term()) :: :ok | {:error, String.t()}
  def check_writes(%__MODULE__{signature: signature} = inputs, writes) do
    with :ok <- check_writes(signature, writes) do
      Enum.each(writes, fn {location, _value} -> declared!(inputs, :writes, location) end)
    end
  end

  def check_writes(%Signature{} = signature, writes) when is_list(writes) do
    kinds = for %{location: %{in: kind}} <- signature.writes, uniq: true, do: kind

    Enum.reduce_while(writes, :ok, fn write, :ok ->
      case write_error(write, kinds) do
        nil -> {:cont, :ok}
        message -> {:halt, {:error, message}}
      end
    end)
  end

  def check_writes(%Signature{}, writes),
    do: {:error, "writes are a list of {location, value} pairs, not #{CallAdapter.shape(writes)}"}

  defp write_error({%{in: kind, name: :any}, _value}, _kinds) when is_atom(kind),
    do: "a write names its place: #{kind} with name :any is a declaration, not a target"

  defp write_error({%{in: kind} = location, _value}, kinds) when is_atom(kind) do
    if kind in kinds,
      do: nil,
      else:
        "the step's signature writes no #{kind}, but it returned a write to the #{describe(location)}"
  end

  # The shape only, never the value: a value may hold a secret, and the
  # message is logged and recorded as the step's error.
  defp write_error(other, _kinds),
    do: "a write is a {location, value} pair, not #{CallAdapter.shape(other)}"

  defp describe(location) do
    Location.describe(location)
  rescue
    _error in [FunctionClauseError, KeyError] -> CallAdapter.shape(location)
  end

  defp declared!(%__MODULE__{strict?: false}, _kind, _location), do: :ok

  defp declared!(%__MODULE__{signature: %Signature{reads_any: true}}, :reads, _location),
    do: :ok

  defp declared!(%__MODULE__{signature: signature}, kind, location) do
    unless Enum.any?(Map.fetch!(signature, kind), &covers?(&1.location, location)) do
      raise ArgumentError,
            "Inputs: the #{describe(location)} is not in the step's signature (#{kind})"
    end

    :ok
  end

  # A part entry (`name: :any`) covers every location of its kind.
  defp covers?(%{in: kind, name: :any}, %{in: kind}), do: true
  defp covers?(declared, location), do: declared == location
end
