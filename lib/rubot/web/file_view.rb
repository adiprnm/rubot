# frozen_string_literal: true

require_relative "../safety_guard"
require_relative "format"
require_relative "highlight"

module Rubot
  module Web
    # The file a diff names, opened in the page.
    #
    # A diff says which lines moved; it does not say what is around them. A
    # reader who wants the rest of the file — where the helper came from, what
    # the method above looks like — had to leave the conversation for it. The
    # path above the hunks now asks for the file as it stands on disk and the
    # page draws it in a dialog.
    #
    # Read when pressed, not when drawn. A session keeps every edit it ever
    # made, so carrying the whole of each file in the page to draw a path would
    # be paid for by every reader, including the ones who never press it.
    #
    # The name is resolved, but not confined to the workspace: a relative path
    # (`lib/thing.rb`) is read from the conversation's workspace, which is what
    # the agent meant when it wrote it, and an absolute one is taken as written
    # — a diff can name a loop's worktree, another repository or a file in
    # `/tmp`, and those have to open too.
    #
    # What is *not* opened is up to the guard the agent's own reads already go
    # through (`SafetyGuard`): an install that keeps reading inside the
    # workspace gets the same answer here, and its sensitive list — SSH keys,
    # cloud credentials, `.env`, `/etc/shadow` — holds whatever the settings
    # say. A diff is a door to a file, not a way around the rules for reading
    # one.
    module FileView
      # Past this a file is not something anyone reads in a dialog, and reading
      # it would put the whole of it on the wire. A file over the line is
      # refused rather than cut: a dialog that stopped partway through a file
      # would read as the end of the file.
      MAX_BYTES = 256 * 1024
      MARKDOWN_EXTENSIONS = %w[.md .markdown .mdown .mkd .mdx].freeze

      private

      # The route: `/s/<sid>/file?path=...` → the fragment the dialog holds.
      #
      # A file that cannot be shown is still a fragment, with the reason in it:
      # the page swaps this into a panel the reader is already looking at, and
      # `not found` in plain text is not an answer to "show me this file".
      def render_file(res, sid, req)
        return not_found(res) unless owner_slug(sid)

        wanted = utf8(req.query["path"].to_s)
        # A relative name is read from the conversation's workspace, so with no
        # workspace there is nothing to read; an absolute name needs none.
        root = workspace_for_session(sid).to_s
        return not_found(res) if root.empty? && !wanted.start_with?("/")

        res["Content-Type"] = "text/html; charset=utf-8"
        res["Cache-Control"] = "no-store"
        res.body = View.render("_file_view", **file_view_locals(root, wanted))
      end

      # What the dialog is drawn from: the path as the reader named it, the kind
      # of thing it turned out to be, and the markup for its body.
      def file_view_locals(root, wanted)
        shown = wanted.to_s
        resolved = resolve_file(root, shown)
        return { path: shown, kind: :missing } if resolved == :missing
        return { path: shown, kind: :forbidden } unless read_allowed?(resolved, root)

        # A file can leave between the resolve and the read, or refuse the read
        # outright (a socket, a device, a `/proc` entry, a mode of 000). None of
        # that is worth a 500 in a panel the reader is already looking at.
        begin
          size = File.size(resolved)
          return { path: shown, kind: :too_large, size_label: human_size(size) } if size > MAX_BYTES

          raw = File.open(resolved, "rb") { |file| file.read(MAX_BYTES + 1) }.to_s
        rescue SystemCallError, IOError
          return { path: shown, kind: :unreadable }
        end
        # A file that grew between the check and the read is the same refusal.
        if raw.bytesize > MAX_BYTES
          return { path: shown, kind: :too_large, size_label: human_size(raw.bytesize) }
        end

        text = raw.dup.force_encoding(Encoding::UTF_8)
        # A NUL byte is what makes a file not text; invalid UTF-8 beyond that is
        # a file in some other encoding, which is also not something to guess at.
        if raw.include?("\0") || !text.valid_encoding?
          return { path: shown, kind: :binary, size_label: human_size(size) }
        end

        lines = text.split("\n", -1)
        lines.pop if lines.last == ""
        return { path: shown, kind: :empty, size_label: human_size(size) } if lines.empty?

        markdown = MARKDOWN_EXTENSIONS.include?(File.extname(resolved).downcase)
        {
          path: shown,
          kind: markdown ? :markdown : :code,
          size_label: human_size(size),
          line_count: lines.length,
          body: markdown ? Format.markdown(lines.join("\n")) : code_markup(lines, resolved)
        }
      end

      # Whether this channel may read the file at all: the same guard the
      # agent's own reads go through, with the same two settings. Without it a
      # diff would be a second door around `restrict_to_workspace`, and the
      # guard's sensitive list would mean nothing here.
      def read_allowed?(path, root)
        config = @app_config
        guard = SafetyGuard.new(
          workspace: root.to_s.empty? ? nil : root,
          restrict_to_workspace: config ? config.restrict_to_workspace : false,
          allow_read_outside: config ? config.allow_read_outside_workspace : false
        )
        guard.check_path(path, operation: :read)
        true
      rescue SafetyGuard::SecurityError
        false
      end

      # One <pre> of highlighted lines. The lexer is the diff's own, one line at
      # a time: a file drawn this way cannot disagree with the hunks that led
      # the reader here.
      def code_markup(lines, path)
        language = Highlight.language(path, lines.first)
        html = lines.map { |line| Highlight.line(line, language: language) }.join("\n")
        %(<pre class="file-view-code"><code>#{html}</code></pre>)
      end

      # The absolute path to read, or :missing when the name leads nowhere.
      #
      # A relative name is read from the workspace the turn was working in; an
      # absolute one is taken as written. `realpath` is what follows a symlink
      # and settles `..`, so the path that is read is the path the dialog was
      # asked for.
      def resolve_file(root, wanted)
        return :missing if wanted.strip.empty?
        return :missing if wanted.include?("\0")

        base = begin
          File.realpath(root.to_s)
        rescue SystemCallError, ArgumentError
          nil
        end

        candidate = if wanted.start_with?("/")
          wanted
        elsif base
          File.expand_path(wanted, base)
        else
          return :missing
        end

        real = begin
          File.realpath(candidate)
        rescue SystemCallError, ArgumentError
          nil
        end
        return :missing if real.nil?

        File.file?(real) ? real : :missing
      end

      # A size a reader can weigh: one decimal below ten, none above, because
      # "1.4 KB" and "1 KB" are different questions.
      def human_size(bytes)
        return "#{bytes} B" if bytes < 1024

        units = %w[KB MB GB TB]
        value = bytes.to_f / 1024
        unit = units.shift
        while value >= 1024 && !units.empty?
          value /= 1024
          unit = units.shift
        end
        "#{value < 10 ? format('%.1f', value) : value.round} #{unit}"
      end

      # Named so a test can drive them without `send`: the fragment is what this
      # route answers with, and the locals under it are the reading itself —
      # which path gets read, what kind of file it turned out to be, and how it
      # is drawn. The route is a seam for the same reason, since a refusal it
      # answers with has no other way to be seen. Everything else here stays
      # private, `resolve_file` included: what a reader can reach is a fact the
      # fragment shows, not a list of method names.
      public :render_file, :file_view_locals
    end
  end
end
