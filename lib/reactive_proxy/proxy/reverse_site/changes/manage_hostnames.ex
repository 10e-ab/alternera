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
  alias ReactiveProxy.Proxy.ReverseSite.MutationLock
  alias ReactiveProxy.Proxy.ReverseSiteHostname

  require Ash.Query
  require Logger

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
  # on update never self-conflicts. Beyond exact-string duplicates this also
  # rejects wildcard/literal overlaps across sites (e.g. claiming the literal
  # `sub.example.com` while another site owns `*.example.com`, or vice versa).
  # `SiteCache.match/1` resolves an exact row before falling back to wildcard
  # suffixes, so without this a later literal would silently shadow an earlier
  # wildcard's traffic — a cross-tenant hostname hijack the plain unique index
  # (exact strings only) can't catch.
  defp check_available(normalized, site_id) do
    # Serialize with concurrent reverse-site mutations so the wildcard/literal
    # collision check below (not backed by a DB constraint, unlike the exact
    # unique index) is atomic. Global lock — hostname uniqueness is cross-tenant.
    # Held for the rest of this create/update transaction. See MutationLock.
    MutationLock.acquire_xact!()

    others =
      ReverseSiteHostname
      |> Ash.Query.filter(reverse_site_id != ^site_id)
      |> Ash.read!(authorize?: false)

    Enum.reduce_while(normalized, :ok, fn candidate, :ok ->
      if Enum.any?(others, &collides?(candidate, {&1.hostname, &1.wildcard})) do
        {:halt, {:error, HostnameTaken.exception(hostname: elem(candidate, 0))}}
      else
        {:cont, :ok}
      end
    end)
  end

  # Two hostname claims collide when they resolve overlapping traffic under
  # `SiteCache.match/1`'s exact-then-wildcard rules:
  #   * identical strings (exact vs exact, or the same wildcard pattern),
  #   * a wildcard and a literal it covers, in either direction,
  #   * nested wildcards where one base is a suffix of the other.
  defp collides?({host, _w1}, {host, _w2}), do: true
  defp collides?({h1, true}, {h2, false}), do: covers?(h1, h2)
  defp collides?({h1, false}, {h2, true}), do: covers?(h2, h1)
  defp collides?({h1, true}, {h2, true}), do: nested_bases?(h1, h2)
  defp collides?({_h1, false}, {_h2, false}), do: false

  # `*.base` covers `label.base` (and deeper sub-labels), never the apex itself.
  defp covers?("*." <> base, literal), do: String.ends_with?(literal, "." <> base)
  defp covers?(_not_wildcard, _literal), do: false

  defp nested_bases?("*." <> base1, "*." <> base2) do
    String.ends_with?(base1, "." <> base2) or String.ends_with?(base2, "." <> base1)
  end

  defp nested_bases?(_, _), do: false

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
        {:ok, _hostname_record} ->
          {:cont, :ok}

        {:error, reason} ->
          # The expected failure here is the unique-index violation from a
          # concurrent claim of the same exact hostname, reported to the caller
          # via the (non-tenant-identifying) hostname string. Log the real
          # reason so a genuine bug/DB error isn't silently misreported as
          # "hostname taken".
          Logger.warning(
            "[ManageHostnames] insert of hostname #{inspect(hostname)} failed; " <>
              "reporting as hostname_taken: #{inspect(reason)}"
          )

          {:halt, {:error, HostnameTaken.exception(hostname: hostname)}}
      end
    end)
  end
end
