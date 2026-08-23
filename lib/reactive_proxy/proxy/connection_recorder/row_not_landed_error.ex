defmodule ReactiveProxy.Proxy.ConnectionRecorder.RowNotLandedError do
  @moduledoc """
  Raised inside a ConnectionRecorder close writer when its UPDATE matched no
  row.

  Open and close are independent spawned writers, so a connection refused
  microseconds after its row was materialised (an SSRF-refused passthrough
  CONNECT on the TLS leg, an immediate `econnrefused`, a failed inner
  handshake) can have its close run BEFORE its insert has committed. A
  zero-row UPDATE is then silently final and the row stays "open" forever.
  Raising lets `run_writer_with_retry/3` re-run the close after its backoff,
  by which time the insert has normally landed. `RecordingRetry.classify/1`
  treats it as retriable; after the backoffs are spent the existing
  "failed after retries — record lost" log fires, which is the right message
  for a row that genuinely never existed.
  """
  defexception [:table, :id]

  @impl true
  def message(%__MODULE__{table: table, id: id}) do
    "#{table} close matched no row for #{id} (insert not landed yet?)"
  end
end
