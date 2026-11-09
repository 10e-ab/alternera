defmodule AlterneraProxy.Proxy.RecordedBodyTest do
  @moduledoc """
  `Proxy.RecordedBody`: an empty body reads as empty, bytes that crossed
  and were not kept as not recorded, and a lost body as lost.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.RecordedBody

  defp exchange(attrs) do
    Map.merge(
      %{
        id: "019a0000-0000-7000-8000-000000000002",
        tenant_id: "t",
        response_headers: %{},
        response_text_body: nil,
        response_binary_body: nil,
        response_body_file_path: nil,
        response_storage_type: nil,
        response_is_truncated: false,
        response_body_decompressed: false,
        response_body_size: 0
      },
      attrs
    )
  end

  test "an empty body reads as empty" do
    assert RecordedBody.read(exchange(%{}), :response) == {:ok, ""}

    # A deflate stream of nothing is 8 bytes; the recorder decoded it to nothing.
    decoded =
      exchange(%{
        response_headers: %{"Content-Encoding" => "deflate"},
        response_body_size: 8,
        response_body_decompressed: true
      })

    assert RecordedBody.read(decoded, :response) == {:ok, ""}
  end

  test "bytes that crossed and were not kept were not recorded" do
    assert RecordedBody.read(exchange(%{response_body_size: 4096}), :response) == {:error, :none}
    assert RecordedBody.describe(:none) == "was not recorded"

    # Encoded on the wire, never decoded here, nothing kept: not "stored compressed".
    encoded =
      exchange(%{response_headers: %{"Content-Encoding" => "gzip"}, response_body_size: 20})

    assert RecordedBody.read(encoded, :response) == {:error, :none}
  end

  test "a lost or cut body is neither" do
    lost =
      exchange(%{
        response_storage_type: :capture_failed,
        response_is_truncated: true,
        response_body_size: 5
      })

    assert RecordedBody.read(lost, :response) == {:error, :capture_failed}

    cut = exchange(%{response_is_truncated: true, response_text_body: "sta"})
    assert RecordedBody.read(cut, :response) == {:error, :truncated}
  end

  test "an inline binary body holding its whole recorded size is whole whatever the flag says" do
    # Rows recorded before the fix flag every binary body over 4 KB.
    bytes = :binary.copy(<<0>>, 5_000)

    flagged =
      exchange(%{
        response_storage_type: :inline_binary,
        response_binary_body: bytes,
        response_is_truncated: true,
        response_body_size: 5_000
      })

    assert RecordedBody.read(flagged, :response) == {:ok, bytes}

    cut_at_threshold =
      exchange(%{
        response_storage_type: :inline_binary,
        response_binary_body: :binary.copy(<<0>>, AlterneraProxy.BodyStorage.inline_threshold()),
        response_is_truncated: true,
        response_body_size: 200_000
      })

    assert RecordedBody.read(cut_at_threshold, :response) == {:error, :truncated}

    # A Max body size under the inline threshold cuts a body that stays inline.
    cut_by_max_size =
      exchange(%{
        response_storage_type: :inline_binary,
        response_binary_body: :binary.copy(<<0>>, 10_000),
        response_is_truncated: true,
        response_body_size: 50_000
      })

    assert RecordedBody.read(cut_by_max_size, :response) == {:error, :truncated}
  end

  test "a stored body reads as stored" do
    stored =
      exchange(%{
        response_storage_type: :inline_text,
        response_text_body: "ok",
        response_body_size: 2
      })

    assert RecordedBody.read(stored, :response) == {:ok, "ok"}
  end
end
