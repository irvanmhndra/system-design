class CrawlController < ApplicationController
  def seed
    url = NormalizeUrl.call(params[:url].to_s) or raise AppError.new("invalid_url", "url must be an http or https address", :unprocessable_content)
    id = Frontier.add([ url ], depth: 0).first or raise AppError.new("host_full", "we already have enough URLs of this site", :conflict)
    render json: Url.find(id).slice(:id, :url, :status), status: :accepted
  end

  def stats
    render json: {
      urls: Url.group(:status).count, hosts: Host.count, waiting: Url.where(due_at: ..Time.current).count,
      pages: Page.where(duplicate_of_id: nil).count, duplicates: Page.where.not(duplicate_of_id: nil).count
    }
  end
end
