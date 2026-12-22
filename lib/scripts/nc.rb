#!/usr/bin/env ruby

require 'socket'

begin
  sock = TCPSocket.new("localhost", ARGV[0])
rescue StandardError
  exit(1)
end

Thread.new do
  while (line = $stdin.gets)
    sock.write(line)
  end
rescue StandardError
  # Closing the socket interrupts the main thread's recv, so the process exits.
  sock.close rescue nil
end

# HACK: Try to read from the socket, which will block as long as the connection is OK since
# the agent isn't sending anything on the connection. As soon as this returns, it means the
# connection was closed on the other end (agent times out the connection if it does not receive
# logs during 1 minute). This is to prevent losing logs because after such a disconnect, the first
# message sent on the socket will succeed, even though it cannot possibly have been received.
begin
  sock.recv(1)
  sock.shutdown(Socket::SHUT_RDWR)
  sock.close
rescue StandardError
end
exit(1)
