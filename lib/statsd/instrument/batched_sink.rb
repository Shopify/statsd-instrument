# frozen_string_literal: true

require "forwardable"

module StatsD
  module Instrument
    class BatchedSink
      extend Forwardable

      def_delegator :@sink, :host
      def_delegator :@sink, :port

      DEFAULT_THREAD_PRIORITY = 100
      DEFAULT_BUFFER_CAPACITY = 5_000
      # https://docs.datadoghq.com/developers/dogstatsd/high_throughput/?code-lang=ruby#ensure-proper-packet-sizes
      DEFAULT_MAX_PACKET_SIZE = 1472
      DEFAULT_STATISTICS_INTERVAL = 0 # in seconds, and 0 implies disabled-by-default.

      class << self
        def for_addr(addr, **kwargs)
          sink = StatsD::Instrument::Sink.for_addr(addr)
          new(sink, **kwargs)
        end

        def finalize(dispatcher)
          proc { dispatcher.shutdown }
        end
      end

      def initialize(
        sink,
        thread_priority: DEFAULT_THREAD_PRIORITY,
        buffer_capacity: DEFAULT_BUFFER_CAPACITY,
        max_packet_size: DEFAULT_MAX_PACKET_SIZE,
        statistics_interval: DEFAULT_STATISTICS_INTERVAL
      )
        @sink = sink
        @dispatcher = Dispatcher.new(
          @sink,
          buffer_capacity,
          thread_priority,
          max_packet_size,
          statistics_interval,
        )
        ObjectSpace.define_finalizer(self, self.class.finalize(@dispatcher))
      end

      def sample?(sample_rate)
        sample_rate == 1.0 || rand < sample_rate
      end

      def <<(datagram)
        @dispatcher << datagram
        self
      end

      def shutdown(*args)
        @dispatcher.shutdown(*args)
      end

      def flush(blocking:)
        @dispatcher.flush(blocking: blocking)
      end

      def connection
        @sink.connection
      end

      # Metric lines dropped at the UDS batch queue, before packet assembly (best effort in signal traps).
      def queue_drops
        @dispatcher.queue_drops
      end

      class Buffer < SizedQueue
        def push_nonblock(item)
          push(item, true)
        rescue ThreadError, ClosedQueueError
          nil
        end

        def inspect
          "<#{self.class.name}:#{object_id} capacity=#{max} size=#{size}>"
        end

        def pop_nonblock
          pop(true)
        rescue ThreadError
          nil
        end
      end

      class DispatcherStats
        def initialize(interval, type, queue_drops: nil)
          # The number of times the batched udp sender needed to
          # send a statsd line synchronously, due to the buffer
          # being full.
          @synchronous_sends = 0
          # The number of times we send a batch of statsd lines,
          # of any size.
          @batched_sends = 0
          # The average buffer length, measured at the beginning of
          # each batch.
          @avg_buffer_length = 0
          # The average per-batch byte size of the packet sent to
          # the underlying UDPSink.
          @avg_batched_packet_size = 0
          # The average number of statsd lines per batch.
          @avg_batch_length = 0

          @sync_sends_metric = "statsd_instrument.batched_#{type}_sink.synchronous_sends"
          @queue_drops = queue_drops
          @queue_drops_metric = "statsd_instrument.batched_#{type}_sink.queue_drops" if @queue_drops
          @last_queue_drops = 0
          @queue_drops_pid = Process.pid if @queue_drops
          @batched_sends_metric = "statsd_instrument.batched_#{type}_sink.batched_sends"
          @avg_buffer_length_metric = "statsd_instrument.batched_#{type}_sink.avg_buffer_length"
          @avg_batched_packet_size_metric = "statsd_instrument.batched_#{type}_sink.avg_batched_packet_size"
          @avg_batch_length_metric = "statsd_instrument.batched_#{type}_sink.avg_batch_length"

          @mutex = Mutex.new

          @interval = interval
          @since = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def maybe_flush!(force: false)
          return if !force && Process.clock_gettime(Process::CLOCK_MONOTONIC) - @since < @interval

          synchronous_sends = 0
          queue_drops = nil
          batched_sends = 0
          avg_buffer_length = 0
          avg_batched_packet_size = 0
          avg_batch_length = 0
          @mutex.synchronize do
            synchronous_sends, @synchronous_sends = @synchronous_sends, synchronous_sends
            queue_drops = queue_drops_since_last_flush if @queue_drops
            batched_sends, @batched_sends = @batched_sends, batched_sends
            avg_buffer_length, @avg_buffer_length = @avg_buffer_length, avg_buffer_length
            avg_batched_packet_size, @avg_batched_packet_size = @avg_batched_packet_size, avg_batched_packet_size
            avg_batch_length, @avg_batch_length = @avg_batch_length, avg_batch_length
            @since = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          end

          StatsD.increment(@sync_sends_metric, synchronous_sends)
          StatsD.increment(@queue_drops_metric, queue_drops) unless queue_drops.nil?
          StatsD.increment(@batched_sends_metric, batched_sends)
          StatsD.gauge(@avg_buffer_length_metric, avg_buffer_length)
          StatsD.gauge(@avg_batched_packet_size_metric, avg_batched_packet_size)
          StatsD.gauge(@avg_batch_length_metric, avg_batch_length)
        end

        def increment_synchronous_sends
          @mutex.synchronize { @synchronous_sends += 1 }
        end

        def increment_batched_sends(buffer_len, packet_size, batch_len)
          @mutex.synchronize do
            @batched_sends += 1
            @avg_buffer_length += (buffer_len - @avg_buffer_length) / @batched_sends
            @avg_batched_packet_size += (packet_size - @avg_batched_packet_size) / @batched_sends
            @avg_batch_length += (batch_len - @avg_batch_length) / @batched_sends
          end
        end

        private

        def queue_drops_since_last_flush
          pid = Process.pid
          if @queue_drops_pid != pid
            @queue_drops_pid = pid
            @last_queue_drops = 0
          end
          total = @queue_drops.call
          delta = total - @last_queue_drops
          @last_queue_drops = total
          delta
        end
      end

      class Dispatcher
        def initialize(sink, buffer_capacity, thread_priority, max_packet_size, statistics_interval)
          @sink = sink
          @interrupted = false
          @thread_priority = thread_priority
          @max_packet_size = max_packet_size
          @buffer_capacity = buffer_capacity
          @buffer = Buffer.new(buffer_capacity)
          @drop_on_overflow = sink.is_a?(Sink) && sink.uds?
          @drop_mutex = Mutex.new if @drop_on_overflow
          @queue_drops = 0
          @pid = Process.pid
          if statistics_interval > 0
            type = @sink.connection.type
            @statistics = DispatcherStats.new(statistics_interval, type, queue_drops: (@drop_on_overflow ? method(:queue_drops) : nil))
          end
          @dispatcher_thread = Thread.new { dispatch }
        end

        def <<(datagram)
          if !thread_healthcheck
            send_inline(datagram)
          elsif !@buffer.push_nonblock(datagram)
            if @drop_on_overflow && !@buffer.closed?
              record_queue_drop
            else
              send_inline(datagram)
            end
          end

          self
        end

        def queue_drops
          return 0 unless @drop_on_overflow

          @drop_mutex.synchronize { @pid == Process.pid ? @queue_drops : 0 }
        end

        def shutdown(wait = 2)
          @interrupted = true
          @buffer.close
          if @dispatcher_thread&.alive?
            @dispatcher_thread.join(wait)
          end
          flush(blocking: false)
        end

        def flush(blocking:, background: false)
          packet = "".b
          next_datagram = nil
          until @buffer.closed? && @buffer.empty? && next_datagram.nil?
            if blocking
              next_datagram ||= @buffer.pop
              break if next_datagram.nil? # queue was closed
            else
              next_datagram ||= @buffer.pop_nonblock
              break if next_datagram.nil? # no datagram in buffer
            end
            buffer_len = @buffer.length + 1
            batch_len = 1

            packet << next_datagram
            next_datagram = nil
            if packet.bytesize <= @max_packet_size
              while (next_datagram = @buffer.pop_nonblock)
                if @max_packet_size - packet.bytesize - 1 > next_datagram.bytesize
                  packet << NEWLINE << next_datagram
                  batch_len += 1
                else
                  break
                end
              end
            end

            packet_size = packet.bytesize
            send_packet(packet, background)
            packet.clear

            @statistics&.increment_batched_sends(buffer_len, packet_size, batch_len)
            @statistics&.maybe_flush!
          end
        end

        private

        def send_packet(packet, background)
          # Custom sinks need only implement the single-argument << contract.
          if background && @drop_on_overflow && !@interrupted && @sink.instance_of?(Sink)
            return @sink.<<(packet, wait_for_writable: true)
          end

          @sink << packet
        end

        def send_inline(datagram)
          # UDS still uses a nonblocking send when batching is unavailable.
          @sink << datagram
          @statistics&.increment_synchronous_sends unless @drop_on_overflow
        end

        def record_queue_drop
          @drop_mutex.synchronize { @queue_drops += 1 }
        rescue ThreadError
          # A signal trap cannot take a mutex. Dropping must still be safe there.
          nil
        end

        NEWLINE = "\n".b.freeze

        def thread_healthcheck
          # TODO: We have a race condition on JRuby / Truffle here. It could cause multiple
          # dispatcher threads to be spawned, which would cause problems.
          # However we can't simply lock here as we might be called from a trap context.
          unless @dispatcher_thread&.alive?
            # At VM teardown we can't respawn the dispatcher. A closed UDS
            # buffer also can't accept new work, even if the VM is still running.
            return false if !Thread.main.alive? || (@drop_on_overflow && @buffer.closed?)

            # If the dispatcher thread is dead, it might be because the process was forked.
            # So to avoid sending datagrams twice we clear the buffer.
            if @pid != Process.pid
              StatsD.logger.info { "[#{self.class.name}] Restarting the dispatcher thread after fork" }
              @buffer.clear
              # Publish the child PID only after clearing inherited drops.
              @queue_drops = 0
              @pid = Process.pid
            else
              StatsD.logger.info { "[#{self.class.name}] Restarting the dispatcher thread" }
            end
            @dispatcher_thread = Thread.new { dispatch }.tap { |t| t.priority = @thread_priority }
          end
          true
        end

        def dispatch
          until @interrupted
            begin
              flush(blocking: true, background: true)
            rescue => error
              report_error(error)
            end
          end

          flush(blocking: false)
        end

        def report_error(error)
          StatsD.logger.error do
            "[#{self.class.name}] The dispatcher thread encountered an error #{error.class}: #{error.message}"
          end
        end
      end
    end
  end
end
