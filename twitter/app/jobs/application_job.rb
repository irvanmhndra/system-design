class ApplicationJob < ActiveJob::Base
  # Solid Queue lives in the same Postgres database, so enqueueing inside a
  # transaction makes the job row part of that transaction: tweet + job commit
  # together or not at all (the "transactional outbox" for free).
  self.enqueue_after_transaction_commit = false
end
