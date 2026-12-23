# frozen_string_literal: true

module Semalume
  # Global read-only publication registry.
  #
  # Ractor safety follows a Context architecture: GLOBAL READ-ONLY content can
  # be shared, CONTEXT information is not shared unless explicitly useful and
  # safe. `Global.publish` is the main-Ractor half: it deep-freezes content
  # (Ractor.make_shareable) and stores it in a constant — the one kind of
  # state non-main Ractors may read — so workers can `Global.fetch` published
  # content by name without it being passed through Ractor arguments.
  #
  # Only global read-only content belongs here (catalog snapshots, artifact
  # sets, vocabularies, contexts). Runtimes, caches and parser state are
  # context: keep them per Ractor (see Semalume::Context) or behind a
  # main-Ractor service/queue; never publish mutable context here.
  module Global
    NAME_PATTERN = /\A[a-z][a-z0-9_]*\z/
    PREFIX = "PUBLISHED_"

    class << self
      # Publishes `content` under `name` (main Ractor only). Returns the
      # shareable content.
      def publish(name, content)
        key = constant_key(name)
        if defined?(Ractor) && Ractor.current != Ractor.main
          raise Ractor::IsolationError,
                "Semalume::Global.publish is main-Ractor only; publish before spawning workers"
        end

        content = Ractor.make_shareable(content) if defined?(Ractor)
        remove_const(key) if const_defined?(key, false)
        const_set(key, content)
        content
      end

      # Reads published content by name; usable from any Ractor.
      def fetch(name)
        key = constant_key(name)
        raise KeyError, "nothing published under #{name.inspect}" unless const_defined?(key, false)

        const_get(key, false)
      end

      # Names published so far (main Ractor only: module constants are
      # main-Ractor state).
      def published
        constants(false).filter_map do |key|
          key.to_s.delete_prefix(PREFIX).downcase if key.to_s.start_with?(PREFIX)
        end.sort
      end

      private

      def constant_key(name)
        unless name.to_s.match?(NAME_PATTERN)
          raise ArgumentError,
                "published names must match #{NAME_PATTERN.inspect}: #{name.inspect}"
        end

        "#{PREFIX}#{name}".upcase
      end
    end
  end
end
