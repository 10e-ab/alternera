defmodule AlterneraProxy.Proxy.Streaming.H2PrefaceDetector do
  @moduledoc """
  Detects the HTTP/2 connection preface in raw bytes from a cleartext socket.

  Returns one of `:preface_present`, `:preface_absent`, or `:need_more_bytes`
  for the 24-byte literal `"PRI * HTTP/2.0\\r\\n\\r\\nSM\\r\\n\\r\\n"`.

  Used by `ConnectionProtocolDetector` on cleartext-listener accept and by
  `PathSelector` for entry-point classification (h2c prior knowledge).

  See `specs/022-byte-faithful-http/contracts/internal-modules.md`.
  """

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @preface_size byte_size(@preface)

  @type result :: :preface_present | :preface_absent | :need_more_bytes

  @spec detect(binary()) :: result()
  def detect(<<>>), do: :need_more_bytes

  def detect(bytes) when is_binary(bytes) and byte_size(bytes) >= @preface_size do
    case binary_part(bytes, 0, @preface_size) do
      @preface -> :preface_present
      _ -> :preface_absent
    end
  end

  def detect(bytes) when is_binary(bytes) do
    # Strictly shorter than the preface. It's only "need more" if the bytes
    # we have so far ARE a true prefix of the preface; otherwise the input
    # has already diverged and we know it's not H2.
    if @preface |> binary_part(0, byte_size(bytes)) == bytes do
      :need_more_bytes
    else
      :preface_absent
    end
  end
end
