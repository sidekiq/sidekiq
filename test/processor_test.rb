# frozen_string_literal: true

require_relative "helper"
require "sidekiq/fetch"
require "sidekiq/cli"
require "sidekiq/api"
require "sidekiq/processor"

TestProcessorException = Class.new(StandardError)
TEST_PROC_EXCEPTION = TestProcessorException.new("kerboom!")

class MockJob
  include Sidekiq::Job

  def perform(args)
    raise TEST_PROC_EXCEPTION if args.to_s == "boom"
    args.pop if args.is_a? Array
    $invokes += 1
  end
end

class MockIterableJob
  include Sidekiq::IterableJob

  def build_enumerator(cursor:)
    array_enumerator((1..10).to_a, cursor: cursor)
  end

  def each_iteration(_number)
    $invokes += 1
  end
end

class ExceptionRaisingMiddleware
  def initialize(raise_before_yield, raise_after_yield, skip)
    @raise_before_yield = raise_before_yield
    @raise_after_yield = raise_after_yield
    @skip = skip
  end

  def call(worker, item, queue)
    raise TEST_PROC_EXCEPTION if @raise_before_yield
    yield unless @skip
    raise TEST_PROC_EXCEPTION if @raise_after_yield
  end
end

class ArgsMutatingServerMiddleware
  def call(worker, item, queue)
    item["args"] = item["args"].map do |arg|
      arg.to_sym if arg.is_a?(String)
    end
    yield
  end
end

class ArgsMutatingClientMiddleware
  def call(worker, item, queue, redis_pool)
    item["args"] = item["args"].map do |arg|
      arg.to_s if arg.is_a?(Symbol)
    end
    yield
  end
end

class CustomJobLogger < Sidekiq::JobLogger
  def call(item, queue)
    $invokes += 1
    yield
  end
end

