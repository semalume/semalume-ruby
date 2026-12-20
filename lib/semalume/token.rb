# frozen_string_literal: true

module Semalume
  Token = Struct.new(:offset, :length, :line, :column, :role, :modifiers, :language,
                     keyword_init: true)
end
