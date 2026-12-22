# pending -> queued -> sending -> sent -> delivered
#    ^                    |         \---> bounced
#    \--- retry later ----+-> skipped, bounced, dead
class Delivery < ApplicationRecord
  MAX_FAILURES = 6
  QUEUE_LEASE = 15.minutes # longer than a full queue takes to work through
  SEND_LEASE = 2.minutes   # much longer than a provider call can take (Providers::TIMEOUT)

  belongs_to :notification

  def summary
    { id:, channel:, status:, failures:, reason:, due_at:, sent_at: }
  end

  # 5s, 10s, 20s, 40s, 80s at most, and a random point below that. Without the
  # randomness, everything that failed together comes back together and knocks
  # the provider over again.
  def self.backoff(failures) = rand(1.0..(5.0 * 2**(failures - 1))).seconds
end
