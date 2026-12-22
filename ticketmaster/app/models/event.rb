class Event < ApplicationRecord
  has_many :seats

  def on_sale? = on_sale_at <= Time.current
  def summary = { id:, name:, on_sale_at:, max_per_user: }
end
