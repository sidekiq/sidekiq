# frozen_string_literal: true

require_relative "helper"
require "sidekiq/launcher"

describe Sidekiq::Launcher do
  before do
    @config = reset!
    @config.default_capsule.concurrency = 3
    @config[:tag] = "myapp"
  end

  describe "memory collection" do
    it "works in any test environment" do
      kb = Sidekiq::Launcher::MEMORY_GRABBER.call($$)
      refute_nil kb
      assert kb > 0
    end

    it "reads memory for the requested pid, not the current process" do
      skip "Linux-only /proc memory grabber" unless RUBY_PLATFORM.match?(/linux/)
      # A non-existent pid must hit /proc/<pid>/status and fail, proving the
      # grabber honors its argument rather than always reading the current process.
      assert_raises(Errno::ENOENT) do
        Sidekiq::Launcher::MEMORY_GRABBER.call(999_999_999)
      end
    end

    it "reads memory for a process other than the current one" do
      kb = Sidekiq::Launcher::MEMORY_GRABBER.call(Process.ppid)
      assert_kind_of Integer, kb
      assert kb > 0
    end

    it "reports memory usage through #memory_usage" do
      launcher = Sidekiq::Launcher.new(@config)
      kb = launcher.send(:memory_usage, Process.pid)
      assert_kind_of Integer, kb
      assert kb > 0
    end
  end

  it "starts and stops" do
    l = Sidekiq::Launcher.new(@config)
    l.run(async_beat: false)
    l.stop
  end

  describe "heartbeat" do
    before do
      @launcher = Sidekiq::Launcher.new(@config)
      @id = @launcher.identity

      Sidekiq::Processor::WORK_STATE.set("a", {"b" => 1})

      @proctitle = $0
    end

    after do
      Sidekiq::Processor::WORK_STATE.clear
      $0 = @proctitle
    end

    it "stores process info in redis" do
      @launcher.send(:beat)

      assert_equal "sidekiq #{Sidekiq::VERSION} myapp [1 of 3 busy]", $0
      workers, concurrency, info, rtt = @config.redis { |c| c.hmget(@id, "busy", "concurrency", "info", "rtt_us") }

      assert_equal "1", workers
      assert_equal "3", concurrency
      refute_includes Sidekiq.load_json(info).keys, "concurrency"
      refute_nil rtt
      # The round trip depends on the machine: a busy CI runner can take several
      # milliseconds, so only check that a sane reading was stored.
      assert_operator rtt.to_i, :>, 0
      assert_operator rtt.to_i, :<, Sidekiq::Launcher::RTT_WARNING_LEVEL

      expires = @config.redis { |c| c.pttl(@id) }
      assert_in_delta 60000, expires, 500
    end

    it "fires start heartbeat event only once" do
      cnt = 0

      @config.on(:heartbeat) do
        cnt += 1
      end
      assert_equal 0, cnt
      @launcher.heartbeat
      assert_equal 1, cnt
      @launcher.heartbeat
      assert_equal 1, cnt
    end

    it "quiets" do
      @launcher.quiet
      @launcher.send(:beat)

      assert_equal "sidekiq #{Sidekiq::VERSION} myapp [1 of 3 busy] stopping", $0

      @launcher.send(:beat)
      info = @config.redis { |c| c.hmget(@id, "busy") }
      assert_equal ["1"], info

      expires = @config.redis { |c| c.pttl(@id) }
      assert_in_delta 60000, expires, 50
    end

    it "allows arbitrary proctitle extensions" do
      Sidekiq::Launcher::PROCTITLES << proc { "xyz" }
      @launcher.send(:beat)
      Sidekiq::Launcher::PROCTITLES.pop
      assert_equal "sidekiq #{Sidekiq::VERSION} myapp [1 of 3 busy] xyz", $0
    end
  end
end
