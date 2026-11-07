defmodule AlterneraProxy.Plugin.Provisional.SavedOutput do
  @moduledoc """
  Provisional: moved here from the Request step for plugins that reach
  outside the proxy, and a change to it needs a changelog line but no new
  major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do with
  the context's `:provisional?` key.

  What a step that reaches outside the proxy (`side_effect?/0`) gives the
  pipeline editor so a played run can be saved and fed to later previews:

    * `fingerprint/1`, a keyed hash of the resolved call, so a saved output
      can be told stale when the step would now call something else;
    * `copy_body/1`, a body as the step's record (`:record` extra) shows it:
      text cut on a whole UTF-8 character, or base64, with its size and
      whether it was cut.
  """

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Host

  @typedoc "One part of a call: text, nil, `{name, value}` pairs, or a held body."
  @type part :: String.t() | nil | [{String.t(), String.t()}] | Body.t()

  @doc """
  A fingerprint of a resolved call from its parts, `"hmac-sha256:"` and
  hex: each part written length-prefixed in order, so it depends only on the
  values and never on the runtime's term encoding (a saved output stays
  current across an OTP upgrade). The parts can hold secrets (a resolved
  header value), so it is an HMAC keyed with the application's secret: a
  stored fingerprint cannot confirm a guessed secret without that key.

  A held body (`Plugin.Body`) hashes as its bytes would, read from its file a
  chunk at a time, so a body in memory and the same body in a file have one
  fingerprint. Equal fingerprints mean the same call.
  """
  @spec fingerprint([part()]) :: String.t()
  def fingerprint(parts) when is_list(parts) do
    mac =
      Enum.reduce(parts, :crypto.mac_init(:hmac, :sha256, Host.impl().fingerprint_key()), fn
        part, mac -> feed_part(mac, part)
      end)

    "hmac-sha256:" <> Base.encode16(:crypto.mac_final(mac), case: :lower)
  end

  defp feed_part(mac, {:inline, text}), do: feed_part(mac, text)

  defp feed_part(mac, {:file, _path, size} = body) do
    body
    |> Body.stream()
    |> Enum.reduce(:crypto.mac_update(mac, <<size::32>>), &:crypto.mac_update(&2, &1))
  end

  defp feed_part(mac, part), do: :crypto.mac_update(mac, fingerprint_part(part))

  defp fingerprint_part(nil), do: <<0xFFFFFFFF::32>>
  defp fingerprint_part(text) when is_binary(text), do: [<<byte_size(text)::32>>, text]

  defp fingerprint_part(pairs) when is_list(pairs),
    do: [
      <<length(pairs)::32>>
      | Enum.map(pairs, fn {name, value} -> [fingerprint_part(name), fingerprint_part(value)] end)
    ]

  @doc """
  `body` (a binary, a held body or nil) as a record shows it, JSON-ready:
  `%{"text" => …}` cut at the application's copy limit on a whole UTF-8
  character, or `%{"base64" => …}` of at most that many bytes when it is not
  text, each with `"size"` (the whole body's) and `"truncated"`. A body in a
  file is read only as far as the copy keeps.
  """
  @spec copy_body(binary() | Body.t() | nil) :: %{String.t() => term()}
  def copy_body(nil), do: copy_body(<<>>)
  def copy_body({:inline, body}), do: copy_body(body)

  # A body in a file: only what the copy keeps is read, and that is what is
  # judged as text.
  def copy_body({:file, _path, size} = body) do
    max = Host.impl().saved_body_max_bytes()
    prefix = Body.read_prefix(body, max + 1)
    text = cut(prefix, max)
    copy(String.valid?(text), text, prefix, size, max)
  end

  # A body in memory is text when all of it is.
  def copy_body(body) when is_binary(body) do
    max = Host.impl().saved_body_max_bytes()
    copy(String.valid?(body), cut(body, max), body, byte_size(body), max)
  end

  defp copy(true = _text?, text, _bytes, size, max),
    do: %{"text" => text, "size" => size, "truncated" => size > max}

  defp copy(false = _text?, _text, bytes, size, max),
    do: %{
      "base64" => Base.encode64(binary_part(bytes, 0, min(byte_size(bytes), max))),
      "size" => size,
      "truncated" => size > max
    }

  @doc """
  `body` cut at `max` bytes on a whole UTF-8 character, unmarked: when the
  byte after the cut continues a character (10xxxxxx), the cut moves back to
  where that character starts, at most three bytes.
  """
  @spec cut(binary(), pos_integer()) :: binary()
  def cut(body, max) when byte_size(body) <= max, do: body

  def cut(body, max) do
    length =
      Enum.find(
        [max, max - 1, max - 2],
        max - 3,
        &(not continuation_byte?(:binary.at(body, &1)))
      )

    binary_part(body, 0, length)
  end

  defp continuation_byte?(byte), do: Bitwise.band(byte, 0xC0) == 0x80
end
