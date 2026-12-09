defmodule Alternera.Proxy.CredentialRedactionTest do
  use ExUnit.Case, async: true

  alias Alternera.DataRedactor
  alias Alternera.Proxy.CredentialRedaction

  @marker DataRedactor.redacted_value()
  @form "application/x-www-form-urlencoded"

  defp inline(body, ct), do: {body, byte_size(body), nil, ct, false}

  describe "redact_headers/1" do
    test "replaces Authorization and Proxy-Authorization in any case, keeps the rest" do
      headers = %{
        "Authorization" => "Basic ZGVtbzpzM2NyZXQ=",
        "proxy-authorization" => "Internal abc",
        "content-type" => @form
      }

      assert CredentialRedaction.redact_headers(headers) == %{
               "Authorization" => @marker,
               "proxy-authorization" => @marker,
               "content-type" => @form
             }
    end
  end

  test "replaces an AWS session token, as a signed SQS call sends it" do
    headers = %{
      "X-Amz-Security-Token" => "IQoJb3JpZ2luX2VjE...",
      "x-amz-date" => "20261207T120000Z"
    }

    assert CredentialRedaction.redact_headers(headers) == %{
             "X-Amz-Security-Token" => @marker,
             "x-amz-date" => "20261207T120000Z"
           }
  end

  describe "redact_recorded_body/2 on a form body" do
    test "redacts credential fields and keeps every other parameter in order" do
      body = "grant_type=password&username=ada&password=p%40ss&client_id=demo&client_secret=s3"

      {redacted, size, nil, @form, false} =
        CredentialRedaction.redact_recorded_body(inline(body, @form), %{})

      marker = URI.encode_www_form(@marker)

      assert redacted ==
               "grant_type=password&username=ada&password=#{marker}&client_id=demo&client_secret=#{marker}"

      assert size == byte_size(body)
    end

    test "redacts the token of an introspection call and keeps its hint" do
      {redacted, _, nil, _, _} =
        CredentialRedaction.redact_recorded_body(
          inline("token=opaque-123&token_type_hint=access_token", @form),
          %{}
        )

      refute redacted =~ "opaque-123"
      assert redacted =~ "token_type_hint=access_token"
    end

    test "matches a field name that is percent-encoded" do
      {redacted, _, nil, _, _} =
        CredentialRedaction.redact_recorded_body(
          inline("grant_type=refresh_token&refresh%5Ftoken=rt-1", @form),
          %{}
        )

      refute redacted =~ "rt-1"
      assert redacted =~ "grant_type=refresh_token"
    end
  end

  describe "redact_recorded_body/2 on a JSON body" do
    test "redacts the tokens and keeps the rest, nested included" do
      body =
        Jason.encode!(%{
          "access_token" => "at-1",
          "refresh_token" => "rt-1",
          "token_type" => "Bearer",
          "expires_in" => 60,
          "extra" => %{"id_token" => "idt-1"}
        })

      {redacted, _, nil, _, false} =
        CredentialRedaction.redact_recorded_body(
          inline(body, "application/json; charset=utf-8"),
          %{}
        )

      assert Jason.decode!(redacted) == %{
               "access_token" => @marker,
               "refresh_token" => @marker,
               "token_type" => "Bearer",
               "expires_in" => 60,
               "extra" => %{"id_token" => @marker}
             }
    end

    test "an IdP error stays readable" do
      body = ~s({"error":"invalid_client","error_description":"bad secret"})

      {redacted, _, nil, _, _} =
        CredentialRedaction.redact_recorded_body(inline(body, "application/json"), %{})

      assert Jason.decode!(redacted) == Jason.decode!(body)
    end

    test "invalid JSON replaces the whole body" do
      assert {@marker, _, {:ok, %{content: @marker}}, _, false} =
               CredentialRedaction.redact_recorded_body(
                 inline(~s({"access_token":"at-1"), "application/json"),
                 %{}
               )
    end
  end

  # Amazon's JSON protocols (`x-amz-json-1.0`, `-1.1`: an SQS call) are
  # JSON too, read field by field; a vendor's `+json` type is not.
  describe "redact_recorded_body/2 on another JSON type" do
    @amz "application/x-amz-json-1.0"

    test "an x-amz-json body with no credential field keeps its bytes as sent" do
      body = ~s({"QueueUrl":"https://sqs.example/q","MaxNumberOfMessages":10})

      assert {^body, _, nil, @amz, false} =
               CredentialRedaction.redact_recorded_body(inline(body, @amz), %{})
    end

    test "an x-amz-json-1.1 body has a credential field masked" do
      ct = "application/x-amz-json-1.1; charset=utf-8"

      {redacted, _, nil, ^ct, false} =
        CredentialRedaction.redact_recorded_body(
          inline(~s({"Name":"q","token":"t-1"}), ct),
          %{}
        )

      assert Jason.decode!(redacted) == %{"Name" => "q", "token" => @marker}
    end

    test "an x-amz-json body that is not JSON is replaced whole" do
      assert {@marker, _, {:ok, %{content: @marker}}, @amz, false} =
               CredentialRedaction.redact_recorded_body(inline("Action=x&token=t-1", @amz), %{})
    end

    # A vendor may name a credential differently (`accessToken`), which
    # the field rule would miss: such a body fails closed.
    test "a vendor +json type is replaced whole" do
      ct = "application/vnd.api+json"

      assert {@marker, _, {:ok, %{content: @marker}}, ^ct, false} =
               CredentialRedaction.redact_recorded_body(
                 inline(~s({"data":{"accessToken":"at-1"}}), ct),
                 %{}
               )
    end

    test "an x-amz-json type of another version is not" do
      assert {@marker, _, {:ok, _}, _, false} =
               CredentialRedaction.redact_recorded_body(
                 inline(~s({"a":1}), "application/x-amz-json-2.0"),
                 %{}
               )
    end
  end

  describe "redact_recorded_body/2 fails closed" do
    test "an unknown content type replaces the whole body" do
      assert {@marker, 17, {:ok, storage}, "text/plain", false} =
               CredentialRedaction.redact_recorded_body(
                 inline("access_token=at-1", "text/plain"),
                 %{}
               )

      assert storage.content == @marker
      assert storage.size == 17
      assert storage.content_encoding == nil
    end

    test "a compressed body replaces the whole body" do
      body = :zlib.gzip(~s({"access_token":"at-1"}))

      assert {@marker, _, {:ok, _}, _, false} =
               CredentialRedaction.redact_recorded_body(
                 inline(body, "application/json"),
                 %{"content-encoding" => "gzip"}
               )
    end

    test "a truncated prefix replaces the whole body" do
      assert {@marker, 1000, {:ok, _}, _, false} =
               CredentialRedaction.redact_recorded_body(
                 {~s({"access_token":"at), 1000, nil, "application/json", true},
                 %{}
               )
    end

    @tag :tmp_dir
    test "a staged file is replaced and removed", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "staged.body")
      File.write!(path, ~s({"access_token":"at-1"}))

      storage = %{storage_type: :file, file_path: path, size: 22}

      assert {@marker, 22, {:ok, %{storage_type: :inline_text}}, _, false} =
               CredentialRedaction.redact_recorded_body(
                 {<<>>, 22, {:ok, storage}, "application/json", false},
                 %{}
               )

      refute File.exists?(path)
    end

    test "an empty body stays empty" do
      assert CredentialRedaction.redact_recorded_body({<<>>, 0, nil, nil, false}, %{}) ==
               {<<>>, 0, nil, nil, false}
    end
  end
end
