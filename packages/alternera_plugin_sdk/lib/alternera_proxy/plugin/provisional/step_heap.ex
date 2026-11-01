defmodule AlterneraProxy.Plugin.Provisional.StepHeap do
  @moduledoc """
  The heap a step's process may reach while it holds a body. The runner limits
  a plugin's body phase with it when the body is past the inline threshold, and
  `Plugins.Script.Sandbox` limits every Script run, which is why a body-sized
  limit has a floor: a small body still gets room for the script's own work.
  """

  @floor_words 16 * 1024 * 1024
  @words_per_byte 16

  @doc "The limit whatever the body's size, in words."
  @spec floor_words() :: pos_integer()
  def floor_words, do: @floor_words

  @doc "The limit of a step on a body of `body_bytes`, in words."
  @spec max_words(non_neg_integer()) :: pos_integer()
  def max_words(body_bytes), do: max(@floor_words, body_bytes * @words_per_byte)
end
