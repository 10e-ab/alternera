# Launch LiveView Agent Tool

## Purpose
Quick launcher for the LiveView expert agent when working with Phoenix LiveView code.

## Usage
When you encounter LiveView-related tasks, use this pattern:

```
Task: liveview-expert
Description: [Brief description of LiveView task]
Prompt: [Detailed requirements including:]
  - Module name and purpose
  - Data requirements (schemas, contexts)
  - UI/UX requirements
  - Form handling needs
  - Real-time features
  - Testing requirements
```

## Common Task Types

### Creating New LiveView
- Define module with proper mount/3, handle_event/3, handle_info/3
- Create HEEx template with correct syntax
- Set up forms with to_form/2
- Implement streams for collections
- Add comprehensive tests

### Fixing LiveView Issues
- Debug HEEx interpolation errors
- Fix form handling problems
- Resolve stream-related issues
- Correct deprecated function usage
- Fix test failures

### Adding Features
- Implement real-time updates via PubSub
- Add JavaScript hooks
- Create reusable components
- Implement filtering/sorting
- Add pagination

### Testing LiveView
- Write comprehensive test coverage
- Test form submissions and validations
- Test real-time updates
- Test error states
- Test navigation

## Agent Activation Keywords
Use the agent when you see:
- "LiveView", "live view", "real-time"
- "HEEx", "template", "~H"
- "handle_event", "mount", "handle_info"
- "stream", "form", "changeset"
- "phx-", "Phoenix.LiveViewTest"
- Navigation functions (push_navigate, push_patch)

## Integration with CLAUDE.md
The agent follows all guidelines from CLAUDE.md:
- Phoenix v1.8 patterns
- Proper error logging
- Testing requirements
- Form handling rules
- Stream best practices