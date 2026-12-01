# frozen_string_literal: true

require "cgi"
require "json"
require "uri"

module Rubot
  module Web
    module Routes
      # The MCP servers this install borrows tools from (ticket 04): the page
      # that lists them, and the door that saves, tests, toggles and deletes
      # one.
      #
      # Its own page rather than a sixth panel of the install settings. A panel
      # lives inside the settings form, and HTML has no nested forms: a button
      # that acted on one row would have to post the whole settings page with
      # it, silently dropping whatever else was being edited. A page of its own
      # gives each row its own form and each save its own answer.
      module McpServers
        # What stands in for a value the form must not echo back. A field that
        # comes back carrying it keeps whatever is stored.
        MASK = "••••"

        def render_mcp_servers(res, req, draft: nil, result: nil)
          store = Rubot::Archive.current
          rows = mcp_rows(store)
          res["Content-Type"] = "text/html; charset=utf-8"
          res["Cache-Control"] = "no-store"
          res.body = View.render(
            "mcp_servers",
            rows: rows,
            editing: draft || mcp_editing_row(store, rows, req),
            result: result,
            saved: req.query["saved"].to_s == "1",
            error: req.query["error"].to_s,
            archived: !store.nil?,
            token_query: token_query,
            back_url: settings_url,
            asset_version: asset_version
          )
        end

        def save_mcp_server(res, req)
          store = Rubot::Archive.current
          return redirect_to(res, mcp_servers_url) unless store

          return mcp_test_only(store, req, res) if mcp_flag(req, "test")

          case mcp_field(req, "action")
          when "delete" then mcp_delete(store, req, res)
          when "toggle" then mcp_toggle(store, req, res)
          when "import" then import_mcp_servers(res, req)
          else mcp_save(store, req, res)
          end
        end

        private

        # --- reading ------------------------------------------------------

        def mcp_rows(store)
          return [] unless store.respond_to?(:mcp_server_rows)

          store.mcp_server_rows.map { |row| mcp_page_row(row) }
        end

        def mcp_editing_row(store, rows, req)
          name = mcp_field(req, "edit")
          return nil if name.empty?

          row = rows.find { |candidate| candidate[:name] == name }
          return row if row
          return nil unless store.respond_to?(:mcp_server_row)

          mcp_page_row(store.mcp_server_row(name))
        rescue StandardError
          nil
        end

        # One row as the page draws it. Values are masked here, at the edge:
        # nothing downstream can put a token in the HTML by accident.
        def mcp_page_row(row)
          return nil if row.nil?

          {
            name: row["name"].to_s,
            transport: (row["transport"] || "stdio").to_s,
            command: row["command"].to_s,
            args: Array(row["args"]),
            env: mcp_masked_map(row["env"]),
            url: row["url"].to_s,
            headers: mcp_masked_map(row["headers"]),
            trust: row["trust"] == true,
            personas: Array(row["personas"]),
            enabled: row["enabled"] != false,
            timeout: row["timeout"].to_i,
            catalog: Array(row["catalog"]),
            catalog_at: row["catalog_at"].to_s,
            test_status: row["test_status"].to_s,
            test_message: row["test_message"].to_s,
            tested_at: row["tested_at"].to_s,
            from_row: true
          }
        end

        # The page says which keys are set and never what they hold: a form that
        # echoes a secret is a secret in the page source, the browser history
        # and every screenshot (ADR 0019).
        def mcp_masked_map(map)
          (map || {}).to_h { |key, value| [ key.to_s, value.to_s.empty? ? "" : MASK ] }
        end

        def mcp_field(req, key)
          form(req, key).to_s.strip
        end

        # --- asking what would happen -------------------------------------

        # "Is this right?" without committing to it: the same test a save runs,
        # against the definition as typed. Nothing is stored and the form comes
        # back exactly as it was submitted, so a test never costs the reader the
        # work they were in the middle of.
        def mcp_test_only(store, req, res)
          name = mcp_field(req, "name").downcase
          name = mcp_name_from(req) if name.empty?
          existing = name.empty? ? nil : store.mcp_server_row(name)
          definition = mcp_definition_from(req, name.empty? ? "untitled" : name, existing)

          status, message, = mcp_test(store, definition)
          render_mcp_servers(res, req, draft: mcp_draft_from_req(req),
                                        result: { status: status, message: message })
        end

        # The form as it was submitted. Text fields come back verbatim, so a
        # value that arrived as the mask goes back as the mask and the next save
        # keeps whatever is stored.
        def mcp_draft_from_req(req)
          {
            name: mcp_field(req, "name"),
            transport: mcp_field(req, "transport"),
            command: mcp_field(req, "command"),
            args_text: form(req, "args").to_s,
            env_text: form(req, "env").to_s,
            url: mcp_field(req, "url"),
            headers_text: form(req, "headers").to_s,
            timeout: mcp_field(req, "timeout").to_i,
            personas_text: form(req, "personas").to_s,
            trust: mcp_flag(req, "trust"),
            enabled: mcp_flag(req, "enabled"),
            from_row: false
          }
        end

        # --- writing ------------------------------------------------------

        def mcp_save(store, req, res)
          name = mcp_field(req, "name").downcase
          name = mcp_name_from(req) if name.empty?
          return redirect_to(res, mcp_servers_url(error: "a server needs a name or an address")) if name.empty?

          existing = store.respond_to?(:mcp_server_row) ? store.mcp_server_row(name) : nil
          # A name that is already taken is refused, not overwritten: the form
          # for an existing row says it is editing, and only that form may
          # rewrite one.
          if existing && !mcp_flag(req, "editing")
            return redirect_to(res, mcp_servers_url(error: "an MCP server named #{name} already exists"))
          end

          mcp_apply(store, mcp_definition_from(req, name, existing), existing)
          redirect_to(res, mcp_servers_url(saved: true))
        rescue Rubot::Store::McpServers::DuplicateName
          redirect_to(res, mcp_servers_url(error: "an MCP server named #{name} already exists"))
        rescue StandardError => e
          warn "[mcp] save #{name}: #{e.class}: #{e.message}"
          redirect_to(res, mcp_servers_url(error: "#{e.class}: #{e.message}"))
        end

        # Test, store, record. One path, so a server pasted from another
        # harness is stored exactly like one typed into the form.
        #
        # Stored whether or not the test passed (ADR 0021): a half-finished
        # setup must not lose the work that was just done.
        def mcp_apply(store, definition, existing = nil)
          status, message, catalog = mcp_test(store, definition)
          stored = Rubot::Mcp::Definition.coerce(
            definition.to_h.merge(
              "catalog" => catalog || Array(existing && existing["catalog"]),
              "tested_at" => Time.now.utc.iso8601,
              "test_message" => message
            )
          )
          existing ? store.update_mcp_server(stored) : store.create_mcp_server(stored)
          store.record_mcp_test(definition.name, status: status, message: message, catalog: catalog)
          status
        end

        # What a name nobody typed becomes: the address's host, or the
        # command's own name. The common case then needs one field, not two.
        def mcp_name_from(req)
          url = mcp_field(req, "url")
          return mcp_host_name(url) unless url.empty?

          command = mcp_field(req, "command")
          return "" if command.empty?

          File.basename(command.split(/\s+/).first.to_s)
        end

        def mcp_host_name(url)
          host = URI.parse(url.to_s).host.to_s
          host = host.delete_prefix("www.")
          host.empty? ? "" : host.downcase
        rescue URI::InvalidURIError
          ""
        end

        # --- importing what another harness already has --------------------

        # A server copied from somewhere else: a bare URL, or the
        # `{"mcpServers": {...}}` block those tools keep in their config. Both
        # become definitions and take the same path a typed form does, so
        # nothing about an import is a second way to store a server.
        def import_mcp_servers(res, req)
          store = Rubot::Archive.current
          return redirect_to(res, mcp_servers_url) unless store

          text = form(req, "import").to_s.strip
          entries = mcp_import_entries(text)
          if entries.empty?
            return redirect_to(res, mcp_servers_url(error: "nothing recognizable was pasted: a URL or an mcpServers block"))
          end

          imported = 0
          skipped = []
          entries.each do |definition|
            if definition.name.empty? || store.mcp_server_row(definition.name)
              skipped << definition.name
              next
            end

            mcp_apply(store, definition)
            imported += 1
          rescue StandardError => e
            skipped << "#{definition.name} (#{e.message})"
          end

          if imported.zero?
            return redirect_to(res, mcp_servers_url(error: "nothing new to import: #{skipped.join(', ')}"))
          end

          redirect_to(res, mcp_servers_url(saved: true))
        end

        def mcp_import_entries(text)
          return [] if text.empty?

          parsed = begin
            JSON.parse(text)
          rescue JSON::ParserError
            nil
          end

          case parsed
          when String then [ mcp_entry_from_import(mcp_host_name(parsed), { "url" => parsed }) ]
          when Hash
            servers = parsed["mcpServers"] || parsed["mcp_servers"] || parsed
            servers = { "mcp" => servers } unless servers.values.all? { |value| value.is_a?(Hash) }
            servers.map { |name, spec| mcp_entry_from_import(name.to_s, spec) }
          else
            text.include?("://") ? [ mcp_entry_from_import(mcp_host_name(text), { "url" => text }) ] : []
          end
        end

        def mcp_entry_from_import(name, spec)
          spec = {} unless spec.is_a?(Hash)
          url = spec["url"].to_s.strip
          command = spec["command"].to_s.strip
          args = Array(spec["args"]).map(&:to_s)
          if args.empty? && command.include?(" ")
            # `command: "npx -y server"` is one string in some configs.
            parts = command.split(/\s+/)
            command = parts.shift.to_s
            args = parts
          end
          derived = url.empty? ? File.basename(command) : mcp_host_name(url)
          name = name.to_s.strip
          name = derived if name.empty? || name == "url" || name == "mcp"

          Rubot::Mcp::Definition.new(
            name: name.downcase,
            transport: url.empty? ? "stdio" : "http",
            command: url.empty? ? command : nil,
            args: args,
            env: spec["env"].is_a?(Hash) ? spec["env"] : {},
            url: url.empty? ? nil : url,
            headers: spec["headers"].is_a?(Hash) ? spec["headers"] : {}
          )
        end

        def mcp_delete(store, req, res)
          store.delete_mcp_server(mcp_field(req, "name"))
          redirect_to(res, mcp_servers_url(saved: true))
        end

        # Off without deleting: a server that is out of reach this month should
        # not cost the command line it took to set up.
        def mcp_toggle(store, req, res)
          name = mcp_field(req, "name")
          row = store.mcp_server_row(name)
          if row
            store.update_mcp_server(
              Rubot::Mcp::Definition.coerce(row.merge("enabled" => !row["enabled"]))
            )
          end
          redirect_to(res, mcp_servers_url(saved: true))
        end

        def mcp_definition_from(req, name, existing)
          transport = mcp_field(req, "transport")
          transport = "stdio" unless Rubot::Mcp::Definition::TRANSPORTS.include?(transport)
          timeout = mcp_field(req, "timeout").to_i
          stored = existing || {}

          Rubot::Mcp::Definition.new(
            name: name,
            transport: transport,
            command: mcp_field(req, "command"),
            args: mcp_field(req, "args").split("\n").map(&:strip).reject(&:empty?),
            env: mcp_lines(mcp_field(req, "env"), stored["env"], "="),
            url: mcp_field(req, "url"),
            headers: mcp_lines(mcp_field(req, "headers"), stored["headers"], ":"),
            trust: mcp_flag(req, "trust"),
            enabled: mcp_flag(req, "enabled"),
            personas: mcp_field(req, "personas").split(/[,\s]+/).reject(&:empty?),
            timeout: timeout.positive? ? timeout : Rubot::Mcp::Definition::DEFAULT_TIMEOUT
          )
        end

        # `KEY=value` or `Header: value`, one per line. A value that came back
        # as the mask keeps the stored one, which is what makes "never rendered
        # back" workable rather than a page that forgets a token on every save.
        def mcp_lines(text, stored, separator)
          (text || "").split("\n").filter_map do |line|
            key, _, value = line.partition(separator)
            key = key.to_s.strip
            next if key.empty?

            value = value.to_s.strip
            value = (stored || {})[key].to_s if value == MASK
            [ key, value ]
          end.to_h
        end

        def mcp_flag(req, key)
          %w[1 on true].include?(mcp_field(req, key))
        end

        # --- the save-time test -------------------------------------------

        # A real connection and a real `tools/list`, against the definition as
        # submitted. Its answer is recorded, never used to refuse the save.
        def mcp_test(store, definition)
          client = Rubot::Mcp::Client.connect(definition)
          catalog = client.tools
          client.close
          collisions = mcp_collisions(store, definition, catalog)
          return [ "failed", collisions.join("; "), nil ] unless collisions.empty?

          [ "ok", nil, catalog ]
        rescue Rubot::Mcp::Error => e
          [ "failed", e.message, nil ]
        rescue StandardError => e
          [ "failed", "#{e.class}: #{e.message}", nil ]
        end

        # A name already spoken for in this install — a built-in, or a tool
        # another server publishes — makes this definition untested rather than
        # silently shadowing the one that was there first (ADR 0020).
        #
        # A server that publishes two names which sanitize alike is *not* a
        # failed save: that collision is resolved when the catalog is offered
        # (both are withheld, with a reason), so it must not cost the definition
        # its tested state.
        def mcp_collisions(store, definition, catalog)
          builtin = Rubot::Tools::Registry.new(tools: []).names
          elsewhere = {}
          store.mcp_server_rows.each do |row|
            next if row["name"] == definition.name

            Array(row["catalog"]).each do |tool|
              elsewhere[Rubot::Mcp::Naming.offered_name(row["name"], tool["name"])] = row["name"]
            end
          end

          catalog.filter_map do |tool|
            offered = Rubot::Mcp::Naming.offered_name(definition.name, tool["name"])
            if builtin.include?(offered)
              "#{offered} is already a built-in tool"
            elsif elsewhere.key?(offered)
              "#{offered} is already offered by the #{elsewhere[offered]} server"
            end
          end
        end

        # --- urls ---------------------------------------------------------

        def mcp_servers_url(saved: false, error: nil)
          query = []
          query << "saved=1" if saved
          query << "error=#{CGI.escape(error.to_s)}" unless error.to_s.empty?
          query << "token=#{CGI.escape(@token)}" if @token
          query.empty? ? "/settings/mcp" : "/settings/mcp?#{query.join("&")}"
        end
      end
    end
  end
end
