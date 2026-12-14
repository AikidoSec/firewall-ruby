# frozen_string_literal: true

require "json"
require "stringio"
require "tempfile"
require "uri"

module Aikido::Zen
  module Middleware
    class SidequestResponder
      FORM_CONTENT_TYPE = "application/x-www-form-urlencoded"
      DECOY_HEADERS = %w[content-type content-disposition location retry-after x-content-type-options x-robots-tag].freeze
      MAX_SAFE_INTEGER = (1 << 53) - 1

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
        return if !context || context.protection_disabled?

        ip = context.request.client_ip
        return unless ip

        sidequest = @zen.sidequest
        settings = sidequest.settings
        return unless sidequest.sidequest_ip?(ip, settings)

        path = raw_path(env)
        return unless path

        user_id = context.request.actor&.id
        sidequest.within_inflight_limit(settings) { |attempt| serve_decoy(env, ip, user_id, path, attempt) }
      rescue
        nil
      end

      def serve_decoy(env, ip, user_id, path, attempt)
        deadline = Sidequest::Deadline.new(attempt.settings.response_timeout_ms)
        decoy_request = {"ipAddress" => ip, "method" => env["REQUEST_METHOD"], "path" => path}
        decoy_request["userId"] = user_id unless user_id.nil?
        action = attempt.call_backend_within_deadline(deadline) do |timeout|
          client.fetch_decoy(decoy_request, timeout: timeout)
        end

        case kind(action)
        when "decoy"
          decoy_response(action, deadline)
        when "form"
          return if deadline.passed?

          continuation_id = action["continuationId"]
          allowed = action["bodyFields"]
          return unless continuation_id.is_a?(String) && !continuation_id.empty?
          return unless allowed.is_a?(Array) && allowed.all?(String)

          body_fields = extract_form_fields(env, allowed, attempt.settings.max_body_size_bytes)
          return unless body_fields

          submission = {"ipAddress" => ip, "continuationId" => continuation_id, "bodyFields" => body_fields}
          next_action = attempt.call_backend_within_deadline(deadline) do |timeout|
            client.submit_form(submission, timeout: timeout)
          end
          decoy_response(next_action, deadline) if kind(next_action) == "decoy"
        end
      end

      def extract_form_fields(env, allowed_fields, max_bytes)
        return if env.key?("HTTP_CONTENT_ENCODING") || env.key?("HTTP_TRANSFER_ENCODING")

        media_type = env["CONTENT_TYPE"]&.split(";", 2)&.first&.strip&.downcase
        return unless media_type == FORM_CONTENT_TYPE || media_type == "application/json"

        body = read_form_body(env, max_bytes)
        return unless body

        fields = (media_type == FORM_CONTENT_TYPE) ? urlencoded_fields(body) : json_fields(body)
        fields&.slice(*allowed_fields)
      end

      def urlencoded_fields(body)
        return if body.match?(/%(?![0-9a-f]{2})/i)

        pairs = URI.decode_www_form(body, Encoding::BINARY)
        fields = {}
        pairs.each do |name, value|
          return nil unless name.force_encoding(Encoding::UTF_8).valid_encoding? && value.force_encoding(Encoding::UTF_8).valid_encoding?
          return nil if fields.key?(name)

          fields[name] = value
        end
        fields
      end

      def json_fields(body)
        return unless body.force_encoding(Encoding::UTF_8).valid_encoding?

        object = JSON.parse(body)
        return unless object.is_a?(Hash)

        object.select do |_, value|
          case value
          when String, true, false then true
          when Integer, Float then value.abs <= MAX_SAFE_INTEGER
          else false
          end
        end
      end

      def kind(action)
        action["kind"] if action.is_a?(Hash)
      end

      def client
        @client ||= Sidequest::Client.new(config: @zen.config)
      end

      def raw_path(env)
        # Sidequest matches the path as sent, which Puma keeps in REQUEST_URI.
        target = env["REQUEST_URI"]
        target.split(/[?#]/, 2).first if target&.start_with?("/")
      end

      # If Sidequest doesn't serve a decoy, the app should see the input as we found it.
      def read_form_body(env, max_bytes)
        length = env["CONTENT_LENGTH"]
        return unless length&.match?(/\A[0-9]+\z/)

        length = length.to_i
        return if length > max_bytes
        return "" if length.zero?

        input = env["rack.input"]
        return unless input.is_a?(StringIO) || input.is_a?(File) || input.is_a?(Tempfile)

        position = input.pos
        begin
          input.seek(0)
          body = input.read(length)
          body if body&.bytesize == length
        ensure
          input.seek(position)
        end
      end

      def decoy_response(decoy, deadline)
        return if deadline.passed?

        status = decoy["status"]
        return unless status.is_a?(Integer) && status.between?(200, 599)

        body = decode_base64_body(decoy["bodyBase64"])
        return unless body
        return if !body.empty? && [204, 205, 304].include?(status)

        headers = decoy_headers(decoy["headers"])
        return unless headers && !deadline.passed?

        if status == 204 || status == 304
          headers.delete("content-type")
        else
          headers["content-length"] = body.bytesize.to_s
        end
        [status, headers, body.empty? ? [] : [body]]
      end

      def decode_base64_body(encoded)
        return "" if encoded.nil?

        encoded.unpack1("m0") if encoded.is_a?(String)
      rescue ArgumentError
        nil
      end

      def decoy_headers(headers)
        return unless headers.nil? || headers.is_a?(Hash)

        result = {"cache-control" => "no-store"}
        headers&.each do |name, value|
          name = name.downcase
          next unless DECOY_HEADERS.include?(name)
          return nil unless value.is_a?(String) && !value.b.match?(/[[:cntrl:]]/)

          result[name] = value
        end
        result
      end
    end
  end
end
