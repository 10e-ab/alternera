defmodule Alternera.DataMaskerShownTest do
  @moduledoc """
  The shared display path the pipeline preview, its name hints and the
  Changes panel go through (`DataMasker.shown_headers/3`, `shown_url/3`,
  `shown_query_params/3`, `shown_body/3`): redacted by the tenant whatever
  the scope, then masked under the scope. `changed_keys/2` keeps a change
  visible once both sides read as the mask token.
  """
  use Alternera.DataCase, async: true
  import Alternera.TestHelpers

  alias Alternera.DataMasker
  alias Alternera.DataRedactor
  alias Alternera.Settings.Defaults

  doctest Alternera.DataMasker, only: [changed_keys: 2]
  doctest Alternera.DataRedactor, only: [redact_url_query: 2]

  @mask DataMasker.mask_value()
  @redacted DataRedactor.redacted_value()

  setup do
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_headers: ["x-redacted"],
        redact_query_params: ["sig"],
        redact_body_patterns: [~S("card":\s*"[^"]*")],
        mask_headers: ["client-secret"],
        mask_query_params: ["token"],
        mask_body_patterns: [~S("password":\s*"[^"]*")]
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  test "headers: redacted for every scope, masked under the tenant", %{tenant: tenant} do
    headers = %{"Client-Secret" => "s3", "X-Redacted" => "r1", "Accept" => "*/*"}

    assert DataMasker.shown_headers(headers, tenant.id, tenant.id) ==
             %{"Client-Secret" => @mask, "X-Redacted" => @redacted, "Accept" => "*/*"}

    assert DataMasker.shown_headers(headers, tenant.id, :unmasked) ==
             %{"Client-Secret" => "s3", "X-Redacted" => @redacted, "Accept" => "*/*"}
  end

  test "a session cookie is masked by default on both sides, each of several too" do
    tenant = create_tenant(%{mask_headers: Defaults.mask_headers()})
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    shown =
      DataMasker.mask_headers(
        %{"cookie" => "sid=abc", "Set-Cookie" => ["sid=abc", "csrf=def"], "accept" => "*/*"},
        tenant.id
      )

    assert shown["accept"] == "*/*"
    refute inspect(shown) =~ "abc"
    refute inspect(shown) =~ "def"
  end

  test "query params and URLs: redacted, then masked, encoding kept", %{tenant: tenant} do
    url = "https://a.test/p?Token=t1&sig=abc&q=a%20b#frag"

    assert DataMasker.shown_url(url, tenant.id, tenant.id) ==
             "https://a.test/p?Token=#{@mask}&sig=#{@redacted}&q=a%20b#frag"

    assert DataMasker.shown_url(url, tenant.id, :unmasked) ==
             "https://a.test/p?Token=t1&sig=#{@redacted}&q=a%20b#frag"

    assert DataMasker.shown_query_params(
             %{"token" => "t1", "sig" => "s", "q" => "x"},
             tenant.id,
             tenant.id
           ) ==
             %{"token" => @mask, "sig" => @redacted, "q" => "x"}
  end

  test "bodies: JSON fields redacted and masked; bytes that are not UTF-8 left alone",
       %{tenant: tenant} do
    body = ~s({"password": "pw", "card": "4111", "qty": 1})

    shown = DataMasker.shown_body(body, tenant.id, tenant.id)
    refute shown =~ "pw"
    refute shown =~ "4111"
    assert shown =~ @mask
    assert shown =~ @redacted

    unmasked = DataMasker.shown_body(body, tenant.id, :unmasked)
    assert unmasked =~ ~s("password": "pw")
    refute unmasked =~ "4111"

    binary = <<0xFF, 0xFE, "password">>
    assert DataMasker.shown_body(binary, tenant.id, tenant.id) == binary
  end

  test "redaction off: only masking applies", %{tenant: tenant} do
    update_tenant_and_sync(tenant, %{redaction_enabled: false})

    assert DataRedactor.redact_url_query("https://a.test/?sig=1", tenant.id) ==
             "https://a.test/?sig=1"

    assert DataMasker.shown_headers(%{"X-Redacted" => "r1"}, tenant.id, :unmasked) ==
             %{"X-Redacted" => "r1"}
  end
end
