# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../scripts/change_boot_lock"

# Two gates on one machine must never hold the same boot port at once.
class ChangeBootLockTest < Minitest::Test
  Boot = Struct.new(:health_url, :target_url)

  def test_port_prefers_the_health_url_then_the_target_url
    assert_equal 5173, ChangeBootLock.port(Boot.new("http://localhost:5173/", "http://host.docker.internal:9999"))
    assert_equal 8080, ChangeBootLock.port(Boot.new("", "http://host.docker.internal:8080"))
    assert_nil ChangeBootLock.port(Boot.new("", ""))
  end

  def test_two_gates_never_hold_the_same_port_at_once
    Dir.mktmpdir do |dir|
      events = Queue.new
      gates = Array.new(2) do |i|
        Thread.new do
          ChangeBootLock.hold(5173, wait: 10, dir: dir) do
            events << [ :in, i ]
            sleep 0.3
            events << [ :out, i ]
          end
        end
      end
      gates.each(&:join)
      log = Array.new(4) { events.pop }

      assert_equal %i[in out in out], log.map(&:first), "overlapping holds: #{log.inspect}"
    end
  end

  def test_a_held_port_times_out_after_the_bounded_wait
    Dir.mktmpdir do |dir|
      ChangeBootLock.hold(5173, wait: 5, dir: dir) do
        other = Thread.new { Thread.current.report_on_exception = false; ChangeBootLock.hold(5173, wait: 0, dir: dir) { flunk "second gate got the port" } }

        assert_raises(ChangeBootLock::Timeout) { other.value }
      end
    end
  end

  def test_different_ports_do_not_wait_on_each_other
    Dir.mktmpdir do |dir|
      ChangeBootLock.hold(5173, wait: 0, dir: dir) do
        assert_equal :ran, ChangeBootLock.hold(5174, wait: 0, dir: dir) { :ran }
      end
    end
  end
end
