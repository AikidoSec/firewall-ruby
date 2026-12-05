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
        try_sidequest(env) || @app.call(env)
      end

      private

      def try_sidequest(env)
        context = @zen.current_context
        return if context.protection_disabled?

        ip = context.request.client_ip
        sidequest = @zen.sidequest
        return unless ip && sidequest.sidequest_ip?(ip)

        sidequest.within_inflight_limit { serve_decoy(env, ip, sidequest.settings) }
      rescue
        nil
      end

      def serve_decoy(env, ip, settings)
        deadline = Sidequest::Deadline.new(settings.response_timeout_ms)

        decoy_request = {"ipAddress" => ip, "method" => env["REQUEST_METHOD"], "path" => raw_path(env)}
        action = client.fetch_decoy(decoy_request, timeout: deadline.remaining)

        case kind(action)
        when "decoy" then decoy_response(action, deadline)
        when "form" then submit_form(env, ip, action, settings.max_body_size_bytes, deadline)
        end
      end

      # The request posts a form from an earlier decoy.
      # Send the requested fields to the backend to get the decoy that comes next.
      def submit_form(env, ip, form_fields_request, max_body_size, deadline)
        return if deadline.passed?

        body = read_form_body(env, max_body_size)
        return unless body

        fields = URI.decode_www_form(body).to_h.slice(*form_fields_request["bodyFields"])
        submission = {"ipAddress" => ip, "continuationId" => form_fields_request["continuationId"], "bodyFields" => fields}

        next_action = client.submit_form(submission, timeout: deadline.remaining)
        decoy_response(next_action, deadline) if kind(next_action) == "decoy"
      end

      def kind(action)
        action["kind"] if action.is_a?(Hash)
      end

      def client
        @client ||= Sidequest::Client.new(config: @zen.config)
      end

      def raw_path(env)
        target = env["REQUEST_URI"] || "#{env["SCRIPT_NAME"]}#{env["PATH_INFO"]}"
        target[/\A[^?#]*/]
      end

      # Earlier middleware can leave the input at EOF.
      def read_form_body(env, max_bytes)
        return unless env["CONTENT_TYPE"]&.start_with?(FORM_CONTENT_TYPE)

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

      def decoy_response(decoy, deadline)
        return if deadline.passed?

        body = decoy["bodyBase64"].to_s.unpack1("m")
        headers = decoy["headers"].to_h.transform_keys(&:downcase)
          .merge("cache-control" => "no-store", "content-length" => body.bytesize.to_s)

        [decoy["status"], headers, [body]]
      end
    end
  end
end
