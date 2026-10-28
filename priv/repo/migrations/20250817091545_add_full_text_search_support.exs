defmodule AlterneraProxy.Repo.Migrations.AddFullTextSearchSupport do
  use Ecto.Migration

  def up do
    # Enable required extensions
    execute "CREATE EXTENSION IF NOT EXISTS pg_trgm"
    execute "CREATE EXTENSION IF NOT EXISTS btree_gin"

    # Add GIN indexes for full-text search on JSON fields
    # GIN indexes are perfect for searching within JSON structures

    # Index for searching in request headers (JSONB field)
    execute """
    CREATE INDEX proxy_requests_headers_gin_idx 
    ON proxy_requests 
    USING gin (headers)
    """

    # Index for searching in request query_params (JSONB field)
    execute """
    CREATE INDEX proxy_requests_query_params_gin_idx 
    ON proxy_requests 
    USING gin (query_params)
    """

    # Index for searching in response headers (JSONB field)
    execute """
    CREATE INDEX proxy_responses_headers_gin_idx 
    ON proxy_responses 
    USING gin (headers)
    """

    # For text_body fields, we'll use GIN with trigram support for better text search
    # This allows for partial matching and similarity searches

    # Index for request text_body with trigram support
    execute """
    CREATE INDEX proxy_requests_text_body_gin_trgm_idx 
    ON proxy_requests 
    USING gin (text_body gin_trgm_ops)
    WHERE text_body IS NOT NULL
    """

    # Index for response text_body with trigram support
    execute """
    CREATE INDEX proxy_responses_text_body_gin_trgm_idx 
    ON proxy_responses 
    USING gin (text_body gin_trgm_ops)
    WHERE text_body IS NOT NULL
    """

    # For URL searching with trigram support
    execute """
    CREATE INDEX proxy_requests_url_gin_trgm_idx 
    ON proxy_requests 
    USING gin (url gin_trgm_ops)
    """

    # Create a computed search column for "all" searches that combines searchable fields
    # This will make the "all" filter much faster
    execute """
    ALTER TABLE proxy_requests 
    ADD COLUMN IF NOT EXISTS search_vector tsvector
    GENERATED ALWAYS AS (
      to_tsvector('simple',
        COALESCE(url, '') || ' ' ||
        COALESCE(method, '') || ' ' ||
        COALESCE(text_body, '') || ' ' ||
        COALESCE(headers::text, '') || ' ' ||
        COALESCE(query_params::text, '')
      )
    ) STORED
    """

    # Index for the search vector
    execute """
    CREATE INDEX proxy_requests_search_vector_idx 
    ON proxy_requests 
    USING gin (search_vector)
    """

    # Similar search vector for responses
    execute """
    ALTER TABLE proxy_responses 
    ADD COLUMN IF NOT EXISTS search_vector tsvector
    GENERATED ALWAYS AS (
      to_tsvector('simple',
        COALESCE(status_code::text, '') || ' ' ||
        COALESCE(text_body, '') || ' ' ||
        COALESCE(headers::text, '')
      )
    ) STORED
    """

    # Index for response search vector
    execute """
    CREATE INDEX proxy_responses_search_vector_idx 
    ON proxy_responses 
    USING gin (search_vector)
    """
  end

  def down do
    # Remove search vector columns
    execute "ALTER TABLE proxy_requests DROP COLUMN IF EXISTS search_vector"
    execute "ALTER TABLE proxy_responses DROP COLUMN IF EXISTS search_vector"

    # Drop indexes
    execute "DROP INDEX IF EXISTS proxy_requests_headers_gin_idx"
    execute "DROP INDEX IF EXISTS proxy_requests_query_params_gin_idx"
    execute "DROP INDEX IF EXISTS proxy_responses_headers_gin_idx"
    execute "DROP INDEX IF EXISTS proxy_requests_text_body_gin_trgm_idx"
    execute "DROP INDEX IF EXISTS proxy_responses_text_body_gin_trgm_idx"
    execute "DROP INDEX IF EXISTS proxy_requests_url_gin_trgm_idx"
    execute "DROP INDEX IF EXISTS proxy_requests_search_vector_idx"
    execute "DROP INDEX IF EXISTS proxy_responses_search_vector_idx"

    # Note: We don't drop the extensions as they might be used elsewhere
  end
end