describe Sidekiq::Processor do
  before do
    $invokes = 0
    @config = reset!
    @config.thread_priority = 0
    @processor = ::Sidekiq::Processor.new(@config.default_capsule) { |*args| }
  end

  def work(msg, queue = "queue:default")
    Sidekiq::BasicFetch::UnitOfWork.new(queue, msg)
  end

  it "processes as expected" do
    msg = Sidekiq.dump_json({"class" => MockJob.to_s, "args" => ["myarg"]})
    @processor.send(:process, work(msg))
    assert_equal 1, $invokes
  end

  it "processes iterable job as expected" do
    msg = Sidekiq.dump_json({"class" => MockIterableJob.to_s})
    @processor.send(:process, work(msg))
    assert_equal 10, $invokes
  end

  it "executes a worker as expected" do
    worker = Minitest::Mock.new
    worker.expect(:perform, nil, [1, 2, 3])
    @processor.send(:execute_job, worker, [1, 2, 3])
  end

  it "re-raises exceptions after handling" do
    msg = Sidekiq.dump_json({"class" => MockJob.to_s, "args" => ["boom"]})
    re_raise = false

    begin
      @processor.send(:process, work(msg))
      flunk "Expected exception"
    rescue TestProcessorException
      re_raise = true
    end

    assert_equal 0, $invokes
    assert re_raise, "does not re-raise exceptions after handling"
  end

  it "does not modify original arguments" do
    msg = {"class" => MockJob.to_s, "args" => [["myarg"]]}
    msgstr = Sidekiq.dump_json(msg)
    @processor.send(:process, work(msgstr))
    assert_equal [["myarg"]], msg["args"]
  end

  describe "exception handling" do
    let(:errors) { [] }
    let(:error_handler) do
      proc do |exception, context, config|
        errors << {exception: exception, context: context, config: config}
      end
    end

    before do
      @config.error_handlers << error_handler
    end

    after do
      @config.error_handlers.pop
    end

    it "handles invalid JSON" do
      ds = Sidekiq::DeadSet.new
      ds.clear
      job_hash = {"class" => MockJob.to_s, "args" => ["boom"]}
      msg = Sidekiq.dump_json(job_hash)
      job = work(msg[0...-2])
      ds = Sidekiq::DeadSet.new
      assert_equal 0, ds.size
      begin
        @processor.instance_variable_set(:@job, job)
        @processor.send(:process, job)
      rescue JSON::ParserError
      end
      assert_equal 1, ds.size
    end

    it "handles exceptions raised by the job" do
      job_hash = {"class" => MockJob.to_s, "args" => ["boom"], "jid" => "123987123"}
      msg = Sidekiq.dump_json(job_hash)
      job = work(msg)
      begin
        @processor.instance_variable_set(:@job, job)
        @processor.send(:process, job)
      rescue TestProcessorException
      end
      assert_equal 1, errors.count
      assert_instance_of TestProcessorException, errors.first[:exception]
      assert_equal job_hash["jid"], errors.first[:context][:job]["jid"]
    end

    it "handles exceptions raised by the reloader" do
      job_hash = {"class" => MockJob.to_s, "args" => ["boom"]}
      msg = Sidekiq.dump_json(job_hash)
      @processor.instance_variable_set(:@reloader, proc { raise TEST_PROC_EXCEPTION })
      job = work(msg)
      begin
        @processor.instance_variable_set(:@job, job)
        @processor.send(:process, job)
      rescue TestProcessorException
      end
      assert_equal 1, errors.count
      assert_instance_of TestProcessorException, errors.first[:exception]
      assert_equal job_hash, errors.first[:context][:job]
    end

    it "handles exceptions raised during fetch" do
      fetch_stub = lambda { raise StandardError, "fetch exception" }
      # swallow logging because actually care about the added exception handler
      capture_logging(@config) do
        @processor.capsule.fetcher.stub(:retrieve_work, fetch_stub) do
          @processor.send(:process_one)
        end
      end

      assert_instance_of StandardError, errors.last[:exception]
    end
  end

  describe "acknowledgement" do
    let(:raise_before_yield) { false }
    let(:raise_after_yield) { false }
    let(:skip_job) { false }
    let(:worker_args) { ["myarg"] }
    let(:work) { Minitest::Mock.new }

    before do
      work.expect(:queue_name, "queue:default")
      work.expect(:job, Sidekiq.dump_json({"class" => MockJob.to_s, "args" => worker_args}))
      @config.server_middleware do |chain|
        chain.prepend ExceptionRaisingMiddleware, raise_before_yield, raise_after_yield, skip_job
      end
    end

    after do
      work.verify
    end

    describe "middleware throws an exception before processing the work" do
      let(:raise_before_yield) { true }

      it "acks the job" do
        work.expect(:acknowledge, nil)
        begin
          @processor.config.logger.level = Logger::ERROR
          @processor.send(:process, work)
          flunk "Expected #process to raise exception"
        rescue TestProcessorException
        end
      end
    end

    describe "middleware throws an exception after processing the work" do
      let(:raise_after_yield) { true }

      it "acks the job" do
        work.expect(:acknowledge, nil)
        begin
          @processor.config.logger.level = Logger::ERROR
          @processor.send(:process, work)
          flunk "Expected #process to raise exception"
        rescue TestProcessorException
        end
      end
    end

    describe "middleware decides to skip work" do
      let(:skip_job) { true }

      it "acks the job" do
        work.expect(:acknowledge, nil)
        @processor.send(:process, work)
      end
    end

    describe "worker raises an exception" do
      let(:worker_args) { ["boom"] }

      it "acks the job" do
        work.expect(:acknowledge, nil)
        begin
          @processor.config.logger.level = Logger::ERROR
          @processor.send(:process, work)
          flunk "Expected #process to raise exception"
        rescue TestProcessorException
        end
      end
    end

    describe "everything goes well" do
      it "acks the job" do
        work.expect(:acknowledge, nil)
        @processor.send(:process, work)
      end
    end
  end

  describe "retry" do
    before do
      @config.server_middleware do |chain|
        chain.prepend ArgsMutatingServerMiddleware
      end
      @config.client_middleware do |chain|
        chain.prepend ArgsMutatingClientMiddleware
      end
    end

    describe "middleware mutates the job args and then fails" do
      it "requeues with original arguments" do
        job_data = {"class" => MockJob.to_s, "args" => ["boom"]}

        retry_stub_called = false
        retry_stub = lambda { |worker, msg, queue, exception|
          retry_stub_called = true
          assert_equal "boom", msg["args"].first
        }

        @processor.instance_variable_get(:@retrier).stub(:process_retry, retry_stub) do
          msg = Sidekiq.dump_json(job_data)
          begin
            @processor.send(:process, work(msg))
            flunk "Expected exception"
          rescue TestProcessorException
          end
        end

        assert retry_stub_called
      end
    end
  end

  describe "custom job logger class" do
    before do
      @config[:job_logger] = CustomJobLogger
      @processor = ::Sidekiq::Processor.new(@config.default_capsule) { |pr, ex| }
    end

    it "is called instead default Sidekiq::JobLogger" do
      msg = Sidekiq.dump_json({"class" => MockJob.to_s, "args" => ["myarg"]})
      @processor.send(:process, work(msg))
      assert_equal 2, $invokes
    end
  end

  describe "stats" do
    before do
      @config.redis { |c| c.flushdb }
    end

    def successful_job
      msg = Sidekiq.dump_json({"class" => MockJob.to_s, "args" => ["myarg"]})
      @processor.send(:process, work(msg))
    end

    it "increments processed stat" do
      Sidekiq::Processor::PROCESSED.reset
      successful_job
      assert_equal 1, Sidekiq::Processor::PROCESSED.reset
    end

    it "increments the failure stat when the job raises" do
      Sidekiq::Processor::PROCESSED.reset
      Sidekiq::Processor::FAILURE.reset
      msg = Sidekiq.dump_json({"class" => MockJob.to_s, "args" => ["boom"], "retry" => 1})

      assert_raises TestProcessorException do
        @processor.send(:process, work(msg))
      end

      assert_equal 1, Sidekiq::Processor::FAILURE.reset
      assert_equal 1, Sidekiq::Processor::PROCESSED.reset
    end

    it "does not count an interrupted iterable job as a failure" do
      @config[:max_iteration_runtime] = 0
      @config.server_middleware do |chain|
        chain.add Sidekiq::Job::InterruptHandler
      end

      output = StringIO.new
      logger = Sidekiq::Logger.new(output, level: :info)
      logger.formatter = Sidekiq::Logger::Formatters::Pretty.new
      @config.logger = logger
      processor = ::Sidekiq::Processor.new(@config.default_capsule) { |*| }

      Sidekiq::Processor::PROCESSED.reset
      Sidekiq::Processor::FAILURE.reset
      msg = Sidekiq.dump_json({"class" => MockIterableJob.to_s, "args" => []})

      assert_raises Sidekiq::JobRetry::Skip do
        processor.send(:process, work(msg))
      end

      assert_equal 0, Sidekiq::Processor::FAILURE.reset
      assert_equal 1, Sidekiq::Processor::PROCESSED.reset
      refute_match(/fail/, output.string)
      assert_match(/start/, output.string)
      refute_match(/done/, output.string)
      assert_equal 1, @config.redis { |c| c.llen("queue:default") }
    end
  end

  describe "#run" do
    it "keeps the capsule redis pool visible inside fibers on the processor thread" do
      capsule = @config.capsule("custom") { |c| c.concurrency = 2 }
      expected_pool = capsule.redis_pool
      results = nil

      done = Queue.new
      processor = ::Sidekiq::Processor.new(capsule) { |*| done.push(true) }
      processor.define_singleton_method(:process_one) do
        results = Fiber.new { [Sidekiq.redis_pool, capsule.config.redis_pool] }.resume
        @done = true
      end

      processor.start
      done.pop
      processor.kill(true)

      assert_equal [expected_pool, expected_pool], results
    end
  end
end
