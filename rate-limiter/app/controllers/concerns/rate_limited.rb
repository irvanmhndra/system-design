# Applies the rules to every action.
#
# Here, and not in a middleware that looks at the path: "/api/login",
# "/api//login/" and "/api/login.json" are different paths and all reach the same
# action. A rule for a path can be walked around; a rule for the
# action can't.
module RateLimited
  extend ActiveSupport::Concern

  included { around_action :limit_rate }

  private

  def limit_rate
    decision = Limiter.instance.call(RequestFacts.new(request, "#{controller_name}##{action_name}"))
    describe(decision)
    return refuse(decision) unless decision.allowed?

    begin
      yield
    ensure
      decision.release&.call
    end
  end

  # So that a good client can slow down before it is refused.
  def describe(decision)
    return unless decision.limit

    response.headers["RateLimit-Limit"] = decision.limit.to_s
    response.headers["RateLimit-Remaining"] = decision.remaining.to_s
    response.headers["RateLimit-Reset"] = (decision.reset_ms / 1000.0).ceil.to_s
  end

  def refuse(decision)
    # Rounded up: half a second too early is one more refusal.
    seconds = (decision.retry_ms / 1000.0).ceil
    response.headers["Retry-After"] = seconds.to_s
    return render_error("unavailable", "try again shortly", :service_unavailable) if decision.reason == :unavailable

    render_error("rate_limited", "too many requests (#{decision.rule.name}); try again in #{seconds} s", :too_many_requests)
  end
end
