# The rules, and what this process has done so far.
class LimitsController < ApplicationController
  def show
    limiter = Limiter.instance
    render json: { rules: Rules.current.all.map(&:as_public), redis: limiter.breaker.open? ? "away" : "ok", counts: limiter.counts.dup }
  end
end
