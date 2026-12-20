# frozen_string_literal: true

require_relative "helper"
require "sidekiq/manager"

describe Sidekiq::Manager do
  before do
    @config = reset!
    @cap = @config.default_capsule
  end

  def new_manager
    Sidekiq::Manager.new(@cap)
  end

  it "creates N processor instances" do
    mgr = new_manager
    assert_equal @cap.concurrency, mgr.workers.size
  end

  it "shuts down the system" do
    mgr = new_manager
    mgr.start
    mgr.stop(::Process.clock_gettime(::Process::CLOCK_MONOTONIC))
  end

  it "throws away dead processors" do
    mgr = new_manager
    init_size = mgr.workers.size
    processor = mgr.workers.first
    mgr.quiet
    mgr.processor_result(processor, "ignored")

    assert_equal init_size - 1, mgr.workers.size
    refute mgr.workers.include?(processor)
  end

  it "does not replace a dead processor when target count is lower than current worker count" do
    mgr = new_manager
    init_size = mgr.workers.size
    processor = mgr.workers.first

    mgr.instance_variable_set(:@count, init_size - 1)
    mgr.processor_result(processor, "ignored")

    assert_equal init_size - 1, mgr.workers.size
    refute mgr.workers.include?(processor)
  end

  it "terminates a replacement processor spawned concurrently with quiet" do
    @cap.concurrency = 1
    mgr = new_manager
    dead = mgr.workers.first

    entered = Queue.new
    release = Queue.new
    replacement = nil
    orig_new = Sidekiq::Processor.method(:new)

    Sidekiq::Processor.stub(:new, ->(*args, &blk) {
      replacement = orig_new.call(*args, &blk)
      replacement.define_singleton_method(:start) { nil }
      entered << true
      release.pop
      replacement
    }) do
      pr_thread = Thread.new { mgr.processor_result(dead, RuntimeError.new("boom")) }
      entered.pop

      quiet_thread = Thread.new { mgr.quiet }
      quiet_thread.join(0.05)
      release << true

      pr_thread.join
      quiet_thread.join
    end

    assert_predicate mgr, :stopped?
    assert_equal 1, mgr.workers.size
    assert_predicate replacement, :stopping?
  end
end
