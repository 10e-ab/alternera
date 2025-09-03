alias ReactiveProxy.Mcp.ProxyTools
require Ash.Query

# Get the action
action = Ash.Resource.Info.action(ProxyTools, :get_proxy_requests)

# Extract the function properly
{_module, opts} = action.run
fun = Keyword.get(opts, :fun)

IO.puts("Function found: #{inspect(fun)}")

# Try to run the action directly
input = %{arguments: %{limit: 3}, context: %{otp_app: :reactive_proxy}}
context = %{}

IO.puts("\nTrying to run action...")

result =
  try do
    fun.(input, context)
  rescue
    e ->
      IO.puts("Error: #{Exception.message(e)}")
      IO.inspect(e, label: "Full error")
      {:error, e}
  end

IO.inspect(result, label: "Result", limit: :infinity)
