# frozen_string_literal: true

module Rubot
  module Mcp
    # One tool an MCP server published, offered to the model as an ordinary
    # tool. It answers like every other tool — the schema decides its arguments,
    # its result is a string, and a failure is text the model can react to —
    # and the only thing it delegates is the run itself, to the server.
    class Tool < Rubot::Tool
      attr_reader :definition, :published_tool

      def initialize(session:, definition:, published_tool:, offered_name:)
        @session = session
        @definition = definition
        @published_tool = published_tool
        @offered_name = offered_name
      end

      # The name the model is shown: `mcp__<server>__<tool>`.
      def name
        @offered_name
      end

      # The name the server itself knows, which is what a call is sent with.
      def published_name
        @published_tool["name"].to_s
      end

      def description
        text = @published_tool["description"].to_s
        return text unless text.strip.empty?

        "#{published_name} on the #{definition.name} MCP server"
      end

      def parameters
        schema = @published_tool["input_schema"]
        return schema if schema.is_a?(Hash) && !schema.empty?

        { "type" => "object", "properties" => {}, "required" => [] }
      end

      def execute(arguments)
        @session.call(self, arguments)
      end

      # Every MCP tool writes. A server's own `readOnlyHint` is self-reported
      # and the specification says not to read it as permission, so it never
      # decides this: a read-only role gets no MCP tool at all, which is what
      # keeps a hint from smuggling a writing tool past its definition.
      def writes?
        true
      end

      # Trust comes from the definition and nothing else. An untrusted server
      # asks before every call, through the confirmation rubot already raises
      # for a dangerous action; annotations may appear in the question but
      # never decide whether it is asked.
      def dangerous_action?(_arguments)
        !definition.trusted?
      end

      def dangerous_action_reason(_arguments)
        "call #{published_name} on the #{definition.name} MCP server, which is not marked trusted"
      end

      # The line that reads better than the sanitized name in a timeline:
      # `github: create_issue`.
      def timeline_label
        "#{definition.name}: #{published_name}"
      end
    end
  end
end
