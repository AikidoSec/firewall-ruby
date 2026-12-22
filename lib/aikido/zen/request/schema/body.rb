# frozen_string_literal: true

require_relative "definition"
require_relative "empty_schema"

module Aikido::Zen
  class Request::Schema
    Body = Struct.new(:type, :schema) do
      def merge(other)
        return self if other.equal?(EMPTY_SCHEMA)

        self.class.new(other.type, schema.merge(other.schema))
      end

      def as_json
        {"type" => type, "schema" => schema.as_json}.compact
      end

      def self.from_json(data)
        new(data["type"], Definition.from_json(data["schema"]))
      end
    end
  end
end
