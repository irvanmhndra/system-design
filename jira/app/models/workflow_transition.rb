# One allowed move in a project's workflow, e.g. "In Review" -> "Done".
class WorkflowTransition < ApplicationRecord
  belongs_to :project
  belongs_to :from_status, class_name: "Status"
  belongs_to :to_status, class_name: "Status"
end
