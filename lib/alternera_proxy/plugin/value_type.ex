defmodule AlterneraProxy.Plugin.ValueType do
  @moduledoc """
  The value types a declared parameter or context entry can have: `text`,
  `number`, `boolean` and `json`.
  """

  @doc """
  `value` as `type`: `{:ok, converted}` or `:error`. text takes text as
  is and any other value as its JSON text; number takes a number or a
  text that reads as an integer or a decimal (`1.5e-3` too, not `.5` or
  `1.`); boolean takes `true`, `false` or their text; json takes any
  value and parses a text.
  """
  @spec convert(term(), String.t()) :: {:ok, term()} | :error
  def convert(value, "text") when is_binary(value), do: {:ok, value}

  def convert(value, "text") do
    case Jason.encode(value) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> :error
    end
  end

  def convert(value, "number") when is_number(value), do: {:ok, value}

  def convert(value, "number") when is_binary(value) do
    text = String.trim(value)

    case Integer.parse(text) do
      {integer, ""} ->
        {:ok, integer}

      _other ->
        case Float.parse(text) do
          {float, ""} -> {:ok, float}
          _other -> :error
        end
    end
  end

  def convert(value, "boolean") when is_boolean(value), do: {:ok, value}
  def convert("true", "boolean"), do: {:ok, true}
  def convert("false", "boolean"), do: {:ok, false}

  def convert(value, "json") when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> :error
    end
  end

  def convert(value, "json"), do: {:ok, value}
  def convert(_value, _type), do: :error
end
