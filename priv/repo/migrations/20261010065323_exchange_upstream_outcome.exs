defmodule AlterneraProxy.Repo.Migrations.AddExchangeUpstreamOutcome do
  @moduledoc """
  Adds `http_exchanges.upstream` and `http_exchanges.on_error`.

  `upstream` records what happened to the upstream: `"called"` (it
  answered and its response went to the client), `"not_called"` (the
  exchange was answered without contacting it), `"failed"` (it was
  unreachable, timed out, reset or closed) or `"replaced"` (it answered
  and a pipeline replaced its response). `on_error` records whether a
  pipeline's On error ran: `"answered"` (it answered the error) or
  `"ran"` (it ran and did not answer, so the error stood); nil when none
  ran.

  Both are added on the partitioned parent, so every partition gets them;
  nullable text, no default, no backfill, no index (a metadata-only
  change on PostgreSQL 11+). Rows recorded before this migration keep nil.

  The column change is what `mix ash.codegen exchange_upstream_outcome`
  writes for `Proxy.HttpExchange`.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :upstream, :text
      add :on_error, :text
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :on_error
      remove :upstream
    end
  end
end
