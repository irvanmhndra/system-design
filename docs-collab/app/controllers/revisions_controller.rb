class RevisionsController < ApplicationController
  def show = render(json: { revision:, content: document.content_at(revision) })

  # Going back is a new change, not a rewrite of history. Whoever is typing at
  # the moment just gets one more operation, and can undo the restore the same way.
  def restore
    need_role!("owner", "editor")
    now = Document.find(document.id)
    ops = Ot.diff(now.content, document.content_at(revision))
    operation = SubmitOperation.call(document:, user: current_user, client_id: SecureRandom.uuid, seq: 1, base_revision: now.revision, ops:)
    render json: operation.summary, status: :created
  end

  private

  def revision
    @revision ||= Integer(params[:revision], 10, exception: false).tap do |number|
      raise ActiveRecord::RecordNotFound unless number&.between?(0, document.revision)
    end
  end
end
