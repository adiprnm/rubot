# frozen_string_literal: true

module Rubot
  module Mcp
    # The names an MCP tool is offered under, and the one place a collision
    # between them is decided.
    #
    # A server publishes its own names and providers accept only letters,
    # digits, `_` and `-`, so every name has to be sanitized before it can be
    # offered. Two names that were different on the server can therefore become
    # the same name here; rather than let load order decide which one the model
    # gets, the whole group is left out and the reason is reported.
    module Naming
      PREFIX = "mcp__"
      SEPARATOR = "__"
      # Providers cap a function name (OpenAI at 64, others near it), so the
      # offered name is cut here rather than at the provider's boundary, where
      # a truncated name would arrive as an unknown tool.
      PROVIDER_NAME_LIMIT = 64

      module_function

      # Letters, digits, `_` and `-`, with everything else folded to `_` and
      # runs collapsed so `foo bar` and `foo.bar` land on the same name.
      def sanitize(text)
        text.to_s
            .gsub(/[^A-Za-z0-9_-]+/, "_")
            .gsub(/_+/, "_")
            .sub(/\A[-_]+/, "")
            .sub(/[-_]+\z/, "")
      end

      # What the model is shown for a tool a server published: `github` plus
      # `create_issue` is `mcp__github__create_issue`.
      def offered_name(server, tool)
        name = "#{PREFIX}#{sanitize(server)}#{SEPARATOR}#{sanitize(tool)}"
        name[0, PROVIDER_NAME_LIMIT]
      end

      # Whether a name is one of ours, and what it would say if it still were.
      # A name that cannot be parsed back (it was cut, or the server had to be
      # sanitized away) answers nil, and the caller falls back to the name the
      # model was shown.
      def split(offered)
        text = offered.to_s
        return nil unless text.start_with?(PREFIX)

        rest = text[PREFIX.length..]
        server, _, tool = rest.to_s.partition(SEPARATOR)
        return nil if server.empty? || tool.empty?

        [ server, tool ]
      end

      # The offered name to publish, or nil when it collides. `taken` is every
      # name already spoken for in this session — the built-in tools included.
      def collision(name, taken)
        taken.include?(name) ? name : nil
      end

      # Drop every member of a colliding group and say why, in words a reader
      # can act on. Returns [kept, withheld] where withheld is a list of
      # { name:, reason: }.
      def resolve(entries, builtin_names: [])
        counted = entries.group_by { |entry| entry[:offered] }
        taken = builtin_names.map(&:to_s)
        kept = []
        withheld = []

        counted.each do |offered, group|
          if group.size > 1 || taken.include?(offered)
            reason = if taken.include?(offered)
              "#{offered} is already a built-in tool"
            else
              "the tools #{group.map { |entry| entry[:published] }.sort.join(", ")} all become #{offered}"
            end
            group.each do |entry|
              withheld << { name: entry[:published], server: entry[:definition].name, reason: reason }
            end
          else
            kept << group.first
          end
        end

        [ kept, withheld ]
      end
    end
  end
end
