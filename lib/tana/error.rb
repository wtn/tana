module Tana
  # Input outside a Tana grammar or past a limit. The rule is the id of
  # the policy entry in docs/policy/, in the file of the parser.
  class Error < StandardError
    attr_reader :rule #: String

    #: (String, String) -> void
    def initialize(rule, message)
      super(message)
      @rule = rule
    end
  end
end
