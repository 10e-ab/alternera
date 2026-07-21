defmodule ReactiveProxy.Proxy.ReverseSite.Changes.ManageHostnames do
  @moduledoc """
  Replaces a `ReverseSite`'s `ReverseSiteHostname` children with the
  normalized `hostnames` argument.

  On `:create` the argument is required (`allow_nil?: false`); on `:update`
  it is optional — when omitted, existing hostnames are left untouched.

  Runs as an `after_action` hook (the child rows need the parent's real
  `id`, only assigned once the `ReverseSite` row is actually inserted).
  Ash wraps create/update actions in a database transaction by default, so
  returning `{:error, ...}` from this hook rolls back the just-written
  `ReverseSite` row too — no orphaned sites are left behind when a hostname
  turns out to be taken.

  Global-uniqueness (FR-008) is enforced with an explicit pre-check here
  (querying `ReverseSiteHostname` with NO tenant scoping — this resource is
  intentionally not tenant-multitenant, see its moduleedoc) rather than
  relying on the database's unique index + translating the resulting
  `Ash.Error.Changes.InvalidAttribute`: the DB-constraint path can't be made
  to omit the owning tenant's identity from its (default) error message,
  whereas we control the `HostnameTaken` error's `message`/`meta` exactly.
  A second check right before each insert closes the TOCTOU race against a
  concurrent claim; whichever hostname trips the unique index at that point
  is reported via the (already-known, non-tenant-identifying) hostname
  string, not by introspecting the constraint error.
  """
  use Ash.Resource.Change

  alias ReactiveProxy.Proxy.ReverseSite.Errors.HostnameTaken
  alias ReactiveProxy.Proxy.ReverseSiteHostname

  require Ash.Query

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :hostnames) do
      nil ->
        changeset

      hostnames ->
        normalized = Enum.map(hostnames, &normalize/1)

        Ash.Changeset.after_action(changeset, fn _changeset, record ->
          with :ok <- check_available(normalized, record.id),
               :ok <- replace_children(record, normalized) do
            {:ok, record}
          end
        end)
    end
  end

  defp normalize(hostname) do
    normalized =
      hostname
      |> to_string()
      |> String.trim()
      |> String.downcase()
      |> String.trim_trailing(".")

    {normalized, String.starts_with?(normalized, "*.")}
  end

  # Excludes the site's own existing rows so re-saving the same hostname(s)
  # on update never self-conflicts.
  defp check_available(normalized, site_id) do
    hostnames = Enum.map(normalized, &elem(&1, 0))

    conflict =
      ReverseSiteHostname
      |> Ash.Query.filter(hostname in ^hostnames and reverse_site_id != ^site_id)
      |> Ash.Query.limit(1)
      |> Ash.read!(authorize?: false)

    case conflict do
      [] -> :ok
      [%{hostname: hostname} | _] -> {:error, HostnameTaken.exception(hostname: hostname)}
    end
  end

  defp replace_children(record, normalized) do
    ReverseSiteHostname
    |> Ash.Query.filter(reverse_site_id == ^record.id)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&Ash.destroy!(&1, authorize?: false))

    Enum.reduce_while(normalized, :ok, fn {hostname, wildcard?}, :ok ->
      attrs = %{
        reverse_site_id: record.id,
        tenant_id: record.tenant_id,
        hostname: hostname,
        wildcard: wildcard?
      }

      ReverseSiteHostname
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.create(authorize?: false)
      |> case do
        {:ok, _hostname_record} -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, HostnameTaken.exception(hostname: hostname)}}
      end
    end)
  end
end
