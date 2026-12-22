# Sidekiq has no built-in "one at a time per key" (that's Sidekiq Enterprise or
# the sidekiq-unique-jobs gem). It isn't needed here: RebalanceRanks locks the
# project row, so a second job for the same project waits, then sees the ranks
# are short again and does nothing.
class RebalanceRanksJob
  include Sidekiq::Job
  sidekiq_options queue: "low"

  def perform(project_id)
    project = Project.find_by(id: project_id) or return
    Issues::RebalanceRanks.call(project)
  end
end
