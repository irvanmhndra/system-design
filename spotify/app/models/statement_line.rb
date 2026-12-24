class StatementLine < ApplicationRecord
  self.primary_key = %i[statement_id rights_holder_id]

  belongs_to :statement
  belongs_to :rights_holder

  def as_json(*)
    { rights_holder: rights_holder.name, streams:, amount_idr:, user_centric_idr: }
  end
end
