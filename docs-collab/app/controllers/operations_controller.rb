class OperationsController < ApplicationController
  PAGE = 500

  # What did I miss? After a gap, a reconnect, or a night offline.
  def index
    since = Integer(params[:since].to_s, 10, exception: false) or raise AppError.new("invalid_since", "since must be a revision", :unprocessable_content)
    operations = Operation.where(document_id: document.id, revision: (since + 1)..).order(:revision).limit(PAGE)
    render json: { operations: operations.map(&:summary), latest_revision: Document.where(id: document.id).pick(:revision) }
  end

  def create
    need_role!("owner", "editor")
    client_id, seq, base_revision = params.values_at(:client_id, :seq, :base_revision)
    unless client_id.to_s.match?(/\A\h{8}(-\h{4}){3}-\h{12}\z/) && seq.is_a?(Integer) && seq.between?(1, 2**31 - 1) && base_revision.is_a?(Integer) && base_revision >= 0
      raise AppError.new("invalid_operation", "client_id must be a UUID; seq and base_revision must be numbers", :unprocessable_content)
    end

    # Raw, because params would turn an empty list into nil.
    operation = SubmitOperation.call(document:, user: current_user, client_id:, seq:, base_revision:, ops: request.request_parameters["ops"])
    render json: operation.summary, status: :created
  end
end
