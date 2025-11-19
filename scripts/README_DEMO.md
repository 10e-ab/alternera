# Demo Scripts for Staleness Detection

## Running the Demo

Since the application is already running with `iex -S mix phx.server`, you need to run the demo script **inside the IEx console** rather than using `mix run`.

### Step 1: Create Demo Data

In your IEx console, run:

```elixir
Code.eval_file("scripts/demo_staleness.exs")
```

This will:
1. Find the ACME tenant (or use the first available tenant)
2. Create or reuse a demo test named "Demo User API"
3. Create or reuse a demo HTTP exchange with newer response data
4. Generate an update candidate showing the differences
5. Mark the test as having updates available

### Step 2: View in the UI

1. Navigate to: `http://localhost:4000/tests`
2. Look for the **"Demo User API"** test
3. You should see a **yellow "Update" badge** next to it
4. Click the row to expand
5. Scroll down to see the **"Available Updates"** section

### Step 3: Test the Features

Try these actions:

- **Check Again**: Manually trigger staleness check
- **View Diff**: See the differences (currently shows placeholder)
- **Apply Update**: Update the test with the newer response
- **Dismiss**: Remove the update candidate

## Verifying the Demo

To verify that demo data was created successfully, run:

```elixir
Code.eval_file("scripts/verify_demo_data.exs")
```

This will show:
- Which tenant is being used
- How many tests have updates available
- Details about each update candidate

## Alternative Script

If you prefer, you can also run:

```elixir
Code.eval_file("scripts/create_test_update_candidate.exs")
```

This is a more verbose version that creates similar demo data with additional output.

## Troubleshooting

### "No tenants found" error

If you see this error, create a tenant first:
1. Go to `http://localhost:4000` and log in
2. Create a new tenant via the UI
3. Run the demo script again

### "Filter being false" error

This usually means the Ash policies are blocking the read. Make sure all Ash operations in the scripts use `authorize?: false` option.

### Port already in use

Don't use `mix run scripts/...` when the server is running. Always use `Code.eval_file("scripts/...")` inside the IEx console instead.
