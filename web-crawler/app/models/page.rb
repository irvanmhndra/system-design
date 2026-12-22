class Page < ApplicationRecord
  belongs_to :url
  belongs_to :duplicate_of, class_name: "Page", optional: true
end
