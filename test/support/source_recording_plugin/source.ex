defmodule AlterneraProxy.Test.SourceRecordingPlugin.Source do
  @moduledoc """
  The source of `AlterneraProxy.Test.SourceRecordingPlugin`: its verbs
  answer nothing useful, and `empty_receive?/2` says a `GET` to a path
  ending in `/receive` answered `[]` brought nothing. A path ending in
  `/receive-raises` makes it raise.
  """

  @behaviour AlterneraProxy.Plugin.Provisional.Source

  @impl true
  def source_schema, do: []

  @impl true
  def source_init(_settings), do: {:ok, %{}}

  @impl true
  def capabilities(_opts), do: %{max_batch: 10, max_wait_ms: 1_000, max_hold_ms: 60_000}

  @impl true
  def open(_opts, context), do: {:ok, %{context: context}}

  @impl true
  def receive(_session, _max, _wait_ms, _hold_ms), do: {:ok, []}

  @impl true
  def settle(_session, verdicts), do: {:ok, Enum.map(verdicts, fn {h, _v} -> {h, :ok} end)}

  @impl true
  def close(_session, _reason), do: :ok

  @impl true
  def empty_receive?(%{method: "GET", url: url}, %{status: 200, body: body}) do
    path = URI.parse(url).path

    cond do
      String.ends_with?(path, "/receive-raises") -> raise "a broken check"
      String.ends_with?(path, "/receive") -> body == "[]"
      true -> false
    end
  end

  def empty_receive?(_request, _response), do: false
end
