defmodule Alternera.SSL.ClientKeyDecryptorTest do
  @moduledoc """
  The PBKDF2 parameters of an encrypted PKCS#8 key come from the upload,
  and OTP derives the key in an Erlang loop of that many rounds, building a
  key of that many bytes. `ClientKeyDecryptor` bounds both before the
  password is used, so a crafted key costs a bounded amount of work instead
  of a process spinning, or growing, for ever.

  Each crafted key is the fixture's real PBES2 key with one parameter
  changed. The decryption runs in a task with a deadline: without the
  bound it would not return.
  """
  use ExUnit.Case, async: true

  alias Alternera.SSL.ClientKeyDecryptor
  alias Alternera.Test.MtlsFixtures

  test "the fixture's PBES2 key still decrypts" do
    fx = MtlsFixtures.fixtures()

    assert {:ok, plain} = decrypt(fx.client.key_pem_pkcs8_encrypted, fx.password)
    assert plain =~ "PRIVATE KEY"
  end

  test "an iteration count above the bound is refused without deriving" do
    pem =
      with_pbkdf2(fn {tag, salt, _iterations, key_length, prf} ->
        {tag, salt, 4_611_686_018_427_387_904, key_length, prf}
      end)

    assert {:error, :unsupported_key_encryption} = decrypt(pem, MtlsFixtures.fixtures().password)
  end

  test "a derived key length above the bound is refused without deriving" do
    pem =
      with_pbkdf2(fn {tag, salt, _iterations, _key_length, prf} ->
        {tag, salt, 1, 2_147_483_647, prf}
      end)

    assert {:error, :unsupported_key_encryption} = decrypt(pem, MtlsFixtures.fixtures().password)
  end

  test "a PBES1 iteration count above the bound is refused without deriving" do
    # PBKDF1 runs its rounds before the cipher is looked at, so the
    # encrypted bytes need not be a real key.
    pbe = {{:PBEParameter, <<1, 2, 3, 4, 5, 6, 7, 8>>, 4_611_686_018_427_387_904}, :sha}

    pem =
      :public_key.pem_encode([
        {:PrivateKeyInfo, :crypto.strong_rand_bytes(64), {~c"DES-CBC", pbe}}
      ])

    assert [{:PrivateKeyInfo, _der, {~c"DES-CBC", ^pbe}}] = :public_key.pem_decode(pem)
    assert {:error, :unsupported_key_encryption} = decrypt(pem, MtlsFixtures.fixtures().password)
  end

  # The fixture's encrypted key with its PBKDF2 parameters passed through
  # `fun`.
  defp with_pbkdf2(fun) do
    [{type, der, {cipher, pbes2}}] =
      :public_key.pem_decode(MtlsFixtures.fixtures().client.key_pem_pkcs8_encrypted)

    {:"PBES2-params", {:"PBES2-params_keyDerivationFunc", oid, pbkdf2}, scheme} = pbes2
    {:"PBKDF2-params", _salt, _iterations, _key_length, _prf} = pbkdf2

    pbes2 = {:"PBES2-params", {:"PBES2-params_keyDerivationFunc", oid, fun.(pbkdf2)}, scheme}
    :public_key.pem_encode([{type, der, {cipher, pbes2}}])
  end

  defp decrypt(pem, password) do
    task = Task.async(fn -> ClientKeyDecryptor.decrypt(pem, password) end)

    case Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :timeout}
    end
  end
end
