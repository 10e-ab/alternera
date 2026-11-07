defmodule AlterneraProxy.MaskTokenTest do
  @moduledoc """
  Masked values shown as tokens (`MaskToken`, `DataMasker`'s `{:tokens,
  tenant_id}` scope): one value, one token in a tenant and another in the
  next; headers, query values and body patterns each get their value's
  token where `**********` stood; a token goes back to its value only
  through a dictionary of the values it may stand for; and a failure hides
  each such value where it stands alone.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskToken
  alias AlterneraProxy.TestHelpers

  @tenant "11111111-1111-1111-1111-111111111111"
  @other "22222222-2222-2222-2222-222222222222"

  test "a token is fixed for a value in a tenant, and differs across tenants and values" do
    token = MaskToken.token(@tenant, "Bearer s3cret")

    assert token =~ ~r/^masked:[0-9a-f]{8}$/
    assert MaskToken.token(@tenant, "Bearer s3cret") == token
    refute MaskToken.token(@other, "Bearer s3cret") == token
    refute MaskToken.token(@tenant, "Bearer s3cres") == token
  end

  test "the token scope shows each masked header, query value and body value as its token" do
    tenant = TestHelpers.create_tenant().id
    scope = DataMasker.tokenized(tenant, tenant)
    assert scope == {:tokens, tenant}
    assert DataMasker.tokenized(:unmasked, tenant) == :unmasked

    headers =
      DataMasker.mask_headers(%{"authorization" => "Bearer s3cret", "accept" => "*/*"}, scope)

    assert headers == %{
             "authorization" => MaskToken.token(tenant, "Bearer s3cret"),
             "accept" => "*/*"
           }

    url = DataMasker.mask_url_query("http://a.test/p?token=abc&q=1", scope)
    assert url == "http://a.test/p?token=#{MaskToken.token(tenant, "abc")}&q=1"

    body = DataMasker.mask_body(~s({"password": "hunter2", "user": "kim"}), scope)
    assert body == ~s({"password": "#{MaskToken.token(tenant, "hunter2")}", "user": "kim"})

    # The stars stay for every other scope.
    assert DataMasker.mask_headers(%{"authorization" => "x"}, tenant) == %{
             "authorization" => DataMasker.mask_value()
           }
  end

  test "the hidden values are what the tokens stand for" do
    tenant = TestHelpers.create_tenant().id

    assert DataMasker.hidden_values(
             {:headers, %{"Authorization" => "B s", "accept" => "a"}},
             tenant
           ) ==
             ["B s"]

    assert DataMasker.hidden_values({:url, "http://a.test/?token=abc&q=1"}, tenant) == ["abc"]
    assert DataMasker.hidden_values({:body, ~s({"password": "hunter2"})}, tenant) == ["hunter2"]
    assert DataMasker.hidden_values({:headers, %{"authorization" => "B s"}}, :unmasked) == []
  end

  test "a token resolves only through the dictionary of what it may stand for" do
    dictionary = MaskToken.dictionary(@tenant, ["Bearer s3cret", nil, ""])
    token = MaskToken.token(@tenant, "Bearer s3cret")
    stranger = MaskToken.token(@tenant, "something else")

    assert MaskToken.resolve(%{"value" => token, "list" => ["x #{token}"]}, dictionary) ==
             {:ok, %{"value" => "Bearer s3cret", "list" => ["x Bearer s3cret"]}}

    assert MaskToken.resolve(%{"value" => stranger}, dictionary) == {:error, [stranger]}
  end

  test "hiding replaces a value where it stands alone, the longest first" do
    dictionary = MaskToken.dictionary(@tenant, ["on", "token on"])

    assert MaskToken.hide("Header has value 'token on' but expected 'on'; content", dictionary) ==
             "Header has value '#{MaskToken.token(@tenant, "token on")}' but expected " <>
               "'#{MaskToken.token(@tenant, "on")}'; content"

    assert MaskToken.hide(nil, dictionary) == nil
  end

  test "hiding takes a value or a text that is not valid UTF-8" do
    raw = <<"key-", 0xFF, 0xFE>>
    dictionary = MaskToken.dictionary(@tenant, [raw, "s3cret"])

    assert MaskToken.hide(<<"a ", raw::binary, " b s3cret ", 0xC3>>, dictionary) ==
             "a #{MaskToken.token(@tenant, raw)} b #{MaskToken.token(@tenant, "s3cret")} " <>
               <<0xC3>>

    assert MaskToken.hide("caf\u00e9 s3cret", dictionary) ==
             "caf\u00e9 #{MaskToken.token(@tenant, "s3cret")}"
  end

  test "hiding leaves a token alone that a shorter value would match inside" do
    long = MaskToken.token(@tenant, "Bearer s3cret")
    hex = String.replace_prefix(long, "masked:", "")
    dictionary = MaskToken.dictionary(@tenant, ["Bearer s3cret", "masked", hex])

    assert MaskToken.hide("Bearer s3cret and masked", dictionary) ==
             "#{long} and #{MaskToken.token(@tenant, "masked")}"
  end
end
