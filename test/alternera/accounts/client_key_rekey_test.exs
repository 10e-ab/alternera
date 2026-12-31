defmodule Alternera.Accounts.ClientKeyRekeyTest do
  @moduledoc """
  The stored hashes of client keys under the server key
  (`Accounts.ClientKeyHash`) and their move to it (`Accounts.ClientKeyRekey`).

  async: false: a change of `CLOAK_KEY` is the vault's application setting
  and its running configuration, which every other test reads.
  """
  use Alternera.DataCase, async: false

  import ExUnit.CaptureLog

  alias Alternera.Accounts.{ClientApiKey, ClientKeyHash, ClientKeyRekey, ClientKeys}
  alias Alternera.Proxy.ApiKeySignIn
  alias Alternera.Repo
  alias Alternera.TestHelpers
  alias Alternera.Vault

  @id "orders"
  @secret "s3cr3t-of-the-old-platform"

  setup do
    ApiKeySignIn.clear()
    on_exit(&ApiKeySignIn.clear/0)

    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    site_id = Ecto.UUID.generate()

    client =
      TestHelpers.create_client(tenant, %{auth_methods: [:api_key], reverse_site_ids: [site_id]})

    {:ok, key, text} = ClientKeys.make(tenant.id, client.id, "made", admin)

    {:ok, pair} =
      ClientApiKey.add_existing(
        %{
          tenant_id: tenant.id,
          client_id: client.id,
          name: "old",
          existing_client_id: @id,
          secret: @secret
        },
        tenant: tenant.id,
        actor: admin
      )

    site = %{
      site_id: site_id,
      sign_in: :required,
      client_id_header: "client-id",
      client_secret_header: "client-secret"
    }

    {:ok, tenant: tenant, admin: admin, key: key, text: text, pair: pair, site: site}
  end

  test "a hash says which server key made it, and is not the key's SHA-256", ctx do
    for {row, digest} <- [
          {ctx.key, :crypto.hash(:sha256, ctx.text)},
          {ctx.pair, pair_digest(ctx.tenant.id)}
        ] do
      assert row.key_hash == ClientKeyHash.stored(digest)
      assert row.key_hash =~ ~r/^[0-9a-f]{8}:[0-9a-f]{64}$/
      refute row.key_hash =~ hex(digest)
      assert {:ok, ^digest} = ClientKeyHash.open(row.key_hash, row.digest_encrypted)
    end
  end

  test "hashes from before the server key work, and are brought under it once", ctx do
    as_before!(ctx)
    assert signed_in?(ctx)

    refused!(ctx.tenant.id, hex(:crypto.hash(:sha256, "nobody's")), 2)
    refused!(ctx.tenant.id, ClientApiKey.hash("nobody's"), 3)

    assert %{rekeyed: 2, failed: 0} = ClientKeyRekey.run()
    assert hash_of(ctx.key) == ctx.key.key_hash
    assert hash_of(ctx.pair) == ctx.pair.key_hash
    assert refusals(ctx.tenant.id) == [[ClientApiKey.hash("nobody's"), 5]]
    assert signed_in?(ctx)

    # The digest was not stored before: it is now, for the next change.
    assert [[<<_::binary>>], [<<_::binary>>]] =
             Repo.query!("SELECT digest_encrypted FROM client_api_keys WHERE tenant_id = $1", [
               Ecto.UUID.dump!(ctx.tenant.id)
             ]).rows

    assert %{rekeyed: 0, failed: 0} = ClientKeyRekey.run()
  end

  test "keys and removed keys survive a change of CLOAK_KEY", ctx do
    :ok = ClientKeys.remove(ctx.pair, ctx.admin)
    refused!(ctx.tenant.id, ctx.pair.key_hash, 4)
    old = current_key()

    with_cloak_key(:crypto.strong_rand_bytes(32), old, fn ->
      ApiKeySignIn.clear()
      # Before the rows are reached, under the retired key.
      assert {:ok, _identity, _header} = sign_in(ctx)
      assert refused_pair?(ctx)

      assert %{rekeyed: 2, failed: 0} = ClientKeyRekey.run()
      assert String.starts_with?(hash_of(ctx.key), ClientKeyHash.prefix())
      assert [[moved, 4]] = refusals(ctx.tenant.id)
      assert moved == ClientApiKey.pair_hash(ctx.tenant.id, @id, @secret)
    end)
  end

  test "a row that cannot be made anew is logged and left", ctx do
    # The tests log nothing otherwise (`config :logger, level: :none`).
    Logger.put_module_level(ClientKeyRekey, :error)
    on_exit(fn -> Logger.delete_module_level(ClientKeyRekey) end)

    set!(ctx.key, "00000000:" <> String.duplicate("a", 64), <<1, 2, 3>>)

    log = capture_log(fn -> assert %{rekeyed: 0, failed: 1} = ClientKeyRekey.run() end)
    assert log =~ ctx.key.id
    assert hash_of(ctx.key) == "00000000:" <> String.duplicate("a", 64)
  end

  defp signed_in?(ctx) do
    ApiKeySignIn.clear()
    match?({:ok, _, _}, sign_in(ctx)) and elem(pair_sign_in(ctx), 0) == :ok
  end

  defp sign_in(ctx),
    do: ApiKeySignIn.attempt(ctx.site, [{"authorization", "Bearer " <> ctx.text}], ctx.tenant.id)

  defp pair_sign_in(ctx) do
    headers = [{"client-id", @id}, {"client-secret", @secret}]
    ApiKeySignIn.attempt_pair(ctx.site, headers, ctx.tenant.id)
  end

  # The upstream still checks the pair, so one nobody has would be passed on.
  defp refused_pair?(ctx) do
    site = Map.put(ctx.site, :upstream_checks_client_secret, true)
    match?({:error, _}, pair_sign_in(%{ctx | site: site}))
  end

  defp as_before!(ctx) do
    set!(ctx.key, hex(:crypto.hash(:sha256, ctx.text)), nil)
    set!(ctx.pair, hex(pair_digest(ctx.tenant.id)), nil)
  end

  defp set!(key, hash, sealed) do
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE client_api_keys SET key_hash = $1, digest_encrypted = $2 WHERE id = $3",
        [hash, sealed, Ecto.UUID.dump!(key.id)]
      )
  end

  defp hash_of(key) do
    [[hash]] =
      Repo.query!("SELECT key_hash FROM client_api_keys WHERE id = $1", [
        Ecto.UUID.dump!(key.id)
      ]).rows

    hash
  end

  defp refused!(tenant_id, hash, count) do
    Repo.query!(
      "INSERT INTO client_unknown_keys (tenant_id, day, key_hash, address, refused, last_at) " <>
        "VALUES ($1, $2, $3, '192.0.2.1', $4, now())",
      [Ecto.UUID.dump!(tenant_id), Date.utc_today(), hash, count]
    )
  end

  defp refusals(tenant_id) do
    Repo.query!("SELECT key_hash, refused FROM client_unknown_keys WHERE tenant_id = $1", [
      Ecto.UUID.dump!(tenant_id)
    ]).rows
  end

  defp pair_digest(tenant_id) do
    text = Enum.map_join(["client_secret", tenant_id, @id, @secret], &"#{byte_size(&1)}:#{&1}")
    :crypto.hash(:sha256, text)
  end

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  defp current_key do
    [{_name, {_cipher, opts}} | _] = Application.fetch_env!(:alternera, Vault)[:ciphers]
    opts[:key]
  end

  defp with_cloak_key(new, retired, fun) do
    before = Application.fetch_env!(:alternera, Vault)
    {:ok, running} = Cloak.Vault.read_config(Vault.Config)
    [{_name, {cipher, opts}} | _] = before[:ciphers]

    ciphers = [
      default: {cipher, Keyword.merge(opts, tag: "TEST.NEW", key: new)},
      retired: {cipher, Keyword.put(opts, :key, retired)}
    ]

    Application.put_env(:alternera, Vault, Keyword.put(before, :ciphers, ciphers))
    save!(Keyword.put(running, :ciphers, ciphers))

    try do
      fun.()
    after
      Application.put_env(:alternera, Vault, before)
      save!(running)
    end
  end

  # The vault's process owns the table, and alone may write it.
  defp save!(config) do
    :sys.replace_state(Vault, fn state ->
      Cloak.Vault.save_config(Vault.Config, config)
      state
    end)
  end
end
