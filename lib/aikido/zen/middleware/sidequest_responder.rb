# frozen_string_literal: true

require "uri"

module Aikido::Zen
  module Middleware
    class SidequestResponder
      FORM_CONTENT_TYPE = "application/x-www-form-urlencoded"

      def initialize(app, zen: Aikido::Zen)
        @app = app
        @zen = zen
      end

      def call(env)
        decoy_response(env) || @app.call(env)
      end

      private

      def decoy_response(env)
        context = @zen.current_context
        return if context.protection_disabled?

        ip = context.request.client_ip
        @zen.sidequest.admit(ip) { |settings| respond(env, ip, settings) }
      rescue
        nil
      end

      def respond(env, ip, settings)
        deadline = now + settings.response_timeout_ms / 1000.0

        lookup = {"ipAddress" => ip, "method" => env["REQUEST_METHOD"], "path" => raw_path(env)}
        response = client.lookup(lookup, timeout: deadline - now)
        response = submit_form(env, ip, response, settings.max_body_size_bytes, deadline) if kind?(response, "form")

        rack_response(response) if kind?(response, "decoy") && now < deadline
      end

      def kind?(response, kind)
        response.is_a?(Hash) && response["kind"] == kind
      end

      def client
        @client ||= Sidequest::Client.new(config: @zen.config)
      end

      def raw_path(env)
        target = env["REQUEST_URI"] || "#{env["SCRIPT_NAME"]}#{env["PATH_INFO"]}"
        target[/\A[^?#]*/]
      end

      def submit_form(env, ip, form, max_body_size, deadline)
        return unless env["CONTENT_TYPE"]&.start_with?(FORM_CONTENT_TYPE)

        body = read_body(env, max_body_size)
        return unless body

        fields = URI.decode_www_form(body).to_h.slice(*form["bodyFields"])
        submission = {"ipAddress" => ip, "continuationId" => form["continuationId"], "bodyFields" => fields}
        client.submit(submission, timeout: deadline - now)
      end

      # Earlier middleware can leave the input at EOF.
      def read_body(env, max_bytes)
        length = env["CONTENT_LENGTH"].to_i
        return unless length.between?(1, max_bytes)

        input = env["rack.input"]
        position = input.pos
        begin
          input.seek(0)
          input.read(length)
        ensure
          input.seek(position)
        end
      end

      def rack_response(decoy)
        body = decoy["bodyBase64"].to_s.unpack1("m")
        headers = decoy["headers"].to_h.transform_keys(&:downcase)
          .merge("cache-control" => "no-store", "content-length" => body.bytesize.to_s)

        [decoy["status"], headers, [body]]
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
