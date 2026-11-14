defmodule AlterneraProxy.Plugin.Secret do
  @moduledoc """
  A tenant secret's value, for the step that must use it in-process: an
  HMAC or JWT signing key, a password a native driver takes. Every other
  step leaves `{{secret.NAME}}` as written and the proxy puts the value in
  where the request leaves it (`Plugin.Template`).

  Only a field the schema declares `reveal: true` may be revealed
  (`reveal/3`); the struct's `Inspect` prints `#Plugin.Secret<NAME>` and
  `Jason.Encoder` refuses it, so a log line, a crash report or an output
  cannot carry the value. `value/1` unwraps it where it is used.
  """

  alias AlterneraProxy.Plugin.Host

  @enforce_keys [:name, :value]
  defstruct [:name, :value]

  @type t :: %__MODULE__{name: String.t(), value: String.t()}

  @reference ~r/\A\{\{secret\.([A-Za-z0-9_]+)(?:\.[A-Za-z0-9_-]{22})?\}\}\z/

  @doc """
  The secret `text` references, `text` being the value of the step's
  setting `key`: `{{secret.NAME}}`, stamped or not, and nothing else.
  `{:error, message}` when `text` is not one reference or the tenant has
  no such secret. Raises `ArgumentError` when the plugin's schema does not
  declare `key` `reveal: true`.
  """
  @spec reveal(map(), String.t(), term()) :: {:ok, t()} | {:error, String.t()}
  def reveal(context, key, text) do
    unless key in Map.get(context, :reveal_keys, []) do
      raise ArgumentError,
            "#{key} is not declared reveal: true in the plugin's settings_schema/0"
    end

    case is_binary(text) && Regex.run(@reference, text) do
      [_whole, name] ->
        case Host.impl().reveal_secret(name, context) do
          {:ok, value} -> {:ok, %__MODULE__{name: name, value: value}}
          {:error, message} -> {:error, message}
        end

      _other ->
        {:error, "#{key} is not one secret reference ({{secret.NAME}})"}
    end
  end

  @doc """
  Whether `text` is exactly one secret reference, `{{secret.NAME}}`,
  stamped or not: what `reveal/3` accepts.
  """
  @spec reference?(term()) :: boolean()
  def reference?(text) when is_binary(text), do: Regex.match?(@reference, text)
  def reference?(_text), do: false

  @doc "The value, for the call that uses it. Never log, record or output it."
  @spec value(t()) :: String.t()
  def value(%__MODULE__{value: value}), do: value

  defimpl Inspect do
    def inspect(%{name: name}, _opts), do: "#Plugin.Secret<#{name}>"
  end

  defimpl Jason.Encoder do
    def encode(%{name: name}, _opts),
      do: raise(ArgumentError, "the secret #{name} cannot be encoded")
  end
end
