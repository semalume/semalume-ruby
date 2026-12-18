# frozen_string_literal: true

module Semalume
  # Three-part semver helpers used by the data distribution manifests
  # (`semalume.collection`, `semalume.bundle`, `semalume.registry`).
  module Semver
    # A 3-part version `x.y.z`.
    class Version
      include Comparable

      attr_reader :major, :minor, :patch

      def self.parse(text)
        trimmed = text.to_s.strip
        parts = trimmed.split(".", -1)
        unless parts.length == 3 && parts.all? { |part| part.match?(/\A[0-9]+\z/) }
          raise DataError, "expected a 3-part version x.y.z, got #{text.to_s.inspect}"
        end

        new(parts[0].to_i, parts[1].to_i, parts[2].to_i)
      end

      def self.valid?(text)
        parse(text)
        true
      rescue DataError
        false
      end

      def initialize(major, minor, patch)
        @major = major
        @minor = minor
        @patch = patch
      end

      def <=>(other)
        [major, minor, patch] <=> [other.major, other.minor, other.patch]
      end

      def to_s
        "#{major}.#{minor}.#{patch}"
      end
    end

    # Version constraint from `semalume.collection` (contract §4): `*`, an
    # exact 3-part version, or a comma-separated conjunction of comparators
    # `>=`, `<=`, `>`, `<`, `=`, `!=`, plus the shorthands `^x.y.z`
    # (`>=x.y.z <(x+1).0.0`) and `~x.y.z` (`>=x.y.z <x.(y+1).0`).
    class Constraint
      Comparator = Struct.new(:op, :version, keyword_init: true)

      attr_reader :raw

      def self.parse(text)
        new(text)
      end

      def initialize(text)
        @raw = text.to_s.strip
        @comparators = []
        @wildcard = @raw.empty? || @raw == "*"
        parse_items unless @wildcard
      end

      def wildcard?
        @wildcard
      end

      def matches?(version)
        version = Version.parse(version) unless version.is_a?(Version)
        return true if @wildcard

        @comparators.all? { |comparator| compare(comparator, version) }
      rescue DataError
        false
      end

      def matches_string?(text)
        matches?(text)
      end

      def to_s
        @raw
      end

      private

      def parse_items
        @raw.split(",", -1).each do |item|
          item = item.strip
          raise DataError, "invalid version constraint #{@raw.inspect}: empty comparator" if item.empty?

          parse_item(item)
        end
      end

      def parse_item(item)
        constraint_error = lambda do |detail|
          DataError.new("invalid version constraint #{@raw.inspect}: #{detail}")
        end

        if item.start_with?("^")
          version = parse_version_item(item[1..], constraint_error, "caret shorthand")
          @comparators << Comparator.new(op: ">=", version: version)
          @comparators << Comparator.new(op: "<", version: Version.new(version.major + 1, 0, 0))
          return
        end
        if item.start_with?("~")
          version = parse_version_item(item[1..], constraint_error, "tilde shorthand")
          @comparators << Comparator.new(op: ">=", version: version)
          @comparators << Comparator.new(op: "<", version: Version.new(version.major, version.minor + 1, 0))
          return
        end

        [">=", "<=", "!=", ">", "<", "="].each do |operator|
          next unless item.start_with?(operator)

          version = parse_version_item(item[operator.length..], constraint_error, "comparator #{operator}")
          @comparators << Comparator.new(op: operator, version: version)
          return
        end

        @comparators << Comparator.new(op: "=", version: parse_version_item(item, constraint_error, "comparator"))
      end

      def parse_version_item(text, constraint_error, label)
        Version.parse(text.to_s.strip)
      rescue DataError => e
        raise constraint_error.call("#{label}: #{e.message}")
      end

      def compare(comparator, version)
        comparison = version <=> comparator.version
        case comparator.op
        when "=" then comparison.zero?
        when "!=" then !comparison.zero?
        when ">" then comparison.positive?
        when ">=" then comparison >= 0
        when "<" then comparison.negative?
        when "<=" then comparison <= 0
        else false
        end
      end
    end
  end
end
