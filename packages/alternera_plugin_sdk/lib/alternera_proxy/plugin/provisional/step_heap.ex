defmodule AlterneraProxy.Plugin.Provisional.StepHeap do
  @moduledoc """
  The heap a step's process may reach while it holds a body. The runner limits
  a plugin's body phase with it when the body is past the inline threshold, and
  `Plugins.Script.Sandbox` limits every Script run, which is why a body-sized
  limit has a floor: a small body still gets room for the script's own work.

  The floor (16 Mi words, 128 MiB on a 64-bit VM) and the factor (16 words a
  byte) are fixed in production. `config :alternera_plugin_sdk, :step_heap,
  floor_words: …, words_per_byte: …` changes them, which only a test does: no
  body within a limit can reach the floor otherwise, so the kill could not be
  checked.
  """

  @floor_words 16 * 1024 * 1024
  @words_per_byte 16

  @doc "The limit whatever the body's size, in words."
  @spec floor_words() :: pos_integer()
  def floor_words, do: Keyword.get(settings(), :floor_words, @floor_words)

  @doc "The limit of a step on a body of `body_bytes`, in words."
  @spec max_words(non_neg_integer()) :: pos_integer()
  def max_words(body_bytes) do
    settings = settings()

    max(
      Keyword.get(settings, :floor_words, @floor_words),
      body_bytes * Keyword.get(settings, :words_per_byte, @words_per_byte)
    )
  end

  defp settings, do: Application.get_env(:alternera_plugin_sdk, :step_heap, [])
end
