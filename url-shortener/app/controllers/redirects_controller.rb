class RedirectsController < ApplicationController
  # GET /:code — 302 (not 301): browsers would cache a 301 forever, and we'd
  # lose analytics and the ability to expire or change the link.
  def show
    url = Links::Resolve.call(params[:code])
    return render_error("not_found", "short link not found or expired", :not_found) unless url

    RedisStore.optional { ClickCounter.record(params[:code]) } # a lost click is better than a dead link
    redirect_to url, status: :found, allow_other_host: true
  end
end
