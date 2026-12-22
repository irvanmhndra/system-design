class CommentsController < ApplicationController
  def index
    comments = issue.comments.includes(:author).order(:id).limit(page_limit)
    comments = comments.where(id: (params[:after_id].to_i + 1)..) if params[:after_id].present?
    render json: { comments: }
  end

  # POST /v1/issues/:issue_key/comments {body}. "@budi" in the body notifies Budi.
  def create
    require_writer!(issue.project)
    comment = Issues::AddComment.call(issue:, author: current_user, body: params.require(:body))
    render json: comment, status: :created
  end
end
