class Checkpoint < ApplicationRecord
  self.primary_key = %i[consumer partition]

  CONSUMERS = %w[aggregator archiver].freeze

  def self.ensure_all!
    rows = CONSUMERS.product(Array(0...Pipeline.settings.partitions)).map { |consumer, partition| { consumer:, partition: } }
    insert_all(rows, unique_by: %i[consumer partition])
  end

  def self.positions(consumer) = where(consumer:).pluck(:partition, :position).to_h
end
