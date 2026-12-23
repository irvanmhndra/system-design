class Node < ApplicationRecord
  # Postgres's clock on both sides: the machines' own clocks may differ.
  scope :live, -> { where("seen_at > now() - make_interval(secs => ?)", Typeahead.settings.node_ttl) }
end
