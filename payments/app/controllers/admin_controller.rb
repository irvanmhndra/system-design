class AdminController < ApplicationController
  before_action :authenticate_admin!

  def audit
    stuck = Operation.where(status: "pending", next_attempt_at: nil).order(:id).limit(100)
    render json: Audit.run.merge(pending_operations: Operation.where(status: "pending").count, stuck_operations: stuck.map(&:as_public))
  end

  def discrepancies = render(json: { discrepancies: Discrepancy.open.order(:id).limit(200).map(&:as_public) })

  # Somebody found out what it was. This changes no money: a correction is a new entry.
  def resolve
    discrepancy = Discrepancy.open.find(params[:id])
    discrepancy.update!(resolved_at: Time.current, note: text_param(:note, 500, required: true))
    render json: discrepancy.as_public
  end
end
