# frozen_string_literal: true

require 'cgi'
require 'fileutils'
require 'securerandom'
require 'tmpdir'

module SecretIntake
  # A local HTML file that meta-refreshes to the presigned page URL. The URL is
  # ~2.3 KB (mostly the STS token), which chat link detection truncates; a file
  # the user opens carries it whole. Created 0600 atomically in the session
  # scratchpad (CLAUDE_SCRATCHPAD) when set, else a private tmpdir, and removed
  # by #delete on every exit path.
  class RedirectFile
    def self.html(url)
      safe = CGI.escapeHTML(url)
      "<!doctype html>\n<html><head><meta charset=\"utf-8\">\n" \
        "<meta name=\"referrer\" content=\"no-referrer\">\n" \
        "<meta http-equiv=\"refresh\" content=\"0; url=#{safe}\"></head>\n" \
        "<body><a href=\"#{safe}\">Continue</a></body></html>\n"
    end

    def initialize(name:, env: ENV)
      @name, @env = name, env
    end

    def write(url)
      dir = scratchpad_dir || (@private_dir = Dir.mktmpdir('secret-intake-'))
      @path = create(dir, url)
    end

    def delete
      FileUtils.rm_f(@path) if @path
      FileUtils.remove_entry(@private_dir) if @private_dir && Dir.exist?(@private_dir)
      @path = @private_dir = nil
    end

    private

    def scratchpad_dir
      dir = @env['CLAUDE_SCRATCHPAD'].to_s
      dir if !dir.empty? && File.directory?(dir)
    end

    # Each invocation gets its own file (name plus a random suffix), created
    # O_EXCL with mode 0600: no world-readable window, and concurrent intakes
    # never share or delete each other's file. A name collision picks a new
    # suffix; no other file is ever touched.
    def create(dir, url)
      attempts = 0
      begin
        path = File.join(dir, "secret-intake-#{@name}-#{SecureRandom.hex(4)}.html")
        File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(self.class.html(url)) }
        path
      rescue Errno::EEXIST
        retry if (attempts += 1) < 5
        raise
      end
    end
  end
end
