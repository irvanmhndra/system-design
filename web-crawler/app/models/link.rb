class Link < ApplicationRecord
  belongs_to :from, class_name: "Url"
  belongs_to :to, class_name: "Url"
end
