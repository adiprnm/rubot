# frozen_string_literal: true

require_relative "mcp/naming"
require_relative "mcp/labels"
require_relative "mcp/definition"
require_relative "mcp/client"
require_relative "mcp/tool"
require_relative "mcp/session"

module Rubot
  # Borrowing tools from MCP servers (ADR 0014), and never serving rubot's own.
  #
  # `Definition` is a server as plain data, `Client` is the one adapter over
  # the official gem, and `Session` turns stored catalogs into the ordinary
  # tools a turn is offered. The acronym is spelled `Mcp` here and `mcp__` in a
  # tool name, so naming stays greppable in both places.
  module Mcp
  end
end
