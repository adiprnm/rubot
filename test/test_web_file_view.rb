# frozen_string_literal: true

require "test_helper"
require "rubot"
require_relative "support/web_channel_support"

module Rubot
  module Web
    # The file a diff's path opens: what the route reads, what it refuses, and
    # how the dialog draws each kind of file.
    #
    # The refusals are the half worth testing twice: the name travels in a URL,
    # so a workspace that can be left through `../..` or a symlink is the whole
    # of this feature's risk.
    class TestWebFileView < Minitest::Test
      include WebChannelSupport

      PERSONAS = { "kanyaah" => { "name" => "Kanyaah" } }.freeze
      SID = "web_kanyaah"

      def setup
        super
        # The channel carries the reading, and the workspace is the test's own
        # directory: `file_view_locals` takes the root it should read under, so
        # the folder a conversation would have is not a thing this file needs.
        @channel = Rubot::Channels::Web.new(channel_config: {})
        @root = Dir.mktmpdir("rubot-web-file-view")
        @fixtures << @root
      end

      def write(name, text)
        path = File.join(@root, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, text)
        path
      end

      # A file somewhere else entirely: a second directory, so nothing about it
      # is reachable by a name relative to the workspace.
      def write_elsewhere(name, text)
        dir = Dir.mktmpdir("rubot-web-file-view-elsewhere")
        @fixtures << dir
        path = File.join(dir, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, text)
        path
      end

      def locals_for(asked)
        @channel.file_view_locals(@root, asked)
      end

      # A channel whose file policy is the one an install would have written
      # down. The config is attached after construction the way
      # `WebChannelSupport` attaches one: a channel built with an app_config
      # spins up a session pool, and a unit test about path policy has no use
      # for actors.
      def channel_with_policy(restrict:, allow_read_outside:)
        dir = Dir.mktmpdir("rubot-web-file-view-config")
        @fixtures << dir
        config = Rubot::Config.from_data(
          {
            "agents" => {
              "defaults" => {
                "workspace" => @root,
                "restrict_to_workspace" => restrict,
                "allow_read_outside_workspace" => allow_read_outside
              }
            }
          },
          config_path: File.join(dir, "config.yml")
        )
        channel = Rubot::Channels::Web.new(channel_config: {})
        channel.instance_variable_set(:@app_config, config)
        channel
      end

      # --- what each kind is drawn as -------------------------------------

      # A note is prose, and prose is what the reader came for: the dialog draws
      # it through the same markdown the conversation uses.
      def test_a_markdown_note_is_drawn_as_prose
        write("notes/hari.md", "# Halo\n\n**tebal** dan `kode`\n")

        locals = locals_for("notes/hari.md")

        assert_equal :markdown, locals[:kind]
        assert_includes locals[:body], "<h1>Halo</h1>"
        assert_includes locals[:body], "<strong>tebal</strong>"
        assert_equal 3, locals[:line_count]
      end

      # Source is drawn as source: the same one-line lexer the diff rows use, so
      # the file and the hunks that led the reader to it agree about colour.
      def test_a_source_file_is_drawn_as_highlighted_code
        write("lib/thing.rb", "def x\n  1\nend\n")

        locals = locals_for("lib/thing.rb")

        assert_equal :code, locals[:kind]
        assert_includes locals[:body], %(class="file-view-code")
        assert_includes locals[:body], %(<span class="tok-key">def</span>)
        assert_equal 3, locals[:line_count]
      end

      def test_an_empty_file_says_it_is_empty
        write("kosong.txt", "")

        assert_equal :empty, locals_for("kosong.txt")[:kind]
      end

      # A NUL byte is what makes a file not text. Drawing one as code would put
      # replacement characters and escape sequences where a file should be.
      def test_a_binary_file_is_not_read_as_text
        write("gambar.bin", "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")

        locals = locals_for("gambar.bin")

        assert_equal :binary, locals[:kind]
        assert_match(/\A\d+ B\z/, locals[:size_label])
      end

      # Past the limit a file is refused, not cut: a dialog that stopped partway
      # through a file with no way to see the rest reads as the end of the file.
      def test_a_file_past_the_limit_is_refused_with_its_size
        write("besar.txt", "x" * (FileView::MAX_BYTES + 10))

        locals = locals_for("besar.txt")

        assert_equal :too_large, locals[:kind]
        assert_equal "256 KB", locals[:size_label]
      end

      def test_a_file_within_the_limit_is_drawn
        write("pendek.txt", "a\nb\n")

        locals = locals_for("pendek.txt")

        assert_equal :code, locals[:kind]
        assert_equal 2, locals[:line_count]
      end

      # --- what it can reach ----------------------------------------------

      # A diff names the file it changed, and that file is not always under the
      # workspace: a loop works in its own worktree, a change can touch a
      # sibling repository, and a scratch file lands in `/tmp`. An absolute name
      # is taken as written, or those diffs would have a path nobody could open.
      def test_a_file_outside_the_workspace_opens_by_its_absolute_path
        outside = write_elsewhere("catatan.md", "# Dari luar\n")

        locals = locals_for(outside)

        assert_equal :markdown, locals[:kind]
        assert_includes locals[:body], "<h1>Dari luar</h1>"
        assert_equal outside, locals[:path]
      end

      # A relative name climbing out is the same case: the agent wrote what it
      # wrote, and `../` is a real place on disk.
      def test_a_relative_path_climbing_out_of_the_workspace_opens
        neighbour = File.join(File.dirname(@root), "#{File.basename(@root)}-tetangga.txt")
        File.write(neighbour, "isi tetangga\n")

        locals = locals_for("../#{File.basename(neighbour)}")

        assert_equal :code, locals[:kind]
        assert_includes locals[:body], "isi tetangga"
      end

      # A symlink is a name like any other: it is followed, and what opens is
      # the file it points at.
      def test_a_symlink_is_followed
        target = write_elsewhere("asli.md", "# Asli\n")
        File.symlink(target, File.join(@root, "link.md"))

        locals = locals_for("link.md")

        assert_equal :markdown, locals[:kind]
        assert_includes locals[:body], "<h1>Asli</h1>"
      end

      # A name that leads nowhere is the common case after a branch switch, and
      # it is a sentence rather than a 404 page.
      def test_a_name_that_leads_nowhere_says_so
        assert_equal :missing, locals_for("lib/gone.rb")[:kind]
        assert_equal :missing, locals_for("/tmp/#{Dir.mktmpdir("nope")}/gone.rb")[:kind]
      end

      # A file that exists and still will not open — a mode of 000, a socket, a
      # `/proc` entry — is a sentence too, not a 500 in a panel the reader is
      # already looking at.
      def test_a_file_that_cannot_be_read_says_so
        path = write("terkunci.txt", "isi\n")
        File.chmod(0o000, path)
        skip "root reads anything" if Process.uid.zero?

        assert_equal :unreadable, locals_for("terkunci.txt")[:kind]
      ensure
        File.chmod(0o600, path) if path && File.exist?(path)
      end

      # An absolute name needs no workspace at all. The route used to answer 404
      # whenever a conversation had no workspace, which made every outside file
      # unreachable again the moment the persona had none.
      def test_an_absolute_name_opens_with_no_workspace_to_start_from
        outside = write_elsewhere("catatan.md", "# Dari luar\n")

        locals = @channel.file_view_locals("", outside)

        assert_equal :markdown, locals[:kind]
        assert_includes locals[:body], "<h1>Dari luar</h1>"
      end

      # The diff's path is a door to a file, not a way around the rules for
      # reading one: an install that keeps reads inside the workspace gets the
      # same answer here.
      def test_a_channel_restricted_to_its_workspace_refuses_an_outside_file
        write("notes/hari.md", "# Halo\n")
        outside = write_elsewhere("catatan.md", "# Dari luar\n")
        channel = channel_with_policy(restrict: true, allow_read_outside: false)

        assert_equal :forbidden, channel.file_view_locals(@root, outside)[:kind]
        assert_equal :markdown, channel.file_view_locals(@root, "notes/hari.md")[:kind]
      end

      def test_a_channel_allowed_to_read_outside_opens_it
        outside = write_elsewhere("catatan.md", "# Dari luar\n")
        channel = channel_with_policy(restrict: true, allow_read_outside: true)

        assert_equal :markdown, channel.file_view_locals(@root, outside)[:kind]
      end

      # The guard's sensitive list holds whatever the settings say: a permissive
      # install is still not a way to read a private key through a diff.
      def test_a_sensitive_file_is_refused_even_when_permissive
        home = ENV.fetch("HOME")
        key = File.join(home, ".ssh", "id_rsa")
        FileUtils.mkdir_p(File.dirname(key))
        File.write(key, "-----BEGIN OPENSSH PRIVATE KEY-----\n")
        channel = channel_with_policy(restrict: false, allow_read_outside: true)

        assert_equal :forbidden, channel.file_view_locals(@root, key)[:kind]
      ensure
        FileUtils.rm_rf(File.join(home, ".ssh")) if home
      end

      def test_an_empty_name_is_refused
        assert_equal :missing, locals_for("")[:kind]
      end

      # --- the fragment and the way in ------------------------------------

      def test_the_dialog_fragment_draws_the_file_it_was_asked_for
        write("notes/hari.md", "# Halo\n")

        html = View.render("_file_view", **locals_for("notes/hari.md"))

        assert_includes html, "file-view-markdown"
        assert_includes html, "<h1>Halo</h1>"
        assert_includes html, "1 lines"
      end

      def test_the_route_refuses_a_conversation_it_does_not_know
        channel = channel_with_sessions(personas: PERSONAS)
        request = FakeRequest.new("/s/web_nobody/file", query: { "path" => "notes/hari.md" })
        response = FakeResponse.new

        channel.render_file(response, "web_nobody", request)

        assert_equal 404, response.status
      end

      # The path above the hunks is a door when the page can open one, and the
      # URL it carries names the conversation, the file and the token.
      def test_the_path_in_a_diff_opens_the_file
        html = Diff.render("a\n", "b\n", path: "lib/thing.rb", session_id: SID, token_query: "?token=t")

        assert_includes html, %(class="diff-path diff-path-open")
        assert_includes html, %(data-file-url="/s/#{SID}/file?path=lib%2Fthing.rb&amp;token=t")
        assert_includes html, %(data-file-path="lib/thing.rb")
      end

      # A diff drawn with no conversation behind it — a test, or a page that is
      # not a chat — keeps the label it always had instead of a dead door.
      def test_a_diff_without_a_session_keeps_the_path_as_a_label
        html = Diff.render("a\n", "b\n", path: "lib/thing.rb")

        assert_includes html, %(<div class="diff-path">lib/thing.rb</div>)
        refute_includes html, "data-file-url"
      end

      # A name with a space in it survives the trip through the query string.
      def test_a_path_with_a_space_is_escaped_for_the_url
        html = Diff.render("a\n", "b\n", path: "docs/Desain Final.md", session_id: SID)

        assert_includes html, "path=docs%2FDesain%20Final.md"
      end
    end
  end
end
