defmodule AlterneraProxy.Plugin.Provisional.SecretReads do
  @moduledoc """
  Provisional: added for the Script step, and a change to it needs a
  changelog line but no new major (`docs/USER_PLUGINS_DESIGN.md`).

  What a script run read from a store the tenant marked secret
  (`Provisional.Store.secret?/2`), and what that means for what the run
  shows. It is in the SDK so that every plugin that runs scripts against
  the tenant's stores keeps the same rules with the same code. A plain
  value the run's engine keeps beside its own state (Script in a Luerl
  private key), with no process: `new/0` at the start of every run,
  `note/4` with each value the run read from a store.

  The rules:

    * A run that read from a secret store is marked (`read?/1`): it may
      have put the value anywhere it writes, so its step answers
      `{:secret_read, result}` and the proxy records every place the step
      wrote as a secret.
    * The text strings of such a value are collected (`texts/1`): the
      strings of at least 4 bytes at any depth, the keys of its objects
      (a map or a `Jason.OrderedObject`), not numbers or booleans. Shorter
      strings are left out, since a value of a letter or two would garble
      every word holding it. Past 1,000 texts the run keeps `:overflow`
      instead, so a run that reads a large secret store per record neither
      grows without bound nor leaks what it did not keep.
    * A failure's message is scrubbed of those texts (`scrub/2`): each is
      replaced by `placeholder/0`, the longest where two overlap. After an
      overflow the whole message is withheld. A value the script changed
      before it reached the message is not found.
    * A failure's error type is matched by name, so it cannot hold a
      placeholder: one that holds a collected text, or any after an
      overflow, becomes `"failed"` (`scrub_type/2`).
    * An error the language runtime raised after a secret read is withheld
      whole (`withhold/2`): the script may have put the value into it in
      any form (joined, encoded, quoted by the runtime's own formatting),
      which no replacement can find.

  `scrub/2` and `scrub_type/2` take the value or what `texts/1` took out
  of it, for a message scrubbed where the run's state is not at hand (a
  called pipeline's failure, scrubbed by the step's process).
  """

  alias AlterneraProxy.Plugin.Provisional.Store

  @placeholder "[secret store value]"
  # Shorter strings read from a secret store are not replaced in a
  # message: a value of a letter or two would garble every word holding it.
  @min_bytes 4
  # The most texts a run keeps; past it a message is withheld whole.
  @max_texts 1000

  @overflow_message "the message is withheld: it may hold values read from a secret store"
  @withheld_message "the script failed after it read from a secret store, so its message is withheld"

  defstruct read?: false, texts: MapSet.new()

  @typedoc """
  What a run read from secret stores: the texts, or `:overflow` past
  #{@max_texts} of them.
  """
  @type texts :: MapSet.t(String.t()) | :overflow

  @typedoc "A run's secret reads: whether it read one, and the texts collected."
  @type t :: %__MODULE__{read?: boolean(), texts: texts()}

  @doc "A run that has read nothing from a secret store."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  `state` after the run read `value` from `store` of `tenant_id`: as it
  was when the store is not marked secret (`Provisional.Store.secret?/2`),
  else `note/2`. A read of several entries passes their keys with their
  values, since a key may hold the secret too.
  """
  @spec note(t(), String.t(), String.t(), term()) :: t()
  def note(%__MODULE__{} = state, tenant_id, store, value) do
    if Store.secret?(tenant_id, store), do: note(state, value), else: state
  end

  @doc """
  `state` after the run read `value` from a store already known to be
  marked secret: marked, with `value`'s text strings collected (see the
  module doc).
  """
  @spec note(t(), term()) :: t()
  def note(%__MODULE__{texts: texts} = state, value),
    do: %{state | read?: true, texts: add_texts(texts, value)}

  @doc "Whether the run read a value from a store marked secret."
  @spec read?(t()) :: boolean()
  def read?(%__MODULE__{read?: read?}), do: read?

  @doc "The texts the run read from secret stores, or `:overflow`."
  @spec texts(t()) :: texts()
  def texts(%__MODULE__{texts: texts}), do: texts

  @doc "What a value from a secret store is shown as: `#{@placeholder}`."
  @spec placeholder() :: String.t()
  def placeholder, do: @placeholder

  @doc """
  `message` with every collected text replaced by `placeholder/0`, the
  longest where two overlap; as it is when the run read none; a
  placeholder for the whole message after an overflow.
  """
  @spec scrub(String.t(), t() | texts()) :: String.t()
  def scrub(message, %__MODULE__{texts: texts}), do: scrub(message, texts)
  def scrub(_message, :overflow), do: @overflow_message

  def scrub(message, %MapSet{} = texts) when is_binary(message) do
    if MapSet.size(texts) == 0,
      do: message,
      else: String.replace(message, MapSet.to_list(texts), @placeholder)
  end

  @doc """
  The error type a script failed with, or `"failed"` when the type holds a
  collected text or the run overflowed.
  """
  @spec scrub_type(String.t(), t() | texts()) :: String.t()
  def scrub_type(type, %__MODULE__{texts: texts}), do: scrub_type(type, texts)
  def scrub_type(_type, :overflow), do: "failed"

  def scrub_type(type, %MapSet{} = texts) when is_binary(type),
    do: if(Enum.any?(texts, &String.contains?(type, &1)), do: "failed", else: type)

  @doc """
  The message of an error the language runtime raised: as given, or a
  fixed text saying it is withheld when the run read from a secret store.
  """
  @spec withhold(String.t(), t()) :: String.t()
  def withhold(_message, %__MODULE__{read?: true}), do: @withheld_message
  def withhold(message, %__MODULE__{}), do: message

  defp add_texts(:overflow, _value), do: :overflow

  defp add_texts(texts, value) do
    texts = value |> collect() |> Enum.into(texts)
    if MapSet.size(texts) > @max_texts, do: :overflow, else: texts
  end

  defp collect(text) when is_binary(text) and byte_size(text) >= @min_bytes, do: [text]

  defp collect(%Jason.OrderedObject{values: values}),
    do: Enum.flat_map(values, fn {key, value} -> collect(key) ++ collect(value) end)

  defp collect(%{} = map) when not is_struct(map),
    do: Enum.flat_map(map, fn {key, value} -> collect(key) ++ collect(value) end)

  defp collect(list) when is_list(list), do: Enum.flat_map(list, &collect/1)
  defp collect(_value), do: []
end
