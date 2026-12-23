# Which ads exist, for ingest. Asking Postgres for every click would make the
# database the bottleneck of the fastest path, so the list is kept in memory and
# refreshed every few seconds. A brand-new ad's first clicks may be refused.
# When Postgres is down, the old list stays: clicks are still taken.
module AdDirectory
  REFRESH_SECONDS = 5
  @lock = Mutex.new

  def self.known?(ad_id)
    @lock.synchronize do
      if @loaded_at.nil? || Process.clock_gettime(Process::CLOCK_MONOTONIC) - @loaded_at > REFRESH_SECONDS
        load
        @loaded_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
      @ids.include?(ad_id)
    end
  end

  def self.load
    @ids = Ad.pluck(:id).to_set
  rescue ActiveRecord::ActiveRecordError => e
    raise unless @ids

    Rails.logger.warn("ads: going on with the last list: #{e.class}")
  end
  private_class_method :load

  # The next click looks again.
  def self.expire! = @lock.synchronize { @loaded_at = -Float::INFINITY }
  def self.reset! = @lock.synchronize { @loaded_at = @ids = nil }
end
