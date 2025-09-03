# Test redaction feature
alias ReactiveProxy.Proxy.Settings
alias ReactiveProxy.DataRedactor

# First, let's create or update settings with redaction configuration
settings_attrs = %{
  redaction_enabled: true,
  redact_headers: ["authorization", "x-api-key"],
  redact_query_params: ["token", "secret"],
  redact_body_patterns: ["password=[^&\\s]+", "\"apiKey\":\\s*\"[^\"]*\""]
}

# Get existing settings or create new ones
{:ok, settings} = case Settings.read() do
  {:ok, [existing | _]} ->
    Settings.update(existing, settings_attrs)
  _ ->
    Settings.create(settings_attrs)
end

# Refresh the cache
ReactiveProxy.SettingsCache.refresh()

# Give it a moment to refresh
Process.sleep(100)

# Test redaction functions
test_headers = %{
  "Authorization" => "Bearer secret-token-123",
  "X-API-Key" => "my-secret-api-key",
  "User-Agent" => "Test Client",
  "Content-Type" => "application/json"
}

test_query_params = %{
  "token" => "abc123",
  "search" => "test query",
  "secret" => "super-secret-value"
}

test_body = "username=john&password=secret123&grant_type=password"
test_json_body = ~s({"apiKey": "sk-12345", "message": "Hello world"})

IO.puts("Testing Data Redaction:")
IO.puts("=======================")

IO.puts("\n1. Redaction enabled: #{DataRedactor.redaction_enabled?()}")

IO.puts("\n2. Headers before redaction:")
IO.inspect(test_headers, limit: :infinity)

redacted_headers = DataRedactor.redact_headers(test_headers)
IO.puts("\n3. Headers after redaction:")
IO.inspect(redacted_headers, limit: :infinity)

IO.puts("\n4. Query params before redaction:")
IO.inspect(test_query_params, limit: :infinity)

redacted_params = DataRedactor.redact_query_params(test_query_params)
IO.puts("\n5. Query params after redaction:")
IO.inspect(redacted_params, limit: :infinity)

IO.puts("\n6. Body before redaction:")
IO.puts(test_body)

redacted_body = DataRedactor.redact_body(test_body)
IO.puts("\n7. Body after redaction:")
IO.puts(redacted_body)

IO.puts("\n8. JSON body before redaction:")
IO.puts(test_json_body)

redacted_json = DataRedactor.redact_body(test_json_body)
IO.puts("\n9. JSON body after redaction:")
IO.puts(redacted_json)

# Test with redaction disabled
IO.puts("\n\n=== Testing with redaction disabled ===")
Settings.update(settings, %{redaction_enabled: false})
ReactiveProxy.SettingsCache.refresh()
Process.sleep(100)

IO.puts("Redaction enabled: #{DataRedactor.redaction_enabled?()}")
no_redact_headers = DataRedactor.redact_headers(test_headers)
IO.puts("Headers (should be unchanged):")
IO.inspect(no_redact_headers, limit: :infinity)

:ok
