defmodule Alternera.SSL.Changes.GenerateProxyClientCertificate do
  @moduledoc """
  Mints a `Alternera.SSL.ProxyClientCertificate` from a server-generated
  self-signed RSA-2048 keypair instead of accepting an uploaded certificate
  (the `:generate` action, specs/029-secure-forward-proxy).

  Sibling of `Alternera.SSL.Changes.GenerateFromTenantCa` (028's
  `ServerCertificate` equivalent): the generated `cert_pem` is handed to
  `Alternera.SSL.Changes.ValidateProxyClientCertificate`, which performs
  the exact same validation and metadata derivation as the `:create`
  (upload) action, so a generated row is indistinguishable from an uploaded
  one once it's persisted.

  **The private key never becomes an attribute.** It exists only for the
  lifetime of this request: stashed in changeset context (never logged, never
  `force_change_attribute`d — the resource has no key column to put it in),
  and copied into the created record's `__metadata__[:private_key_pem]` by
  an `after_action` hook, mirroring the "shown once" idiom used for
  `Alternera.Accounts.Client` password minting. Once the create
  response is sent, the key is gone — rotation is generate-new +
  delete-old, same as an uploaded certificate.
  """
  use Ash.Resource.Change

  alias Alternera.SSL.Changes.ValidateProxyClientCertificate
  alias Alternera.SSL.ProxyClientCertGenerator

  @default_validity_days 365

  @impl true
  def change(changeset, opts, context) do
    changeset
    # The key pair is generated in before_action, i.e. AFTER policy
    # authorization: RSA-2048 generation is expensive, and `change/3` runs
    # when the changeset is built, before `authorize`, so a caller the
    # policies refuse would have the node generate a key for nothing.
    # Hooks run in the order they are added, so the validation's own
    # before_action below sees the generated `cert_pem`.
    |> Ash.Changeset.before_action(&generate/1)
    |> Ash.Changeset.after_action(&attach_private_key_metadata/2)
    # Reuse the upload path's validation + derivation verbatim (fingerprint
    # uniqueness pre-check, client tenant-membership check, expiry
    # check, and subject/serial/fingerprint/validity derivation). That
    # validation defers to `before_action` — i.e. runs AFTER policy
    # authorization — see its moduledoc; calling it here keeps that
    # ordering guarantee intact for the checks that matter (an unauthorized
    # caller must still get 403, never a validation error).
    |> ValidateProxyClientCertificate.change(opts, context)
  end

  defp generate(changeset) do
    name = Ash.Changeset.get_attribute(changeset, :name)

    # The argument is `allow_nil? true` with no attribute-level default —
    # see the resource's moduledoc comment on `:validity_days` for why
    # (AshJsonApi requires an argument with `allow_nil?: false` even when it
    # has a default, same 028 gotcha `LeafCertificateMinter` works around).
    validity_days =
      Ash.Changeset.get_argument(changeset, :validity_days) || @default_validity_days

    generated = ProxyClientCertGenerator.generate(name, validity_days)

    changeset
    |> Ash.Changeset.force_change_attribute(:cert_pem, generated.cert_pem)
    |> Ash.Changeset.set_context(%{generated_private_key_pem: generated.private_key_pem})
  end

  defp attach_private_key_metadata(changeset, result) do
    private_key_pem = changeset.context[:generated_private_key_pem]
    metadata = Map.put(result.__metadata__ || %{}, :private_key_pem, private_key_pem)
    {:ok, %{result | __metadata__: metadata}}
  end
end
