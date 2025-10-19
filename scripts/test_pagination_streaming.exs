#!/usr/bin/env elixir

# Test script to verify pagination + streaming behavior
# This script tests that:
# 1. Messages stream on page 1
# 2. Messages don't stream on page 2+
# 3. new_messages_count increments correctly
# 4. Counter resets when navigating back to page 1

IO.puts """
=== Pagination + Streaming Test ===

This is a manual test guide. Follow these steps:

1. Start the Phoenix server:
   iex -S mix phx.server

2. Navigate to the monitor page:
   http://localhost:4000/monitor

3. Generate some traffic to populate the database (>20 requests):
   for i in {1..30}; do
     https_proxy=http://localhost:8888 curl -k https://httpbin.dev/get?test=$i &
   done

4. Test Scenario 1: Page 1 Streaming
   - Ensure you're on page 1 (Recorded Traffic tab)
   - Open DevTools console
   - Generate new traffic:
     https_proxy=http://localhost:8888 curl -k https://httpbin.dev/get?page1test=1
   - EXPECTED: New request appears at top of table immediately

5. Test Scenario 2: Page 2+ No Streaming
   - Click "Next" to go to page 2
   - Generate new traffic:
     https_proxy=http://localhost:8888 curl -k https://httpbin.dev/get?page2test=1
   - EXPECTED: Blue notification banner appears showing "1 new message received"
   - EXPECTED: Request does NOT appear in the table (still on page 2)

6. Test Scenario 3: Multiple Messages
   - While still on page 2, generate more traffic:
     for i in {1..5}; do
       https_proxy=http://localhost:8888 curl -k https://httpbin.dev/get?multi=$i
     done
   - EXPECTED: Banner updates to show "6 new messages received" (or similar count)

7. Test Scenario 4: Return to Page 1
   - Click "Go to Page 1" button in the notification banner
   - EXPECTED: Navigate to page 1
   - EXPECTED: Notification banner disappears
   - EXPECTED: New requests stream in real-time again

8. Test Scenario 5: Filter Active
   - On page 1, apply a filter (e.g., URL contains "github")
   - Generate matching traffic:
     https_proxy=http://localhost:8888 curl -k https://api.github.com/
   - EXPECTED: Matching request appears
   - Generate non-matching traffic:
     https_proxy=http://localhost:8888 curl -k https://httpbin.dev/get
   - EXPECTED: Non-matching request does NOT appear

9. Verify in Browser DevTools:
   - Check that no errors appear in console
   - Network tab should show WebSocket updates
   - LiveView debug info should show assigns updating

SUCCESS CRITERIA:
✅ Messages stream only on page 1
✅ Notification appears on page 2+ when new messages arrive
✅ Counter increments correctly
✅ Counter resets when returning to page 1
✅ No JavaScript errors
✅ No Elixir crashes in server logs

KNOWN LIMITATIONS:
- This is Solution 2 only (pagination fix)
- Filter issue (Solution 1) is NOT yet implemented
- Some filters may still not work for broadcasted messages
"""
