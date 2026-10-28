defmodule AlterneraProxy.Repo.Migrations.AddPipelineLinkedExchangeSnapshot do
  @moduledoc """
  Adds `pipelines.linked_exchange_snapshot` and
  `pipelines.linked_exchange_snapshot_at`: a copy of the pipeline's linked
  exchange (`source_exchange_id`), so the editor's preview keeps working
  once retention has removed the exchange.

  The columns were generated with `mix ash.codegen
  add_pipeline_linked_exchange_snapshot`. The backfill is by hand: every
  pipeline linked to an exchange that is still stored gets its copy, built
  in SQL in the shape `Testing.ExchangeSnapshot.build_for_pipeline/1`
  builds (`snapshot_select_sql/0`; a test compares the two on the same
  exchange). Pipelines whose exchange is already gone get none. Down drops
  the columns, copies included.
  """

  use Ecto.Migration

  # The copy's body cap, as `ExchangeSnapshot`'s.
  @max_body 65_536

  def up do
    alter table(:pipelines) do
      add :linked_exchange_snapshot, :map
      add :linked_exchange_snapshot_at, :utc_datetime_usec
    end

    flush()

    execute("""
    UPDATE pipelines AS p
       SET linked_exchange_snapshot = s.snapshot,
           linked_exchange_snapshot_at = (now() AT TIME ZONE 'utc')
      FROM (#{snapshot_select_sql()}) AS s
     WHERE p.id = s.pipeline_id
       AND p.linked_exchange_snapshot IS NULL
    """)
  end

  def down do
    alter table(:pipelines) do
      remove :linked_exchange_snapshot_at
      remove :linked_exchange_snapshot
    end
  end

  @doc """
  `pipeline_id, snapshot` for every pipeline whose linked exchange is still
  stored (`http_exchanges` is partitioned by tenant: the join names
  `tenant_id` and `id`, its primary key).
  """
  def snapshot_select_sql do
    """
    SELECT p.id AS pipeline_id,
           jsonb_build_object(
             'exchange_id', e.id::text,
             'method', e.method,
             'url', e.url,
             'request_headers', COALESCE(e.request_headers, '{}'::jsonb),
             'response_headers', COALESCE(e.response_headers, '{}'::jsonb),
             'query_params', COALESCE(e.query_params, '{}'::jsonb),
             'request_text_body', #{cut("e.request_text_body")},
             'response_text_body', #{cut("e.response_text_body")},
             'status_code', e.status_code,
             'response_time_us', e.response_time_us,
             'client_ip', e.client_ip,
             'proxy_user_id', e.proxy_user_id::text,
             'requested_at', to_char(e.requested_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
             'request_content_type', e.request_content_type,
             'response_content_type', e.response_content_type,
             'request_body_size', e.request_body_size,
             'response_body_size', e.response_body_size,
             'request_body_decompressed', e.request_body_decompressed,
             'response_body_decompressed', e.response_body_decompressed,
             'request_is_truncated', #{truncated("e.request_is_truncated", "e.request_text_body")},
             'response_is_truncated', #{truncated("e.response_is_truncated", "e.response_text_body")},
             'request_storage_type', #{storage_type("request")},
             'response_storage_type', #{storage_type("response")},
             'original_request', e.original_request,
             'original_response', e.original_response,
             'rewritten_bodies', #{rewritten_bodies()}
           ) AS snapshot
      FROM pipelines AS p
      JOIN http_exchanges AS e
        ON e.tenant_id = p.tenant_id AND e.id = p.source_exchange_id
     WHERE p.source_exchange_id IS NOT NULL
    """
  end

  # At most @max_body bytes, ending on a whole UTF-8 character: when the
  # byte after the cut continues a character (10xxxxxx), the cut moves back
  # to where that character starts.
  defp cut(text) do
    bytes = "convert_to(#{text}, 'UTF8')"

    """
    (CASE WHEN #{text} IS NULL THEN NULL
          WHEN octet_length(#{text}) <= #{@max_body} THEN #{text}
          ELSE convert_from(substring(#{bytes} FROM 1 FOR
                 CASE WHEN get_byte(#{bytes}, #{@max_body}) & 192 <> 128 THEN #{@max_body}
                      WHEN get_byte(#{bytes}, #{@max_body - 1}) & 192 <> 128 THEN #{@max_body - 1}
                      WHEN get_byte(#{bytes}, #{@max_body - 2}) & 192 <> 128 THEN #{@max_body - 2}
                      ELSE #{@max_body - 3} END), 'UTF8')
     END)
    """
  end

  defp truncated(flag, text),
    do: "(COALESCE(#{flag}, false) OR COALESCE(octet_length(#{text}) > #{@max_body}, false))"

  defp storage_type(side) do
    """
    (CASE WHEN e.#{side}_storage_type = 'capture_failed' THEN 'capture_failed'
          WHEN e.#{side}_text_body IS NOT NULL THEN 'inline_text'
          WHEN e.#{side}_storage_type IN ('file', 'inline_binary')
               OR e.#{side}_binary_body IS NOT NULL
               OR e.#{side}_body_file_path IS NOT NULL THEN 'not_copied'
     END)
    """
  end

  defp rewritten_bodies do
    """
    (CASE WHEN jsonb_typeof(e.rewritten_bodies) = 'object' AND e.rewritten_bodies <> '{}'::jsonb
          THEN (SELECT jsonb_object_agg(r.side,
                  CASE WHEN r.entry ->> 'storage_type' = 'inline_text' THEN
                         jsonb_build_object(
                           'storage_type', 'inline_text',
                           'text', #{cut("(r.entry ->> 'text')")},
                           'size', r.entry -> 'size',
                           'content_type', r.entry -> 'content_type',
                           'truncated', COALESCE(octet_length(r.entry ->> 'text') > #{@max_body}, false))
                       ELSE
                         jsonb_build_object(
                           'storage_type',
                           CASE WHEN r.entry ->> 'storage_type' = 'capture_failed'
                                THEN 'capture_failed' ELSE 'not_copied' END,
                           'size', r.entry -> 'size',
                           'content_type', r.entry -> 'content_type')
                  END)
                  FROM jsonb_each(e.rewritten_bodies) AS r(side, entry))
     END)
    """
  end
end
