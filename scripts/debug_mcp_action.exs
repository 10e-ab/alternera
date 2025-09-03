alias ReactiveProxy.Mcp.ProxyTools
require Ash.Query

# Get the action
action = Ash.Resource.Info.action(ProxyTools, :get_proxy_requests)
IO.inspect(action, label: "Action")

# Try to run the action directly
input = %{arguments: %{limit: 3}, context: %{otp_app: :reactive_proxy}}
context = %{}

IO.puts("\nTrying to run action...")

result =
  try do
    action.run.fun.(input, context)
  rescue
    e ->
      IO.puts("Error: #{Exception.message(e)}")
      IO.inspect(e, label: "Full error")
      {:error, e}
  end

IO.inspect(result, label: "Result")
