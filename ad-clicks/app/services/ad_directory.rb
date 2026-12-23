# Which ads exist, for ingest. Asking Postgres for every click would make the
# database the bottleneck of the fastest path, so the list is kept in memory and
# refreshed every few seconds. A brand-new ad's first clicks may be refused.
module AdDirectory
  REFRESH_SECONDS = 5
  @lock = Mutex.new

  def self.known?(ad_id)
    @lock.synchronize do
      if @loaded_at.nil? || Process.clock_gettime(Process::CLOCK_MONOTONIC) - @loaded_at > REFRESH_SECONDS
        @ids = Ad.pluck(:id).to_set
        @loaded_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
      @ids.include?(ad_id)
    end
  end

  def self.reset! = @lock.synchronize { @loaded_at = nil }
end
