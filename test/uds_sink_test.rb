# frozen_string_literal: true

require "open3"
require "test_helper"
require "open3"
require "timeout"

module UdsTestHelper
  MAX_READ_BYTES = 64 * 1024
  private_constant :MAX_READ_BYTES

  private

  def create_socket_file
    tmpdir = Dir.mktmpdir
    socket_path = File.join(tmpdir, "sockets", "statsd.sock")
    FileUtils.mkdir_p(File.dirname(socket_path))

    socket_path
  end

  def create_receiver(socket_path)
    FileUtils.rm_f(socket_path)
    receiver = Socket.new(Socket::AF_UNIX, Socket::SOCK_DGRAM)
    receiver.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
    receiver.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, (2 * MAX_READ_BYTES).to_i)
    receiver.bind(Socket.pack_sockaddr_un(socket_path))

    receiver
  end

  def build_sink(socket_path)
    connection = StatsD::Instrument::UdsConnection.new(socket_path)
    @sink_class.new(connection)
  end

  def sink
    @sink ||= build_sink(@socket_path)
  end

  def read_datagrams(count, timeout: ENV["CI"] ? 5 : 1)
    datagrams = []
    count.times do
      if @receiver.wait_readable(timeout)

        datagrams += @receiver.recvfrom(MAX_READ_BYTES).first.lines(chomp: true)
        break if datagrams.size >= count
      else
        break
      end
    end

    datagrams
  end
end

class UdsSinkTest < Minitest::Test
  include UdsTestHelper

  def setup
    @sink_class = StatsD::Instrument::Sink
    @socket_path = create_socket_file
    skip_on_jruby

    @receiver = create_receiver(@socket_path)
  end

  def teardown
    return if RUBY_PLATFORM == "java"

    @receiver.close
    FileUtils.rm_f(@socket_path)
  end

  def test_send_metric_with_tags
    metric = "test.metric"
    value = 42
    tags = { region: "us-west", environment: "production" }
    sink << "#{metric}:#{value}|c|##{"region:#{tags[:region]},environment:#{tags[:environment]}"}"
    # Assert that the metric with tags was sent successfully

    datagrams = read_datagrams(1)
    assert_equal("test.metric:42|c|#region:us-west,environment:production".b, datagrams.first)
  end

  def test_send_metric_with_sample_rate
    metric = "test.metric"
    value = 42
    sample_rate = 0.5
    sink << "#{metric}:#{value}|c|@#{sample_rate}"
    datagrams = read_datagrams(1)
    assert_equal("test.metric:42|c|@0.5".b, datagrams.first)
  end

  def test_socket_pressure_drops_without_reconnecting_and_recovers
    connection = sink.connection
    socket = connection.send(:socket)
    socket.expects(:sendmsg_nonblock).returns(:wait_writable).then.raises(Errno::ENOBUFS).twice
    socket.expects(:wait_writable).never
    sink << "full:1|c"
    sink << "full:2|c"

    assert_equal(2, connection.socket_drops)
    assert_same(socket, connection.send(:socket))
    socket.unstub(:sendmsg_nonblock)
    sink << "healthy:1|c"
    assert_equal(["healthy:1|c"], read_datagrams(1))
  end

  def test_bounded_send_drops_once_if_wait_times_out
    connection = sink.connection
    socket = connection.send(:socket)
    socket.expects(:sendmsg_nonblock).returns(:wait_writable).once
    socket.expects(:wait_writable).with(0.025).returns(nil).once

    connection.send_datagram("timeout:1|c", wait_for_writable: true)

    assert_equal(1, connection.socket_drops)
  end

  def test_bounded_send_drops_once_if_retry_still_hits_pressure
    connection = sink.connection
    socket = connection.send(:socket)
    socket.expects(:sendmsg_nonblock).raises(Errno::ENOBUFS).then.returns(:wait_writable).twice
    socket.expects(:wait_writable).with(0.025).returns(socket).once

    connection.send_datagram("still_full:1|c", wait_for_writable: true)

    assert_equal(1, connection.socket_drops)
  end

  def test_socket_setup_enobufs_is_retried_without_counting_a_drop
    socket = Socket.new(Socket::AF_UNIX, Socket::SOCK_DGRAM)
    Socket.expects(:new).with(Socket::AF_UNIX, Socket::SOCK_DGRAM).raises(Errno::ENOBUFS).then.returns(socket).twice

    sink << "retried:1|c"

    assert_equal(["retried:1|c"], read_datagrams(1))
    assert_equal(0, sink.connection.socket_drops)
  end

  def test_flush_with_empty_batch
    sink.flush
    datagrams = read_datagrams(1, timeout: 0.1)
    assert_empty(datagrams)
  end
end

