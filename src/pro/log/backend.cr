require "log"
require "log/json"
require "json"
require "http/web_socket"

module JoobQPro
  module Log
    class Backend < ::Log::Backend
      def initialize(server_url : String)
        Licensing.require!("log_export")
        @dispatcher = WebSocketDispatcher.new(server_url)
      end

      def write(entry : ::Log::Entry) : String
        format(entry)
      end

      def format(entry : ::Log::Entry, io : IO = IO::Memory.new)
        JSON.build do |json|
          json.object do
            json.field "host", System.hostname
            json.field "pid", Process.pid
            json.field "timestamp", entry.timestamp.to_rfc3339
            json.field "severity", entry.severity
            json.field "message", entry.message
            json.field "source", entry.source
            json.field "data", entry.data
            json.field "context", entry.context
            json.field "exception", "#{entry.exception.class}: #{entry.exception.try(&.message)}" if entry.exception
          end
        end
      end
    end

    class WebSocketDispatcher
      include ::Log::Dispatcher

      def initialize(server_url : String)
        @server_url = URI.parse(server_url)
        @socket = HTTP::WebSocket.new(@server_url)
        spawn { @socket.run }
      end

      def dispatch(entry : ::Log::Entry, backend : ::Log::Backend)
        if message = backend.write(entry)
          @socket.send(message)
        end
      end

      def close
        @socket.close
      end
    end
  end
end
