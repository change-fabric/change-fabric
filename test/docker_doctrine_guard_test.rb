# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"

require_relative "../scripts/docker_doctrine_guard"
require_relative "support/autopilot_stub"

class DockerDoctrineGuardTest < Minitest::Test
  include AutopilotStub
  def setup
    @prev = ENV.delete("CF_ALLOW_HOSTDAEMON")
  end

  def teardown
    # Restore exactly, deleting when it was unset: a test here sets it to "1",
    # and leaving that behind turns off the doctrine check for every later test.
    @prev ? ENV["CF_ALLOW_HOSTDAEMON"] = @prev : ENV.delete("CF_ALLOW_HOSTDAEMON")
  end

  def guard(tool_name, tool_input)
    io = StringIO.new
    DockerDoctrineGuard.new("tool_name" => tool_name, "tool_input" => tool_input).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string)["hookSpecificOutput"]
  end

  def decision(command)
    guard("Bash", "command" => command)&.dig("permissionDecision")
  end

  def test_denies_brew_services_for_a_proxy
    assert_equal "deny", decision("brew services start caddy")
  end

  def test_denies_brew_install_for_a_datastore
    assert_equal "deny", decision("brew install postgresql@16")
  end

  def test_denies_a_bare_daemon_binary
    assert_equal "deny", decision("redis-server --port 6380 &")
  end

  def test_denies_caddy_run
    assert_equal "deny", decision("caddy run --config /opt/homebrew/etc/Caddyfile")
  end

  def test_allows_unrelated_brew_install
    assert_nil decision("brew install jq")
  end

  def test_allows_brew_services_list
    assert_nil decision("brew services list")
  end

  def test_allows_listing_a_service_in_a_downstream_pipe
    # The service name sits past a pipe, in a command that does not start a daemon.
    assert_nil decision("brew services list | grep caddy")
  end

  def test_allows_a_dockerized_service
    assert_nil decision("docker run -d --name caddy caddy:2")
  end

  def test_allows_a_commit_message_that_mentions_the_daemons
    # A service name inside an argument or quoted prose is a mention, not a run.
    assert_nil decision(%q(git commit -m "guard denies brew install caddy and redis-server"))
  end

  def test_allows_grep_for_a_daemon_binary
    assert_nil decision("grep -rn redis-server scripts/")
  end

  def test_denies_after_a_shell_separator
    assert_equal "deny", decision("cd /tmp && brew services start nginx")
  end

  def test_denies_behind_sudo
    assert_equal "deny", decision("sudo redis-server /etc/redis.conf")
  end

  def test_ignores_non_bash_tools
    assert_nil guard("Write", "content" => "brew services start caddy")
  end

  def test_escape_hatch_bypasses
    ENV["CF_ALLOW_HOSTDAEMON"] = "1"
    assert_nil decision("brew services start caddy")
  end

  def test_deny_reason_names_the_offender_and_the_fix
    reason = guard("Bash", "command" => "brew install redis")&.dig("permissionDecisionReason")
    assert_includes reason, "brew install redis"
    assert_includes reason, "Docker container"
    assert_includes reason, "CF_ALLOW_HOSTDAEMON=1"
  end

  # What the guard decides, without the autopilot lookup every deny makes.
  def verdict(command) = DockerDoctrineGuard.match(command) && "deny"

  INTERVAL = "<key>StartInterval</key><integer>300</integer>"
  KEEP_ALIVE = "<key>KeepAlive</key><true/>"
  SCAN = %w[/opt/homebrew/opt/ruby/bin/ruby /home/example/scan.rb].freeze

  def plist(keys, program = SCAN)
    args = program.map { |arg| "<string>#{arg}</string>" }.join
    "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>org.example.job</string>" \
      "<key>ProgramArguments</key><array>#{args}</array>#{keys}</dict></plist>"
  end

  # The same plist named by path and written inline must get the same answer.
  def plist_decision(text)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "job.plist")
      inline = verdict("cat > #{path} <<'X'\n#{text}\nX\nlaunchctl bootstrap gui/501 #{path}")
      File.write(path, text)
      named = [ "launchctl load -w #{path}", "launchctl bootstrap gui/501 '#{path}'" ].map { |command| verdict(command) }
      assert_equal [ inline ], named.uniq, text
      inline
    end
  end

  CALENDAR = "<key>StartCalendarInterval</key><array><dict><key>Minute</key><integer>0</integer></dict></array>"

  def test_allows_a_scheduled_job_that_runs_and_exits
    [ INTERVAL, CALENDAR, CALENDAR.gsub(%r{</?array>}, ""), INTERVAL + CALENDAR, "#{CALENDAR}<key>RunAtLoad</key><false/>" ].each do |keys|
      assert_nil plist_decision(plist(keys)), keys
    end
    assert_nil verdict("launchctl bootstrap gui/501 #{File.expand_path('fixtures/triage/scheduler/mini.plist', __dir__)}")
  end

  def test_denies_every_other_launch_shape
    { "KeepAlive only" => KEEP_ALIVE, "both" => INTERVAL + KEEP_ALIVE, "neither" => "",
      "KeepAlive false" => "#{INTERVAL}<key>KeepAlive</key><false/>",
      "KeepAlive dict" => "#{INTERVAL}<key>KeepAlive</key><dict><key>Crashed</key><true/></dict>",
      "calendar and KeepAlive" => CALENDAR + KEEP_ALIVE, "RunAtLoad only" => "<key>RunAtLoad</key><true/>",
      "RunAtLoad false only" => "<key>RunAtLoad</key><false/>", "RunAtLoad with a schedule" => "#{INTERVAL}<key>RunAtLoad</key><true/>",
      "WatchPaths" => "#{INTERVAL}<key>WatchPaths</key><array/>" }.each do |name, keys|
      assert_equal "deny", plist_decision(plist(keys)), name
    end
  end

  def test_denies_a_scheduled_job_that_runs_a_server
    [ %w[postgres], %w[redis-server], %w[nginx], %w[caddy run], %w[/opt/homebrew/bin/redis-server --port 6380],
      %w[/usr/bin/env caddy run], %w[/opt/homebrew/opt/postgresql@16/bin/postgres -D /data],
      [ "/bin/sh", "-c", "exec /usr/local/bin/nginx -g x" ], [ "/bin/zsh", "-lc", "cd /srv;postgres" ] ].each do |program|
      [ INTERVAL, CALENDAR ].each { |keys| assert_equal "deny", plist_decision(plist(keys, program)), program.join(" ") }
    end
  end

  def test_denies_a_plist_that_does_not_parse
    whole = plist(INTERVAL)
    [ whole.delete_suffix("</dict></plist>"), whole.sub("</array>", ""), "<plist version=\"1.0\"></plist>" ].each do |text|
      assert_equal "deny", plist_decision(text), text
    end
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, "b.plist"), "bplist00\xD1".b)
      assert_equal "deny", verdict("launchctl load #{dir}/b.plist")
    end
  end

  def test_a_good_plist_does_not_cover_a_bad_one_in_the_same_command
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.plist"), plist(INTERVAL))
      File.write(File.join(dir, "b.plist"), plist(KEEP_ALIVE))
      assert_equal "deny", verdict("launchctl load #{dir}/a.plist && launchctl load #{dir}/b.plist")
      assert_equal "deny", verdict("launchctl load #{dir}/a.plist #{dir}/b.plist")
    end
  end

  # A folder with good.plist, a scheduled job, and bad.plist, a kept-alive one.
  def with_jobs
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "good.plist"), plist(INTERVAL))
      File.write(File.join(dir, "bad.plist"), plist(INTERVAL + KEEP_ALIVE))
      yield dir
    end
  end

  def test_denies_a_load_whose_plist_it_cannot_resolve_and_read
    with_jobs do |dir|
      File.write("#{dir}/bad.conf", plist(KEEP_ALIVE))
      { "no extension" => "launchctl load #{dir}/bad.conf", "directory" => "launchctl load #{dir}", "missing" => "launchctl load #{dir}/none.plist",
        "variable" => "P=#{dir}/bad.plist; launchctl load $P", "glob" => "launchctl load #{dir}/*.plist", "no path" => "launchctl bootstrap gui/501",
        "substitution" => "launchctl load $(ls #{dir}/bad.plist)", "cd" => "cd #{dir} && launchctl load bad.plist",
        "cp" => "cp #{dir}/bad.plist #{dir}/good.plist && launchctl load #{dir}/good.plist", "full path" => "/bin/launchctl load #{dir}/bad.plist",
        "sudo flags" => "sudo -n /bin/launchctl load #{dir}/bad.plist", "assignment" => "A=1 launchctl load #{dir}/bad.plist",
        "second line" => "launchctl load #{dir}/good.plist\nlaunchctl load #{dir}/bad.plist",
        "shell heredoc" => "bash <<'X'\nlaunchctl load #{dir}/bad.plist\nX",
        "edited" => "plutil -replace Label -string y #{dir}/good.plist; launchctl load #{dir}/good.plist",
        "overwritten" => "cat #{dir}/bad.plist > #{dir}/good.plist; launchctl load #{dir}/good.plist",
        "heredoc then edit" => "cat > #{dir}/n.plist <<'X'\n#{plist(INTERVAL)}\nX\nsed -i '' s/a/b/ #{dir}/n.plist\nlaunchctl load #{dir}/n.plist" }.each do |name, command|
        assert_equal "deny", verdict(command), name
      end
    end
  end

  def test_allows_a_readable_scheduled_job_however_it_is_loaded
    with_jobs do |dir|
      [ "launchctl unload #{dir}/good.plist; launchctl load -w #{dir}/good.plist 2>/dev/null", "/bin/launchctl load #{dir}/good.plist",
        "plutil -lint #{dir}/good.plist && launchctl bootstrap gui/$(id -u) #{dir}/good.plist",
        "launchctl bootstrap \"gui/$UID\" '#{dir}/good.plist' 2>&1",
        "cat > #{dir}/n.plist <<'X'\n#{plist(INTERVAL)}\nX\nplutil -lint #{dir}/n.plist && launchctl load #{dir}/n.plist",
        "git commit -m 'notes\nlaunchctl load x.plist\n'", "cat > notes.md <<'X'\nlaunchctl load x.plist\nX",
        "launchctl list" ].each { |command| assert_nil verdict(command), command }
    end
  end

  def test_a_relative_plist_is_read_from_the_sessions_directory
    with_jobs do |dir|
      { "good" => false, "bad" => true }.each do |name, denied|
        io = StringIO.new
        DockerDoctrineGuard.new("tool_name" => "Bash", "cwd" => dir, "tool_input" => { "command" => "launchctl load #{name}.plist" }).emit(io)
        assert_equal denied, !io.string.empty?, name
      end
    end
  end

  # Without plutil (not macOS) a binary plist cannot be read, so it is denied.
  def test_a_binary_plist_is_converted_and_judged_like_any_other
    with_jobs do |dir|
      mac = system("command -v plutil >/dev/null 2>&1")
      %w[good bad].each do |name|
        mac ? system("plutil", "-convert", "binary1", "#{dir}/#{name}.plist", exception: true) : File.binwrite("#{dir}/#{name}.plist", "bplist00")
      end
      mac ? assert_nil(verdict("launchctl load #{dir}/good.plist")) : assert_equal("deny", verdict("launchctl load #{dir}/good.plist"))
      assert_equal "deny", verdict("launchctl load #{dir}/bad.plist")
    end
  end

  def test_harmless_job_keys_are_allowed
    keys = "<key>WorkingDirectory</key><string>/tmp</string><key>ProcessType</key><string>Background</string><key>Nice</key><integer>5</integer>" \
           "<key>LowPriorityIO</key><true/><key>StandardOutPath</key><string>/tmp/o</string><key>Umask</key><integer>63</integer>"
    assert_nil plist_decision(plist(INTERVAL + keys))
  end

  def env(name, value) = "<key>EnvironmentVariables</key><dict><key>#{name}</key><string>#{value}</string></dict>"

  def test_a_server_name_that_is_not_a_program_is_allowed
    [ %w[pg_dump -d postgres], %w[/usr/bin/env PGDATABASE=postgres pg_dump postgres], [ "/bin/sh", "-c", "pg_dump -d postgres | gzip" ],
      [ "/bin/sh", "-c", "$HOME/bin/backup nginx" ], %w[python3 -m json.tool x] ].each do |program|
      assert_nil plist_decision(plist(INTERVAL + env("HOME", "/home/example"), program)), program.join(" ")
    end
  end

  def test_a_server_is_found_wherever_a_program_runs
    [ [ "/bin/sh", "-c", "exec $C" ], [ "/bin/sh", "-c", "${C} --port 1" ], [ "/bin/sh", "-c", "$UNSET x" ],
      [ "/bin/sh", "-c", "if true; then redis-server; fi" ], [ "/bin/sh", "-c", "(redis-server)" ], %w[/usr/bin/env -u X A=1 redis-server],
      %w[/usr/bin/nice -n 5 nginx], %w[python3 -m http.server], %w[/usr/bin/python3 -u -m http.server 80],
      [ "/bin/sh", "-c", "cd /srv && python3 -m http.server" ], %w[php -S localhost:80], %w[ruby -run -e httpd .],
      %w[brew services start caddy] ].each do |program|
      assert_equal "deny", plist_decision(plist(INTERVAL + env("C", "redis-server"), program)), program.join(" ")
    end
  end

  def test_big_commands_are_judged_quickly
    { "unclosed heredocs" => "cat <<A x\n" * 8000, "accented" => "echo '#{"\u00e9" * 180_000}'\n", "blank lines" => "\n" * 80_000,
      "separators" => "a;" * 40_000, "closed heredocs" => "cat <<A\nx\nA\n" * 8000, "backticks" => "`" * 80_001, "substitutions" => "$(" * 40_000,
      "quotes" => "'launchctl load " * 8000 }.each do |name, text|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      verdict("#{text}\nlaunchctl list")
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5, name
    end
  end

  def test_a_load_in_a_command_too_long_to_check_is_denied
    long = "echo #{'a' * DockerDoctrineGuard::MAX_CHARS}\n"
    assert_includes DockerDoctrineGuard.match("#{long}launchctl load x.plist"), "too long"
    assert_nil verdict("#{long}launchctl list")
  end

  def test_input_that_breaks_the_reader_never_allows_a_load
    with_jobs do |dir|
      [ "launchctl load ~nosuchuser/x.plist", "launchctl load #{dir}/a\u0000.plist", "echo \xFF; launchctl load #{dir}/bad.plist",
        "launchctl load '#{dir}/bad.plist" ].each { |command| assert_equal "deny", verdict(command), command.inspect }
    end
    assert_equal "deny", decision("launchctl load ~nosuchuser/x.plist")
  end

  def test_loads_inside_shell_strings_are_judged
    with_jobs do |dir|
      wraps = [ "bash -c '%s'", "zsh -lc '%s'", "eval '%s'", "eval %s", "sudo sh -c \"%s\"", "bash -c \"zsh -c '%s'\"", "cat <<X | bash\n%s\nX" ]
      wraps.each do |wrap|
        assert_equal "deny", verdict(wrap % "launchctl load #{dir}/bad.plist"), wrap
        assert_nil verdict(wrap % "launchctl load #{dir}/good.plist"), wrap
      end
      [ "find #{dir} -name '*.plist' -exec launchctl load {} \\;", "launchctl submit -l x -- /usr/bin/true",
        "cat > #{dir}/good.plist <<'X'\n#{plist(KEEP_ALIVE.sub('KeepAlive', 'WatchPaths'))}\nX\nbash -c 'launchctl load #{dir}/good.plist'" ].each do |command|
        assert_equal "deny", verdict(command), command
      end
    end
  end

  def test_a_quoted_or_continued_verb_is_still_a_load
    with_jobs do |dir|
      [ "launchctl \"load\" %s", "launchctl 'load' -w %s", "launchctl \\\nload %s", "launchctl \\\n  \\\n  load %s", "launchctl\\\n load %s",
        "'launchctl' \"bootstrap\" gui/501 %s" ].each do |form|
        assert_equal "deny", verdict(form % "#{dir}/bad.plist"), form
        assert_nil verdict(form % "#{dir}/good.plist"), form
      end
      assert_equal "deny", verdict("# note \\\nlaunchctl load #{dir}/bad.plist")
    end
  end

  def test_a_heredoc_that_writes_a_script_is_not_a_load
    [ "cat > install.sh <<'X'\nlaunchctl load \"$PLIST\"\nX", "tee bin/zsh.md <<X\nlaunchctl load x.plist\nX",
      "bash build.sh; cat > a <<X\nlaunchctl load x.plist\nX" ].each { |command| assert_nil verdict(command), command }
  end

  def test_an_autopilot_naming_host_daemon_allows_and_logs
    with_autopilot do |calls|
      assert_nil decision("brew services start caddy")
      assert_equal [ "host_daemon", "brew services start caddy" ], [ calls.first.first, calls.first.last[:detail] ]
    end
    assert_equal "deny", decision("brew services start caddy")
  end

  def test_no_autopilot_means_deny
    with_autopilot(nil) { assert_equal "deny", decision("brew install redis") }
  end
end