class BatchedUdsSinkTest < Minitest::Test
  include UdsTestHelper

  def setup
    @socket_path = create_socket_file
    @sink_class = StatsD::Instrument::BatchedSink
    @sinks = []

    skip_on_jruby

    @receiver = create_receiver(@socket_path)
  end

  def teardown
    return if RUBY_PLATFORM == "java"

    @receiver.close
    FileUtils.remove_entry(@socket_path)
    @sinks.each(&:shutdown)
  end

  def test_construct_from_addr
    batched_sink = StatsD::Instrument::BatchedSink.for_addr(@socket_path)
    assert_instance_of(StatsD::Instrument::BatchedSink, batched_sink)
    assert_instance_of(StatsD::Instrument::UdsConnection, batched_sink.connection)
  end

  def test_send_metric_with_tags
    metric = "test.metric"
    value = 42
    tags = { region: "us-west", environment: "production" }
    sink << "#{metric}:#{value}|c|##{"region:#{tags[:region]},environment:#{tags[:environment]}"}"
    datagrams = read_datagrams(1)
    assert_equal("test.metric:42|c|#region:us-west,environment:production".b, datagrams.first)
  end

  def test_send_metric_with_sample_rate
    metric = "test.metric"
    value = 42
    sample_rate = 0.5
    sink << "#{metric}:#{value}|c|@#{sample_rate}"
    datagrams = read_datagrams(1)
    assert_equal("test.metric:42|c|@0.5".b, datagrams.first)
  end

  def test_flush_with_empty_batch
    sink.flush(blocking: false)
    datagrams = read_datagrams(1, timeout: 0.1)
    assert_empty(datagrams)
  end

  def test_normal_process_exit_sends_pending_aggregate
    skip("TruffleRuby does not finalize live objects at process exit") if RUBY_ENGINE == "truffleruby"

    run_aggregation_subprocess(flush: false)
    assert_equal(["pending_aggregate:2|c"], read_datagrams(1, timeout: 0.1))
  end

  def test_explicit_shutdown_sends_pending_aggregate
    run_aggregation_subprocess(flush: true)
    assert_equal(["pending_aggregate:2|c"], read_datagrams(1, timeout: 0.1))
  end

  def test_full_queue_drops_instead_of_sending_on_the_caller
    batched = build_sink(@socket_path, buffer_capacity: 1, statistics_interval: 60)
    connection = batched.connection
    entered = Queue.new
    release = Queue.new
    original_send = connection.method(:send_datagram)
    caller = Thread.current
    test = self
    connection.define_singleton_method(:send_datagram) do |message, **options|
      test.flunk("overflow must not send on the caller") if Thread.current == caller
      if message == "first:1|c"
        entered << true
        release.pop
      end
      original_send.call(message, **options)
    end

    begin
      batched << "first:1|c"
      Timeout.timeout(5) { entered.pop }
      batched << "queued:1|c"
      batched << "dropped:1|c"
      assert_equal(1, batched.queue_drops)
    ensure
      release << true
    end
    assert_equal(["first:1|c", "queued:1|c"], read_datagrams(2))

    statistics = batched.instance_variable_get(:@dispatcher).instance_variable_get(:@statistics)
    datagrams = StatsD.singleton_client.capture do
      2.times { statistics.maybe_flush!(force: true) }
    end
    assert_equal([1, 0], statistic_values(datagrams, "queue_drops"))
    assert_equal([0, 0], statistic_values(datagrams, "synchronous_sends"))
    assert_equal(1, batched.queue_drops)
  end

  def test_background_dispatcher_retries_when_socket_becomes_writable
    connection = sink.connection
    socket = connection.send(:socket)
    sendmsg = socket.method(:sendmsg_nonblock)
    first_attempt = true
    socket.define_singleton_method(:sendmsg_nonblock) do |message, exception:|
      if first_attempt
        first_attempt = false
        :wait_writable
      else
        sendmsg.call(message, exception: exception)
      end
    end
    socket.expects(:wait_writable).with(0.025).returns(socket).once

    sink << "retried:1|c"

    assert_equal(["retried:1|c"], read_datagrams(1))
    assert_equal(0, connection.socket_drops)
    assert_equal(0, sink.queue_drops)
  end

  def test_send_after_shutdown_bypasses_queue_but_drops_on_socket_pressure
    sink.shutdown
    sink << "after_shutdown:1|c"
    assert_equal(["after_shutdown:1|c"], read_datagrams(1, timeout: 0.1))

    connection = sink.connection
    socket = connection.send(:socket)
    socket.expects(:sendmsg_nonblock).with("pressured:1|c", exception: false).returns(:wait_writable).once
    socket.expects(:wait_writable).never
    sink << "pressured:1|c"

    assert_equal(0, sink.queue_drops)
    assert_equal(1, connection.socket_drops)
    assert_same(socket, connection.send(:socket))
  end

  def test_normal_process_exit_sends_pending_aggregate
    env = {
      "RAILS_ENV" => "production",
      "STATSD_SOCKET_PATH" => @socket_path,
      "STATSD_ENABLE_AGGREGATION" => "1",
      "STATSD_AGGREGATION_INTERVAL" => "60",
      "STATSD_BUFFER_CAPACITY" => "10",
    }
    lib_dir = File.expand_path("../lib", __dir__)
    _, stderr, status = Open3.capture3(env, RbConfig.ruby, "-I", lib_dir, "-r", "statsd/instrument", "-e", <<~RUBY)
      2.times { StatsD.increment("pending_aggregate") }
    RUBY

    assert_predicate(status, :success?, stderr)
    assert_equal(["pending_aggregate:2|c"], read_datagrams(1, timeout: 0.1))
  end

  def test_drop_counters_are_process_local_after_fork
    skip("fork unavailable") unless Process.respond_to?(:fork)

    batched = build_sink(@socket_path, statistics_interval: 60)
    dispatcher = batched.instance_variable_get(:@dispatcher)
    statistics = dispatcher.instance_variable_get(:@statistics)
    connection = batched.connection
    2.times do
      dispatcher.send(:record_queue_drop)
      connection.send(:record_socket_drop)
    end
    StatsD.singleton_client.capture { statistics.maybe_flush!(force: true) }

    IO.pipe do |reader, writer|
      pid = Process.fork do
        reader.close
        before = [batched.queue_drops, connection.socket_drops]
        batched << "child:1|c" # restart the dispatcher and clear inherited drops
        dispatcher.send(:record_queue_drop)
        connection.send(:record_socket_drop)
        reports = StatsD.singleton_client.capture { statistics.maybe_flush!(force: true) }
        Marshal.dump([before, batched.queue_drops, connection.socket_drops, statistic_values(reports, "queue_drops")], writer)
        writer.close
        exit!(0)
      end
      writer.close
      assert_equal([[0, 0], 1, 1, [1]], Timeout.timeout(5) { Marshal.load(reader) })
      assert_predicate(Process.wait2(pid).last, :success?)
    end

    assert_equal(2, batched.queue_drops)
    assert_equal(2, connection.socket_drops)
  end

  def test_flush
    buffer_size = 50
    sink = build_sink(@socket_path, buffer_capacity: buffer_size)
    dispatcher = sink.instance_variable_get(:@dispatcher)
    buffer = dispatcher.instance_variable_get(:@buffer)
    (buffer_size * 2).times { |i| sink << "foo:#{i}|c" }
    assert(!buffer.empty?)
    sink.flush(blocking: false)
    assert(buffer.empty?)
  end

  def test_statistics
    datagrams = StatsD.singleton_client.capture do
      buffer_size = 2
      sink = build_sink(@socket_path, buffer_capacity: buffer_size, statistics_interval: 0.1)
      2.times { |i| sink << "foo:#{i}|c" }
      sink.flush(blocking: false)
      sink.instance_variable_get(:@dispatcher).instance_variable_get(:@statistics).maybe_flush!(force: true)
    end

    assert(datagrams.any? { |d| d.name.start_with?("statsd_instrument.batched_uds_sink.avg_batch_length") })
    assert(datagrams.any? { |d| d.name.start_with?("statsd_instrument.batched_uds_sink.avg_batched_packet_size") })
    assert(datagrams.any? { |d| d.name.start_with?("statsd_instrument.batched_uds_sink.avg_buffer_length") })
    assert(datagrams.any? { |d| d.name.start_with?("statsd_instrument.batched_uds_sink.batched_sends") })
    assert_equal([0], statistic_values(datagrams, "synchronous_sends"))
    assert_equal([0], statistic_values(datagrams, "queue_drops"))
  end

  private

  def run_aggregation_subprocess(flush:)
    env = {
      "STATSD_ENV" => "production",
      "STATSD_SOCKET_PATH" => @socket_path,
      "STATSD_ENABLE_AGGREGATION" => "1",
      "STATSD_AGGREGATION_INTERVAL" => "60",
      "STATSD_BUFFER_CAPACITY" => "10",
    }
    lib_dir = File.expand_path("../lib", __dir__)
    _, stderr, status = Open3.capture3(env, RbConfig.ruby, "-I", lib_dir, "-r", "statsd/instrument", "-e", <<~RUBY)
      2.times { StatsD.increment("pending_aggregate") }
      if #{flush}
        StatsD.singleton_client.force_flush
        StatsD.singleton_client.sink.shutdown
      end
    RUBY

    assert_predicate(status, :success?, stderr)
  end

  def statistic_values(datagrams, name)
    datagrams.select { |datagram| datagram.name == "statsd_instrument.batched_uds_sink.#{name}" }.map(&:value)
  end

  def build_sink(socket_path, buffer_capacity: 50, statistics_interval: 0)
    sink = StatsD::Instrument::Sink.for_addr(socket_path)
    sink = @sink_class.new(
      sink,
      buffer_capacity: buffer_capacity,
      statistics_interval: statistics_interval,
    )
    @sinks << sink
    sink
  end
end
