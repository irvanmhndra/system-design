module Jql
  # A query the user wrote that we can't run. Its message is shown to them.
  class Error < StandardError; end
end
