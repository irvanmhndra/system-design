class Statement < ApplicationRecord
  has_many :lines, class_name: "StatementLine"
  has_many :plays

  def as_json(*)
    {
      month: month.strftime("%Y-%m"), subscribers:, pool_idr:, streams:, late_streams:, not_counted:,
      lines: lines.includes(:rights_holder).order(amount_idr: :desc, rights_holder_id: :asc).map(&:as_json)
    }
  end
end
