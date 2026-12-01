# The MCP client is the official `mcp` gem, behind one adapter

Handshake negotiation, two transports, pagination and cancellation are exactly what a client of a protocol that has changed shape more than once in a year needs, and the official Ruby SDK already implements them. A client written in-tree was rejected as a standing maintenance job. The cost accepted is a dependency on a 1.x library whose API may still move, so every protocol call goes through `Rubot::Mcp::Client` and nothing else calls the gem directly: replacing it should touch that file and its tests, not the agent.
