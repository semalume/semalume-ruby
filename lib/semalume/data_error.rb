# frozen_string_literal: true

module Semalume
  # Base error for the shared data cache, manifests, and resolver.
  class DataError < StandardError; end

  # A required artifact is not installed / not available.
  class DataMissingError < DataError; end

  # A blob or artifact canonical checksum did not match.
  class DataChecksumError < DataError; end

  # Manifest schema major, vocabulary version, or runtime_compat mismatch.
  class DataCompatibilityError < DataError; end

  # Network access was needed while running in offline mode.
  class DataOfflineError < DataError; end

  # Lockfile did not match the collection resolution.
  class DataLockError < DataError; end
end
