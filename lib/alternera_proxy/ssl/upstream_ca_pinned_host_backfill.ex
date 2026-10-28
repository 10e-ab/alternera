defmodule AlterneraProxy.SSL.UpstreamCaPinnedHostBackfill do
  @moduledoc """
  SQL that sets `pinned_host` on the upstream CA certificates the UI saved
  before that column existed. The UI wrote the host into the row's text, so
  the rows are recognised by the exact texts it wrote: a description
  `Extracted from <host>:<port>`, or the description `Imported from SSL
  error` with the name `<host> CA Certificate`. A host here is one or more
  characters with no colon or whitespace (a name or an IPv4 literal); a row
  that does not match exactly, and every uploaded certificate, is left NULL.
  Only rows whose `pinned_host` is still NULL are touched.

  Shared by the migration and its test, so both run the same statements.
  """

  @doc "The statements, in the order they run."
  @spec statements() :: [String.t()]
  def statements do
    [
      ~S"""
      UPDATE upstream_ca_certificates
      SET pinned_host = lower((regexp_match(description, '^Extracted from ([^:[:space:]]+):[0-9]+$'))[1])
      WHERE pinned_host IS NULL
        AND description ~ '^Extracted from [^:[:space:]]+:[0-9]+$'
      """,
      ~S"""
      UPDATE upstream_ca_certificates
      SET pinned_host = lower((regexp_match(name, '^([^:[:space:]]+) CA Certificate$'))[1])
      WHERE pinned_host IS NULL
        AND description = 'Imported from SSL error'
        AND name ~ '^[^:[:space:]]+ CA Certificate$'
      """
    ]
  end
end
