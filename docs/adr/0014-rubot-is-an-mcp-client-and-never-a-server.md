# Rubot borrows tools over MCP and never serves them

Rubot speaks MCP only as a client. Serving rubot's own tools to an outside client (an editor, Claude Desktop) was considered and rejected: every tool rubot has assumes a **Turn**, a workspace, and a reader who confirms a dangerous action, and an outside client supplies none of the three. Borrowing tools adds capability without touching that shape; serving them would be a channel of its own, not a flag on this one.
