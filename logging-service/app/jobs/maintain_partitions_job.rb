class MaintainPartitionsJob < ApplicationJob
  def perform = Partitions.maintain!
end
