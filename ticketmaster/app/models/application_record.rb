class ApplicationRecord < ActiveRecord::Base
  primary_abstract_class

  # Values from an `UPDATE ... RETURNING`. Plain select_value would go through
  # the query cache, and a second identical bump in one request or job would
  # get the first answer back.
  def self.returning_values(sql)
    connection.clear_query_cache
    connection.exec_query(sql).rows.flatten
  end
end
