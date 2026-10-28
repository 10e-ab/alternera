defmodule AlterneraProxy.SSL.UpstreamCaCertificate.Changes.NormalizePinnedHost do
  @moduledoc """
  Stores `pinned_host` in the form the verifier compares it in: trimmed,
  lowercased, without a trailing dot. A value that is empty after that
  becomes nil, because nil is the one spelling of "no pinned host".
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :pinned_host) do
      {:ok, value} when is_binary(value) ->
        Ash.Changeset.force_change_attribute(changeset, :pinned_host, normalize(value))

      _ ->
        changeset
    end
  end

  defp normalize(value) do
    case value |> String.trim() |> String.downcase() |> String.trim_trailing(".") do
      "" -> nil
      host -> host
    end
  end
end
