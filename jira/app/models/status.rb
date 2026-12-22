class Status < ApplicationRecord
  belongs_to :project

  def done? = category == "done"

  def summary = { id:, name:, category: }
end
