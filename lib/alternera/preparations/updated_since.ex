defmodule Alternera.Preparations.UpdatedSince do
  @moduledoc """
  Keeps the records changed at or after the action's `updated_since`
  argument, when it is given: what a program that keeps a copy asks for
  (`GET /tenants/:tenant_id/specs?updated_since=…`).

  `field` is the time to compare: `changed_at` on a record whose parts count
  as its own (`Changes.TouchParent`), else `updated_at`, the default. It is a
  query of its own rather than a JSON:API filter, so it also works where
  filters are closed because the values are masked, and every kind takes the
  same parameter whichever column answers it.
  """

  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(query, opts, _context) do
    field = Keyword.get(opts, :field, :updated_at)

    case Ash.Query.get_argument(query, :updated_since) do
      nil -> query
      since -> Ash.Query.filter(query, ^ref(field) >= ^since)
    end
  end
end
