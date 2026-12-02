# frozen_string_literal: true

module StatsD
  module Instrument
    class UdsConnection
      include ConnectionBehavior

      DEFAULT_MAX_PACKET_SIZE = 8_192

      def initialize(socket_path, max_packet_size: DEFAULT_MAX_PACKET_SIZE)
        if max_packet_size <= 0
          StatsD.logger.warn do
            "[StatsD::Instrument::UdsConnection] max_packet_size must be greater than 0, " \
              "using default: #{DEFAULT_MAX_PACKET_SIZE}"
          end
        end
        @socket_path = socket_path
        @max_packet_size = max_packet_size
        @socket_drops = 0
        @drop_pid = Process.pid
        @drop_mutex = Mutex.new
      end

      def send_datagram(message)
        sock = socket
        return unless sock

        begin
          result = sock.sendmsg_nonblock(message, exception: false)
          return result unless result == :wait_writable

          record_socket_drop
        rescue Errno::ENOBUFS
          record_socket_drop
        end
      end

      # Datagrams discarded due to socket pressure in this process (best effort in signal traps).
      def socket_drops
        @drop_mutex.synchronize { @drop_pid == Process.pid ? @socket_drops : 0 }
      end

      def host
        nil
      end

      def port
        nil
      end

      def type
        :uds
      end

      private

      def record_socket_drop
        @drop_mutex.synchronize do
          pid = Process.pid
          if @drop_pid != pid
            @drop_pid = pid
            @socket_drops = 0
          end
          @socket_drops += 1
        end
        nil
      rescue ThreadError
        # A signal trap cannot take a mutex. Dropping must still be safe there.
        nil
      end

      def socket
        @socket ||= begin
          unix_socket = Socket.new(Socket::AF_UNIX, Socket::SOCK_DGRAM)
          setup_socket(unix_socket)&.tap do |s|
            s.connect(Socket.pack_sockaddr_un(@socket_path))
          end
        end
      end
    end
  end
end
